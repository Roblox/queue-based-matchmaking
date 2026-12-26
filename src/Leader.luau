--!strict
-- Copyright 2026 Roblox Corporation
--
-- Permission is hereby granted, free of charge, to any person obtaining a copy
-- of this software and associated documentation files (the "Software"), to deal
-- in the Software without restriction, including without limitation the rights
-- to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
-- copies of the Software, and to permit persons to whom the Software is
-- furnished to do so, subject to the following conditions:
--
-- The above copyright notice and this permission notice shall be included in all
-- copies or substantial portions of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
-- IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
-- FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
-- AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
-- LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
-- OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
-- SOFTWARE.

local Constants = require(script.Parent.Constants)
local Ingest = require(script.Parent.Ingest)
local LeaderElection = require(script.Parent.LeaderElection)
local MatchHistory = require(script.Parent.MatchHistory)
local MatchResults = require(script.Parent.MatchResults)
local NotificationPublisher = require(script.Parent.NotificationPublisher)
local Pool = require(script.Parent.Pool)
local Services = require(script.Parent.Services)
local Types = require(script.Parent.Types)
local Utils = require(script.Parent.Utils)

local MAX_ELECTION_POLLS_PER_SECOND = 150
local HISTORY_LOAD_ATTEMPTS = 3
local HISTORY_LOAD_RETRY_DELAY_SECONDS = 0.5
local RENEW_INTERVAL_SECONDS = 10
local HEARTBEAT_INTERVAL_SECONDS = 10

local Leader = {}
Leader.__index = Leader

export type Leader = typeof(setmetatable(
	{} :: {
		options: Types.Options,
		ingest: Ingest.Ingest,
		election: LeaderElection.LeaderElection,
		pool: Pool.Pool,
		results: MatchResults.MatchResults,
		publisher: NotificationPublisher.NotificationPublisher,
		history: MatchHistory.MatchHistory,
		-- Removed tickets whose lobby hasn't been told yet.
		pendingRemovalByTicketId: { [string]: { lobbyId: string, reason: Types.FailureReason } },
		isEligible: boolean,
		lastLeaderSeenAtMs: number?,
		stats: Types.Stats,
		lastTickAtMs: number?,
		sleeper: thread?,
		sleepTimer: thread?,
		ledEra: number?,
		gen: number,
		isClosing: boolean,
		isBusy: boolean,
		isLeader: boolean,
		leaseUntilMs: number,
		heartbeater: thread?,
		closeWaiter: thread?,
		httpService: HttpService,
		dateTime: typeof(DateTime),
		logger: Services.Logger,
	},
	Leader
))

function Leader.new(
	options: Types.Options,
	ingest: Ingest.Ingest,
	election: LeaderElection.LeaderElection,
	results: MatchResults.MatchResults,
	publisher: NotificationPublisher.NotificationPublisher,
	history: MatchHistory.MatchHistory,
	httpService: HttpService,
	dateTime: typeof(DateTime),
	logger: Services.Logger
): Leader
	return setmetatable({
		options = options,
		ingest = ingest,
		election = election,
		pool = Pool.new(),
		results = results,
		publisher = publisher,
		history = history,
		httpService = httpService,
		dateTime = dateTime,
		logger = logger,
		pendingRemovalByTicketId = {},
		isEligible = false,
		lastLeaderSeenAtMs = nil,
		stats = {
			lobbyCount = 0,
			ticketCount = 0,
			ticketsEnqueuedPerSecond = nil,
		},
		lastTickAtMs = nil,
		sleeper = nil,
		sleepTimer = nil,
		ledEra = nil,
		gen = 0,
		isClosing = false,
		isBusy = false,
		isLeader = false,
		leaseUntilMs = 0,
		heartbeater = nil,
		closeWaiter = nil,
	}, Leader)
end

