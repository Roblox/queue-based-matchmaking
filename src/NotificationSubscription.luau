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
	Receives the matches on one notification shard's topic for the lobby ids that need them, subscribing only while
	one of them does. MessagingService can drop messages, so each heartbeat checks back from the shard's cursor to
	the last key already checked, and reads the messages this server missed from NotificationArchive. A match
	message whose previousKey is missing starts that check right away.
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
local UNSUBSCRIBE_DELAY_SECONDS = 5
local PARTITION_READ_ATTEMPTS = 2
local PARTITION_READ_RETRY_DELAY_SECONDS = 0.5

local NotificationSubscription = {}
NotificationSubscription.__index = NotificationSubscription

export type SubscriptionListener = {
	onMatch: (Types.Match) -> (),
	onCancelled: (ticketId: string) -> (),
	onMatchNotification: (notification: Types.MatchNotification) -> (),
}

type PartitionToRetry = {
	key: MessageKey,
	partitionNumber: number,
	firstFailedAt: number,
}

export type NotificationSubscription = typeof(setmetatable(
	{} :: {
		poolName: string,
		shard: number,
		listener: SubscriptionListener,
		-- The newest key this server has received on any topic.
		getNewestMessageKey: () -> MessageKey?,
		-- The lobby ids on this shard whose matches are needed.
		neededLobbyIds: { [string]: boolean },
		matchConnection: RBXScriptConnection?,
		isSubscribing: boolean,
		subscribeError: string?,
		unsubscribeTimer: thread?,
		subscriptionWaiters: { thread },
		isClosed: boolean,
		-- Every message on the shard up to this key was received, read back, or published before matches were needed.
		checkedUpToKey: MessageKey?,
		isCheckingForMissedMessages: boolean,
		-- Match notifications this server has, so checking only reads the ones it missed and can walk back through
		-- the rest.
		seenNotificationById: { [string]: Types.MatchNotification },
		-- Entries expire with the archive, since checking can't read back further than that.
		seenNotificationsOldestFirst: { { id: string, seenAt: number } },
		-- Partitions whose read failed, retried on each heartbeat until they expire.
		partitionsToRetry: { [string]: PartitionToRetry },
		partitionIdsBeingRead: { [string]: boolean },
		results: MatchResults.MatchResults,
		archive: NotificationArchive.NotificationArchive,
		messagingService: MessagingService,
		encodingService: any,
		logger: Services.Logger,
	},
	NotificationSubscription
))

function NotificationSubscription.new(
	poolName: string,
	shard: number,
	listener: SubscriptionListener,
	getNewestMessageKey: () -> MessageKey?,
	results: MatchResults.MatchResults,
	archive: NotificationArchive.NotificationArchive,
	messagingService: MessagingService,
	encodingService: any,
	logger: Services.Logger
): NotificationSubscription
	return setmetatable({
		poolName = poolName,
		shard = shard,
		listener = listener,
		getNewestMessageKey = getNewestMessageKey,
		neededLobbyIds = {},
		matchConnection = nil,
		isSubscribing = false,
		subscribeError = nil,
		unsubscribeTimer = nil,
		subscriptionWaiters = {},
		isClosed = false,
		checkedUpToKey = nil,
		isCheckingForMissedMessages = false,
		seenNotificationById = {},
		seenNotificationsOldestFirst = {},
		partitionsToRetry = {},
		partitionIdsBeingRead = {},
		results = results,
		archive = archive,
		messagingService = messagingService,
		encodingService = encodingService,
		logger = logger,
	}, NotificationSubscription)
end

local function hasNeededLobbyIds(self: NotificationSubscription): boolean
	return next(self.neededLobbyIds) ~= nil
end

local function formatMessageKey(key: MessageKey): string
	return `{key.e}_{key.g}_{key.n}`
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
local function initCheckedUpTo(self: NotificationSubscription, key: MessageKey)
	if self.checkedUpToKey == nil then
		self.checkedUpToKey = beforeGen(key)
	end
