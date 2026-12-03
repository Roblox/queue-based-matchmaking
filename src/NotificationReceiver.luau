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

--[[
	Receives matches for one lobby id on its shard's topic, subscribing only while they're needed. MessagingService
	can drop messages, so missed ones are read back from NotificationArchive. Recovery never goes below the floor,
	the start of the gen in which the topic subscribed.
--]]

local BloomFilter = require(script.Parent.BloomFilter)
local Constants = require(script.Parent.Constants)
local MatchResults = require(script.Parent.MatchResults)
local NotificationArchive = require(script.Parent.NotificationArchive)
local NotificationUtils = require(script.Parent.NotificationUtils)
local Services = require(script.Parent.Services)
local Types = require(script.Parent.Types)
local Utils = require(script.Parent.Utils)

type MessageKey = Types.MessageKey

local SUBSCRIBE_TIMEOUT_SECONDS = 10
local SUBSCRIBE_RETRY_SECONDS = 1
local MAX_SUBSCRIBE_RETRY_SECONDS = 30
local MATCH_UNSUBSCRIBE_DELAY_SECONDS = 5
local MAX_RECOVERY_GENS = 5
local PARTITION_READ_ATTEMPTS = 2
local PARTITION_READ_RETRY_DELAY_SECONDS = 0.5

local NotificationReceiver = {}
NotificationReceiver.__index = NotificationReceiver

export type Listener = {
	onMatch: (Types.Match) -> (),
	onNotification: (notification: Types.Notification, isNewest: boolean) -> (),
}

type PendingPartition = {
	key: MessageKey,
	partitionNumber: number,
	addedAt: number,
}

export type NotificationReceiver = typeof(setmetatable(
	{} :: {
		poolName: string,
		lobbyId: string,
		shard: number,
		listener: Listener,
		results: MatchResults.MatchResults,
		subscribeError: string?,
		heartbeatConnection: RBXScriptConnection?,
		matchConnection: RBXScriptConnection?,
		isNeeded: boolean,
		isSubscribing: boolean,
		unsubscribeTimer: thread?,
		readyWaiters: { thread },
		floorKey: MessageKey?,
		isClosed: boolean,
		newestKey: MessageKey?,
		newestHeartbeatKey: MessageKey?,
		stats: Types.Stats?,
		-- Match notifications this server has, so recovery only reads the ones it missed from the archive.
		seen: { [string]: boolean },
		-- Oldest first. Entries expire with the archive, since recovery can't read back further than that.
		seenOrder: { { id: string, seenAt: number } },
		inFlightIds: { [string]: boolean },
		-- Partitions whose read failed, retried on each heartbeat until they expire.
		pendingPartitions: { [string]: PendingPartition },
		readingPartitionIds: { [string]: boolean },
		archive: NotificationArchive.NotificationArchive,
		messagingService: MessagingService,
		encodingService: any,
		logger: Services.Logger,
	},
	NotificationReceiver
))

function NotificationReceiver.new(
	poolName: string,
	lobbyId: string,
	listener: Listener,
	results: MatchResults.MatchResults,
	archive: NotificationArchive.NotificationArchive,
	messagingService: MessagingService,
	encodingService: any,
	logger: Services.Logger
): NotificationReceiver
	return setmetatable({
		poolName = poolName,
		lobbyId = lobbyId,
		shard = NotificationUtils.getShard(lobbyId),
		listener = listener,
		results = results,
		subscribeError = nil,
		heartbeatConnection = nil,
		matchConnection = nil,
		isNeeded = false,
		isSubscribing = false,
		unsubscribeTimer = nil,
		readyWaiters = {},
		floorKey = nil,
		isClosed = false,
		newestKey = nil,
		newestHeartbeatKey = nil,
		stats = nil,
		seen = {},
		seenOrder = {},
		inFlightIds = {},
		pendingPartitions = {},
		readingPartitionIds = {},
		archive = archive,
		messagingService = messagingService,
		encodingService = encodingService,
		logger = logger,
	}, NotificationReceiver)
end

local function formatMessageKey(key: MessageKey): string
	return `{key.e}_{key.g}_{key.n}`
end