-- Starts an era from match history, so tickets the previous leader matched aren't matched again.
local function bootstrapAsync(self: Leader, era: number)
	if era == self.ledEra then
		return
	end
	local history = Utils.retryWithBackoffAsync(function()
		return self.history:loadAsync()
	end, HISTORY_LOAD_ATTEMPTS, HISTORY_LOAD_RETRY_DELAY_SECONDS)
	self.pool = Pool.new()
	self.pendingRemovalByTicketId = {}
	self.ingest:reset(history.ingestShardCount)
	for _, ticketId in history.closedTicketIds do
		self.pool:remove(ticketId, history.untilMs)
	end
	self.publisher:restoreCursors(history.cursors or {})
	self.ledEra = era
	self.gen = 0
	self.lastTickAtMs = nil
end

local function validateProposal(
	self: Leader,
	proposal: any,
	used: { [string]: boolean },
	nowMs: number
): ({ string }?, string?)
	if
		typeof(proposal) ~= "table"
		or typeof(proposal.tickets) ~= "table"
		or #proposal.tickets == 0
		or typeof(proposal.matchData) ~= "table"
	then
		return nil, "it needs a nonempty tickets array and a matchData table"
	end
	local ok, err = pcall(Utils.getJsonBytes, proposal.matchData, self.httpService)
	if not ok then
		return nil, `its matchData isn't JSON-serializable: {err}`
	end
	local ticketIds = {}
	local inProposal = {}
	for _, ticket in proposal.tickets do
		local id = if typeof(ticket) == "table" then ticket.id else nil
		local poolTicket = if typeof(id) == "string" then self.pool:getTicket(id) else nil
		if poolTicket == nil or poolTicket.ticket ~= ticket then
			return nil, "it names a ticket that isn't live, or a copy of one"
		elseif inProposal[id] then
			return nil, `it names ticket {id} twice`
		elseif used[id] then
			return nil, `ticket {id} is already in an earlier proposal`
		elseif nowMs >= poolTicket.ticket.createdAtMs + poolTicket.ticket.durationSeconds * 1000 then
			return nil, `ticket {id} has expired`
		end
		inProposal[id] = true
		table.insert(ticketIds, id)
	end
	return ticketIds, nil
end

local function toMatches(self: Leader, proposals: any, gen: number, nowMs: number): { Types.Match }
	if typeof(proposals) ~= "table" then
		self.logger:Warn(`matchFunction returned a {typeof(proposals)}, expected an array of proposals`)
		return {}
	end
	local matches = {}
	local used = {}
	for index, proposal in proposals do
		local ticketIds, problem = validateProposal(self, proposal, used, nowMs)
		if ticketIds == nil then
			self.logger:Warn(`dropping match proposal {index} in gen {gen}: {problem}`)
			continue
		end
		for _, ticketId in ticketIds do
			used[ticketId] = true
		end
		table.insert(matches, {
			matchId = self.httpService:GenerateGUID(false),
			ticketIds = ticketIds,
			matchData = proposal.matchData,
		})
	end
	return matches
end

local function holdsLease(self: Leader): boolean
	return self.dateTime.now().UnixTimestampMillis < self.leaseUntilMs
end

local function updateStats(self: Leader, matchedTicketIds: { string }, joins: number, nowMs: number)
	local isMatched = {}
	for _, ticketId in matchedTicketIds do
		isMatched[ticketId] = true
	end
	local ticketCount = 0
	local lobbyCount = 0
	local lobbyIds = {}
	for ticketId, poolTicket in self.pool:getTickets() do
		if isMatched[ticketId] then
			continue
		end
		ticketCount += 1
		if not lobbyIds[poolTicket.lobbyId] then
			lobbyIds[poolTicket.lobbyId] = true
			lobbyCount += 1
		end
	end
	local lastTickAtMs = self.lastTickAtMs
	self.lastTickAtMs = nowMs
	self.stats = {
		lobbyCount = lobbyCount,
		ticketCount = ticketCount,
		ticketsEnqueuedPerSecond = if lastTickAtMs and nowMs > lastTickAtMs
			then joins / ((nowMs - lastTickAtMs) / 1000)
			else nil,
	}
end

