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

-- In-memory MemoryStoreService and MessagingService shared by fake servers, all on Jest's fake clock.

local EncodingService = game:GetService("EncodingService")
local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local jest = require(ReplicatedStorage.DevPackages.JestGlobals).jest

local MAX_VALUE_BYTES = 32 * 1024
local MAX_MESSAGE_BYTES = 1024
local DELIVERY_SECONDS = 0.05
local STEP_SECONDS = 0.1

local fakes = {}

-- Jest's fake DateTime.now() has whole seconds only, so time comes from its fake os.clock().
local function nowMs(): number
	return os.clock() * 1000
end

fakes.DateTime = {
	now = function()
		return { UnixTimestampMillis = nowMs() }
	end,
} :: any

-- A JSON round trip, so values come back in the form real services return them.
local function copy(value: any): any
	if value == nil then
		return nil
	end
	return HttpService:JSONDecode(HttpService:JSONEncode(value))
end

local function isLive(entry: any): boolean
	return entry ~= nil and nowMs() < entry.expiresAtMs
end

local function newEntry(value: any, expirationSeconds: number): any
	local bytes = #HttpService:JSONEncode(value)
	if bytes > MAX_VALUE_BYTES then
		error(`value is {bytes} bytes, over the 32 KB limit`, 0)
	end
	return { value = copy(value), expiresAtMs = nowMs() + expirationSeconds * 1000 }
end