local function compareMessageKeys(a: MessageKey, b: MessageKey): number
	if a.e ~= b.e then
		return a.e - b.e
	elseif a.g ~= b.g then
		return a.g - b.g
	end
	return a.n - b.n
end

local function genFloor(key: MessageKey): MessageKey
	return { e = key.e, g = key.g, n = 0 }
end

-- The topic can subscribe before any notification arrives, leaving no key to set the floor from.
local function initFloor(self: NotificationReceiver, key: MessageKey)
	if self.floorKey == nil then
		self.floorKey = genFloor(key)
	end
end

local function isNewer(key: MessageKey, than: MessageKey?): boolean
	return than == nil or compareMessageKeys(key, than) > 0
end

-- A heartbeat shares its tick's gen with that tick's match messages, sorts before them, and can arrive after
-- them, so heartbeats are only compared with other heartbeats.
local function observe(self: NotificationReceiver, notification: Types.Notification)
	local isNewest = isNewer(notification.k, self.newestKey)
	if isNewest then
		self.newestKey = notification.k
	end
	if notification.t == "Heartbeat" then
		isNewest = isNewer(notification.k, self.newestHeartbeatKey)
		if isNewest then
			self.newestHeartbeatKey = notification.k
			-- Frozen because getStats returns it and the leader reads it.
			self.stats = Utils.deepFreeze(notification.s)
		end
	end
	self.listener.onNotification(notification, isNewest)
end

