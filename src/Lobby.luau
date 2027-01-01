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

-- Each era's leader has its own ingest queues, so the lobby requeues its tickets whenever the era changes.

local Constants = require(script.Parent.Constants)
local Ingest = require(script.Parent.Ingest)
local MatchLookup = require(script.Parent.MatchLookup)
local Services = require(script.Parent.Services)
local Types = require(script.Parent.Types)
local Utils = require(script.Parent.Utils)

local LOCAL_TIMEOUT_CHECK_INTERVAL_SECONDS = 0.5
local TICKET_ID_BYTES = 8
local MAX_TICKET_DATA_BYTES = 31 * 1024

local Lobby = {}
Lobby.__index = Lobby

export type Callbacks = {
	onTicketsUpdated: (live: { Types.Ticket }, added: { Types.Ticket }, removed: { Types.Ticket }) -> (),
}

export type Lobby = typeof(setmetatable(
	{} :: {
		options: Types.Options,
		ingest: Ingest.Ingest,
		lookup: MatchLookup.MatchLookup,
		callbacks: Callbacks,
		ticketById: { [string]: Types.Ticket },
		-- Asked of the leader and not yet answered.
		pendingCancellationTicketIds: { [string]: boolean },
		-- Tickets added before the first era. The requeue sends them, so removing one sends nothing.
		unsentTicketIds: { [string]: boolean },
		currentEra: number?,
		ingestShardCount: number?,
		requeueEra: number?,
		shouldRequeueOnNextMessage: boolean,
		isClosed: boolean,
		jobId: string,
		httpService: HttpService,
		encodingService: any,
		dateTime: typeof(DateTime),
		logger: Services.Logger,
	},
	Lobby
))

function Lobby.new(
	options: Types.Options,
	ingest: Ingest.Ingest,
	lookup: MatchLookup.MatchLookup,
	callbacks: Callbacks,
	jobId: string,
	httpService: HttpService,
	encodingService: any,
	dateTime: typeof(DateTime),
	logger: Services.Logger
): Lobby
	return setmetatable({
		options = options,
		ingest = ingest,
		lookup = lookup,
		callbacks = callbacks,
		ticketById = {},
		pendingCancellationTicketIds = {},
		unsentTicketIds = {},
		currentEra = nil,
		ingestShardCount = nil,
		requeueEra = nil,
		shouldRequeueOnNextMessage = false,
		isClosed = false,
		jobId = jobId,
		httpService = httpService,
		encodingService = encodingService,
		dateTime = dateTime,
		logger = logger,
	}, Lobby)
end

local function nowMs(self: Lobby): number
	return self.dateTime.now().UnixTimestampMillis
end

local function expiresAtMs(ticket: Types.Ticket): number
	return ticket.createdAtMs + ticket.durationSeconds * 1000
end

-- A match made before expiration may still be in flight.
local function localTimeoutAtMs(self: Lobby, ticket: Types.Ticket): number
	return expiresAtMs(ticket) + 2 * self.options.tickIntervalSeconds * 1000
end

local function getSecondsUntilExpiration(self: Lobby, deadlineMs: number): number?
	local remainingMs = deadlineMs - nowMs(self)
	if remainingMs <= 0 then
		return nil
	end
	return math.ceil(remainingMs / 1000)
end

-- Runs the callback in its own thread, so an error or yield in developer code can't break the lobby.
local function spawnUserCallback(self: Lobby, name: string, callback: (...any) -> (), ...: any)
	task.spawn(xpcall, callback, function(err)
		self.logger:Warn(`{name} errored: {debug.traceback(tostring(err))}`)
	end, ...)
end

local function newRemoval(self: Lobby, ticket: Types.Ticket, shouldBroadcast: boolean): Types.TicketRemoval
	return {
		t = "TicketRemoval",
		r = ticket.id,
		e = expiresAtMs(ticket),
		o = self.jobId,
		b = shouldBroadcast,
	}
end