-- Archives and checks the lease before publishing, so every published notification is recoverable and a
-- leader that lost its lease never publishes. Returns false if leadership was lost.
local function tryCommitAsync(
	self: Leader,
	era: number,
	gen: number,
	matches: { Types.Match },
	joins: number,
	tickAtMs: number
): boolean
	local cancelledTicketIds, playerLeftTicketIds = {}, {}
	for ticketId, removal in self.pendingRemovalByTicketId do
		table.insert(if removal.reason == "PlayerLeft" then playerLeftTicketIds else cancelledTicketIds, ticketId)
	end
	local written = self.results:writeAsync(era, gen, matches, cancelledTicketIds, playerLeftTicketIds)
	local matchedTicketIds = {}
	local publishedRemovedTicketIds = {}
	-- Matched or removed. History keeps both, so the next leader ignores a requeue of either.
	local closedTicketIds = {}
	local lobbyIdByTicketId: { [string]: string } = {}
	for _, partition in written do
		for _, match in partition.matches do
			for _, ticketId in match.ticketIds do
				table.insert(matchedTicketIds, ticketId)
				table.insert(closedTicketIds, ticketId)
				-- validateProposal only accepts tickets in the pool.
				lobbyIdByTicketId[ticketId] = (self.pool:getTicket(ticketId) :: Types.PoolTicket).lobbyId
			end
		end
		for _, ticketIds in { partition.cancelled, partition.playerLeft } do
			for _, ticketId in ticketIds do
				table.insert(publishedRemovedTicketIds, ticketId)
				table.insert(closedTicketIds, ticketId)
				lobbyIdByTicketId[ticketId] = self.pendingRemovalByTicketId[ticketId].lobbyId
			end
		end
	end
	updateStats(self, matchedTicketIds, joins, tickAtMs)
	local shardCount = self.ingest:getShardCount()
	local plan = self.publisher:plan(era, gen, written, lobbyIdByTicketId, shardCount)
	local isArchived = self.publisher:archiveAsync(plan)
	if not holdsLease(self) then
		return false
	elseif not isArchived then
		self.logger:Warn(`skipping gen {gen} in era {era} because its notifications weren't archived`)
		return true
	end

	local nowMs = self.dateTime.now().UnixTimestampMillis
	local historySeconds = math.ceil(self.options.ticketDurationSeconds)
	for _, ticketId in matchedTicketIds do
		local ticket = (self.pool:getTicket(ticketId) :: Types.PoolTicket).ticket
		local expiresAtMs = ticket.createdAtMs + ticket.durationSeconds * 1000
		self.pool:remove(ticketId, expiresAtMs)
		historySeconds = math.max(historySeconds, math.ceil((expiresAtMs - nowMs) / 1000))
	end
	for _, ticketId in publishedRemovedTicketIds do
		self.pendingRemovalByTicketId[ticketId] = nil
	end
	local results = Utils.runAllAsync({
		function()
			self.publisher:publishAsync(plan)
		end,
		function()
			self.history:writeAsync(era, gen, closedTicketIds, plan.cursors, shardCount, historySeconds)
		end,
	})
	for _, result in results do
		if not result.ok then
			self.logger:Warn(`failed to publish or record gen {gen} in era {era}: {result.result}`)
		end
	end
	return true
end

-- With a reason, the lobby is told once the ticket is removed. Without one, the removal isn't answered.
local function removeTicket(
	self: Leader,
	ticketId: string,
	expiresAtMs: number,
	lobbyId: string,
	reason: Types.FailureReason?
)
	if reason == nil then
		self.pool:remove(ticketId, expiresAtMs)
	elseif not self.pool:isTombstoned(ticketId) then
		-- A ticket that already matched stays matched.
		self.pool:remove(ticketId, expiresAtMs)
		self.pendingRemovalByTicketId[ticketId] = { lobbyId = lobbyId, reason = reason }
	end
end

-- Returns how many new tickets joined, not counting requeues.
local function drainChangesAsync(self: Leader, era: number, nowMs: number): number
	local joins = 0
	for _, event in self.ingest:drainAsync(era, nowMs) do
		if event.t == "TicketAdd" then
			if
				self.pool:add({ ticket = Utils.fromJsonEncodableTicket(event.a), lobbyId = event.o }, nowMs) == "Added"
			then
				joins += 1
			end
		elseif event.t == "TicketAddBatch" then
			for _, jsonEncodableTicket in event.a do
				self.pool:add({ ticket = Utils.fromJsonEncodableTicket(jsonEncodableTicket), lobbyId = event.o }, nowMs)
			end
		elseif event.t == "TicketRemovalBatch" then
			for _, ticketId in event.r do
				removeTicket(self, ticketId, event.e, event.o, if event.b then "Cancelled" else nil)
			end
			for _, ticketId in event.p do
				removeTicket(self, ticketId, event.e, event.o, if event.b then "PlayerLeft" else nil)
			end
		else
			removeTicket(self, event.r, event.e, event.o, if event.b then event.f else nil)
		end
	end
	self.pool:expireTickets(nowMs)
	return joins
