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
	can drop messages, so each heartbeat checks back from the shard's cursor to the last key already checked, and
	reads the messages this server missed from NotificationArchive. A match message whose previousKey is missing
	starts that check right away.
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
local PARTITION_READ_ATTEMPTS = 2
local PARTITION_READ_RETRY_DELAY_SECONDS = 0.5

local NotificationReceiver = {}
NotificationReceiver.__index = NotificationReceiver

export type Listener = {
	onMatch: (Types.Match) -> (),
	onTicketFailed: (ticketId: string, reason: Types.FailureReason) -> (),
	-- isNewest is whether the message is the newest of its kind this server has received.
	onMatchNotification: (notification: Types.MatchNotification, isNewest: boolean) -> (),
	onHeartbeat: (heartbeat: Types.Heartbeat, isNewest: boolean) -> (),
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
		-- Every message on the shard up to this key was received, read back, or published before matches were needed.
		checkedUpToKey: MessageKey?,
		isChecking: boolean,
		isClosed: boolean,
		newestKey: MessageKey?,
		newestHeartbeatKey: MessageKey?,
		stats: Types.Stats?,
		-- Match notifications this server has, so checking only reads the ones it missed and can walk back through
		-- the rest.
		seen: { [string]: Types.MatchNotification },
		-- Oldest first. Entries expire with the archive, since checking can't read back further than that.
		seenOrder: { { id: string, seenAt: number } },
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
		checkedUpToKey = nil,
		isChecking = false,
		isClosed = false,
		newestKey = nil,
		newestHeartbeatKey = nil,
		stats = nil,
		seen = {},
		seenOrder = {},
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

-- Sorts before every message in key's gen.
local function beforeGen(key: MessageKey): MessageKey
	return { e = key.e, g = key.g, n = 0 }
end

--[[
	The topic can subscribe before any notification arrives, leaving no key to start checking from. Starting before
	the oldest key the first notification refers to lets a match dropped just before it still be recovered, at the
	cost of a few reads of messages published before subscribing.
--]]
local function initCheckedUpTo(self: NotificationReceiver, key: MessageKey)
	if self.checkedUpToKey == nil then
		self.checkedUpToKey = beforeGen(key)
	end
end

local function isNewer(key: MessageKey, than: MessageKey?): boolean
	return than == nil or compareMessageKeys(key, than) > 0
end

local function observeMatchNotification(self: NotificationReceiver, notification: Types.MatchNotification)
	local isNewest = isNewer(notification.k, self.newestKey)
	if isNewest then
		self.newestKey = notification.k
	end
	self.listener.onMatchNotification(notification, isNewest)
end

-- A heartbeat shares its tick's gen with that tick's match messages, sorts before them, and can arrive after
-- them, so heartbeats are only compared with other heartbeats.
local function observeHeartbeat(self: NotificationReceiver, heartbeat: Types.Heartbeat)
	if isNewer(heartbeat.k, self.newestKey) then
		self.newestKey = heartbeat.k
	end
	local previousKey = self.newestHeartbeatKey
	local isNewest = previousKey == nil or compareMessageKeys(heartbeat.k, previousKey) >= 0
	if isNewest then
		self.newestHeartbeatKey = heartbeat.k
		if previousKey == nil or heartbeat.k.e > previousKey.e then
			self.logger:Info(`job {heartbeat.j} is now leader in era {heartbeat.k.e}`)
		end
		-- Frozen because getStats returns it and the leader reads it.
		self.stats = Utils.deepFreeze(heartbeat.s)
	end
	self.listener.onHeartbeat(heartbeat, isNewest)
end

local function markSeen(self: NotificationReceiver, notification: Types.MatchNotification): boolean
	local id = formatMessageKey(notification.k)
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
	self.seen[id] = notification
	table.insert(order, { id = id, seenAt = now })
	return true
end

local function applyMatchesAsync(self: NotificationReceiver, key: MessageKey, partitionNumber: number)
	local id = `{key.e}_{key.g}_{partitionNumber}`
	if self.readingPartitionIds[id] then
		return
	end
	self.readingPartitionIds[id] = true
	local ok, partition = pcall(Utils.retryWithBackoffAsync, function()
		return self.results:getPartitionAsync(key.e, key.g, partitionNumber)
	end, PARTITION_READ_ATTEMPTS, PARTITION_READ_RETRY_DELAY_SECONDS)
	self.readingPartitionIds[id] = nil
	if not ok then
		if self.pendingPartitions[id] == nil then
			self.logger:Warn(`failed to read match partition {id}, retrying on heartbeats: {partition}`)
			self.pendingPartitions[id] = { key = key, partitionNumber = partitionNumber, addedAt = os.time() }
		end
		return
	end
	self.pendingPartitions[id] = nil
	if partition == nil then
		self.logger:Warn(`match partition {id} expired before it was read`)
		return
	end
	for _, match in partition.matches do
		self.listener.onMatch(Utils.deepFreeze(match))
	end
	for _, ticketId in partition.cancelled do
		self.listener.onTicketFailed(ticketId, "Cancelled")
	end
	for _, ticketId in partition.playerLeft do
		self.listener.onTicketFailed(ticketId, "PlayerLeft")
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

-- The listener ignores matches and removals for tickets it doesn't hold, so delivering one twice is harmless.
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

-- Returns whether the notification was new to this server.
local function processMatch(self: NotificationReceiver, notification: Types.MatchNotification): boolean
	if not markSeen(self, notification) then
		return false
	end
	dispatchMatches(self, notification)
	return true
end

local function isUnchecked(self: NotificationReceiver, key: MessageKey): boolean
	local checkedUpToKey = self.checkedUpToKey
	return checkedUpToKey ~= nil and compareMessageKeys(key, checkedUpToKey) > 0
end

local function isReceivingMatches(self: NotificationReceiver): boolean
	return self.matchConnection ~= nil and self.isNeeded
end

--[[
	Reads the messages of key's gen up to key that this server missed. Returns the gen's previousKey, or nil if none of
	its messages are known or one is gone from the archive, and whether every read succeeded. Every message of a
	published gen was archived, and older gens expire first, so once one is gone every older one is too.
--]]
local function checkGenAsync(self: NotificationReceiver, key: MessageKey): (MessageKey?, boolean)
	local previousKey: MessageKey? = nil
	local isComplete = true
	local isExpired = false
	local tasks = {}
	for messageNumber = 1, key.n do
		local messageKey = { e = key.e, g = key.g, n = messageNumber }
		local seen = self.seen[formatMessageKey(messageKey)]
		if seen then
			previousKey = seen.p
			continue
		end
		table.insert(tasks, function()
			local ok, notification = pcall(self.archive.readAsync, self.archive, self.shard, messageKey)
			if not ok then
				isComplete = false
				self.logger:Warn(`failed to read match notification {formatMessageKey(messageKey)}: {notification}`)
			elseif notification then
				if processMatch(self, notification) then
					self.logger:Info(`recovered match notification {formatMessageKey(messageKey)} from the archive`)
				end
				previousKey = notification.p
			else
				isExpired = true
			end
		end)
	end
	Utils.runAllAsync(tasks)
	return if isExpired then nil else previousKey, isComplete
end

--[[
	Walks back from fromKey through each gen's previousKey to checkedUpToKey, reading every message in between that
	this server missed. fromKey must be the last key of its gen, like a cursor or a previousKey, so the walk knows how
	many messages the gen has. checkedUpToKey only moves once every read succeeded, so the next heartbeat retries a
	failed one.
--]]
local function checkAsync(self: NotificationReceiver, fromKey: MessageKey)
	if self.isChecking then
		return
	end
	self.isChecking = true
	local isComplete = true
	local current: MessageKey? = fromKey
	while current and isUnchecked(self, current) and isReceivingMatches(self) do
		local previousKey, isGenComplete = checkGenAsync(self, current)
		isComplete = isComplete and isGenComplete
		current = previousKey
	end
	if isComplete and isReceivingMatches(self) and isUnchecked(self, fromKey) then
		self.checkedUpToKey = fromKey
	end
	self.isChecking = false
end

local function isMissingAny(self: NotificationReceiver, key: MessageKey): boolean
	for messageNumber = 1, key.n do
		if not self.seen[formatMessageKey({ e = key.e, g = key.g, n = messageNumber })] then
			return true
		end
	end
	return false
end

local function onMatchMessage(self: NotificationReceiver, notification: Types.MatchNotification)
	initCheckedUpTo(self, notification.p or notification.k)
	observeMatchNotification(self, notification)
	processMatch(self, notification)
	-- A message is missing right behind this one, so check now instead of waiting for the next heartbeat's cursor.
	local previousKey = notification.p
	if previousKey and isUnchecked(self, previousKey) and isMissingAny(self, previousKey) then
		task.spawn(checkAsync, self, previousKey)
	end
end

-- The cursor is the shard's last key as of the previous tick, so checking back from it finds every missed message.
local function onHeartbeat(self: NotificationReceiver, heartbeat: Types.Heartbeat)
	observeHeartbeat(self, heartbeat)
	if not isReceivingMatches(self) then
		return
	end
	retryPendingPartitions(self)
	local cursorKey: MessageKey? = nil
	for _, cursor in heartbeat.c do
		if cursor.s == self.shard then
			cursorKey = cursor.k
		end
	end
	-- A heartbeat has no cursor for a shard that hasn't had a message yet, so its first message still needs a key
	-- below it to be checked from if it's dropped.
	initCheckedUpTo(self, cursorKey or heartbeat.k)
	if cursorKey then
		task.spawn(checkAsync, self, cursorKey)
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
			-- With no tickets left on this server, nothing pending is for it, and subscribing again picks a new key
			-- to check from.
			table.clear(self.pendingPartitions)
			self.checkedUpToKey = nil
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
	self.checkedUpToKey = if newestKey then beforeGen(newestKey) else nil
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
