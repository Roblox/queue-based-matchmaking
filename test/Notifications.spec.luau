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

-- NotificationPublisher and NotificationReceiver together: what the leader publishes reaches the lobbies it's for.

local EncodingService = game:GetService("EncodingService")
local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local JestGlobals = require(ReplicatedStorage.DevPackages.JestGlobals)
local MatchResults = require(ReplicatedStorage.QueueBasedMatchmaking.MatchResults)
local NotificationArchive = require(ReplicatedStorage.QueueBasedMatchmaking.NotificationArchive)
local NotificationPublisher = require(ReplicatedStorage.QueueBasedMatchmaking.NotificationPublisher)
local NotificationReceiver = require(ReplicatedStorage.QueueBasedMatchmaking.NotificationReceiver)
local NotificationUtils = require(ReplicatedStorage.QueueBasedMatchmaking.NotificationUtils)
local Types = require(ReplicatedStorage.QueueBasedMatchmaking.Types)
local fakes = require(script.Parent.fakes)

local afterEach = JestGlobals.afterEach
local beforeEach = JestGlobals.beforeEach
local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it
local jest = JestGlobals.jest

local ERA = 1

local function newLogger(warnings)
	return {
		Info = function() end,
		Warn = function(_, message)
			table.insert(warnings, message)
		end,
	}
end

-- The leader's side: stores each tick's results and publishes them.
local function newLeader(cloud, warnings)
	local logger = newLogger(warnings)
	local results = MatchResults.new("pool", cloud.MemoryStoreService, HttpService, logger)
	local archive = NotificationArchive.new("pool", cloud.MemoryStoreService)
	local publisher = NotificationPublisher.new(
		"pool",
		archive,
		cloud.MessagingService,
		{} :: any,
		{
			GetPlayers = function()
				return {}
			end,
		} :: any,
		HttpService,
		EncodingService,
		fakes.DateTime,
		logger
	)
	local leader = {}
	-- matches is a list of { matchId, lobbyId }, one ticket each. Ticks are 10 seconds apart, so each carries a
	-- heartbeat.
	function leader.publishTick(gen: number, matches: { { matchId: string, lobbyId: string } })
		local call = fakes.spawn(function()
			local ticketById: { [string]: Types.PoolTicket }, tickMatches = {}, {}
			for _, match in matches do
				local ticketId = `ticket-{match.matchId}`
				local ticket = { id = ticketId, createdAtMs = 0, durationSeconds = 300, data = {} }
				ticketById[ticketId] = { ticket = ticket, lobbyId = match.lobbyId }
				table.insert(tickMatches, { matchId = match.matchId, ticketIds = { ticketId }, matchData = {} })
			end
			local partitions = results:writeAsync(ERA, gen, tickMatches)
			local stats = { lobbyCount = gen, ticketCount = 0 }
			local plan = publisher:plan(ERA, gen, gen * 10000, stats, partitions, ticketById, 1)
			publisher:archiveAsync(plan)
			publisher:publishAsync(plan)
		end)
		fakes.advance(1)
		expect(call.ok).toBe(true)
	end
	return leader
end

local function watch(receiver, lobbyIds: { string })
	local watched = {}
	for _, lobbyId in lobbyIds do
		watched[lobbyId] = true
	end
	receiver:setLobbyIds(watched)
end

-- A lobby server's side, watching lobbyIds. Counts how many times each match id arrives.
local function newReceiver(cloud, warnings, lobbyIds: { string })
	local received = { matchIds = {} :: { [string]: number } }
	local logger = newLogger(warnings)
	local receiver = NotificationReceiver.new(
		"pool",
		{
			onMatch = function(match)
				received.matchIds[match.matchId] = (received.matchIds[match.matchId] or 0) + 1
			end,
			onNotification = function() end,
		},
		MatchResults.new("pool", cloud.MemoryStoreService, HttpService, logger),
		NotificationArchive.new("pool", cloud.MemoryStoreService),
		cloud.MessagingService,
		EncodingService,
		logger
	)
	receiver:start()
	watch(receiver, lobbyIds)
	fakes.advance(1)
	return received, receiver
end

-- A lobby id whose matches arrive on shard's topic.
local function lobbyOnShard(shard: number, name: string): string
	for index = 1, 1000 do
		local lobbyId = `{name}{index}`
		if NotificationUtils.getShard(lobbyId) == shard then
			return lobbyId
		end
	end
	error(`no lobby id on shard {shard}`)
end

-- Returns everything tryWaitUntilReadyAsync returns, once it does.
local function waitUntilReady(receiver, lobbyId: string)
	return fakes.spawn(function()
		return { receiver:tryWaitUntilReadyAsync(lobbyId) }
	end)
