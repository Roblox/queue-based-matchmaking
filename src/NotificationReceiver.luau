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
	Receives matches for a set of lobby ids. Each lobby id's matches arrive on its shard's topic. MessagingService
	can drop messages, so missed ones are read back from NotificationArchive. A shard's recovery never goes below
	its floor, the start of the gen in which it subscribed.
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

type ShardState = {
	connection: RBXScriptConnection?,
	isSubscribing: boolean,
	unsubscribeTimer: thread?,
	readyWaiters: { thread },
	floorKey: MessageKey?,
}

export type NotificationReceiver = typeof(setmetatable(
	{} :: {
		poolName: string,
		listener: Listener,
		results: MatchResults.MatchResults,
		subscribeError: string?,
		heartbeatConnection: RBXScriptConnection?,
		isClosed: boolean,
		newestKey: MessageKey?,
		newestHeartbeatKey: MessageKey?,
		stats: Types.Stats?,
		lobbyIds: { [string]: boolean },
		shards: { ShardState },
		-- Match notifications this server has, so recovery only reads the ones it missed from the archive.
		seen: { [string]: boolean },
		-- Oldest first. Entries expire with the archive, since recovery can't read back further than that.
		seenOrder: { { id: string, seenAt: number } },
		inFlightIds: { [string]: boolean },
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
	local shards = {}
	for _ = 1, Constants.NOTIFICATION_TOPIC_SHARD_COUNT do
		table.insert(shards, {
			connection = nil,
			isSubscribing = false,
			unsubscribeTimer = nil,
			readyWaiters = {},
			floorKey = nil,
		})
	end
	return setmetatable({
		poolName = poolName,
		listener = listener,
		results = results,
		subscribeError = nil,
		heartbeatConnection = nil,
		isClosed = false,
		newestKey = nil,
		newestHeartbeatKey = nil,
		stats = nil,
		lobbyIds = {},
		shards = shards,
		seen = {},
		seenOrder = {},
		inFlightIds = {},
		archive = archive,
		messagingService = messagingService,
		encodingService = encodingService,
		logger = logger,
	}, NotificationReceiver)
end

local function formatMessageKey(key: MessageKey): string
	return `{key.e}_{key.g}_{key.n}`
end

-- Message numbers count within a shard, so the same key appears on every shard.
local function getSeenId(shard: number, key: MessageKey): string
	return `{shard}_{formatMessageKey(key)}`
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

local function getLobbyIdsOnShard(self: NotificationReceiver, shard: number): { string }
	local lobbyIds = {}
	for lobbyId in self.lobbyIds do
		if NotificationUtils.getShard(lobbyId) == shard then
			table.insert(lobbyIds, lobbyId)
		end
	end
	return lobbyIds
end

local function isShardNeeded(self: NotificationReceiver, shard: number): boolean
	return #getLobbyIdsOnShard(self, shard) > 0
end

-- The topic can subscribe before any notification arrives, leaving no key to set the floor from.
local function initFloor(state: ShardState, key: MessageKey)
	if state.floorKey == nil then
		state.floorKey = genFloor(key)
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

local function unmarkSeen(self: NotificationReceiver, id: string)
	for index, entry in self.seenOrder do
		if entry.id == id then
			table.remove(self.seenOrder, index)
			self.seen[id] = nil
			return
		end
	end
end

local function applyMatchesAsync(self: NotificationReceiver, key: MessageKey, partitionNumber: number, seenId: string)
	local ok, matches = pcall(Utils.retryWithBackoffAsync, function()
		return self.results:getPartitionAsync(key.e, key.g, partitionNumber)
	end, PARTITION_READ_ATTEMPTS, PARTITION_READ_RETRY_DELAY_SECONDS)
	if not ok then
		self.logger:Warn(`failed to read match partition {key.e}_{key.g}_{partitionNumber}: {matches}`)
		-- Lets the next recovery pass retry the read.
		unmarkSeen(self, seenId)
		return
	end
	for _, match in matches do
		self.listener.onMatch(Utils.deepFreeze(match))
	end
end

-- The listener ignores matches for tickets it doesn't hold, so delivering one twice is harmless.
local function dispatchMatches(
	self: NotificationReceiver,
	notification: Types.MatchNotification,
	lobbyIds: { string },
	seenId: string
)
	local key = notification.k
	local ok, bloom = pcall(self.encodingService.Base64Decode, self.encodingService, buffer.fromstring(notification.b))
	if not ok or buffer.len(bloom) == 0 then
		self.logger:Warn(`dropping match notification {formatMessageKey(key)} with malformed bloom`)
		return
	end
	for partitionNumber = notification.f, notification.l do
		for _, lobbyId in lobbyIds do
			if BloomFilter.contains(bloom, NotificationUtils.getPairKey(lobbyId, partitionNumber)) then
				task.spawn(applyMatchesAsync, self, key, partitionNumber, seenId)
				break
			end
		end
	end
end

local function processMatch(self: NotificationReceiver, shard: number, notification: Types.MatchNotification): boolean
	local seenId = getSeenId(shard, notification.k)
	if not markSeen(self, seenId) then
		return false
	end
	dispatchMatches(self, notification, getLobbyIdsOnShard(self, shard), seenId)
	return true
end

local function aboveFloor(state: ShardState, key: MessageKey): boolean
	local floorKey = state.floorKey
	return floorKey ~= nil and compareMessageKeys(key, floorKey) > 0
end

local function isReceivingMatches(self: NotificationReceiver, shard: number): boolean
	return self.shards[shard].connection ~= nil and isShardNeeded(self, shard)
end

local function recoverMessageAsync(self: NotificationReceiver, shard: number, key: MessageKey): Types.MatchNotification?
	local id = getSeenId(shard, key)
	if
		not isReceivingMatches(self, shard)
		or not aboveFloor(self.shards[shard], key)
		or self.seen[id]
		or self.inFlightIds[id]
	then
		return nil
	end
	self.inFlightIds[id] = true
	local ok, notification = pcall(self.archive.readAsync, self.archive, shard, key)
	self.inFlightIds[id] = nil
	if not ok then
		self.logger:Warn(`failed to read notification archive at {id}: {notification}`)
		return nil
	end
	if notification == nil or not processMatch(self, shard, notification) then
		return nil
	end
	return notification
end

-- Recovers key's gen up to key, then follows previousKey back while it keeps finding missed messages.
-- A gen with nothing new was already walked back from when its messages arrived.
local function recoverAsync(self: NotificationReceiver, shard: number, key: MessageKey)
	local current = key
	for _ = 1, MAX_RECOVERY_GENS do
		local recovered: { Types.MatchNotification } = {}
		local tasks = {}
		for messageNumber = 1, current.n do
			local sibling = { e = current.e, g = current.g, n = messageNumber }
			table.insert(tasks, function()
				local notification = recoverMessageAsync(self, shard, sibling)
				if notification then
					table.insert(recovered, notification)
				end
			end)
		end
		Utils.runAllAsync(tasks)
		local previousKey = if #recovered > 0 then recovered[1].p else nil
		if previousKey == nil or not aboveFloor(self.shards[shard], previousKey) then
			return
		end
		current = previousKey
	end
end

local function recoverFrom(self: NotificationReceiver, shard: number, key: MessageKey?)
	if key and aboveFloor(self.shards[shard], key) then
		task.spawn(recoverAsync, self, shard, key)
	end
end

local function onMatchMessage(self: NotificationReceiver, shard: number, notification: Types.MatchNotification)
	local state = self.shards[shard]
	initFloor(state, notification.k)
	observe(self, notification)
	if processMatch(self, shard, notification) then
		recoverFrom(self, shard, notification.p)
	end
end

-- The cursor catches a lost newest message, which no later message points back to.
local function onHeartbeat(self: NotificationReceiver, heartbeat: Types.Heartbeat)
	observe(self, heartbeat)
	-- A heartbeat has no cursor for a shard that hasn't had a message yet, so its first message still needs a floor
	-- below it to be recovered if it's dropped.
	for shard, state in self.shards do
		if isReceivingMatches(self, shard) then
			initFloor(state, heartbeat.k)
		end
	end
	for _, cursor in heartbeat.c do
		if self.shards[cursor.s] and isReceivingMatches(self, cursor.s) then
			recoverFrom(self, cursor.s, cursor.k)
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
	local topicName = NotificationUtils.getHeartbeatTopic(self.poolName)
	local connection = subscribeWithRetryAsync(self, topicName, function(heartbeat: Types.Heartbeat)
		onHeartbeat(self, heartbeat)
	end, function()
		return not self.isClosed
	end)
	if connection and self.isClosed then
		connection:Disconnect()
	else
		self.heartbeatConnection = connection
	end
end

-- Messages from before this gen were published while no lobby id on the shard was watched, so none are for them.
local function raiseFloor(self: NotificationReceiver, state: ShardState)
	local newestKey = self.newestKey
	if newestKey then
		state.floorKey = genFloor(newestKey)
	end
end

-- Delayed so a shard needed again soon keeps the subscription.
local function scheduleUnsubscribe(self: NotificationReceiver, shard: number)
	local state = self.shards[shard]
	if state.connection == nil or state.unsubscribeTimer then
		return
	end
	state.unsubscribeTimer = task.delay(MATCH_UNSUBSCRIBE_DELAY_SECONDS, function()
		state.unsubscribeTimer = nil
		local connection = state.connection
		if connection then
			connection:Disconnect()
			state.connection = nil
			self.logger:Info(`unsubscribed from {NotificationUtils.getTopic(self.poolName, shard)}`)
		end
	end)
end

local function wakeReadyWaiters(state: ShardState, isReady: boolean)
	local waiters = state.readyWaiters
	state.readyWaiters = {}
	for _, waiter in waiters do
		task.spawn(waiter, isReady)
	end
end

local function subscribeMatchesAsync(self: NotificationReceiver, shard: number)
	local state = self.shards[shard]
	local topicName = NotificationUtils.getTopic(self.poolName, shard)
	local connection = subscribeWithRetryAsync(self, topicName, function(notification: Types.MatchNotification)
		onMatchMessage(self, shard, notification)
	end, function()
		return isShardNeeded(self, shard) and not self.isClosed
	end)
	state.isSubscribing = false
	if connection and self.isClosed then
		connection:Disconnect()
		return
	elseif connection == nil then
		return
	end
	state.connection = connection
	state.floorKey = nil
	raiseFloor(self, state)
	wakeReadyWaiters(state, true)
	if not isShardNeeded(self, shard) then
		scheduleUnsubscribe(self, shard)
	end
end

local function reconcile(self: NotificationReceiver)
	if self.isClosed then
		return
	end
	for shard, state in self.shards do
		if not isShardNeeded(self, shard) then
			scheduleUnsubscribe(self, shard)
		elseif state.unsubscribeTimer then
			task.cancel(state.unsubscribeTimer)
			state.unsubscribeTimer = nil
			raiseFloor(self, state)
		elseif state.connection == nil and not state.isSubscribing then
			state.isSubscribing = true
			-- Not task.defer, which Jest's fake timers don't control.
			task.delay(0, task.spawn, subscribeMatchesAsync, self, shard)
		end
	end
end

function NotificationReceiver.start(self: NotificationReceiver)
	task.spawn(subscribeHeartbeatsAsync, self)
end

-- Matches are only received for these lobby ids.
function NotificationReceiver.setLobbyIds(self: NotificationReceiver, lobbyIds: { [string]: boolean })
	self.lobbyIds = lobbyIds
	reconcile(self)
end

-- Waits until matches for lobbyId can arrive. Call it after setLobbyIds includes lobbyId.
function NotificationReceiver.tryWaitUntilReadyAsync(self: NotificationReceiver, lobbyId: string): (boolean, string?)
	if self.isClosed then
		return false, self.subscribeError
	end
	local state = self.shards[NotificationUtils.getShard(lobbyId)]
	if state.connection then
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
	for _, state in self.shards do
		if state.unsubscribeTimer then
			task.cancel(state.unsubscribeTimer)
			state.unsubscribeTimer = nil
		end
		if state.connection then
			state.connection:Disconnect()
			state.connection = nil
		end
		wakeReadyWaiters(state, false)
	end
	self.lobbyIds = {}
	self.logger:Info("closed")
end

function NotificationReceiver.getStats(self: NotificationReceiver): Types.Stats?
	return self.stats
end

return NotificationReceiver