-- Only a ticket that was sent is removed, and sending needs an era. Resends while the era changes, since the new
-- era's requeue may have carried the ticket over. A cancellation is resent by the requeue instead.
local function sendRemovalAsync(self: Lobby, ticket: Types.Ticket, shouldBroadcast: boolean): (boolean, any)
	local removal = newRemoval(self, ticket, shouldBroadcast)
	local secondsUntilExpiration = getSecondsUntilExpiration(self, removal.e)
	if secondsUntilExpiration == nil then
		return true
	end
	repeat
		local era = self.currentEra :: number
		local ok, err = pcall(function()
			self.ingest:addAsync(era, removal, secondsUntilExpiration, self.ingestShardCount)
		end)
		if not ok then
			self.logger:Warn(`failed to send removal for ticket {ticket.id}: {err}`)
			return false, err
		end
		self.logger:Info(`sent removal for ticket {ticket.id} in era {era}`)
	until shouldBroadcast or self.currentEra == era
	return true
end

local function notifyTicketsUpdated(self: Lobby, added: { Types.Ticket }, removed: { Types.Ticket })
	local live = {}
	for _, ticket in self.ticketById do
		table.insert(live, ticket)
	end
	self.callbacks.onTicketsUpdated(live, added, removed)
end

local function forget(self: Lobby, ticket: Types.Ticket)
	self.ticketById[ticket.id] = nil
	self.pendingCancellationTicketIds[ticket.id] = nil
	self.unsentTicketIds[ticket.id] = nil
end

local function notifyFailed(self: Lobby, ticket: Types.Ticket, reason: Types.FailureReason)
	self.logger:Info(`ticket {ticket.id} failed: {reason}`)
	local onTicketFailed = self.options.onTicketFailed
	if onTicketFailed then
		spawnUserCallback(self, "onTicketFailed", onTicketFailed, ticket, reason)
	end
end

function Lobby.applyFailure(self: Lobby, ticketId: string, reason: Types.FailureReason)
	local ticket = self.ticketById[ticketId]
	if ticket then
		forget(self, ticket)
		notifyTicketsUpdated(self, {}, { ticket })
		notifyFailed(self, ticket, reason)
	end
end

local function runLocalTimeoutLoopAsync(self: Lobby)
	while not self.isClosed do
		task.wait(LOCAL_TIMEOUT_CHECK_INTERVAL_SECONDS)
		local now = nowMs(self)
		local timedOut = {}
		for _, ticket in self.ticketById do
			if now >= localTimeoutAtMs(self, ticket) then
				forget(self, ticket)
				table.insert(timedOut, ticket)
			end
		end
		if #timedOut > 0 then
			notifyTicketsUpdated(self, {}, timedOut)
			for _, ticket in timedOut do
				notifyFailed(self, ticket, "Expired")
			end
		end
	end
end

