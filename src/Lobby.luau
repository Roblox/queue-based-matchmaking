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

local EXPIRATION_CHECK_INTERVAL_SECONDS = 0.5
local MAX_TICKET_BYTES = 31 * 1024
local TICKET_ID_BYTES = 8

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
		-- Asked of the leader and not yet answered, with the reason sent with each request.
		pendingRemovalReasonByTicketId: { [string]: Types.FailureReason },
		-- Tickets added before the first era. The requeue sends them, so removing one sends nothing.
		unsentTicketIds: { [string]: boolean },
		-- Tickets whose add is being sent. "PlayerLeft" once a player on the ticket leaves meanwhile.
		addStateByTicketId: { [string]: "Sending" | "PlayerLeft" },
		currentEra: number?,
		ingestShardCount: number?,
		requeueEra: number?,
		shouldRequeueOnNextMessage: boolean,
		isClosed: boolean,
		jobId: string,
		httpService: HttpService,
		encodingService: any,
		players: any,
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
	players: any,
	dateTime: typeof(DateTime),
	logger: Services.Logger
): Lobby
	return setmetatable({
		options = options,
		ingest = ingest,
		lookup = lookup,
		callbacks = callbacks,
		ticketById = {},
		pendingRemovalReasonByTicketId = {},
		unsentTicketIds = {},
		addStateByTicketId = {},
		currentEra = nil,
		ingestShardCount = nil,
		requeueEra = nil,
		shouldRequeueOnNextMessage = false,
		isClosed = false,
		jobId = jobId,
		httpService = httpService,
		encodingService = encodingService,
		players = players,
		dateTime = dateTime,
		logger = logger,
	}, Lobby)
end

local function nowMs(self: Lobby): number
	return self.dateTime.now().UnixTimestampMillis
end

local function getSecondsUntilExpiration(self: Lobby, expiresAtMs: number): number?
	local remainingMs = expiresAtMs - nowMs(self)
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
		e = ticket.createdAtMs + ticket.durationSeconds * 1000,
		o = self.jobId,
		b = shouldBroadcast,
		f = if shouldBroadcast then self.pendingRemovalReasonByTicketId[ticket.id] else nil,
	}
end

-- Only a ticket that was sent is removed, and sending needs an era. Resends while the era changes, since the new
-- era's requeue may have carried the ticket over. A removal that asks for an answer is resent by the requeue instead.
local function sendRemovalEventAsync(self: Lobby, event: Types.TicketRemoval | Types.TicketRemovalBatch)
	local secondsUntilExpiration = getSecondsUntilExpiration(self, event.e)
	if secondsUntilExpiration == nil then
		return
	end
	repeat
		local era = self.currentEra :: number
		self.ingest:addAsync(era, event, secondsUntilExpiration, self.ingestShardCount)
	until event.b or self.currentEra == era
end

local function sendRemovalAsync(self: Lobby, ticket: Types.Ticket, shouldBroadcast: boolean): (boolean, any)
	local removal = newRemoval(self, ticket, shouldBroadcast)
	local ok, err = pcall(function(): any
		sendRemovalEventAsync(self, removal)
		return nil
	end)
	if ok then
		self.logger:Info(`sent removal for ticket {ticket.id}`)
	else
		self.logger:Warn(`failed to send removal for ticket {ticket.id}: {err}`)
	end
	return ok, err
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
	self.pendingRemovalReasonByTicketId[ticket.id] = nil
	self.unsentTicketIds[ticket.id] = nil
end

local function notifyFailed(self: Lobby, ticket: Types.Ticket, reason: Types.FailureReason)
	self.logger:Info(`ticket {ticket.id} failed: {reason}`)
	local onTicketFailed = self.options.onTicketFailed
	if onTicketFailed then
		spawnUserCallback(self, "onTicketFailed", onTicketFailed, ticket, reason)
	end
end

local function forgetAndNotifyFailed(self: Lobby, ticket: Types.Ticket, reason: Types.FailureReason)
	forget(self, ticket)
	notifyTicketsUpdated(self, {}, { ticket })
	notifyFailed(self, ticket, reason)
