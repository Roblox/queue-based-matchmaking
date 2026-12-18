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

-- MatchHistory, MatchLookup, and NotificationArchive: the leader's and lobbies' records in MemoryStore.

local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local JestGlobals = require(ReplicatedStorage.DevPackages.JestGlobals)
local MatchHistory = require(ReplicatedStorage.QueueBasedMatchmaking.MatchHistory)
local MatchLookup = require(ReplicatedStorage.QueueBasedMatchmaking.MatchLookup)
local NotificationArchive = require(ReplicatedStorage.QueueBasedMatchmaking.NotificationArchive)
local fakes = require(script.Parent.fakes)

local afterEach = JestGlobals.afterEach
local beforeEach = JestGlobals.beforeEach
local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it
local jest = JestGlobals.jest

local logger = { Info = function() end, Warn = function() end }

beforeEach(function()
	jest.useFakeTimers()
	jest.setEngineFrameTime(1000 / 60)
end)

afterEach(function()
	jest.useRealTimers()
end)

describe("MatchHistory", function()
	local function newHistory(cloud)
		return MatchHistory.new("pool", cloud.MemoryStoreService, HttpService, fakes.DateTime, logger)
	end

	local function inSeconds(seconds: number): number
		return fakes.DateTime.now().UnixTimestampMillis + seconds * 1000
	end

	it("loads every matched ticket with the newest cursors and shard count", function()
		local cloud = fakes.newCloud()
		local history = newHistory(cloud)
		local oldCursors = { { s = 1, k = { e = 1, g = 1, n = 1 } } }
		local newCursors = { { s = 1, k = { e = 1, g = 2, n = 1 } } }
		history:writeAsync(1, 1, { "a", "b" }, oldCursors, 1, 60)
		history:writeAsync(1, 2, { "c" }, newCursors, 2, 60)

		local loaded = newHistory(cloud):loadAsync()
		table.sort(loaded.closedTicketIds)
		expect(loaded.closedTicketIds).toEqual({ "a", "b", "c" })
		expect(loaded.cursors).toEqual(newCursors)
		expect(loaded.ingestShardCount).toBe(2)
	end)

	it("loads the latest expiry of any entry", function()
		local cloud = fakes.newCloud()
		local history = newHistory(cloud)
		history:writeAsync(1, 1, { "a" }, {}, 1, 600)
		history:writeAsync(1, 2, { "b" }, {}, 1, 60)

		expect(newHistory(cloud):loadAsync().untilMs).toBe(inSeconds(600))
	end)

	it("loads the shard count from a tick that matched nothing", function()
		local cloud = fakes.newCloud()
		newHistory(cloud):writeAsync(1, 1, {}, {}, 4, 60)

		local loaded = newHistory(cloud):loadAsync()
		expect(loaded.closedTicketIds).toEqual({})
		expect(loaded.ingestShardCount).toBe(4)
	end)

	it("loads every ticket id from a tick with thousands of matches", function()
		local cloud = fakes.newCloud()
		local ticketIds = {}
		for index = 1, 2000 do
			table.insert(ticketIds, HttpService:GenerateGUID(false) .. index)
		end
		newHistory(cloud):writeAsync(1, 1, ticketIds, {}, 1, 60)

		expect(#newHistory(cloud):loadAsync().closedTicketIds).toBe(2000)
	end)

	it("expires entries", function()
		local cloud = fakes.newCloud()
		newHistory(cloud):writeAsync(1, 1, { "a" }, {}, 1, 5)
		fakes.advance(6)

		expect(newHistory(cloud):loadAsync().closedTicketIds).toEqual({})
	end)
end)

describe("MatchLookup", function()
	it("returns the whole match, with its ticket ids, by match id", function()
		local lookup = MatchLookup.new(fakes.newCloud().MemoryStoreService)
		local match = { matchId = "m", ticketIds = { "a", "b" }, matchData = { mode = "duel" } }
		lookup:writeAsync(match)

		expect(lookup:getMatchAsync("m")).toEqual(match)
		expect(function()
			lookup:getMatchAsync("missing")
		end).toThrow("not found")
	end)

	it("returns a match this server wrote without reading it back, until the match expires", function()
		local cloud = fakes.newCloud()
		local lookup = MatchLookup.new(cloud.MemoryStoreService)
		local match = { matchId = "cached", ticketIds = { "a" }, matchData = {} }
		lookup:writeAsync(match)

		expect(lookup:getMatchAsync("cached")).toEqual(match)
		expect(cloud.countReads("mm_match_lookup")).toBe(0)
		fakes.advance(301)
		expect(function()
			lookup:getMatchAsync("cached")
		end).toThrow("not found")
	end)
end)

describe("NotificationArchive", function()
	it("reads a notification back by shard and key", function()
		local archive = NotificationArchive.new("pool", fakes.newCloud().MemoryStoreService)
		local key = { e = 1, g = 2, n = 3 }
		local notification = { k = key, f = 1, l = 1, i = 1, b = "" }
		archive:writeAsync(4, notification :: any)

		expect(archive:readAsync(4, key)).toEqual(notification)
		expect(archive:readAsync(5, key)).toBeNil()
		expect(archive:readAsync(4, { e = 1, g = 3, n = 3 })).toBeNil()
	end)
end)
