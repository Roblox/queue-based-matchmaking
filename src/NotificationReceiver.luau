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
	Receives matches for the lobby ids that need them, each on its shard's topic, subscribing to a shard only while
	one of its lobby ids needs it. Each shard keeps its own state, so shards are checked and recovered separately.
	MessagingService can drop messages, so each heartbeat checks back from a shard's cursor to the last key already
	checked, and reads the messages this server missed from NotificationArchive. A match message whose previousKey
	is missing starts that check right away.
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
	onCancelled: (ticketId: string) -> (),
	-- isNewest is whether the message is the newest of its kind this server has received.
	onMatchNotification: (notification: Types.MatchNotification, isNewest: boolean) -> (),
	onHeartbeat: (heartbeat: Types.Heartbeat, isNewest: boolean) -> (),
}

type PendingPartition = {
	key: MessageKey,
	partitionNumber: number,
	addedAt: number,
}

type ShardState = {
	shard: number,
	-- The lobby ids on this shard whose matches are needed.
	lobbyIds: { [string]: boolean },
	matchConnection: RBXScriptConnection?,
	isSubscribing: boolean,
	unsubscribeTimer: thread?,
	readyWaiters: { thread },
	-- Every message on the shard up to this key was received, read back, or published before matches were needed.
	checkedUpToKey: MessageKey?,
	isChecking: boolean,
	-- Match notifications this server has, so checking only reads the ones it missed and can walk back through
	-- the rest.
	seen: { [string]: Types.MatchNotification },
	-- Oldest first. Entries expire with the archive, since checking can't read back further than that.
	seenOrder: { { id: string, seenAt: number } },
	-- Partitions whose read failed, retried on each heartbeat until they expire.
	pendingPartitions: { [string]: PendingPartition },
	readingPartitionIds: { [string]: boolean },
}

export type NotificationReceiver = typeof(setmetatable(
	{} :: {
		poolName: string,
		listener: Listener,
		results: MatchResults.MatchResults,
		subscribeError: string?,
		heartbeatConnection: RBXScriptConnection?,
		-- By shard, created when a lobby id on the shard is first needed.
		shardStates: { [number]: ShardState },
		isClosed: boolean,
		newestKey: MessageKey?,
		newestHeartbeatKey: MessageKey?,
		stats: Types.Stats?,
		archive: NotificationArchive.NotificationArchive,
		messagingService: MessagingService,
		encodingService: any,
		logger: Services.Logger,
	},
	NotificationReceiver
))

function NotificationReceiver.new(
	poolName: string,
	listener: Listener,
	results: MatchResults.MatchResults,
	archive: NotificationArchive.NotificationArchive,
	messagingService: MessagingService,
	encodingService: any,
	logger: Services.Logger
): NotificationReceiver
	return setmetatable({
		poolName = poolName,
		listener = listener,
		results = results,
		subscribeError = nil,
		heartbeatConnection = nil,
		shardStates = {},
		isClosed = false,
		newestKey = nil,
		newestHeartbeatKey = nil,
		stats = nil,
		archive = archive,
		messagingService = messagingService,
		encodingService = encodingService,
		logger = logger,
	}, NotificationReceiver)
end

local function getShardState(self: NotificationReceiver, lobbyId: string): ShardState
	local shard = NotificationUtils.getShard(lobbyId)
	local state = self.shardStates[shard]
	if state == nil then
		state = {
			shard = shard,
			lobbyIds = {},
			matchConnection = nil,
			isSubscribing = false,
			unsubscribeTimer = nil,
			readyWaiters = {},
			checkedUpToKey = nil,
			isChecking = false,
			seen = {},
			seenOrder = {},
			pendingPartitions = {},
			readingPartitionIds = {},
		}
		self.shardStates[shard] = state
	end
	return state
end

local function isNeeded(state: ShardState): boolean
	return next(state.lobbyIds) ~= nil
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
local function initCheckedUpTo(state: ShardState, key: MessageKey)
	if state.checkedUpToKey == nil then
		state.checkedUpToKey = beforeGen(key)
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

