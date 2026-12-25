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
	Receives heartbeats, and matches for the lobby ids that need them. Each lobby id's matches arrive on its
	notification shard, and each NotificationSubscription subscribes and recovers dropped messages on its own.
--]]

local MatchResults = require(script.Parent.MatchResults)
local NotificationArchive = require(script.Parent.NotificationArchive)
local NotificationSubscription = require(script.Parent.NotificationSubscription)
local NotificationUtils = require(script.Parent.NotificationUtils)
local Services = require(script.Parent.Services)
local Types = require(script.Parent.Types)
local Utils = require(script.Parent.Utils)

type MessageKey = Types.MessageKey

local NotificationReceiver = {}
NotificationReceiver.__index = NotificationReceiver

export type Listener = {
	onMatch: (Types.Match) -> (),
	onCancelled: (ticketId: string) -> (),
	-- isNewest is whether the message is the newest of its kind this server has received.
	onMatchNotification: (notification: Types.MatchNotification, isNewest: boolean) -> (),
	onHeartbeat: (heartbeat: Types.Heartbeat, isNewest: boolean) -> (),
}

export type NotificationReceiver = typeof(setmetatable(
	{} :: {
		poolName: string,
		listener: Listener,
		heartbeatConnection: RBXScriptConnection?,
		-- Created when a lobby id on the shard is first needed.
		subscriptionByShard: { [number]: NotificationSubscription.NotificationSubscription },
		isClosed: boolean,
		newestMessageKey: MessageKey?,
		newestHeartbeatKey: MessageKey?,
		stats: Types.Stats?,
		results: MatchResults.MatchResults,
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
		heartbeatConnection = nil,
		subscriptionByShard = {},
		isClosed = false,
		newestMessageKey = nil,
		newestHeartbeatKey = nil,
		stats = nil,
		results = results,
		archive = archive,
		messagingService = messagingService,
		encodingService = encodingService,
		logger = logger,
	}, NotificationReceiver)
end

local function isNewer(key: MessageKey, than: MessageKey?): boolean
	return than == nil or NotificationUtils.compareMessageKeys(key, than) > 0
end

local function observeMatchNotification(self: NotificationReceiver, notification: Types.MatchNotification)
	local isNewest = isNewer(notification.k, self.newestMessageKey)
	if isNewest then
		self.newestMessageKey = notification.k
	end
	self.listener.onMatchNotification(notification, isNewest)
end

-- A heartbeat shares its tick's gen with that tick's match messages, sorts before them, and can arrive after
-- them, so heartbeats are only compared with other heartbeats.
local function observeHeartbeat(self: NotificationReceiver, heartbeat: Types.Heartbeat)
	if isNewer(heartbeat.k, self.newestMessageKey) then
		self.newestMessageKey = heartbeat.k
	end
	local previousKey = self.newestHeartbeatKey
	local isNewest = previousKey == nil or NotificationUtils.compareMessageKeys(heartbeat.k, previousKey) >= 0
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

local function getSubscription(
	self: NotificationReceiver,
	lobbyId: string
): NotificationSubscription.NotificationSubscription
	local shardNumber = NotificationUtils.getShard(lobbyId)
	local subscription = self.subscriptionByShard[shardNumber]
	if not subscription then
		subscription = NotificationSubscription.new(self.poolName, shardNumber, {
			onMatch = self.listener.onMatch,
			onCancelled = self.listener.onCancelled,
			onMatchNotification = function(notification)
				observeMatchNotification(self, notification)
			end,
		}, function()
			return self.newestMessageKey
		end, self.results, self.archive, self.messagingService, self.encodingService, self.logger)
		self.subscriptionByShard[shardNumber] = subscription
	end
	return subscription
end

local function subscribeHeartbeatsAsync(self: NotificationReceiver)
	local connection = NotificationUtils.subscribeWithRetryAsync(
		self.messagingService,
		self.logger,
		NotificationUtils.getHeartbeatTopic(self.poolName),
		function(heartbeat: Types.Heartbeat)
			observeHeartbeat(self, heartbeat)
			for _, subscription in self.subscriptionByShard do
				subscription:onHeartbeat(heartbeat)
			end
		end,
		function()
			return not self.isClosed
		end
	)
	if connection and self.isClosed then
		connection:Disconnect()
	else
		self.heartbeatConnection = connection
	end
end

function NotificationReceiver.start(self: NotificationReceiver)
	task.spawn(subscribeHeartbeatsAsync, self)
end

function NotificationReceiver.setNeeded(self: NotificationReceiver, lobbyId: string, isNeeded: boolean)
	if not self.isClosed then
		getSubscription(self, lobbyId):setNeeded(lobbyId, isNeeded)
	end
end

-- Waits until matches for lobbyId can arrive. Call it after setNeeded(lobbyId, true).
function NotificationReceiver.tryWaitUntilReadyAsync(self: NotificationReceiver, lobbyId: string): (boolean, string?)
	if self.isClosed then
		return false, "the pool was unregistered"
	end
	return getSubscription(self, lobbyId):tryWaitUntilReadyAsync()
end

function NotificationReceiver.close(self: NotificationReceiver)
	self.isClosed = true
	if self.heartbeatConnection then
		self.heartbeatConnection:Disconnect()
		self.heartbeatConnection = nil
	end
	for _, subscription in self.subscriptionByShard do
		subscription:close()
	end
	self.logger:Info("closed")
end

function NotificationReceiver.getStats(self: NotificationReceiver): Types.Stats?
	return self.stats
end

return NotificationReceiver
