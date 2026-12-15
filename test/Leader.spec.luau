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

-- The leader's checks on match proposals, which keep a bad match function from matching a ticket twice.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Constants = require(ReplicatedStorage.QueueBasedMatchmaking.Constants)
local JestGlobals = require(ReplicatedStorage.DevPackages.JestGlobals)
local fakes = require(script.Parent.fakes)

local afterEach = JestGlobals.afterEach
local beforeEach = JestGlobals.beforeEach
local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it
local jest = JestGlobals.jest

-- One server, which leads, with count tickets waiting and matchFunction registered.
local function serverWithTickets(matchFunction, count, overrides)
	local server = fakes.newServer(fakes.newCloud(), "a")
	server.register(matchFunction, overrides)
	for _ = 1, count do
		fakes.spawn(server.matchmaker.addToPoolAsync, server.matchmaker, {})
		fakes.advance(1)
	end
	return server
end

local function countWarnings(server, pattern)
	local count = 0
	for _, warning in server.warnings do
		if string.find(warning, pattern, 1, true) then
			count += 1
		end
	end
	return count
end

describe("Leader proposal checks", function()
	beforeEach(function()
		jest.useFakeTimers()
		jest.setEngineFrameTime(1000 / 60)
	end)

	afterEach(function()
		jest.useRealTimers()
	end)

	it("drops a proposal of copied ticket tables", function()
		local server = serverWithTickets(function(live)
			if #live < 2 then
				return {}
			end
			return { { tickets = { table.clone(live[1]), table.clone(live[2]) }, matchData = {} } }
		end, 2)
		fakes.advance(15)

		expect(server.found).toEqual({})
		expect(countWarnings(server, "a copy of one")).toBeGreaterThan(0)
	end)

	it("drops a proposal that names a ticket twice", function()
		local server = serverWithTickets(function(live)
			if #live < 1 then
				return {}
			end
			return { { tickets = { live[1], live[1] }, matchData = {} } }
		end, 1)
		fakes.advance(15)

		expect(server.found).toEqual({})
		expect(countWarnings(server, "twice")).toBeGreaterThan(0)
	end)

	it("keeps a ticket out of a second proposal in the same tick", function()
		local proposed = false
		local server = serverWithTickets(function(live)
			if proposed or #live < 3 then
				return {}
			end
			proposed = true
			return {
				{ tickets = { live[1], live[2] }, matchData = {} },
				{ tickets = { live[1], live[3] }, matchData = {} },
			}
		end, 3)
		fakes.advance(15)

		-- One call for each of the match's two tickets, both held by this server.
		expect(#server.found).toBe(2)
		expect(server.found[1].match.matchId).toBe(server.found[2].match.matchId)
		expect(server.found[1].ticket.id).never.toBe(server.found[2].ticket.id)
		expect(countWarnings(server, "already in an earlier proposal")).toBe(1)
		-- The third ticket wasn't matched, so it's still waiting.
		expect(server.failed).toEqual({})
	end)

	it("renews the lease on its own loop, not in each tick", function()
		local cloud = fakes.newCloud()
		local server = fakes.newServer(cloud, "a")
		server.register(function()
			return {}
		end)
		fakes.spawn(server.matchmaker.addToPoolAsync, server.matchmaker, {})
		fakes.advance(10)
		expect(server.matchmaker.leader.isLeader).toBe(true)

		local election = cloud.MemoryStoreService:GetSortedMap("mm_leader_pool_Default")
		local updateAsync = election.UpdateAsync
		local updates = 0
		election.UpdateAsync = function(...)
			updates += 1
			return updateAsync(...)
		end
		fakes.advance(30)

		expect(updates).toBeGreaterThanOrEqual(2)
		expect(updates).toBeLessThanOrEqual(5)
		expect(server.matchmaker.leader.isLeader).toBe(true)
	end)

	it("stops ticking and heartbeating soon after another server takes the lease", function()
		local cloud = fakes.newCloud()
		local server = fakes.newServer(cloud, "a")
		local ticks = 0
		server.register(function()
			ticks += 1
			return {}
		end)
		fakes.spawn(server.matchmaker.addToPoolAsync, server.matchmaker, {})
		fakes.advance(10)
		expect(server.matchmaker.leader.isLeader).toBe(true)

		local heartbeats = 0
		local publishAsync = cloud.MessagingService.PublishAsync
		cloud.MessagingService.PublishAsync = function(service, topic: string, message)
			if string.find(topic, "mm_heartbeats_", 1, true) then
				heartbeats += 1
			end
			return publishAsync(service, topic, message)
		end
		local election = cloud.MemoryStoreService:GetSortedMap("mm_leader_pool_Default")
		local state = election:GetAsync("state")
		state.e += 1
		state.i = "other"
		state.c = "other"
		state.d = os.clock() * 1000 + 600 * 1000
		election:SetAsync("state", state, 600)
		fakes.advance(15)

		expect(server.matchmaker.leader.isLeader).toBe(false)
		local ticksBefore, heartbeatsBefore = ticks, heartbeats
		fakes.advance(30)
		expect(ticks).toBe(ticksBefore)
		expect(heartbeats).toBe(heartbeatsBefore)
	end)

	it(
		"keeps the lease, and keeps followers hearing from it, through a match function that outlasts the lease",
		function()
			local cloud = fakes.newCloud()
			local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
			local isSlow = true
			local function slowOnce(live)
				if isSlow and #live == 2 then
					isSlow = false
					task.wait(Constants.LEADER_LEASE_SECONDS + 15)
				end
				return fakes.pairUp(live)
			end
			a.register(slowOnce)
			b.register(slowOnce)
			-- Only servers holding tickets run for leader, so a leads.
			fakes.spawn(a.matchmaker.addToPoolAsync, a.matchmaker, {})
			fakes.advance(10)
			fakes.spawn(b.matchmaker.addToPoolAsync, b.matchmaker, {})

			local election = cloud.MemoryStoreService:GetSortedMap("mm_leader_pool_Default")
			local leastLeaseLeftMs = math.huge
			local longestSilenceMs = 0
			for _ = 1, 600 do
				fakes.advance(0.1)
				local nowMs = os.clock() * 1000
				leastLeaseLeftMs = math.min(leastLeaseLeftMs, election:GetAsync("state").d - nowMs)
				longestSilenceMs = math.max(longestSilenceMs, nowMs - b.matchmaker.leader.lastLeaderSeenAtMs)
			end

			expect(leastLeaseLeftMs).toBeGreaterThan(0)
			expect(longestSilenceMs).toBeLessThan((Constants.LEADER_LEASE_SECONDS - 5) * 1000)
			expect(a.matchmaker.leader.isLeader).toBe(true)
			expect(election:GetAsync("state").e).toBe(1)
			expect(#a.found).toBe(1)
			expect(#b.found).toBe(1)
		end
	)

	it("starts ticks tickIntervalSeconds apart, however long a tick takes", function()
		local startedAt = {}
		serverWithTickets(function()
			table.insert(startedAt, os.clock())
			task.wait(1)
			return {}
		end, 1)
		fakes.advance(20)

		expect(#startedAt).toBeGreaterThanOrEqual(3)
		for index = 2, #startedAt do
			expect(startedAt[index] - startedAt[index - 1]).toBeCloseTo(2, 0)
		end
	end)

	it("passes the tickets added and removed since the previous call", function()
		local index: { [any]: boolean } = {}
		local mismatches, removedCount = 0, 0
		local proposed = false
		local server = serverWithTickets(function(live, added, removed)
			for _, ticket in removed do
				index[ticket] = nil
				removedCount += 1
			end
			for _, ticket in added do
				index[ticket] = true
			end
			local indexedCount = 0
			for _ in index do
				indexedCount += 1
			end
			for _, ticket in live do
				if not index[ticket] then
					mismatches += 1
				end
			end
			if indexedCount ~= #live then
				mismatches += 1
			end
			if proposed or #live < 2 then
				return {}
			end
			proposed = true
			return { { tickets = { live[1], live[2] }, matchData = {} } }
		end, 3)
		fakes.advance(15)

		expect(#server.found).toBe(2)
		expect(removedCount).toBe(2)
		expect(mismatches).toBe(0)
	end)

	it("drops a ticket that expired while the match function ran", function()
		local server = serverWithTickets(function(live)
			if #live < 2 then
				return {}
			end
			-- A slow match function. The tickets expire before it returns.
			task.wait(10)
			return { { tickets = { live[1], live[2] }, matchData = {} } }
		end, 2, { ticketDurationSeconds = 8 })
		fakes.advance(30)

		expect(server.found).toEqual({})
		expect(countWarnings(server, "has expired")).toBeGreaterThan(0)
	end)
end)
