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

local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local JestGlobals = require(ReplicatedStorage.DevPackages.JestGlobals)
local MatchResults = require(ReplicatedStorage.QueueBasedMatchmaking.MatchResults)
local fakes = require(script.Parent.fakes)

local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it

local function newResults(warnings)
	local logger = {
		Info = function() end,
		Warn = function(_, message)
			table.insert(warnings, message)
		end,
	}
	return MatchResults.new("pool", fakes.newCloud().MemoryStoreService, HttpService, logger :: any)
end

local function newMatch(index: number, dataBytes: number)
	return {
		matchId = `match-{index}`,
		ticketIds = { `ticket-{index}` },
		matchData = { s = string.rep("x", dataBytes) },
	}
end

describe("MatchResults", function()
	-- Reads back every partition writeAsync reports as written.
	local function readBack(results, written)
		local matchIds = {}
		for partitionNumber in written do
			for _, match in results:getPartitionAsync(1, 1, partitionNumber).matches do
				table.insert(matchIds, match.matchId)
			end
		end
		table.sort(matchIds)
		return matchIds
	end

	it("stores every match of a busy tick so lobbies can read it back", function()
		local warnings = {}
		local results = newResults(warnings)
		local matches, expected = {}, {}
		for index = 1, 100 do
			table.insert(matches, newMatch(index, 1000))
			table.insert(expected, `match-{index}`)
		end
		table.sort(expected)

		local matchIds = readBack(results, results:writeAsync(1, 1, matches, {}, {}))
		expect(matchIds).toEqual(expected)
		expect(warnings).toEqual({})
	end)

	it("caps the tickets in a partition, and gives a match over the cap its own partition", function()
		local results = newResults({})
		local matches, expected = {}, {}
		for index = 1, 120 do
			local match = newMatch(index, 10)
			for ticket = 2, 5 do
				table.insert(match.ticketIds, `ticket-{index}-{ticket}`)
			end
			table.insert(matches, match)
			table.insert(expected, `match-{index}`)
		end
		local large = newMatch(121, 10)
		for index = 1, 500 do
			table.insert(large.ticketIds, `large-ticket-{index}`)
		end
		table.insert(matches, large)
		table.insert(expected, "match-121")
		table.sort(expected)

		local written = results:writeAsync(1, 1, matches, {}, {})
		for _, partition in written do
			local ticketCount = 0
			for _, match in partition.matches do
				ticketCount += #match.ticketIds
			end
			expect(ticketCount <= 500 or #partition.matches == 1).toBe(true)
		end
		expect(#written).toBe(3)
		expect(readBack(results, written)).toEqual(expected)
	end)

	it("drops a match too big to store, says why, and stores the rest", function()
		local warnings = {}
		local results = newResults(warnings)

		local matches = { newMatch(1, 40 * 1024), newMatch(2, 10) }
		local matchIds = readBack(results, results:writeAsync(1, 1, matches, {}, {}))
		expect(matchIds).toEqual({ "match-2" })
		expect(warnings).toEqual({ "dropping match match-1: it doesn't fit in one 32KB partition" })
	end)

	it("stores cancellations and expirations with matches and on their own", function()
		local results = newResults({})
		local matches = { newMatch(1, 10) }

		local written = results:writeAsync(1, 1, matches, { "cancelled" }, { "expired" })
		expect(#written).toBe(1)
		expect(results:getPartitionAsync(1, 1, 1)).toEqual({
			matches = matches,
			cancelled = { "cancelled" },
			expired = { "expired" },
		})

		results:writeAsync(1, 2, {}, { "cancelled" }, { "expired" })
		expect(results:getPartitionAsync(1, 2, 1)).toEqual({
			matches = {},
			cancelled = { "cancelled" },
			expired = { "expired" },
		})
	end)

	it("counts expired tickets toward the partition limit", function()
		local results = newResults({})
		local expired = {}
		for index = 1, 500 do
			table.insert(expired, `ticket-{index}`)
		end

		results:writeAsync(1, 1, {}, { "cancelled" }, expired)
		expect(results:getPartitionAsync(1, 1, 2)).toEqual({ matches = {}, cancelled = {}, expired = { "ticket-500" } })
	end)

	it("reads partitions written before leaders reported expirations", function()
		local results = newResults({})
		results.memoryStoreService:GetHashMap("mm_match_pool_1_1"):SetAsync("1", { m = {}, c = { "cancelled" } }, 60)

		expect(results:getPartitionAsync(1, 1, 1)).toEqual({ matches = {}, cancelled = { "cancelled" }, expired = {} })
	end)

	it("returns nil for a partition that isn't stored", function()
		local results = newResults({})
		results:writeAsync(1, 1, { newMatch(1, 10) }, {}, {})

		expect(results:getPartitionAsync(1, 1, 2)).toBeNil()
		expect(results:getPartitionAsync(1, 2, 1)).toBeNil()
	end)
end)
