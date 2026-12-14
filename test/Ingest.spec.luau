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

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Ingest = require(ReplicatedStorage.QueueBasedMatchmaking.Ingest)
local JestGlobals = require(ReplicatedStorage.DevPackages.JestGlobals)
local Types = require(ReplicatedStorage.QueueBasedMatchmaking.Types)
local fakes = require(script.Parent.fakes)

local afterEach = JestGlobals.afterEach
local beforeEach = JestGlobals.beforeEach
local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it
local jest = JestGlobals.jest

local function newIngest(cloud, warnings: { string }?)
	local logger = {
		Info = function() end,
		Warn = function(_, message)
			table.insert(warnings or {}, message)
		end,
	}
	return Ingest.new("pool", cloud.MemoryStoreService, fakes.DateTime, logger)
end

local function ticketAdd(id: string): Types.TicketAdd
	return {
		t = "TicketAdd",
		a = { id = id, createdAtMs = os.clock() * 1000, durationSeconds = 60, data = {} },
		o = "a",
	}
end

describe("Ingest", function()
	beforeEach(function()
		jest.useFakeTimers()
		jest.setEngineFrameTime(1000 / 60)
	end)

	afterEach(function()
		jest.useRealTimers()
	end)

	it("drains each added event once, from the era it was added in", function()
		local ingest = newIngest(fakes.newCloud())
		ingest:addAsync(1, ticketAdd("t1"), 60)
		ingest:addAsync(2, ticketAdd("t2"), 60)

		local drained = ingest:drainAsync(1, 0)
		expect(#drained).toBe(1)
		expect((drained[1] :: Types.TicketAdd).a.id).toBe("t1")
		expect(ingest:drainAsync(1, 1000)).toEqual({})
		expect(#ingest:drainAsync(2, 2000)).toBe(1)
	end)

	it("drops events once the tickets they name expire", function()
		local ingest = newIngest(fakes.newCloud())
		ingest:addAsync(1, ticketAdd("t"), 60)
		ingest:addAsync(1, { t = "TicketRemoval", r = "t", e = os.clock() * 1000 + 60000 }, 60)
		fakes.advance(61)

		expect(ingest:drainAsync(1, 0)).toEqual({})
	end)

	it("logs a failed read and returns what it drained", function()
		local cloud = fakes.newCloud()
		local warnings = {}
		local ingest = newIngest(cloud, warnings)
		ingest:addAsync(1, ticketAdd("t"), 60)
		cloud.failNext("ReadAsync")

		expect(ingest:drainAsync(1, 0)).toEqual({})
		expect(#warnings).toBe(1)
		expect(#ingest:drainAsync(1, 1000)).toBe(1)
	end)

	it("drains events written with a shard count restored from a previous leader", function()
		for _, restored in { 0, 4, 1000 } do
			local ingest = newIngest(fakes.newCloud())
			ingest:reset(restored)
			for index = 1, 20 do
				ingest:addAsync(1, ticketAdd(`t{index}`), 60, ingest:getShardCount())
			end
			expect(#ingest:drainAsync(1, 0)).toBe(20)
		end
	end)

	it("reports an ideal shard count below the shard count when load is low", function()
		local ingest = newIngest(fakes.newCloud())
		ingest:reset(4)
		ingest:drainAsync(1, 0)

		expect(ingest:getIdealShardCount()).toBe(1)
		expect(ingest:getShardCount()).toBe(4)
	end)

	it("adds shards under sustained load and still drains events written with the old count", function()
		local ingest = newIngest(fakes.newCloud())
		local oldCount = ingest:getShardCount()
		local nowMs = 0
		ingest:drainAsync(1, nowMs)
		for _ = 1, 3 do
			for index = 1, 1500 do
				ingest:addAsync(1, ticketAdd(`t{index}`), 60, oldCount)
			end
			nowMs += 1000
			expect(#ingest:drainAsync(1, nowMs)).toBe(1500)
		end
		local newCount = ingest:getShardCount()
		expect(newCount).toBe(2)

		-- Lobbies that haven't heard the new count keep writing with the old one.
		for index = 1, 50 do
			ingest:addAsync(1, ticketAdd(`new{index}`), 60, newCount)
			ingest:addAsync(1, ticketAdd(`old{index}`), 60, oldCount)
		end
		expect(#ingest:drainAsync(1, nowMs + 1000)).toBe(100)
	end)
end)