-- A requeue takes as few requests as fit in 32 KB values.
local function buildRequeueBatches(self: Lobby, now: number): { Types.TicketAddBatch }
	local batches: { Types.TicketAddBatch } = {}
	-- Starts full, so the first ticket opens a batch.
	local bytes = math.huge
	for _, ticket in self.ticketById do
		if self.pendingCancellationTicketIds[ticket.id] or now >= expiresAtMs(ticket) then
			continue
		end
		local ticketBytes = Utils.getJsonBytes(ticket, self.httpService) + 1
		if bytes + ticketBytes > Constants.MAX_MEMORY_STORE_VALUE_BYTES then
			local batch: Types.TicketAddBatch = { t = "TicketAddBatch", a = {}, o = self.jobId }
			table.insert(batches, batch)
			bytes = Utils.getJsonBytes(batch, self.httpService)
		end
		table.insert(batches[#batches].a, ticket)
		bytes += ticketBytes
	end
	return batches
end

local function buildRequeueRemovalBatches(self: Lobby, now: number): { Types.TicketRemovalBatch }
	local latestExpiresAtMs = 0
	for ticketId in self.pendingCancellationTicketIds do
		latestExpiresAtMs = math.max(latestExpiresAtMs, expiresAtMs(self.ticketById[ticketId]))
	end
	local batches: { Types.TicketRemovalBatch } = {}
	local bytes = math.huge
	for ticketId in self.pendingCancellationTicketIds do
		if now >= expiresAtMs(self.ticketById[ticketId]) then
			continue
		end
		local ticketIdBytes = Utils.getJsonBytes(ticketId, self.httpService) + 1
		if bytes + ticketIdBytes > Constants.MAX_MEMORY_STORE_VALUE_BYTES then
			local batch: Types.TicketRemovalBatch =
				{ t = "TicketRemovalBatch", r = {}, e = latestExpiresAtMs, o = self.jobId }
			table.insert(batches, batch)
			bytes = Utils.getJsonBytes(batch, self.httpService)
		end
		table.insert(batches[#batches].r, ticketId)
		bytes += ticketIdBytes
	end
	return batches
end

local function tryRequeueAsync(self: Lobby, era: number): boolean
	local tasks = {}
	local now = nowMs(self)
	for _, batch in buildRequeueBatches(self, now) do
		table.insert(tasks, function()
			local latestExpiresAtMs = -math.huge
			for _, ticket in batch.a do
				latestExpiresAtMs = math.max(latestExpiresAtMs, expiresAtMs(ticket))
			end
			local secondsUntilExpiration = getSecondsUntilExpiration(self, latestExpiresAtMs)
			if secondsUntilExpiration then
				self.ingest:addAsync(era, batch, secondsUntilExpiration, self.ingestShardCount)
			end
		end)
	end
	for _, batch in buildRequeueRemovalBatches(self, now) do
		table.insert(tasks, function()
			local secondsUntilExpiration = getSecondsUntilExpiration(self, batch.e)
			if secondsUntilExpiration then
				self.ingest:addAsync(era, batch, secondsUntilExpiration, self.ingestShardCount)
			end
		end)
	end
	local ok = true
	for _, result in Utils.runAllAsync(tasks) do
		if not result.ok then
			ok = false
			self.logger:Warn(`failed to requeue tickets in era {era}: {result.result}`)
		end
	end
	if ok and #tasks > 0 then
		self.logger:Info(`requeued tickets in {#tasks} requests for era {era}`)
	end
	return ok
end

local function startRequeue(self: Lobby, era: number)
	if self.requeueEra == era then
		return
	end
	self.requeueEra = era
	self.shouldRequeueOnNextMessage = false
	task.spawn(function()
		local ok = tryRequeueAsync(self, era)
		if self.requeueEra == era then
			self.requeueEra = nil
			self.shouldRequeueOnNextMessage = not ok
		end
	end)
end

function Lobby.observeIngestShardCount(self: Lobby, shardCount: number)
	self.ingestShardCount = shardCount
end

function Lobby.observeEra(self: Lobby, era: number)
	local currentEra = self.currentEra
	if currentEra == nil or era > currentEra then
		self.currentEra = era
		table.clear(self.unsentTicketIds)
		if next(self.ticketById) ~= nil then
			startRequeue(self, era)
		end
	elseif self.shouldRequeueOnNextMessage then
		startRequeue(self, currentEra)
	end
end

local function generateId(self: Lobby, byteCount: number): string
	local bytes = buffer.create(byteCount)
	for i = 0, byteCount - 1 do
		buffer.writeu8(bytes, i, math.random(0, 255))
	end
	return buffer.tostring(self.encodingService:Base64Encode(bytes))
end

local function createTicketAsync(self: Lobby, data: { [string]: any }): Types.Ticket
	if self.isClosed then
		error("the pool was unregistered while the ticket was being added", 0)
	end
	local createdAtMs = nowMs(self)
	local ticket: Types.Ticket = Utils.deepFreeze({
		id = generateId(self, TICKET_ID_BYTES),
		createdAtMs = createdAtMs,
		durationSeconds = self.options.ticketDurationSeconds,
		data = data,
	})
	self.ticketById[ticket.id] = ticket

	-- With no era yet, the ticket is sent by the requeue when the first era is observed.
	local era = self.currentEra
	if era == nil then
		self.unsentTicketIds[ticket.id] = true
	else
		local ok, err = pcall(function()
			local secondsUntilExpiration = getSecondsUntilExpiration(self, expiresAtMs(ticket))
			if secondsUntilExpiration then
				self.ingest:addAsync(era, {
					t = "TicketAdd",
					a = ticket,
					o = self.jobId,
				}, secondsUntilExpiration, self.ingestShardCount)
			end
		end)
		if not ok then
			if self.ticketById[ticket.id] == ticket then
				forget(self, ticket)
			end
			-- The add may have landed even though it errored.
			task.spawn(sendRemovalAsync, self, ticket, false)
			notifyTicketsUpdated(self, {}, {})
			error(err, 0)
		end
	end
	notifyTicketsUpdated(self, { ticket }, {})
	self.logger:Info(`added ticket {ticket.id} in era {era or "unknown"}`)
	return ticket
end

-- Keep the ticket until the leader answers or the local fallback expires it.
function Lobby.removeFromPoolAsync(self: Lobby, ticketId: string)
	local ticket = self.ticketById[ticketId]
	if ticket == nil then
		error(`ticket {ticketId} isn't waiting on this server`, 0)
	elseif nowMs(self) >= expiresAtMs(ticket) then
		return
	elseif self.unsentTicketIds[ticketId] then
		self:applyFailure(ticketId, "Removed")
		return
	end
	-- Set before sending, so a requeue that starts meanwhile carries the cancellation.
	local wasPending = self.pendingCancellationTicketIds[ticketId]
	self.pendingCancellationTicketIds[ticketId] = true
	local ok, err = sendRemovalAsync(self, ticket, true)
	if not ok then
		if self.ticketById[ticketId] == ticket and not wasPending then
			self.pendingCancellationTicketIds[ticketId] = nil
		end
		error(err, 0)
	end
end

function Lobby.hasTickets(self: Lobby): boolean
	return next(self.ticketById) ~= nil
end

-- Decoding gives the ticket a copy in the same form other servers will see.
local function copyData(self: Lobby, data: any): { [string]: any }
	if type(data) ~= "table" then
		error("data must be a table", 0)
	end
	local ok, json = pcall(self.httpService.JSONEncode, self.httpService, data)
	if not ok then
		error(`data must be JSON-serializable: {json}`, 0)
	elseif #json > MAX_TICKET_DATA_BYTES then
		error(`data must be at most {MAX_TICKET_DATA_BYTES} bytes as JSON, got {#json}`, 0)
	end
	return self.httpService:JSONDecode(json)
end

function Lobby.addToPoolAsync(self: Lobby, data: { [string]: any }): Types.Ticket
	return createTicketAsync(self, copyData(self, data))
end

function Lobby.applyMatch(self: Lobby, match: Types.Match)
	local ticketsInLobby = {}
	for _, ticketId in match.ticketIds do
		local ticket = self.ticketById[ticketId]
		if ticket then
			forget(self, ticket)
			table.insert(ticketsInLobby, ticket)
		end
	end
	if #ticketsInLobby == 0 then
		return
	end
	notifyTicketsUpdated(self, {}, ticketsInLobby)
	task.spawn(function()
		local ok, err: any = pcall(self.lookup.writeAsync, self.lookup, match)
		if not ok then
			self.logger:Warn(`failed to write match data for match {match.matchId}: {err}`)
		end
		local onMatchFound = self.options.onMatchFound
		if onMatchFound then
			for _, ticket in ticketsInLobby do
				spawnUserCallback(self, "onMatchFound", onMatchFound, ticket, match)
			end
		end
	end)
end

function Lobby.start(self: Lobby)
	task.spawn(runLocalTimeoutLoopAsync, self)
end

-- Leaves tickets in the pool, so the game decides what to remove. The tickets stay held so removeFromPoolAsync still
-- removes them during shutdown.
function Lobby.close(self: Lobby)
	self.isClosed = true
end

return Lobby