end

local function expire(self: Lobby, ticket: Types.Ticket)
	local isUnsent = self.unsentTicketIds[ticket.id]
	forget(self, ticket)
	if not isUnsent then
		task.spawn(sendRemovalAsync, self, ticket, false)
	end
	notifyFailed(self, ticket, "Expired")
end

local function runExpirationLoopAsync(self: Lobby)
	while not self.isClosed do
		task.wait(EXPIRATION_CHECK_INTERVAL_SECONDS)
		local now = nowMs(self)
		local expired = {}
		for _, ticket in self.ticketById do
			if now >= ticket.createdAtMs + ticket.durationSeconds * 1000 then
				table.insert(expired, ticket)
			end
		end
		for _, ticket in expired do
			expire(self, ticket)
		end
		if #expired > 0 then
			notifyTicketsUpdated(self, {}, expired)
		end
	end
end

-- A requeue takes as few requests as fit in 32 KB values.
local function buildRequeueBatches(self: Lobby): { Types.TicketAddBatch }
	local batches: { Types.TicketAddBatch } = {}
	-- Starts full, so the first ticket opens a batch.
	local bytes = math.huge
	for _, ticket in self.ticketById do
		if self.pendingRemovalReasonByTicketId[ticket.id] then
			continue
		end
		local jsonEncodableTicket = Utils.toJsonEncodableTicket(ticket)
		local ticketBytes = Utils.getJsonBytes(jsonEncodableTicket, self.httpService) + 1
		if bytes + ticketBytes > Constants.MAX_MEMORY_STORE_VALUE_BYTES then
			local batch: Types.TicketAddBatch = { t = "TicketAddBatch", a = {}, o = self.jobId }
			table.insert(batches, batch)
			bytes = Utils.getJsonBytes(batch, self.httpService)
		end
		table.insert(batches[#batches].a, jsonEncodableTicket)
		bytes += ticketBytes
	end
	return batches
end

-- Packs the tickets' removals into as few events as fit. A broadcast removal goes in the list for its reason.
local function buildRemovalBatches(
	self: Lobby,
	tickets: { Types.Ticket },
	shouldBroadcast: boolean
): { Types.TicketRemovalBatch }
	local latestExpiresAtMs = 0
	for _, ticket in tickets do
		latestExpiresAtMs = math.max(latestExpiresAtMs, ticket.createdAtMs + ticket.durationSeconds * 1000)
	end
	local batches: { Types.TicketRemovalBatch } = {}
	-- Starts full, so the first ticket opens a batch.
	local bytes = math.huge
	for _, ticket in tickets do
		local ticketIdBytes = Utils.getJsonBytes(ticket.id, self.httpService) + 1
		if bytes + ticketIdBytes > Constants.MAX_MEMORY_STORE_VALUE_BYTES then
			local batch: Types.TicketRemovalBatch =
				{ t = "TicketRemovalBatch", r = {}, p = {}, e = latestExpiresAtMs, o = self.jobId, b = shouldBroadcast }
			table.insert(batches, batch)
			bytes = Utils.getJsonBytes(batch, self.httpService)
		end
		local batch = batches[#batches]
		local hasPlayerLeft = shouldBroadcast and self.pendingRemovalReasonByTicketId[ticket.id] == "PlayerLeft"
		table.insert(if hasPlayerLeft then batch.p else batch.r, ticket.id)
		bytes += ticketIdBytes
	end
	return batches
end

local function tryRequeueAsync(self: Lobby, era: number): boolean
	local tasks = {}
	for _, batch in buildRequeueBatches(self) do
		table.insert(tasks, function()
			local latestExpiresAtMs = -math.huge
			for _, ticket in batch.a do
				latestExpiresAtMs = math.max(latestExpiresAtMs, ticket.c + ticket.s * 1000)
			end
			local secondsUntilExpiration = getSecondsUntilExpiration(self, latestExpiresAtMs)
			if secondsUntilExpiration then
				self.ingest:addAsync(era, batch, secondsUntilExpiration, self.ingestShardCount)
			end
		end)
	end
	local pendingRemovalTickets = {}
	for ticketId in self.pendingRemovalReasonByTicketId do
		table.insert(pendingRemovalTickets, self.ticketById[ticketId])
	end
	for _, batch in buildRemovalBatches(self, pendingRemovalTickets, true) do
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

local function addTicketAsync(self: Lobby, ticket: Types.Ticket): Types.Ticket
	if self.isClosed then
		error("the pool was unregistered while the ticket was being added", 0)
	end
	self.ticketById[ticket.id] = ticket

	-- With no era yet, the ticket is sent by the requeue when the first era is observed.
	local era = self.currentEra
	if era == nil then
		self.unsentTicketIds[ticket.id] = true
	else
		self.addStateByTicketId[ticket.id] = "Sending"
		local ok, err = pcall(function()
			local secondsUntilExpiration =
				getSecondsUntilExpiration(self, ticket.createdAtMs + ticket.durationSeconds * 1000)
			if secondsUntilExpiration then
				self.ingest:addAsync(era, {
					t = "TicketAdd",
					a = Utils.toJsonEncodableTicket(ticket),
					o = self.jobId,
				}, secondsUntilExpiration, self.ingestShardCount)
			end
		end)
		if ok and self.addStateByTicketId[ticket.id] == "PlayerLeft" then
			-- handlePlayerRemoving forgot the ticket.
			ok, err = false, "a player on the ticket left while it was being added"
		end
		self.addStateByTicketId[ticket.id] = nil
		if not ok then
			if self.ticketById[ticket.id] == ticket then
				forget(self, ticket)
			end
			-- The add may have landed even though it errored.
			task.spawn(sendRemovalAsync, self, ticket, false)
			notifyTicketsUpdated(self, {}, {})
			error(err, 0)
		end
		-- closeAsync removed the ticket while it was being sent.
		if self.isClosed and self.ticketById[ticket.id] ~= ticket then
			error("the pool was unregistered while the ticket was being added", 0)
		end
	end
	notifyTicketsUpdated(self, { ticket }, {})
	self.logger:Info(`added ticket {ticket.id} in era {era or "unknown"}`)
	return ticket
end

-- The ticket stays held until the leader answers with the removal or a match.
local function removeAsync(self: Lobby, ticketId: string, reason: Types.FailureReason)
	local ticket = self.ticketById[ticketId]
	if ticket == nil then
		error(`ticket {ticketId} isn't waiting on this server`, 0)
	elseif self.unsentTicketIds[ticketId] then
		forgetAndNotifyFailed(self, ticket, reason)
		return
	end
	-- Set before sending, so a requeue that starts meanwhile carries the removal. The first reason is kept.
	local wasPending = self.pendingRemovalReasonByTicketId[ticketId] ~= nil
	if not wasPending then
		self.pendingRemovalReasonByTicketId[ticketId] = reason
	end
	local ok, err = sendRemovalAsync(self, ticket, true)
	if not ok then
		if self.ticketById[ticketId] == ticket and not wasPending then
			self.pendingRemovalReasonByTicketId[ticketId] = nil
		end
		error(err, 0)
	end
end

function Lobby.removeFromPoolAsync(self: Lobby, ticketId: string)
	removeAsync(self, ticketId, "Cancelled")
end

--[[
	Asks the leader to remove every ticket this server holds that includes the player, unless playerLeaveBehavior is
	"None". A ticket with several players is removed as a whole. A removal that fails to send is logged by
	sendRemovalAsync, and the ticket waits until it matches or expires. A ticket whose add is still being sent is
	forgotten instead, and its add throws.
--]]
function Lobby.handlePlayerRemoving(self: Lobby, userId: Types.UserId)
	if self.options.playerLeaveBehavior ~= "RemoveTicket" then
		return
	end
	local ticketIds = {}
	for ticketId, ticket in self.ticketById do
		if not ticket.playerData[userId] then
			continue
		elseif self.addStateByTicketId[ticketId] then
			self.addStateByTicketId[ticketId] = "PlayerLeft"
			forget(self, ticket)
		elseif not self.pendingRemovalReasonByTicketId[ticketId] then
			table.insert(ticketIds, ticketId)
		end
	end
	for _, ticketId in ticketIds do
		task.spawn(pcall, removeAsync, self, ticketId, "PlayerLeft" :: Types.FailureReason)
	end
end

function Lobby.hasTickets(self: Lobby): boolean
	return next(self.ticketById) ~= nil
end

local function validateTicketData(
	self: Lobby,
	ticketData: { [string]: any },
	playerData: { [Types.UserId]: { [string]: any } }
)
	if type(ticketData) ~= "table" then
		error("ticketData must be a table", 0)
	end
	if type(playerData) ~= "table" then
		error("playerData must be a table of tables keyed by UserId", 0)
	end
	for userId, data in playerData do
		if type(userId) ~= "number" or type(data) ~= "table" then
			error("playerData must be a table of tables keyed by UserId", 0)
		end
	end
	-- The module can only track players who are on this server.
	for userId in playerData do
		if self.players:GetPlayerByUserId(userId) == nil then
			error(`player {userId} is not on this server`, 0)
		end
	end
end

function Lobby.addToPoolAsync(
	self: Lobby,
	playerData: { [Types.UserId]: { [string]: any } },
	ticketData: { [string]: any }
): Types.Ticket
	validateTicketData(self, ticketData, playerData)
	local jsonEncodableTicket = Utils.toJsonEncodableTicket({
		id = generateId(self, TICKET_ID_BYTES),
		createdAtMs = nowMs(self),
		durationSeconds = self.options.ticketDurationSeconds,
		data = ticketData,
		playerData = playerData,
	})
	local ok, json = pcall(self.httpService.JSONEncode, self.httpService, jsonEncodableTicket)
	if not ok then
		error(`ticketData and playerData must be JSON-serializable: {json}`, 0)
	elseif #json > MAX_TICKET_BYTES then
		error(`ticket must be at most {MAX_TICKET_BYTES} bytes as JSON, got {#json}`, 0)
	end
	-- Decoding gives the ticket a copy in the same form other servers will see.
	local ticket = Utils.deepFreeze(Utils.fromJsonEncodableTicket(self.httpService:JSONDecode(json)))
	return addTicketAsync(self, ticket)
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
				spawnUserCallback(self, "onMatchFound", onMatchFound, match.matchId, ticket)
			end
		end
	end)
end

function Lobby.applyTicketFailed(self: Lobby, ticketId: string, reason: Types.FailureReason)
	local ticket = self.ticketById[ticketId]
	if ticket then
		forgetAndNotifyFailed(self, ticket, reason)
	end
end

function Lobby.start(self: Lobby)
	task.spawn(runExpirationLoopAsync, self)
end

--[[
	Treats every player as having left: unless playerLeaveBehavior is "None", removes each ticket with players. This
	server stops listening once it closes, so the removals ask for no answer and onTicketFailed doesn't run. Tickets
	without players stay in the pool and stay held, so removeFromPoolAsync still removes them.
--]]
function Lobby.closeAsync(self: Lobby)
	self.isClosed = true
	if self.options.playerLeaveBehavior ~= "RemoveTicket" then
		return
	end
	local removed = {}
	for _, ticket in self.ticketById do
		if next(ticket.playerData) ~= nil then
			table.insert(removed, ticket)
		end
	end
	if #removed == 0 then
		return
	end
	-- Only a ticket that was sent is removed.
	local sent = {}
	for _, ticket in removed do
		if not self.unsentTicketIds[ticket.id] then
			table.insert(sent, ticket)
		end
		forget(self, ticket)
	end
	notifyTicketsUpdated(self, {}, removed)
	local tasks = {}
	for _, batch in buildRemovalBatches(self, sent, false) do
		table.insert(tasks, function()
			sendRemovalEventAsync(self, batch)
		end)
	end
	for _, result in Utils.runAllAsync(tasks) do
		if not result.ok then
			self.logger:Warn(`failed to send removals while unregistering: {result.result}`)
		end
	end
end

return Lobby