function fakes.newCloud()
	local failuresByMethod: { [string]: number } = {}
	local dropsByTopicPrefix: { [string]: number } = {}
	local duplicatesByTopicPrefix: { [string]: number } = {}
	local delaysByTopicPrefix: { [string]: { number } } = {}
	local waitsByMethod: { [string]: { number } } = {}
	local cloud = {}

	-- Makes the next count calls to method error, on any map, queue, or topic.
	function cloud.failNext(method: string, count: number?)
		failuresByMethod[method] = (failuresByMethod[method] or 0) + (count or 1)
	end

	-- Makes the next call to method yield for seconds before it runs, like a slow request.
	function cloud.waitNext(method: string, seconds: number)
		waitsByMethod[method] = waitsByMethod[method] or {}
		table.insert(waitsByMethod[method], seconds)
	end

	-- Drops the next count messages published to topics starting with topicPrefix.
	function cloud.dropNext(topicPrefix: string, count: number?)
		dropsByTopicPrefix[topicPrefix] = (dropsByTopicPrefix[topicPrefix] or 0) + (count or 1)
	end

	-- Delivers the next count messages published to topics starting with topicPrefix twice.
	function cloud.duplicateNext(topicPrefix: string, count: number?)
		duplicatesByTopicPrefix[topicPrefix] = (duplicatesByTopicPrefix[topicPrefix] or 0) + (count or 1)
	end

	-- Delivers the next message published to topics starting with topicPrefix seconds late, so later ones overtake it.
	function cloud.delayNext(topicPrefix: string, seconds: number)
		delaysByTopicPrefix[topicPrefix] = delaysByTopicPrefix[topicPrefix] or {}
		table.insert(delaysByTopicPrefix[topicPrefix], seconds)
	end

	local function takeCount(countsByPrefix: { [string]: number }, topic: string): boolean
		for prefix, count in countsByPrefix do
			if count > 0 and string.sub(topic, 1, #prefix) == prefix then
				countsByPrefix[prefix] = count - 1
				return true
			end
		end
		return false
	end

	local function takeDelay(topic: string): number
		for prefix, delays in delaysByTopicPrefix do
			if #delays > 0 and string.sub(topic, 1, #prefix) == prefix then
				return table.remove(delays, 1) :: number
			end
		end
		return 0
	end

	local function maybeFail(method: string)
		local waits = waitsByMethod[method]
		if waits and #waits > 0 then
			-- task.delay rather than task.wait, because Jest's fake timers control it.
			task.delay(table.remove(waits, 1) :: number, task.spawn, coroutine.running())
			coroutine.yield()
		end
		local count = failuresByMethod[method]
		if count and count > 0 then
			failuresByMethod[method] = count - 1
			error(`fake {method} failure`, 0)
		end
	end

	local hashMaps = {}
	local readsByMapName: { [string]: number } = {}

	-- How many times GetAsync was called on the hash map named mapName, failed calls included.
	function cloud.countReads(mapName: string): number
		return readsByMapName[mapName] or 0
	end

	local function getHashMap(_, name: string)
		if hashMaps[name] then
			return hashMaps[name]
		end
		local entries: { [string]: any } = {}
		local map = {}
		function map:GetAsync(key: string)
			readsByMapName[name] = (readsByMapName[name] or 0) + 1
			maybeFail("GetAsync")
			local entry = entries[key]
			return if isLive(entry) then copy(entry.value) else nil
		end
		function map:SetAsync(key: string, value: any, expirationSeconds: number)
			maybeFail("SetAsync")
			entries[key] = newEntry(value, expirationSeconds)
			return true
		end
		function map:UpdateAsync(key: string, transform: (any) -> any, expirationSeconds: number)
			maybeFail("UpdateAsync")
			local entry = entries[key]
			local value = transform(if isLive(entry) then copy(entry.value) else nil)
			if value == nil then
				return nil
			end
			entries[key] = newEntry(value, expirationSeconds)
			return copy(value)
		end
		function map:RemoveAsync(key: string)
			maybeFail("RemoveAsync")
			entries[key] = nil
		end
		hashMaps[name] = map
		return map
	end

	local queues = {}
	local readCount = 0
	-- shortcut: read items never become visible again, which matches src's maximum invisibility timeout.
	local function getQueue(_, name: string)
		if queues[name] then
			return queues[name]
		end
		local items: { any } = {}
		local queue = {}
		function queue:AddAsync(value: any, expirationSeconds: number)
			maybeFail("AddAsync")
			table.insert(items, newEntry(value, expirationSeconds))
		end
		function queue:ReadAsync(count: number): ({ any }?, string?)
			maybeFail("ReadAsync")
			local values = {}
			while #values < count and #items > 0 do
				local item = table.remove(items, 1)
				if isLive(item) then
					table.insert(values, copy(item.value))
				end
			end
			if #values == 0 then
				-- Like the real service, an empty queue returns nil rather than an empty table.
				return nil, nil
			end
			readCount += 1
			return values, tostring(readCount)
		end
		function queue:RemoveAsync()
			maybeFail("RemoveAsync")
		end
		queues[name] = queue
		return queue
	end

	local sortedMaps = {}
	local function getSortedMap(_, name: string)
		if sortedMaps[name] then
			return sortedMaps[name]
		end
		local entries: { [string]: any } = {}
		local map = {}
		function map:GetAsync(key: string)
			maybeFail("GetAsync")
			local entry = entries[key]
			return if isLive(entry) then copy(entry.value) else nil
		end
		function map:SetAsync(key: string, value: any, expirationSeconds: number)
			maybeFail("SetAsync")
			entries[key] = newEntry(value, expirationSeconds)
			return true
		end
		function map:UpdateAsync(key: string, transform: (any) -> any, expirationSeconds: number)
			maybeFail("UpdateAsync")
			local entry = entries[key]
			local value = transform(if isLive(entry) then copy(entry.value) else nil)
			if value == nil then
				return nil
			end
			entries[key] = newEntry(value, expirationSeconds)
			return copy(value)
		end
		function map:GetRangeAsync(direction: Enum.SortDirection, count: number, lower: any, upper: any)
			maybeFail("GetRangeAsync")
			local keys = {}
			for key, entry in entries do
				if isLive(entry) and (lower == nil or key > lower.key) and (upper == nil or key < upper.key) then
					table.insert(keys, key)
				end
			end
			table.sort(keys, function(a, b)
				return if direction == Enum.SortDirection.Descending then a > b else a < b
			end)
			local items = {}
			for index = 1, math.min(count, #keys) do
				items[index] = { key = keys[index], value = copy(entries[keys[index]].value) }
			end
			return items
		end
		sortedMaps[name] = map
		return map
	end

	cloud.MemoryStoreService = {
		GetHashMap = getHashMap,
		GetQueue = getQueue,
		GetSortedMap = getSortedMap,
	} :: any

	local subscribersByTopic: { [string]: { any } } = {}
	local function deliver(subscribers: { any }, subscriber: any, message: any)
		if table.find(subscribers, subscriber) then
			subscriber.callback(message)
		end
	end
	cloud.MessagingService = {
		SubscribeAsync = function(_, topic: string, callback)
			maybeFail("SubscribeAsync")
			local subscribers = subscribersByTopic[topic] or {}
			subscribersByTopic[topic] = subscribers
			local subscriber = { callback = callback }
			table.insert(subscribers, subscriber)
			return {
				Disconnect = function()
					local index = table.find(subscribers, subscriber)
					if index then
						table.remove(subscribers, index)
					end
				end,
			}
		end,
		PublishAsync = function(_, topic: string, message: any)
			maybeFail("PublishAsync")
			local bytes = #HttpService:JSONEncode(message)
			if bytes > MAX_MESSAGE_BYTES then
				error(`message is {bytes} bytes, over the 1 KB limit`, 0)
			end
			if takeCount(dropsByTopicPrefix, topic) then
				return
			end
			local delaySeconds = DELIVERY_SECONDS + takeDelay(topic)
			local copies = if takeCount(duplicatesByTopicPrefix, topic) then 2 else 1
			local subscribers = subscribersByTopic[topic] or {}
			for _, subscriber in table.clone(subscribers) do
				for _ = 1, copies do
					local received = { Data = copy(message), Sent = os.time() }
					task.delay(delaySeconds, task.spawn, deliver, subscribers, subscriber, received)
				end
			end
		end,
	} :: any

	return cloud
end

local function newLogService(warnings: { string })
	local logger = {}
	function logger:GetLogger()
		return logger
	end
	function logger:Info() end
	function logger:Warn(message)
		table.insert(warnings, message)
	end
	return {
		GetLogger = function()
			return logger
		end,
	}
end

-- One game server with its own copy of the library, so module-level state isn't shared between servers.
function fakes.newServer(cloud, jobId: string)
	local Matchmaker, Options
	jest.isolateModules(function()
		Matchmaker = require(ReplicatedStorage.QueueBasedMatchmaking.Matchmaker)
		Options = require(ReplicatedStorage.QueueBasedMatchmaking.Options)
	end)
	local server = {
		jobId = jobId,
		warnings = {} :: { string },
		found = {} :: { any },
		failed = {} :: { any },
		-- Players a test puts on this server, and the analytics events logged against them.
		players = {} :: { any },
		analyticsEvents = {} :: { any },
		closeCallbacks = {} :: { () -> () },
		restartScheduledCallbacks = {} :: { (...any) -> () },
		playerRemovingCallbacks = {} :: { (...any) -> () },
		-- Every player is on the server until removePlayer removes them.
		leftUserIds = {} :: { [number]: boolean },
		matchmaker = nil :: any,
		-- The table passed to register, which a test can assign to like a game changing options live.
		options = nil :: any,
	}
	local services = {
		AnalyticsService = {
			LogCustomEvent = function(_, player, eventName: string, value: number, fields)
				table.insert(
					server.analyticsEvents,
					{ player = player, name = eventName, value = value, fields = fields }
				)
			end,
		},
		MemoryStoreService = cloud.MemoryStoreService,
		MessagingService = cloud.MessagingService,
		HttpService = HttpService,
		EncodingService = EncodingService,
		LogService = newLogService(server.warnings),
		Players = {
			GetPlayers = function()
				return server.players
			end,
			GetPlayerByUserId = function(_, userId: number)
				return if server.leftUserIds[userId] then nil else { UserId = userId }
			end,
			PlayerRemoving = {
				Connect = function(_, callback: (...any) -> ())
					table.insert(server.playerRemovingCallbacks, callback)
					return {
						Disconnect = function()
							local index = table.find(server.playerRemovingCallbacks, callback)
							if index then
								table.remove(server.playerRemovingCallbacks, index)
							end
						end,
					}
				end,
			},
		},
		DateTime = fakes.DateTime,
		game = {
			JobId = jobId,
			ServerRegion = "",
			PrivateServerId = "",
			MatchmakingType = { Name = "Default" },
			BindToClose = function(_, callback: () -> ())
				table.insert(server.closeCallbacks, callback)
			end,
			ServerRestartScheduled = {
				Connect = function(_, callback: (...any) -> ())
					table.insert(server.restartScheduledCallbacks, callback)
					return {
						Disconnect = function()
							local index = table.find(server.restartScheduledCallbacks, callback)
							if index then
								table.remove(server.restartScheduledCallbacks, index)
							end
						end,
					}
				end,
			},
		},
	}

	-- Records onMatchFound in server.found and onTicketFailed in server.failed.
	function server.register(matchFunction, overrides: { [string]: any }?)
		local options = {
			matchFunction = matchFunction,
			onMatchFound = function(matchId, ticket)
				table.insert(server.found, { ticket = ticket, matchId = matchId })
			end,
			onTicketFailed = function(ticket, reason)
				table.insert(server.failed, { ticket = ticket, reason = reason })
			end,
			tickIntervalSeconds = 2,
			ticketDurationSeconds = 5 * 60,
			logLevel = "Warn" :: "Warn",
		}
		for name, value in (overrides or {}) :: { [string]: any } do
			options[name] = value
		end
		server.options = options
		server.matchmaker = Matchmaker.registerAsync("pool", Options.watch(options), services)
		return server.matchmaker
	end

	-- Fires ServerRestartScheduled like a delayed developer restart.
	function server.scheduleRestart()
		local restartAt = { UnixTimestampMillis = os.clock() * 1000 + 60 * 1000 }
		for _, callback in table.clone(server.restartScheduledCallbacks) do
			task.spawn(callback, restartAt, Enum.CloseReason.DeveloperUpdate, {})
		end
	end

	-- Fires PlayerRemoving for a player with this user id, who is then off the server until addPlayer.
	-- Like Roblox, the player is still in Players while PlayerRemoving runs.
	function server.removePlayer(userId: number)
		for _, callback in table.clone(server.playerRemovingCallbacks) do
			callback({ UserId = userId })
		end
		server.leftUserIds[userId] = true
	end

	function server.addPlayer(userId: number)
		server.leftUserIds[userId] = nil
	end

	function server.shutdown()
		for _, callback in server.closeCallbacks do
			task.spawn(callback)
		end
	end

	return server
end

-- Steps the clock in small increments: Jest can skip a timer when another is canceled during one long advance.
function fakes.advance(seconds: number)
	for _ = 1, math.ceil(seconds / STEP_SECONDS) do
		jest.advanceTimersByTime(STEP_SECONDS * 1000)
	end
end

-- Runs a yielding call off the test thread, which has to stay free to advance the clock.
function fakes.spawn(callback: (...any) -> ...any, ...: any)
	local call = { isDone = false, ok = false, value = nil :: any }
	task.spawn(function(...)
		call.ok, call.value = pcall(callback, ...)
		call.isDone = true
	end, ...)
	return call
end

-- Matches live tickets two at a time.
function fakes.pairUp(live)
	local proposals = {}
	for index = 1, #live - 1, 2 do
		table.insert(proposals, { tickets = { live[index], live[index + 1] }, matchData = {} })
	end
	return proposals
end

return fakes