end

local function proposeMatches(self: Leader, gen: number, live: { Types.Ticket }): { Types.Match }
	local ok, proposals = pcall(self.options.matchFunction, live)
	if not ok then
		self.logger:Warn(`matchFunction errored: {proposals}`)
		return {}
	end
	return toMatches(self, proposals, gen, self.dateTime.now().UnixTimestampMillis)
end

local function tryTickAsync(self: Leader, era: number, gen: number): boolean
	if not holdsLease(self) then
		return false
	end
	local nowMs = self.dateTime.now().UnixTimestampMillis
	self.pool:pruneTombstones(nowMs)
	local joins = drainChangesAsync(self, era, nowMs)
	local live = {}
	for _, poolTicket in self.pool:getTickets() do
		table.insert(live, poolTicket.ticket)
	end
	local matches: { Types.Match } = {}
	if #live > 0 then
		matches = proposeMatches(self, gen, live)
		if not holdsLease(self) then
			return false
		end
	end
	self.logger:Info(`tick {gen}: {#live} live, {#matches} matches`)
	return tryCommitAsync(self, era, gen, matches, joins, nowMs)
end

local function wake(self: Leader)
	local timer = self.sleepTimer
	self.sleepTimer = nil
	if timer then
		task.cancel(timer)
	end
	local sleeper = self.sleeper
	self.sleeper = nil
	if sleeper then
		-- Not task.defer, which Jest's fake timers don't control.
		task.delay(0, task.spawn, sleeper)
	end
end

local function sleepAsync(self: Leader, seconds: number?)
	self.sleeper = coroutine.running()
	if seconds then
		self.sleepTimer = task.delay(seconds, function()
			self.sleepTimer = nil
			wake(self)
		end)
	end
	coroutine.yield()
end

local function waitForAcquireTurnAsync(self: Leader)
	while not self.isClosing do
		if not self.isEligible then
			sleepAsync(self, nil)
			continue
		end
		local lastSeenAtMs = self.lastLeaderSeenAtMs
		if not lastSeenAtMs then
			return
		end
		local remaining = lastSeenAtMs / 1000
			+ Constants.LEADER_LEASE_SECONDS
			- self.dateTime.now().UnixTimestampMillis / 1000
		if remaining > 0 then
			sleepAsync(self, remaining)
			continue
		end
		local jitter = math.random() * self.stats.lobbyCount / MAX_ELECTION_POLLS_PER_SECOND
		if jitter > 0 then
			sleepAsync(self, jitter)
		end
		if self.lastLeaderSeenAtMs == lastSeenAtMs then
			return
		end
	end
end

local function runRenewLoopAsync(self: Leader, era: number)
	while true do
		task.wait(RENEW_INTERVAL_SECONDS)
		local startedAtMs = self.dateTime.now().UnixTimestampMillis
		local ok, renewedEra = pcall(self.election.renewAsync, self.election)
		if not ok then
			self.logger:Warn(`failed to renew leadership in era {era}: {renewedEra}`)
		elseif renewedEra == era then
			self.leaseUntilMs = startedAtMs + Constants.LEADER_LEASE_SECONDS * 1000
		else
			self.leaseUntilMs = 0
		end
		if not holdsLease(self) then
			wake(self)
			return
		end
	end
end

local function runHeartbeatLoopAsync(self: Leader, era: number)
	while true do
		if holdsLease(self) then
			self.publisher:publishHeartbeatAsync(era, self.gen, self.stats, self.ingest:getShardCount())
		end
		task.wait(HEARTBEAT_INTERVAL_SECONDS)
	end
end