local function markSeen(state: ShardState, notification: Types.MatchNotification): boolean
	local id = formatMessageKey(notification.k)
	if state.seen[id] then
		return false
	end
	local now = os.time()
	local order = state.seenOrder
	local expired = 0
	while expired < #order and now - order[expired + 1].seenAt >= Constants.NOTIFICATION_ARCHIVE_SECONDS do
		expired += 1
		state.seen[order[expired].id] = nil
	end
	if expired > 0 then
		order = table.move(order, expired + 1, #order, 1, {})
		state.seenOrder = order
	end
	state.seen[id] = notification
	table.insert(order, { id = id, seenAt = now })
	return true
end

local function applyMatchesAsync(
	self: NotificationReceiver,
	state: ShardState,
	key: MessageKey,
	partitionNumber: number
)
	local id = `{key.e}_{key.g}_{partitionNumber}`
	if state.readingPartitionIds[id] then
		return
	end
	state.readingPartitionIds[id] = true
	local ok, partition = pcall(Utils.retryWithBackoffAsync, function()
		return self.results:getPartitionAsync(key.e, key.g, partitionNumber)
	end, PARTITION_READ_ATTEMPTS, PARTITION_READ_RETRY_DELAY_SECONDS)
	state.readingPartitionIds[id] = nil
	if not ok then
		if state.pendingPartitions[id] == nil then
			self.logger:Warn(`failed to read match partition {id}, retrying on heartbeats: {partition}`)
			state.pendingPartitions[id] = { key = key, partitionNumber = partitionNumber, addedAt = os.time() }
		end
		return
	end
	state.pendingPartitions[id] = nil
	if partition == nil then
		self.logger:Warn(`match partition {id} expired before it was read`)
		return
	end
	for _, match in partition.matches do
		self.listener.onMatch(Utils.deepFreeze(match))
	end
	for _, ticketId in partition.cancelled do
		self.listener.onCancelled(ticketId)
	end
end

local function retryPendingPartitions(self: NotificationReceiver, state: ShardState)
	local now = os.time()
	for id, pending in state.pendingPartitions do
		if now - pending.addedAt >= Constants.MATCH_RESULTS_SECONDS then
			state.pendingPartitions[id] = nil
			self.logger:Warn(`giving up on match partition {id}: it expired before a read succeeded`)
		else
			task.spawn(applyMatchesAsync, self, state, pending.key, pending.partitionNumber)
		end
	end
end

-- The listener ignores matches and cancellations for tickets it doesn't hold, so delivering one twice is harmless.
local function dispatchMatches(self: NotificationReceiver, state: ShardState, notification: Types.MatchNotification)
	local key = notification.k
	local ok, bloom = pcall(self.encodingService.Base64Decode, self.encodingService, buffer.fromstring(notification.b))
	if not ok or buffer.len(bloom) == 0 then
		self.logger:Warn(`dropping match notification {formatMessageKey(key)} with malformed bloom`)
		return
	end
	for partitionNumber = notification.f, notification.l do
		for lobbyId in state.lobbyIds do
			if BloomFilter.contains(bloom, NotificationUtils.getPairKey(lobbyId, partitionNumber)) then
				task.spawn(applyMatchesAsync, self, state, key, partitionNumber)
				break
			end
		end
	end
end

-- Returns whether the notification was new to this server.
local function processMatch(
	self: NotificationReceiver,
	state: ShardState,
	notification: Types.MatchNotification
): boolean
	if not markSeen(state, notification) then
		return false
	end
	dispatchMatches(self, state, notification)
	return true
end

local function isUnchecked(state: ShardState, key: MessageKey): boolean
	local checkedUpToKey = state.checkedUpToKey
	return checkedUpToKey ~= nil and compareMessageKeys(key, checkedUpToKey) > 0
end

local function isReceivingMatches(state: ShardState): boolean
	return state.matchConnection ~= nil and isNeeded(state)
end

--[[
	Reads the messages of key's gen up to key that this server missed. Returns the gen's previousKey, or nil if none of
	its messages are known or one is gone from the archive, and whether every read succeeded. Every message of a
	published gen was archived, and older gens expire first, so once one is gone every older one is too.
--]]
local function checkGenAsync(self: NotificationReceiver, state: ShardState, key: MessageKey): (MessageKey?, boolean)
	local previousKey: MessageKey? = nil
	local isComplete = true
	local isExpired = false
	local tasks = {}
	for messageNumber = 1, key.n do
		local messageKey = { e = key.e, g = key.g, n = messageNumber }
		local seen = state.seen[formatMessageKey(messageKey)]
		if seen then
			previousKey = seen.p
			continue
		end
		table.insert(tasks, function()
			local ok, notification = pcall(self.archive.readAsync, self.archive, state.shard, messageKey)
			if not ok then
				isComplete = false
				self.logger:Warn(`failed to read match notification {formatMessageKey(messageKey)}: {notification}`)
			elseif notification then
				if processMatch(self, state, notification) then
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
local function checkAsync(self: NotificationReceiver, state: ShardState, fromKey: MessageKey)
	if state.isChecking then
		return
	end
	state.isChecking = true
	local isComplete = true
	local current: MessageKey? = fromKey
	while current and isUnchecked(state, current) and isReceivingMatches(state) do
		local previousKey, isGenComplete = checkGenAsync(self, state, current)
		isComplete = isComplete and isGenComplete
		current = previousKey
	end
	if isComplete and isReceivingMatches(state) and isUnchecked(state, fromKey) then
		state.checkedUpToKey = fromKey
	end
	state.isChecking = false
end

local function isMissingAny(state: ShardState, key: MessageKey): boolean
	for messageNumber = 1, key.n do
		if not state.seen[formatMessageKey({ e = key.e, g = key.g, n = messageNumber })] then
			return true
		end
	end
	return false
end

local function onMatchMessage(self: NotificationReceiver, state: ShardState, notification: Types.MatchNotification)
	initCheckedUpTo(state, notification.p or notification.k)
	observeMatchNotification(self, notification)
	processMatch(self, state, notification)
	-- A message is missing right behind this one, so check now instead of waiting for the next heartbeat's cursor.
	local previousKey = notification.p
	if previousKey and isUnchecked(state, previousKey) and isMissingAny(state, previousKey) then
		task.spawn(checkAsync, self, state, previousKey)
	end
end

-- The cursor is the shard's last key as of the previous tick, so checking back from it finds every missed message.
local function onHeartbeat(self: NotificationReceiver, heartbeat: Types.Heartbeat)
	observeHeartbeat(self, heartbeat)
	for _, state in self.shardStates do
		if not isReceivingMatches(state) then
			continue
		end
		retryPendingPartitions(self, state)
		local cursorKey: MessageKey? = nil
		for _, cursor in heartbeat.c do
			if cursor.s == state.shard then
				cursorKey = cursor.k
			end
		end
		-- A heartbeat has no cursor for a shard that hasn't had a message yet, so its first message still needs a
		-- key below it to be checked from if it's dropped.
		initCheckedUpTo(state, cursorKey or heartbeat.k)
		if cursorKey then
			task.spawn(checkAsync, self, state, cursorKey)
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

local function wakeReadyWaiters(state: ShardState, isReady: boolean)
	local waiters = state.readyWaiters
	state.readyWaiters = {}
	for _, waiter in waiters do
		task.spawn(waiter, isReady)
	end
end

-- Delayed so matches needed again soon keep the subscription.
local function scheduleUnsubscribe(self: NotificationReceiver, state: ShardState)
	if state.matchConnection == nil or state.unsubscribeTimer then
		return
	end
	state.unsubscribeTimer = task.delay(MATCH_UNSUBSCRIBE_DELAY_SECONDS, function()
		state.unsubscribeTimer = nil
		local connection = state.matchConnection
		if connection then
			connection:Disconnect()
			state.matchConnection = nil
			-- With no lobby id on the shard needing matches, nothing pending is for this server, and subscribing
			-- again picks a new key to check from.
			table.clear(state.pendingPartitions)
			state.checkedUpToKey = nil
			self.logger:Info(`unsubscribed from {NotificationUtils.getTopic(self.poolName, state.shard)}`)
		end
	end)
end

local function subscribeMatchesAsync(self: NotificationReceiver, state: ShardState)
	local connection = subscribeWithRetryAsync(
		self,
		NotificationUtils.getTopic(self.poolName, state.shard),
		function(notification: Types.MatchNotification)
			onMatchMessage(self, state, notification)
		end,
		function()
			return isNeeded(state) and not self.isClosed
		end
	)
	state.isSubscribing = false
	if connection == nil then
		return
	end
	state.matchConnection = connection
	-- Messages from before this gen were published while matches weren't needed, so none are for this server.
	local newestKey = self.newestKey
	state.checkedUpToKey = if newestKey then beforeGen(newestKey) else nil
	wakeReadyWaiters(state, true)
	if not isNeeded(state) then
		scheduleUnsubscribe(self, state)
	end
end

function NotificationReceiver.start(self: NotificationReceiver)
	task.spawn(subscribeHeartbeatsAsync, self)
end

-- Matches are only received while needed, so MessagingService quota isn't spent on a shard with no tickets.
function NotificationReceiver.setNeeded(self: NotificationReceiver, lobbyId: string, isLobbyNeeded: boolean)
	local state = getShardState(self, lobbyId)
	state.lobbyIds[lobbyId] = if isLobbyNeeded then true else nil :: any
	if self.isClosed then
		return
	elseif not isNeeded(state) then
		scheduleUnsubscribe(self, state)
	elseif state.unsubscribeTimer then
		task.cancel(state.unsubscribeTimer)
		state.unsubscribeTimer = nil
	elseif state.matchConnection == nil and not state.isSubscribing then
		state.isSubscribing = true
		task.spawn(subscribeMatchesAsync, self, state)
	end
end

-- Waits until matches for lobbyId can arrive. Call it after setNeeded(lobbyId, true).
function NotificationReceiver.tryWaitUntilReadyAsync(self: NotificationReceiver, lobbyId: string): (boolean, string?)
	local state = getShardState(self, lobbyId)
	if self.isClosed then
		return false, self.subscribeError
	elseif state.matchConnection then
		return true, nil
	end
	local thread = coroutine.running()
	table.insert(state.readyWaiters, thread)
	local timeout = task.delay(SUBSCRIBE_TIMEOUT_SECONDS, function()
		local index = table.find(state.readyWaiters, thread)
		if index then
			table.remove(state.readyWaiters, index)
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
	if self.heartbeatConnection then
		self.heartbeatConnection:Disconnect()
		self.heartbeatConnection = nil
	end
	for _, state in self.shardStates do
		if state.unsubscribeTimer then
			task.cancel(state.unsubscribeTimer)
			state.unsubscribeTimer = nil
		end
		if state.matchConnection then
			state.matchConnection:Disconnect()
			state.matchConnection = nil
		end
		wakeReadyWaiters(state, false)
	end
	self.logger:Info("closed")
end

function NotificationReceiver.getStats(self: NotificationReceiver): Types.Stats?
	return self.stats
end

return NotificationReceiver
