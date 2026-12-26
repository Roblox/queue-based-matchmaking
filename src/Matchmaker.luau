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

local Ingest = require(script.Parent.Ingest)
local Leader = require(script.Parent.Leader)
local LeaderElection = require(script.Parent.LeaderElection)
local Lobby = require(script.Parent.Lobby)
local MatchHistory = require(script.Parent.MatchHistory)
local MatchLookup = require(script.Parent.MatchLookup)
local MatchResults = require(script.Parent.MatchResults)
local NotificationArchive = require(script.Parent.NotificationArchive)
local NotificationPublisher = require(script.Parent.NotificationPublisher)
local NotificationReceiver = require(script.Parent.NotificationReceiver)
local Services = require(script.Parent.Services)
local Types = require(script.Parent.Types)
local Utils = require(script.Parent.Utils)
local Matchmaker = {}
Matchmaker.__index = Matchmaker

type PendingAdd = {
	playerData: { [Types.UserId]: { [string]: any } },
	hasPlayerLeft: boolean,
}

export type Matchmaker = typeof(setmetatable(
	{} :: {
		poolName: string,
		jobId: string,
		leader: Leader.Leader,
		lobby: Lobby.Lobby,
		receiver: NotificationReceiver.NotificationReceiver,
		election: LeaderElection.LeaderElection,
		restartScheduledConnection: RBXScriptConnection?,
		playerRemovingConnection: RBXScriptConnection?,
		players: any,
		root: any,
		options: Types.Options,
		-- Adds waiting to subscribe. Their tickets don't exist yet, so a player leaving is recorded here instead.
		pendingAdds: { [PendingAdd]: boolean },
		closeState: "Open" | "Closing" | "Closed",
		closeWaiters: { thread },
	},
	Matchmaker
))

local matchmakerByPoolName: { [string]: Matchmaker } = {}
local isBoundToClose = false

-- Matches are addressed to this server's lobby id, so it only receives them while it holds or is adding tickets.
local function updateSubscription(self: Matchmaker)
	self.receiver:setNeeded(self.lobby:hasTickets() or next(self.pendingAdds) ~= nil)
end