local function cancel(thread: thread)
	if coroutine.status(thread) ~= "dead" then
		task.cancel(thread)
	end
end

local function leadAsync(self: Leader, era: number)
	self.logger:Info(`job {self.election.jobId} became leader in era {era}`)
	while not self.isClosing do
		local startedAtMs = self.dateTime.now().UnixTimestampMillis
		self.gen += 1
		local ok, isStillLeader = pcall(tryTickAsync, self, era, self.gen)
		if not ok then
			self.logger:Warn(`tick {self.gen} failed in era {era}: {isStillLeader}`)
			isStillLeader = holdsLease(self)
		end
		if not isStillLeader or self.isClosing then
			return
		end
		local elapsedSeconds = (self.dateTime.now().UnixTimestampMillis - startedAtMs) / 1000
		sleepAsync(self, math.max(self.options.tickIntervalSeconds - elapsedSeconds, 0))
	end
end

local function releaseAsync(self: Leader, era: number)
	local ok, released = pcall(self.election.tryReleaseAsync, self.election)
	if not ok then
		self.logger:Warn(`failed to release leadership in era {era}: {released}`)
	elseif released then
		self.logger:Info(`job {self.election.jobId} released leadership in era {era}`)
		self.gen += 1
		self.publisher:publishReleaseAsync(era, self.gen, self.stats, self.ingest:getShardCount())
	end
end

local function leadEraAsync(self: Leader, era: number)
	if self.isClosing then
		return
	end
	bootstrapAsync(self, era)
	if not self.isClosing and holdsLease(self) then
		self.isLeader = true
		self.heartbeater = task.spawn(runHeartbeatLoopAsync, self, era)
		leadAsync(self, era)
	end
end

local function runAsync(self: Leader)
	while true do
		waitForAcquireTurnAsync(self)
		if self.isClosing then
			return
		end

		self.isBusy = true
		local acquireStartedAtMs = self.dateTime.now().UnixTimestampMillis
		local ok, era = pcall(self.election.tryAcquireAsync, self.election)
		if not ok then
			self.logger:Warn(`failed to acquire leadership: {era}`)
		elseif era then
			self.leaseUntilMs = acquireStartedAtMs + Constants.LEADER_LEASE_SECONDS * 1000
			local renewer = task.spawn(runRenewLoopAsync, self, era)
			local led, err: any = pcall(leadEraAsync, self, era)
			if not led then
				self.logger:Warn(`failed to lead era {era}: {err}`)
			end
			cancel(renewer)
			if self.heartbeater then
				cancel(self.heartbeater)
				self.heartbeater = nil
			end
			releaseAsync(self, era)
			self.isLeader = false
		end
		self.isBusy = false
		self.lastLeaderSeenAtMs = self.dateTime.now().UnixTimestampMillis

		local closeWaiter = self.closeWaiter
		if closeWaiter then
			self.closeWaiter = nil
			task.spawn(closeWaiter)
		end
	end
end

function Leader.start(self: Leader)
	task.spawn(runAsync, self)
end

function Leader.closeAsync(self: Leader)
	self.isClosing = true
	wake(self)
	if not self.isBusy then
		return
	end
	local previous = self.closeWaiter
	self.closeWaiter = coroutine.running()
	coroutine.yield()
	if previous then
		task.spawn(previous)
	end
end

function Leader.observeMatchNotification(self: Leader)
	if self.isLeader then
		return
	end
	self.lastLeaderSeenAtMs = self.dateTime.now().UnixTimestampMillis
end

function Leader.observeHeartbeat(self: Leader, heartbeat: Types.Heartbeat)
	if self.isLeader then
		return
	end
	self.stats = heartbeat.s
	local nowMs = self.dateTime.now().UnixTimestampMillis
	if heartbeat.r then
		self.lastLeaderSeenAtMs = nowMs - Constants.LEADER_LEASE_SECONDS * 1000
		wake(self)
	else
		self.lastLeaderSeenAtMs = nowMs
	end
end

function Leader.setEligible(self: Leader, isEligible: boolean)
	if self.isEligible == isEligible then
		return
	end
	self.isEligible = isEligible
	wake(self)
end

return Leader