local function markSeen(self: NotificationReceiver, id: string): boolean
	if self.seen[id] then
		return false
	end
	local now = os.time()
	local order = self.seenOrder
	local expired = 0
	while expired < #order and now - order[expired + 1].seenAt >= Constants.NOTIFICATION_ARCHIVE_SECONDS do
		expired += 1
		self.seen[order[expired].id] = nil
	end
	if expired > 0 then
		order = table.move(order, expired + 1, #order, 1, {})
		self.seenOrder = order
	end
	self.seen[id] = true
	table.insert(order, { id = id, seenAt = now })
	return true
end

local function applyMatchesAsync(self: NotificationReceiver, key: MessageKey, partitionNumber: number)
	local id = `{key.e}_{key.g}_{partitionNumber}`
	if self.readingPartitionIds[id] then
		return
	end
	self.readingPartitionIds[id] = true
	local ok, matches = pcall(Utils.retryWithBackoffAsync, function()
		return self.results:getPartitionAsync(key.e, key.g, partitionNumber)
	end, PARTITION_READ_ATTEMPTS, PARTITION_READ_RETRY_DELAY_SECONDS)
	self.readingPartitionIds[id] = nil
	if not ok then
		if self.pendingPartitions[id] == nil then
			self.logger:Warn(`failed to read match partition {id}, retrying on heartbeats: {matches}`)
			self.pendingPartitions[id] = { key = key, partitionNumber = partitionNumber, addedAt = os.time() }
		end
		return
	end
	self.pendingPartitions[id] = nil
	if matches == nil then
		self.logger:Warn(`match partition {id} expired before it was read`)
		return
	end
	for _, match in matches do
		self.listener.onMatch(Utils.deepFreeze(match))
	end
end

local function retryPendingPartitions(self: NotificationReceiver)
	local now = os.time()
	for id, pending in self.pendingPartitions do
		if now - pending.addedAt >= Constants.MATCH_RESULTS_SECONDS then
			self.pendingPartitions[id] = nil
			self.logger:Warn(`giving up on match partition {id}: it expired before a read succeeded`)
		else
			task.spawn(applyMatchesAsync, self, pending.key, pending.partitionNumber)
		end
	end
end

-- The listener ignores matches for tickets it doesn't hold, so delivering one twice is harmless.
local function dispatchMatches(self: NotificationReceiver, notification: Types.MatchNotification)
	local key = notification.k
	local ok, bloom = pcall(self.encodingService.Base64Decode, self.encodingService, buffer.fromstring(notification.b))
	if not ok or buffer.len(bloom) == 0 then
		self.logger:Warn(`dropping match notification {formatMessageKey(key)} with malformed bloom`)
		return
	end
	for partitionNumber = notification.f, notification.l do
		if BloomFilter.contains(bloom, NotificationUtils.getPairKey(self.lobbyId, partitionNumber)) then
			task.spawn(applyMatchesAsync, self, key, partitionNumber)
		end
	end
end

local function processMatch(self: NotificationReceiver, notification: Types.MatchNotification): boolean
	if not markSeen(self, formatMessageKey(notification.k)) then
		return false
	end
	dispatchMatches(self, notification)
	return true
end

local function aboveFloor(self: NotificationReceiver, key: MessageKey): boolean
	local floorKey = self.floorKey
	return floorKey ~= nil and compareMessageKeys(key, floorKey) > 0
end

local function isReceivingMatches(self: NotificationReceiver): boolean
	return self.matchConnection ~= nil and self.isNeeded
end

local function recoverMessageAsync(self: NotificationReceiver, key: MessageKey): Types.MatchNotification?
	local id = formatMessageKey(key)
	if not isReceivingMatches(self) or not aboveFloor(self, key) or self.seen[id] or self.inFlightIds[id] then
		return nil
	end
	self.inFlightIds[id] = true
	local ok, notification = pcall(self.archive.readAsync, self.archive, self.shard, key)
	self.inFlightIds[id] = nil
	if not ok then
		self.logger:Warn(`failed to read notification archive at {self.shard}_{id}: {notification}`)
		return nil
	end
	if notification == nil or not processMatch(self, notification) then
		return nil
	end
	return notification
end

-- Recovers key's gen up to key, then follows previousKey back while it keeps finding missed messages.
-- A gen with nothing new was already walked back from when its messages arrived.
local function recoverAsync(self: NotificationReceiver, key: MessageKey)
	local current = key
	for _ = 1, MAX_RECOVERY_GENS do
		local recovered: { Types.MatchNotification } = {}
		local tasks = {}
		for messageNumber = 1, current.n do
			local sibling = { e = current.e, g = current.g, n = messageNumber }
			table.insert(tasks, function()
				local notification = recoverMessageAsync(self, sibling)
				if notification then
					table.insert(recovered, notification)
				end
			end)
		end
		Utils.runAllAsync(tasks)
		local previousKey = if #recovered > 0 then recovered[1].p else nil
		if previousKey == nil or not aboveFloor(self, previousKey) then
			return
		end
		current = previousKey
	end
end

local function recoverFrom(self: NotificationReceiver, key: MessageKey?)
	if key and aboveFloor(self, key) then
		task.spawn(recoverAsync, self, key)
	end
end

local function onMatchMessage(self: NotificationReceiver, notification: Types.MatchNotification)
	initFloor(self, notification.k)
	observe(self, notification)
	if processMatch(self, notification) then
		recoverFrom(self, notification.p)
	end
end

-- The cursor catches a lost newest message, which no later message points back to.
local function onHeartbeat(self: NotificationReceiver, heartbeat: Types.Heartbeat)
	observe(self, heartbeat)
	if not isReceivingMatches(self) then
		return
	end
	retryPendingPartitions(self)
	-- A heartbeat has no cursor for a shard that hasn't had a message yet, so its first message still needs a floor
	-- below it to be recovered if it's dropped.
	initFloor(self, heartbeat.k)
	for _, cursor in heartbeat.c do
		if cursor.s == self.shard then
			recoverFrom(self, cursor.k)
		end
	end
end

local function subscribeWithRetryAsync(
	self: NotificationReceiver,
	topicName: string,
	onMessage: (any) -> (),
	shouldContinue: () -> boolean
): RBXScriptConnection?
	local service = self.messagingService
	local delaySeconds = SUBSCRIBE_RETRY_SECONDS
	while shouldContinue() do
		local ok, result = pcall(service.SubscribeAsync, service, topicName, function(message)
			onMessage(message.Data)
		end)
		if ok then
			self.logger:Info(`subscribed to {topicName}`)
			if self.isClosed then
				result:Disconnect()
				return nil
			end
			return result
		end
		self.subscribeError = tostring(result)
		self.logger:Warn(`failed to subscribe to {topicName}: {result}`)
		task.wait(delaySeconds)
		delaySeconds = math.min(delaySeconds * 2, MAX_SUBSCRIBE_RETRY_SECONDS)
	end
	return nil
end

local function subscribeHeartbeatsAsync(self: NotificationReceiver)
	self.heartbeatConnection = subscribeWithRetryAsync(
		self,
		NotificationUtils.getHeartbeatTopic(self.poolName),
		function(heartbeat: Types.Heartbeat)
			onHeartbeat(self, heartbeat)
		end,
		function()
			return not self.isClosed
		end
	)
end

local function wakeReadyWaiters(self: NotificationReceiver, isReady: boolean)
	local waiters = self.readyWaiters
	self.readyWaiters = {}
	for _, waiter in waiters do
		task.spawn(waiter, isReady)
	end
end

-- Delayed so matches needed again soon keep the subscription.
local function scheduleUnsubscribe(self: NotificationReceiver)
	if self.matchConnection == nil or self.unsubscribeTimer then
		return
	end
	self.unsubscribeTimer = task.delay(MATCH_UNSUBSCRIBE_DELAY_SECONDS, function()
		self.unsubscribeTimer = nil
		local connection = self.matchConnection
		if connection then
			connection:Disconnect()
			self.matchConnection = nil
			-- With no tickets left on this server, none of the pending partitions' matches are for it.
			table.clear(self.pendingPartitions)
			self.logger:Info(`unsubscribed from {NotificationUtils.getTopic(self.poolName, self.shard)}`)
		end
	end)
end

local function subscribeMatchesAsync(self: NotificationReceiver)
	local connection = subscribeWithRetryAsync(
		self,
		NotificationUtils.getTopic(self.poolName, self.shard),
		function(notification: Types.MatchNotification)
			onMatchMessage(self, notification)
		end,
		function()
			return self.isNeeded and not self.isClosed
		end
	)
	self.isSubscribing = false
	if connection == nil then
		return
	end
	self.matchConnection = connection
	-- Messages from before this gen were published while matches weren't needed, so none are for this server.
	local newestKey = self.newestKey
	self.floorKey = if newestKey then genFloor(newestKey) else nil
	wakeReadyWaiters(self, true)
	if not self.isNeeded then
		scheduleUnsubscribe(self)
	end
end

function NotificationReceiver.start(self: NotificationReceiver)
	task.spawn(subscribeHeartbeatsAsync, self)
end

-- Matches are only received while needed, so MessagingService quota isn't spent on a server with no tickets.
function NotificationReceiver.setNeeded(self: NotificationReceiver, isNeeded: boolean)
	self.isNeeded = isNeeded
	if self.isClosed then
		return
	elseif not isNeeded then
		scheduleUnsubscribe(self)
	elseif self.unsubscribeTimer then
		task.cancel(self.unsubscribeTimer)
		self.unsubscribeTimer = nil
	elseif self.matchConnection == nil and not self.isSubscribing then
		self.isSubscribing = true
		task.spawn(subscribeMatchesAsync, self)
	end
end

-- Waits until matches for the lobby can arrive. Call it after setNeeded(true).
function NotificationReceiver.tryWaitUntilReadyAsync(self: NotificationReceiver): (boolean, string?)
	if self.isClosed then
		return false, self.subscribeError
	elseif self.matchConnection then
		return true, nil
	end
	local thread = coroutine.running()
	table.insert(self.readyWaiters, thread)
	local timeout = task.delay(SUBSCRIBE_TIMEOUT_SECONDS, function()
		local index = table.find(self.readyWaiters, thread)
		if index then
			table.remove(self.readyWaiters, index)
			task.spawn(thread, false)
		end
	end)
	if coroutine.yield() then
		task.cancel(timeout)
		return true, nil
	end
	return false, self.subscribeError or "timed out"
end

function NotificationReceiver.close(self: NotificationReceiver)
	self.isClosed = true
	self.subscribeError = "the pool was unregistered"
	if self.unsubscribeTimer then
		task.cancel(self.unsubscribeTimer)
		self.unsubscribeTimer = nil
	end
	if self.heartbeatConnection then
		self.heartbeatConnection:Disconnect()
		self.heartbeatConnection = nil
	end
	if self.matchConnection then
		self.matchConnection:Disconnect()
		self.matchConnection = nil
	end
	wakeReadyWaiters(self, false)
	self.logger:Info("closed")
end

function NotificationReceiver.getStats(self: NotificationReceiver): Types.Stats?
	return self.stats
end

return NotificationReceiver