local function handleTicketsUpdated(self: Matchmaker, live: { Types.Ticket })
	self.leader:setEligible(#live > 0)
	updateSubscription(self)
end

local function handleMatchNotification(self: Matchmaker, notification: Types.MatchNotification, isNewest: boolean)
	if isNewest then
		self.leader:observeMatchNotification()
		self.lobby:observeIngestShardCount(notification.i)
	end
	self.lobby:observeEra(notification.k.e)
end

local function handleHeartbeat(self: Matchmaker, heartbeat: Types.Heartbeat, isNewest: boolean)
	if isNewest then
		self.leader:observeHeartbeat(heartbeat)
		self.lobby:observeIngestShardCount(heartbeat.i)
	end
	self.lobby:observeEra(heartbeat.k.e)
end

local function new(registeredName: string, options: Types.Options, services: Services.ServicesTable): Matchmaker
	local root = services.game :: any
	local poolName = `{registeredName}_{root.MatchmakingType.Name}`
	local jobId = root.JobId
	local memoryStoreService = services.MemoryStoreService
	local messagingService = services.MessagingService
	local httpService = services.HttpService
	local dateTime = services.DateTime
	local function newLogger(component: string): Services.Logger
		return Services.logger(services.LogService, options, poolName, component)
	end

	local ingestLogger = newLogger("ingest")
	local results = MatchResults.new(poolName, memoryStoreService, httpService, newLogger("matchResults"))
	local archive = NotificationArchive.new(poolName, memoryStoreService)
	local election = LeaderElection.new(
		poolName,
		jobId,
		root.ServerRegion,
		root.PrivateServerId ~= "",
		memoryStoreService,
		httpService,
		dateTime
	)
	local leader = Leader.new(
		options,
		Ingest.new(poolName, memoryStoreService, dateTime, ingestLogger),
		election,
		results,
		NotificationPublisher.new(
			poolName,
			jobId,
			archive,
			messagingService,
			services.AnalyticsService,
			services.Players,
			httpService,
			services.EncodingService,
			dateTime,
			newLogger("publisher")
		),
		MatchHistory.new(poolName, memoryStoreService, httpService, dateTime, newLogger("matchHistory")),
		httpService,
		dateTime,
		newLogger("leader")
	)
	-- Components only call back into the matchmaker, which is assigned before any callback can run.
	local matchmaker: Matchmaker
	local lobby = Lobby.new(
		options,
		Ingest.new(poolName, memoryStoreService, dateTime, ingestLogger),
		MatchLookup.new(memoryStoreService),
		{
			onTicketsUpdated = function(live)
				handleTicketsUpdated(matchmaker, live)
			end,
		},
		jobId,
		httpService,
		services.EncodingService,
		services.Players,
		dateTime,
		newLogger("lobby")
	)
	local receiver = NotificationReceiver.new(poolName, jobId, {
		onMatch = function(match)
			lobby:applyMatch(match)
		end,
		onTicketFailed = function(ticketId, reason)
			lobby:applyTicketFailed(ticketId, reason)
		end,
		onMatchNotification = function(notification, isNewest)
			handleMatchNotification(matchmaker, notification, isNewest)
		end,
		onHeartbeat = function(heartbeat, isNewest)
			handleHeartbeat(matchmaker, heartbeat, isNewest)
		end,
	}, results, archive, messagingService, services.EncodingService, newLogger("receiver"))

	matchmaker = setmetatable({
		poolName = registeredName,
		jobId = jobId,
		leader = leader,
		lobby = lobby,
		receiver = receiver,
		election = election,
		restartScheduledConnection = nil,
		playerRemovingConnection = nil,
		players = services.Players,
		root = root,
		options = options,
		pendingAdds = {},
		closeState = "Open" :: "Open" | "Closing" | "Closed",
		closeWaiters = {},
	}, Matchmaker)
	return matchmaker
end

-- Fires for delayed developer restarts (bleed off) and for Roblox maintenance. It doesn't fire again for a
-- restart scheduled before the pool registered.
local function watchRestartSchedule(self: Matchmaker)
	self.restartScheduledConnection = self.root.ServerRestartScheduled:Connect(function()
		self.election:markRestartScheduled()
	end)
end

local function watchPlayersLeaving(self: Matchmaker)
	self.playerRemovingConnection = self.players.PlayerRemoving:Connect(function(player: Player)
		for pendingAdd in self.pendingAdds do
			-- playerData isn't validated until the lobby creates the ticket.
			if type(pendingAdd.playerData) == "table" and pendingAdd.playerData[player.UserId] then
				pendingAdd.hasPlayerLeft = true
			end
		end
		self.lobby:handlePlayerRemoving(player.UserId)
	end)
end

local function start(self: Matchmaker)
	watchRestartSchedule(self)
	watchPlayersLeaving(self)
	self.receiver:start()
	self.lobby:start()
	self.leader:start()
end

local function closeAsync(self: Matchmaker)
	if self.closeState == "Closed" then
		return
	elseif self.closeState == "Closing" then
		table.insert(self.closeWaiters, coroutine.running())
		coroutine.yield()
		return
	end
	self.closeState = "Closing"
	if self.restartScheduledConnection then
		self.restartScheduledConnection:Disconnect()
		self.restartScheduledConnection = nil
	end
	if self.playerRemovingConnection then
		self.playerRemovingConnection:Disconnect()
		self.playerRemovingConnection = nil
	end
	-- Together, so sending the lobby's removals doesn't hold up releasing leadership.
	Utils.runAllAsync({
		function()
			self.lobby:closeAsync()
		end,
		function()
			self.leader:closeAsync()
		end,
	})
	self.receiver:close()
	self.closeState = "Closed"
	for _, waiter in self.closeWaiters do
		task.spawn(waiter)
	end
	table.clear(self.closeWaiters)
end

function Matchmaker.addToPoolAsync(
	self: Matchmaker,
	playerData: { [Types.UserId]: { [string]: any } },
	ticketData: { [string]: any }
): Types.Ticket
	if self.closeState ~= "Open" then
		error(`pool {self.poolName} is unregistered`, 2)
	end
	-- A match can arrive as soon as the ticket is sent, so subscribe before adding it.
	local pendingAdd: PendingAdd = { playerData = playerData, hasPlayerLeft = false }
	self.pendingAdds[pendingAdd] = true
	updateSubscription(self)
	local ready, reason = self.receiver:tryWaitUntilReadyAsync()
	local ok: boolean, result: any
	if not ready then
		ok, result = false, `not subscribed to match notifications: {reason}`
	elseif pendingAdd.hasPlayerLeft and self.options.playerLeaveBehavior == "RemoveTicket" then
		ok, result = false, "a player on the ticket left while it was being added"
	else
		ok, result = pcall(self.lobby.addToPoolAsync, self.lobby, playerData, ticketData)
	end
	self.pendingAdds[pendingAdd] = nil
	updateSubscription(self)
	if not ok then
		error(result, 2)
	end
	return result
end

function Matchmaker.removeFromPoolAsync(self: Matchmaker, ticketId: string)
	local ok, err: any = pcall(self.lobby.removeFromPoolAsync, self.lobby, ticketId)
	if not ok then
		error(err, 2)
	end
end

function Matchmaker.getStats(self: Matchmaker): Types.Stats?
	return self.receiver:getStats()
end

function Matchmaker.unregisterAsync(self: Matchmaker)
	closeAsync(self)
	if matchmakerByPoolName[self.poolName] == self then
		matchmakerByPoolName[self.poolName] = nil
	end
end

-- Bound to close so every pool releases leadership before the server shuts down. Tickets are left to the game, so
-- the pools keep running.
local function releaseLeadershipAsync()
	local tasks = {}
	for _, matchmaker in matchmakerByPoolName do
		table.insert(tasks, function()
			matchmaker.leader:closeAsync()
		end)
	end
	Utils.runAllAsync(tasks)
end

-- Errors without a position, so init.luau can rethrow at its caller.
function Matchmaker.registerAsync(
	poolName: string,
	options: Types.Options,
	services: Services.ServicesTable
): Types.Matchmaker
	local existing = matchmakerByPoolName[poolName]
	if existing and existing.closeState == "Open" then
		error(`pool {poolName} is already registered on this server`, 0)
	elseif existing then
		error(`pool {poolName} is still unregistering`, 0)
	end
	local matchmaker = new(poolName, options, services)
	matchmakerByPoolName[poolName] = matchmaker
	if not isBoundToClose then
		isBoundToClose = true
		services.game:BindToClose(releaseLeadershipAsync)
	end
	start(matchmaker)
	return matchmaker :: any
end

return Matchmaker
