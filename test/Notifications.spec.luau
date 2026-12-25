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

local function newLogger(warnings, infos: { string }?)
	return {
		Info = function(_, message)
			if infos then
				table.insert(infos, message)
			end
		end,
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
		"leader",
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
	-- matches is a list of { matchId, lobbyId }, one ticket each. Each tick is followed by a heartbeat.
	-- cancelled is a list of { ticketId, lobbyId }.
	function leader.publishTick(
		gen: number,
		matches: { { matchId: string, lobbyId: string } },
		cancelled: { { ticketId: string, lobbyId: string } }?
	)
		local tickCancelled: { { ticketId: string, lobbyId: string } } = cancelled or {}
		local call = fakes.spawn(function()
			local lobbyIdByTicketId: { [string]: string }, tickMatches = {}, {}
			for _, match in matches do
				local ticketId = `ticket-{match.matchId}`
				lobbyIdByTicketId[ticketId] = match.lobbyId
				table.insert(tickMatches, { matchId = match.matchId, ticketIds = { ticketId }, matchData = {} })
			end
			local cancelledTicketIds = {}
			for _, ticket in tickCancelled do
				lobbyIdByTicketId[ticket.ticketId] = ticket.lobbyId
				table.insert(cancelledTicketIds, ticket.ticketId)
			end
			local partitions = results:writeAsync(ERA, gen, tickMatches, cancelledTicketIds)
			local stats = { lobbyCount = gen, ticketCount = 0 }
			local plan = publisher:plan(ERA, gen, partitions, lobbyIdByTicketId, 1)
			publisher:archiveAsync(plan)
			publisher:publishAsync(plan)
			publisher:publishHeartbeatAsync(ERA, gen, stats, 1)
		end)
		fakes.advance(1)
		expect(call.ok).toBe(true)
	end
	return leader
end

-- A lobby server's side for lobbyId. Counts how many times each match id arrives.
local function newReceiver(cloud, warnings, lobbyId: string, infos: { string }?)
	local received = { matchIds = {} :: { [string]: number }, cancelledTicketIds = {} :: { string } }
	local logger = newLogger(warnings, infos)
	local receiver = NotificationReceiver.new(
		"pool",
		{
			onMatch = function(match)
				received.matchIds[match.matchId] = (received.matchIds[match.matchId] or 0) + 1
			end,
			onCancelled = function(ticketId)
				table.insert(received.cancelledTicketIds, ticketId)
			end,
			onMatchNotification = function() end,
			onHeartbeat = function() end,
		},
		MatchResults.new("pool", cloud.MemoryStoreService, HttpService, logger),
		NotificationArchive.new("pool", cloud.MemoryStoreService),
		cloud.MessagingService,
		EncodingService,
		logger
	)
	receiver:start()
	receiver:setNeeded(lobbyId, true)
	fakes.advance(1)
	return received, receiver
end

-- Returns everything tryWaitUntilReadyAsync returns, once it does.
local function waitUntilReady(receiver)
	return fakes.spawn(function()
		return { receiver:tryWaitUntilReadyAsync("a") }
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

	it("delivers a lobby's match from the last message of a busy tick", function()
		local cloud, warnings = fakes.newCloud(), {}
		-- Enough lobbies that the lobby's shard needs several messages, with the lobby's match in the last one.
		local matches = {}
		for index = 1, 1500 do
			table.insert(matches, { matchId = `match-{index}`, lobbyId = HttpService:GenerateGUID(false) })
		end
		table.insert(matches, { matchId = "mine", lobbyId = "a" })
		local received = newReceiver(cloud, warnings, "a")

		newLeader(cloud, warnings).publishTick(1, matches)
		fakes.advance(5)

		-- An earlier message's bloom can falsely name the same partition, and the lobby ignores a match it already
		-- applied, so the match can arrive more than once.
		expect(received.matchIds.mine).toBeGreaterThanOrEqual(1)
		expect(warnings).toEqual({})
	end)

	it("delivers a cancelled ticket's id to the lobby holding the ticket", function()
		local cloud, warnings = fakes.newCloud(), {}
		local received = newReceiver(cloud, warnings, "a")

		newLeader(cloud, warnings).publishTick(1, {}, { { ticketId = "t", lobbyId = "a" } })

		expect(received.cancelledTicketIds).toEqual({ "t" })
		expect(warnings).toEqual({})
	end)

	it("doesn't deliver another lobby's matches", function()
		local cloud, warnings = fakes.newCloud(), {}
		local received = newReceiver(cloud, warnings, "watched")

		newLeader(cloud, warnings).publishTick(1, { { matchId = "m", lobbyId = "other" } })
		fakes.advance(5)

		expect(count(received.matchIds)).toBe(0)
	end)

	it("receives each needed lobby id's matches on its own shard, until the lobby id isn't needed", function()
		local cloud, warnings = fakes.newCloud(), {}
		local other = "b"
		while NotificationUtils.getShard(other) == NotificationUtils.getShard("a") do
			other ..= "b"
		end
		local received, receiver = newReceiver(cloud, warnings, "a")
		local leader = newLeader(cloud, warnings)
		receiver:setNeeded(other, true)
		fakes.advance(1)

		leader.publishTick(1, { { matchId = "theirs", lobbyId = other } })
		fakes.advance(5)
		expect(received.matchIds).toEqual({ theirs = 1 })

		receiver:setNeeded(other, false)
		fakes.advance(6)
		leader.publishTick(2, { { matchId = "late", lobbyId = other } })
		leader.publishTick(3, { { matchId = "mine", lobbyId = "a" } })
		fakes.advance(5)

		expect(received.matchIds).toEqual({ theirs = 1, mine = 1 })
		expect(warnings).toEqual({})
	end)

	it("recovers a dropped match message after the next tick", function()
		local cloud, warnings = fakes.newCloud(), {}
		local received = newReceiver(cloud, warnings, "a")
		local leader = newLeader(cloud, warnings)

		cloud.dropNext("mm_notifs_")
		leader.publishTick(1, { { matchId = "m", lobbyId = "a" } })
		fakes.advance(5)
		expect(count(received.matchIds)).toBe(0)
		leader.publishTick(2, {})
		fakes.advance(5)

		expect(received.matchIds).toEqual({ m = 1 })
	end)

	it("logs the leader's job id once when it hears about a new era", function()
		local cloud, warnings, infos = fakes.newCloud(), {}, {}
		newReceiver(cloud, warnings, "a", infos)
		local leader = newLeader(cloud, warnings)

		leader.publishTick(1, {})
		leader.publishTick(2, {})

		local logged = {}
		for _, message in infos do
			if string.find(message, "is now leader") then
				table.insert(logged, message)
			end
		end
		expect(logged).toEqual({ "job leader is now leader in era 1" })
	end)

	describe("messages out of order", function()
		it("delivers a match once when its message arrives twice", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, "a")

			cloud.duplicateNext("mm_notifs_")
			newLeader(cloud, warnings).publishTick(1, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({ m = 1 })
			expect(warnings).toEqual({})
		end)

		it("delivers each match once when a tick's message arrives after the next tick's", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, "a")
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
			local _, receiver = newReceiver(cloud, warnings, "a")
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
			local received, receiver = newReceiver(cloud, warnings, "a")

			local ready = waitUntilReady(receiver)
			fakes.advance(5)
			expect(ready.value).toEqual({ true })

			newLeader(cloud, warnings).publishTick(1, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)
			expect(received.matchIds).toEqual({ m = 1 })
			expect(#warnings).toBe(2)
		end)

		it("says why it isn't ready when subscribing keeps failing", function()
			local cloud = fakes.newCloud()
			cloud.failNext("SubscribeAsync", 1000)
			local _, receiver = newReceiver(cloud, {}, "a")

			local ready = waitUntilReady(receiver)
			fakes.advance(11)

			expect(ready.value).toEqual({ false :: any, "fake SubscribeAsync failure" })
			receiver:close()
		end)

		it("tells callers waiting to be ready that the receiver closed", function()
			local cloud = fakes.newCloud()
			cloud.failNext("SubscribeAsync", 1000)
			local _, receiver = newReceiver(cloud, {}, "a")

			local ready = waitUntilReady(receiver)
			receiver:close()
			fakes.advance(1)

			expect(ready.value).toEqual({ false :: any, "the pool was unregistered" })
		end)

		it("delivers nothing once closed", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received, receiver = newReceiver(cloud, warnings, "a")

			receiver:close()
			newLeader(cloud, warnings).publishTick(1, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({})
		end)

		it("recovers a match dropped before the first heartbeat after subscribing", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, "a")
			local leader = newLeader(cloud, warnings)

			-- Nothing arrives for tick 1, so tick 2's heartbeat is the first notification and its cursor points at
			-- tick 1.
			cloud.dropNext("mm_notifs_")
			cloud.dropNext("mm_heartbeats_")
			leader.publishTick(1, { { matchId = "first", lobbyId = "a" } })
			leader.publishTick(2, {})
			fakes.advance(5)

			expect(received.matchIds).toEqual({ first = 1 })
			expect(warnings).toEqual({})
		end)

		it("recovers a match dropped before the first match message after subscribing", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, "a")
			local leader = newLeader(cloud, warnings)

			-- Nothing arrives for tick 1, and tick 2's heartbeat is dropped too, so tick 2's match message is the
			-- first notification and its previousKey points at tick 1.
			cloud.dropNext("mm_notifs_")
			cloud.dropNext("mm_heartbeats_", 2)
			leader.publishTick(1, { { matchId = "first", lobbyId = "a" } })
			leader.publishTick(2, { { matchId = "second", lobbyId = "a" } })
			leader.publishTick(3, {})
			fakes.advance(5)

			expect(received.matchIds).toEqual({ first = 1, second = 1 })
			expect(warnings).toEqual({})
		end)

		it("doesn't recover matches published while matches weren't needed", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received, receiver = newReceiver(cloud, warnings, "a")
			local leader = newLeader(cloud, warnings)
			receiver:setNeeded("a", false)
			fakes.advance(6)
			leader.publishTick(1, { { matchId = "before", lobbyId = "a" } })
			leader.publishTick(2, {})

			receiver:setNeeded("a", true)
			local ready = waitUntilReady(receiver)
			fakes.advance(1)
			expect(ready.value).toEqual({ true })
			leader.publishTick(3, { { matchId = "after", lobbyId = "a" } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({ after = 1 })
		end)

		it("keeps the subscription when matches are needed again within a few seconds", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received, receiver = newReceiver(cloud, warnings, "a")

			receiver:setNeeded("a", false)
			fakes.advance(2)
			-- Resubscribing would fail, so a match only arrives on the subscription that was kept.
			cloud.failNext("SubscribeAsync", 1000)
			receiver:setNeeded("a", true)
			newLeader(cloud, warnings).publishTick(1, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({ m = 1 })
			receiver:close()
		end)

		it("unsubscribes once matches aren't needed", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received, receiver = newReceiver(cloud, warnings, "a")

			receiver:setNeeded("a", false)
			fakes.advance(6)
			cloud.failNext("SubscribeAsync", 1000)
			receiver:setNeeded("a", true)
			newLeader(cloud, warnings).publishTick(1, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({})
			receiver:close()
		end)
	end)

	describe("checks interrupted by unsubscribing", function()
		it("stops reading once the match topic unsubscribes during a check", function()
			local cloud, warnings = fakes.newCloud(), {}
			local _, receiver = newReceiver(cloud, warnings, "a")
			local leader = newLeader(cloud, warnings)
			leader.publishTick(1, {})
			-- Ticks 2 and 3 are lost, heartbeats included, so tick 4's heartbeat starts the only check.
			cloud.dropNext("mm_notifs_", 2)
			cloud.dropNext("mm_heartbeats_", 2)
			leader.publishTick(2, { { matchId = "second", lobbyId = "a" } })
			leader.publishTick(3, { { matchId = "third", lobbyId = "a" } })

			-- The check's read of tick 3 is slow, and the topic unsubscribes while it's in flight.
			cloud.waitNext("GetAsync", 10)
			leader.publishTick(4, {})
			receiver:setNeeded("a", false)
			fakes.advance(12)

			expect(cloud.countReads("mm_notifs_archive_pool_1_3")).toBe(1)
			expect(cloud.countReads("mm_notifs_archive_pool_1_2")).toBe(0)
			receiver:close()
		end)
	end)

	describe("read failures and bad messages", function()
		it("retries reading a tick's matches after the read fails", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, "a")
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

		it("retries a failed partition read on a heartbeat after newer matches arrive", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, "a")
			local leader = newLeader(cloud, warnings)

			-- The first read is still in flight when the next tick's match arrives, and only fails after that.
			cloud.waitNext("GetAsync", 3)
			leader.publishTick(1, { { matchId = "first", lobbyId = "a" } })
			leader.publishTick(2, { { matchId = "second", lobbyId = "a" } })
			cloud.failNext("GetAsync", 2)
			fakes.advance(2)
			expect(received.matchIds).toEqual({ second = 1 })
			leader.publishTick(3, { { matchId = "third", lobbyId = "a" } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({ first = 1, second = 1, third = 1 })
			expect(#warnings).toBe(1)
		end)

		it("gives up on a partition whose reads keep failing once it expires", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received, receiver = newReceiver(cloud, warnings, "a")
			local leader = newLeader(cloud, warnings)

			cloud.failNext("GetAsync", 1000)
			leader.publishTick(1, { { matchId = "m", lobbyId = "a" } })
			for gen = 2, 16 do
				fakes.advance(9)
				leader.publishTick(gen, {})
			end

			expect(received.matchIds).toEqual({})
			expect(warnings).toEqual({
				"failed to read match partition 1_1_1, retrying on heartbeats: fake GetAsync failure",
				"giving up on match partition 1_1_1: it expired before a read succeeded",
			})
			receiver:close()
		end)

		it("recovers a dropped match even when the first archive read fails", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, "a")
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

		it("recovers a dropped match as soon as the next match message arrives", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, "a")
			local leader = newLeader(cloud, warnings)
			leader.publishTick(1, {})

			cloud.dropNext("mm_notifs_")
			leader.publishTick(2, { { matchId = "second", lobbyId = "a" } })
			-- Tick 3's heartbeat would point at tick 2 too, so it's dropped to leave only tick 3's match message.
			cloud.dropNext("mm_heartbeats_")
			leader.publishTick(3, { { matchId = "third", lobbyId = "a" } })
			fakes.advance(1)

			expect(received.matchIds).toEqual({ second = 1, third = 1 })
			expect(warnings).toEqual({})
		end)

		it("logs each match notification it recovers from the archive", function()
			local cloud, warnings, infos = fakes.newCloud(), {}, {}
			newReceiver(cloud, warnings, "a", infos)
			local leader = newLeader(cloud, warnings)
			leader.publishTick(1, {})

			cloud.dropNext("mm_notifs_")
			leader.publishTick(2, { { matchId = "second", lobbyId = "a" } })
			leader.publishTick(3, { { matchId = "third", lobbyId = "a" } })
			fakes.advance(5)

			local recoveries = {}
			for _, message in infos do
				if string.find(message, "^recovered") then
					table.insert(recoveries, message)
				end
			end
			expect(recoveries).toEqual({ "recovered match notification 1_2_1 from the archive" })
		end)

		it("retries a failed archive read on the next heartbeat after newer matches arrive", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, "a")
			local leader = newLeader(cloud, warnings)
			leader.publishTick(1, {})

			cloud.dropNext("mm_notifs_")
			leader.publishTick(2, { { matchId = "second", lobbyId = "a" } })
			-- One failure goes to tick 3's partition read, which retries, and one to the archive read for tick 2. Tick 3's
			-- heartbeat is dropped, so tick 4's retries by walking back through tick 3.
			cloud.failNext("GetAsync", 2)
			cloud.dropNext("mm_heartbeats_")
			leader.publishTick(3, { { matchId = "third", lobbyId = "a" } })
			fakes.advance(1)
			expect(received.matchIds).toEqual({ third = 1 })
			leader.publishTick(4, { { matchId = "fourth", lobbyId = "a" } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({ second = 1, third = 1, fourth = 1 })
			expect(warnings).toEqual({ "failed to read match notification 1_2_1: fake GetAsync failure" })
		end)

		it("recovers a long run of dropped matches in one check", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, "a")
			local leader = newLeader(cloud, warnings)
			leader.publishTick(1, {})

			cloud.dropNext("mm_notifs_", 6)
			cloud.dropNext("mm_heartbeats_", 6)
			for gen = 2, 8 do
				leader.publishTick(gen, { { matchId = `match-{gen}`, lobbyId = "a" } })
			end
			fakes.advance(5)

			for gen = 2, 8 do
				expect(received.matchIds[`match-{gen}`]).toBe(1)
			end
			expect(warnings).toEqual({})
		end)

		it("stops walking back at a match notification the archive has expired", function()
			local cloud, warnings = fakes.newCloud(), {}
			newReceiver(cloud, warnings, "a")
			local shard = NotificationUtils.getShard("a")
			local function publishHeartbeat(gen: number, cursorKey: Types.MessageKey?)
				local heartbeat: Types.Heartbeat = {
					k = { e = ERA, g = gen, n = 0 },
					c = if cursorKey then { { s = shard, k = cursorKey } } else {},
					s = { lobbyCount = 0, ticketCount = 0 },
					i = 1,
					r = false,
					j = "leader",
				}
				local topic = NotificationUtils.getHeartbeatTopic("pool")
				fakes.spawn(cloud.MessagingService.PublishAsync, cloud.MessagingService, topic, heartbeat)
				fakes.advance(1)
			end
			publishHeartbeat(1, nil)

			-- Tick 3 had two messages and only the first is still archived, so tick 2's has expired too.
			local first: Types.MatchNotification = {
				k = { e = ERA, g = 3, n = 1 },
				p = { e = ERA, g = 2, n = 1 },
				f = 1,
				l = 1,
				i = 1,
				b = buffer.tostring(EncodingService:Base64Encode(buffer.create(48))),
			}
			NotificationArchive.new("pool", cloud.MemoryStoreService):writeAsync(shard, first)
			publishHeartbeat(4, { e = ERA, g = 3, n = 2 })

			expect(cloud.countReads("mm_notifs_archive_pool_1_3")).toBe(2)
			expect(cloud.countReads("mm_notifs_archive_pool_1_2")).toBe(0)
			-- Tick 3 is checked, so the same cursor doesn't read it again.
			publishHeartbeat(5, { e = ERA, g = 3, n = 2 })
			expect(cloud.countReads("mm_notifs_archive_pool_1_3")).toBe(2)
			expect(warnings).toEqual({})
		end)

		it("drops a match message with a malformed bloom filter and keeps receiving", function()
			local cloud, warnings = fakes.newCloud(), {}
			local received = newReceiver(cloud, warnings, "a")
			local topic = NotificationUtils.getTopic("pool", NotificationUtils.getShard("a"))

			local malformed = { k = { e = 1, g = 1, n = 1 }, f = 1, l = 1, i = 1, b = "" }
			fakes.spawn(cloud.MessagingService.PublishAsync, cloud.MessagingService, topic, malformed)
			fakes.advance(1)
			newLeader(cloud, warnings).publishTick(2, { { matchId = "m", lobbyId = "a" } })
			fakes.advance(5)

			expect(received.matchIds).toEqual({ m = 1 })
			expect(warnings).toEqual({ "dropping match notification 1_1_1 with malformed bloom" })
		end)
	end)
end)