end

local function count(set)
	local total = 0
	for _ in set do
		total += 1
	end
	return total
end

describe("Notifications", function()
	beforeEach(function()
		jest.useFakeTimers()
		jest.setEngineFrameTime(1000 / 60)
	end)

	afterEach(function()
		jest.useRealTimers()
	end)

	it("delivers every match of a busy tick to the lobbies it's for", function()
		local cloud, warnings = fakes.newCloud(), {}
		local matches, lobbyIds = {}, {}
		for index = 1, 600 do
			local lobbyId = HttpService:GenerateGUID(false)
			table.insert(lobbyIds, lobbyId)
			table.insert(matches, { matchId = `match-{index}`, lobbyId = lobbyId })
		end
		local received = newReceiver(cloud, warnings, lobbyIds)

		newLeader(cloud, warnings).publishTick(1, matches)
		fakes.advance(5)

		-- A partition named on several shards' messages is read once for each, and lobbies ignore a match they
		-- already applied, so a match can arrive more than once.
		for _, match in matches do
			expect(received.matchIds[match.matchId]).toBeGreaterThanOrEqual(1)
		end
		expect(warnings).toEqual({})
	end)

	it("doesn't deliver matches to a server watching none of their lobbies", function()
		local cloud, warnings = fakes.newCloud(), {}
		local received = newReceiver(cloud, warnings, { "watched" })

		newLeader(cloud, warnings).publishTick(1, { { matchId = "m", lobbyId = "other" } })
		fakes.advance(5)

		expect(count(received.matchIds)).toBe(0)
	end)

	it("recovers a dropped match message after the next tick", function()
		local cloud, warnings = fakes.newCloud(), {}
		local received = newReceiver(cloud, warnings, { "a" })
		local leader = newLeader(cloud, warnings)

		cloud.dropNext("mm_notifs_")
		leader.publishTick(1, { { matchId = "m", lobbyId = "a" } })
		fakes.advance(5)
		expect(count(received.matchIds)).toBe(0)
		leader.publishTick(2, {})
		fakes.advance(5)

		expect(received.matchIds).toEqual({ m = 1 })
	end)

	describe("messages out of order", function()
		it("delivers a match once when its message arrives twice", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, { "a" })

			cloud.duplicateNext("mm_notifs_")
			newLeader(cloud, warnings).publishTick(1, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({ m = 1 })
			expect(warnings).toEqual({})
		end)

		it("delivers each match once when a tick's message arrives after the next tick's", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, { "a" })
			local leader = newLeader(cloud, warnings)

			cloud.delayNext("mm_notifs_", 15)
			leader.publishTick(1, { { matchId = "first", lobbyId = "a" } })
			leader.publishTick(2, { { matchId = "second", lobbyId = "a" } })
			fakes.advance(5)
			expect(received.matchIds).toEqual({ first = 1, second = 1 })

			-- The late message arrives now, after its match was recovered from the archive.
			fakes.advance(15)
			expect(received.matchIds).toEqual({ first = 1, second = 1 })
			expect(warnings).toEqual({})
		end)

		it("keeps the newest stats when an older heartbeat arrives late", function()
			local cloud, warnings = fakes.newCloud(), {}
			local _, receiver = newReceiver(cloud, warnings, { "a" })
			local leader = newLeader(cloud, warnings)

			cloud.delayNext("mm_heartbeats_", 15)
			leader.publishTick(1, {})
			leader.publishTick(2, {})
			fakes.advance(20)

			expect((receiver:getStats() :: Types.Stats).lobbyCount).toBe(2)
		end)
	end)

	describe("subscriptions", function()
		it("retries a failed subscribe and then delivers matches", function()
			local cloud, warnings = fakes.newCloud(), {}
			cloud.failNext("SubscribeAsync", 2)
			local received, receiver = newReceiver(cloud, warnings, { "a" })

			local ready = waitUntilReady(receiver, "a")
			fakes.advance(5)
			expect(ready.value).toEqual({ true })

			newLeader(cloud, warnings).publishTick(1, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)
			expect(received.matchIds).toEqual({ m = 1 })
			expect(#warnings).toBe(2)
		end)

		it("says why a lobby isn't ready when subscribing keeps failing", function()
			local cloud = fakes.newCloud()
			cloud.failNext("SubscribeAsync", 1000)
			local _, receiver = newReceiver(cloud, {}, { "a" })

			local ready = waitUntilReady(receiver, "a")
			fakes.advance(11)

			expect(ready.value).toEqual({ false :: any, "fake SubscribeAsync failure" })
			receiver:close()
		end)

		it("tells lobbies waiting to be ready that the receiver closed", function()
			local cloud = fakes.newCloud()
			cloud.failNext("SubscribeAsync", 1000)
			local _, receiver = newReceiver(cloud, {}, { "a" })

			local ready = waitUntilReady(receiver, "a")
			receiver:close()
			fakes.advance(1)

			expect(ready.value).toEqual({ false :: any, "the pool was unregistered" })
		end)

		it("delivers nothing once closed", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received, receiver = newReceiver(cloud, warnings, { "a" })

			receiver:close()
			newLeader(cloud, warnings).publishTick(1, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({})
		end)

		it("delivers a newly watched lobby's matches from then on, not ones from before", function()
			local cloud, warnings = fakes.newCloud(), {}
			local a, b = lobbyOnShard(1, "a"), lobbyOnShard(2, "b")
			local received, receiver = newReceiver(cloud, warnings, { a })
			local leader = newLeader(cloud, warnings)
			leader.publishTick(1, { { matchId = "before", lobbyId = b } })
			leader.publishTick(2, {})

			watch(receiver, { a, b })
			local ready = waitUntilReady(receiver, b)
			fakes.advance(1)
			expect(ready.value).toEqual({ true })
			leader.publishTick(3, { { matchId = "after", lobbyId = b } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({ after = 1 })
		end)

		it("delivers a match published while a newly watched lobby's shard is subscribing", function()
			local cloud, warnings = fakes.newCloud(), {}
			local a, b = lobbyOnShard(1, "a"), lobbyOnShard(2, "b")
			local received, receiver = newReceiver(cloud, warnings, { a })
			local leader = newLeader(cloud, warnings)
			leader.publishTick(1, {})

			-- The first subscribe fails, so the match is published before the retry succeeds.
			cloud.failNext("SubscribeAsync")
			watch(receiver, { a, b })
			leader.publishTick(2, { { matchId = "m", lobbyId = b } })
			leader.publishTick(3, {})
			leader.publishTick(4, {})
			fakes.advance(5)

			expect(received.matchIds).toEqual({ m = 1 })
		end)

		it("keeps a shard's subscription when its lobby is watched again within a few seconds", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received, receiver = newReceiver(cloud, warnings, { "a" })

			watch(receiver, {})
			fakes.advance(2)
			-- Resubscribing would fail, so a match only arrives on the subscription that was kept.
			cloud.failNext("SubscribeAsync", 1000)
			watch(receiver, { "a" })
			newLeader(cloud, warnings).publishTick(1, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({ m = 1 })
			receiver:close()
		end)

		it("unsubscribes from a shard once none of its lobbies are watched", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received, receiver = newReceiver(cloud, warnings, { "a" })

			watch(receiver, {})
			fakes.advance(6)
			cloud.failNext("SubscribeAsync", 1000)
			watch(receiver, { "a" })
			newLeader(cloud, warnings).publishTick(1, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({})
			receiver:close()
		end)
	end)

	describe("read failures and bad messages", function()
		it("retries reading a tick's matches after the read fails", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, { "a" })
			local leader = newLeader(cloud, warnings)

			cloud.failNext("GetAsync", 2)
			leader.publishTick(1, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)
			expect(received.matchIds).toEqual({})
			leader.publishTick(2, {})
			fakes.advance(5)

			expect(received.matchIds).toEqual({ m = 1 })
			expect(#warnings).toBe(1)
		end)

		it("recovers a dropped match even when the first archive read fails", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, { "a" })
			local leader = newLeader(cloud, warnings)

			cloud.dropNext("mm_notifs_")
			leader.publishTick(1, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)
			cloud.failNext("GetAsync")
			leader.publishTick(2, {})
			fakes.advance(5)
			expect(received.matchIds).toEqual({})
			leader.publishTick(3, {})
			fakes.advance(5)

			expect(received.matchIds).toEqual({ m = 1 })
			expect(#warnings).toBe(1)
		end)

		it("drops a match message with a malformed bloom filter and keeps receiving", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, { "a" })
			local topic = NotificationUtils.getTopic("pool", NotificationUtils.getShard("a"))

			local malformed = { t = "Match", k = { e = 1, g = 1, n = 1 }, f = 1, l = 1, i = 1, b = "" }
			fakes.spawn(cloud.MessagingService.PublishAsync, cloud.MessagingService, topic, malformed)
			fakes.advance(1)
			newLeader(cloud, warnings).publishTick(2, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({ m = 1 })
			expect(warnings).toEqual({ "dropping match notification 1_1_1 with malformed bloom" })
		end)
	end)
end)