end

local function markNotificationSeen(self: NotificationSubscription, notification: Types.MatchNotification): boolean
	local notificationId = formatMessageKey(notification.k)
	if self.seenNotificationById[notificationId] then
		return false
	end
	local now = os.time()
	local seenNotifications = self.seenNotificationsOldestFirst
	local expired = 0
	while
		expired < #seenNotifications
		and now - seenNotifications[expired + 1].seenAt >= Constants.NOTIFICATION_ARCHIVE_SECONDS
	do
		expired += 1
		self.seenNotificationById[seenNotifications[expired].id] = nil
	end
	if expired > 0 then
		seenNotifications = table.move(seenNotifications, expired + 1, #seenNotifications, 1, {})
		self.seenNotificationsOldestFirst = seenNotifications
	end
	self.seenNotificationById[notificationId] = notification
	table.insert(seenNotifications, { id = notificationId, seenAt = now })
	return true
end

local function readAndApplyPartitionAsync(self: NotificationSubscription, key: MessageKey, partitionNumber: number)
	local partitionId = `{key.e}_{key.g}_{partitionNumber}`
	if self.partitionIdsBeingRead[partitionId] then
		return
	end
	self.partitionIdsBeingRead[partitionId] = true
	local ok, partition = pcall(Utils.retryWithBackoffAsync, function()
		return self.results:getPartitionAsync(key.e, key.g, partitionNumber)
	end, PARTITION_READ_ATTEMPTS, PARTITION_READ_RETRY_DELAY_SECONDS)
	self.partitionIdsBeingRead[partitionId] = nil
	if not ok then
		if self.partitionsToRetry[partitionId] == nil then
			self.logger:Warn(`failed to read match partition {partitionId}, retrying on heartbeats: {partition}`)
			self.partitionsToRetry[partitionId] =
				{ key = key, partitionNumber = partitionNumber, firstFailedAt = os.time() }
		end
		return
	end
	self.partitionsToRetry[partitionId] = nil
	if partition == nil then
		self.logger:Warn(`match partition {partitionId} expired before it was read`)
		return
	end
	for _, match in partition.matches do
		self.listener.onMatch(Utils.deepFreeze(match))
	end
	for _, ticketId in partition.cancelled do
		self.listener.onCancelled(ticketId)
	end
end

local function retryFailedPartitionReads(self: NotificationSubscription)
	local now = os.time()
	for partitionId, partitionToRetry in self.partitionsToRetry do
		if now - partitionToRetry.firstFailedAt >= Constants.MATCH_RESULTS_SECONDS then
			self.partitionsToRetry[partitionId] = nil
			self.logger:Warn(`giving up on match partition {partitionId}: it expired before a read succeeded`)
		else
			task.spawn(readAndApplyPartitionAsync, self, partitionToRetry.key, partitionToRetry.partitionNumber)
		end
	end
end

-- The listener ignores matches and cancellations for tickets it doesn't hold, so delivering one twice is harmless.
local function readPartitionsForNeededLobbyIds(self: NotificationSubscription, notification: Types.MatchNotification)
	local key = notification.k
	local ok, bloom = pcall(self.encodingService.Base64Decode, self.encodingService, buffer.fromstring(notification.b))
	if not ok or buffer.len(bloom) == 0 then
		self.logger:Warn(`dropping match notification {formatMessageKey(key)} with malformed bloom`)
		return
	end
	for partitionNumber = notification.f, notification.l do
		for lobbyId in self.neededLobbyIds do
			if BloomFilter.contains(bloom, NotificationUtils.getPairKey(lobbyId, partitionNumber)) then
				task.spawn(readAndApplyPartitionAsync, self, key, partitionNumber)
				break
			end
		end
	end
end

-- Returns whether the notification was new to this server.
local function processMatchNotification(self: NotificationSubscription, notification: Types.MatchNotification): boolean
	if not markNotificationSeen(self, notification) then
		return false
	end
	readPartitionsForNeededLobbyIds(self, notification)
	return true
end

local function isUnchecked(self: NotificationSubscription, key: MessageKey): boolean
	local checkedUpToKey = self.checkedUpToKey
	return checkedUpToKey ~= nil and NotificationUtils.compareMessageKeys(key, checkedUpToKey) > 0
end

local function isReceivingMatches(self: NotificationSubscription): boolean
	return self.matchConnection ~= nil and hasNeededLobbyIds(self)
end

--[[
	Reads the messages of key's gen up to key that this server missed. Returns the gen's previousKey, or nil if none of
	its messages are known or one is gone from the archive, and whether every read succeeded. Every message of a
	published gen was archived, and older gens expire first, so once one is gone every older one is too.
--]]
local function readMissedMessagesInGenAsync(self: NotificationSubscription, key: MessageKey): (MessageKey?, boolean)
	local previousKey: MessageKey? = nil
	local isComplete = true
	local isExpired = false
	local tasks = {}
	for messageNumber = 1, key.n do
		local messageKey = { e = key.e, g = key.g, n = messageNumber }
		local seenNotification = self.seenNotificationById[formatMessageKey(messageKey)]
		if seenNotification then
			previousKey = seenNotification.p
			continue
		end
		table.insert(tasks, function()
			local ok, notification = pcall(self.archive.readAsync, self.archive, self.shard, messageKey)
			if not ok then
				isComplete = false
				self.logger:Warn(`failed to read match notification {formatMessageKey(messageKey)}: {notification}`)
			elseif notification then
				if processMatchNotification(self, notification) then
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
local function checkForMissedMessagesAsync(self: NotificationSubscription, fromKey: MessageKey)
	if self.isCheckingForMissedMessages then
		return
	end
	self.isCheckingForMissedMessages = true
	local isComplete = true
	local current: MessageKey? = fromKey
	while current and isUnchecked(self, current) and isReceivingMatches(self) do
		local previousKey, isGenComplete = readMissedMessagesInGenAsync(self, current)
		isComplete = isComplete and isGenComplete
		current = previousKey
	end
	if isComplete and isReceivingMatches(self) and isUnchecked(self, fromKey) then
		self.checkedUpToKey = fromKey
	end
	self.isCheckingForMissedMessages = false
end

local function isMissingAnyInGen(self: NotificationSubscription, key: MessageKey): boolean
	for messageNumber = 1, key.n do
		if not self.seenNotificationById[formatMessageKey({ e = key.e, g = key.g, n = messageNumber })] then
			return true
		end
	end
	return false
end

local function onMatchMessage(self: NotificationSubscription, notification: Types.MatchNotification)
	initCheckedUpTo(self, notification.p or notification.k)
	self.listener.onMatchNotification(notification)
	processMatchNotification(self, notification)
	-- A message is missing right behind this one, so check now instead of waiting for the next heartbeat's cursor.
	local previousKey = notification.p
	if previousKey and isUnchecked(self, previousKey) and isMissingAnyInGen(self, previousKey) then
		task.spawn(checkForMissedMessagesAsync, self, previousKey)
	end
end

local function wakeSubscriptionWaiters(self: NotificationSubscription, isReady: boolean)
	local waiters = self.subscriptionWaiters
	self.subscriptionWaiters = {}
	for _, waiter in waiters do
		task.spawn(waiter, isReady)
	end
end

-- Delayed so matches needed again soon keep the subscription.
local function scheduleUnsubscribe(self: NotificationSubscription)
	if self.matchConnection == nil or self.unsubscribeTimer then
		return
	end
	self.unsubscribeTimer = task.delay(UNSUBSCRIBE_DELAY_SECONDS, function()
		self.unsubscribeTimer = nil
		local connection = self.matchConnection
		if connection then
			connection:Disconnect()
			self.matchConnection = nil
			-- With no lobby id on the shard needing matches, no partition to retry is for this server, and
			-- subscribing again picks a new key to check from.
			table.clear(self.partitionsToRetry)
			self.checkedUpToKey = nil
			self.logger:Info(`unsubscribed from {NotificationUtils.getTopic(self.poolName, self.shard)}`)
		end
	end)
end

local function subscribeAsync(self: NotificationSubscription)
	local connection = NotificationUtils.subscribeWithRetryAsync(
		self.messagingService,
		self.logger,
		NotificationUtils.getTopic(self.poolName, self.shard),
		function(notification: Types.MatchNotification)
			onMatchMessage(self, notification)
		end,
		function()
			return hasNeededLobbyIds(self) and not self.isClosed
		end,
		function(err)
			self.subscribeError = err
		end
	)
	self.isSubscribing = false
	if connection == nil then
		return
	elseif self.isClosed then
		connection:Disconnect()
		return
	end
	self.matchConnection = connection
	-- Messages from before this gen were published while matches weren't needed, so none are for this server.
	local newestMessageKey = self.getNewestMessageKey()
	self.checkedUpToKey = if newestMessageKey then beforeGen(newestMessageKey) else nil
	wakeSubscriptionWaiters(self, true)
	if not hasNeededLobbyIds(self) then
		scheduleUnsubscribe(self)
	end
end

-- Matches are only received while needed, so MessagingService quota isn't spent on a shard with no tickets.
function NotificationSubscription.setNeeded(self: NotificationSubscription, lobbyId: string, isLobbyNeeded: boolean)
	self.neededLobbyIds[lobbyId] = if isLobbyNeeded then true else nil :: any
	if self.isClosed then
		return
	elseif not hasNeededLobbyIds(self) then
		scheduleUnsubscribe(self)
	elseif self.unsubscribeTimer then
		task.cancel(self.unsubscribeTimer)
		self.unsubscribeTimer = nil
	elseif self.matchConnection == nil and not self.isSubscribing then
		self.isSubscribing = true
		task.spawn(subscribeAsync, self)
	end
end

-- Waits until matches on the shard can arrive. Call it after setNeeded(lobbyId, true).
function NotificationSubscription.tryWaitUntilReadyAsync(self: NotificationSubscription): (boolean, string?)
	if self.isClosed then
		return false, self.subscribeError
	elseif self.matchConnection then
		return true, nil
	end
	local thread = coroutine.running()
	table.insert(self.subscriptionWaiters, thread)
	local timeout = task.delay(SUBSCRIBE_TIMEOUT_SECONDS, function()
		local index = table.find(self.subscriptionWaiters, thread)
		if index then
			table.remove(self.subscriptionWaiters, index)
			task.spawn(thread, false)
		end
	end)
	if coroutine.yield() then
		task.cancel(timeout)
		return true, nil
	end
	return false, self.subscribeError or "timed out"
end

-- The cursor is the shard's last key as of the previous tick, so checking back from it finds every missed message.
function NotificationSubscription.onHeartbeat(self: NotificationSubscription, heartbeat: Types.Heartbeat)
	if not isReceivingMatches(self) then
		return
	end
	retryFailedPartitionReads(self)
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
		task.spawn(checkForMissedMessagesAsync, self, cursorKey)
	end
end

function NotificationSubscription.close(self: NotificationSubscription)
	self.isClosed = true
	self.subscribeError = "the pool was unregistered"
	if self.unsubscribeTimer then
		task.cancel(self.unsubscribeTimer)
		self.unsubscribeTimer = nil
	end
	if self.matchConnection then
		self.matchConnection:Disconnect()
		self.matchConnection = nil
	end
	wakeSubscriptionWaiters(self, false)
end

return NotificationSubscription
