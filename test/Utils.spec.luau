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
local Constants = require(ReplicatedStorage.QueueBasedMatchmaking.Constants)
local JestGlobals = require(ReplicatedStorage.DevPackages.JestGlobals)
local NotificationUtils = require(ReplicatedStorage.QueueBasedMatchmaking.NotificationUtils)
local Utils = require(ReplicatedStorage.QueueBasedMatchmaking.Utils)
local fakes = require(script.Parent.fakes)

local afterEach = JestGlobals.afterEach
local beforeEach = JestGlobals.beforeEach
local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it
local jest = JestGlobals.jest

describe("Utils", function()
	beforeEach(function()
		jest.useFakeTimers()
		jest.setEngineFrameTime(1000 / 60)
	end)

	afterEach(function()
		jest.useRealTimers()
	end)

	it("hashes the same string to the same value within the modulus", function()
		for index = 1, 100 do
			local value = Utils.hash(`lobby{index}`, 7)
			expect(value).toBe(Utils.hash(`lobby{index}`, 7))
			expect(value >= 0 and value < 7).toBe(true)
		end
		expect(Utils.hash32("a")).never.toBe(Utils.hash32("b"))
	end)

	it("freezes nested tables and returns the same table", function()
		local value = { a = { b = { 1 } } }
		expect(Utils.deepFreeze(value)).toBe(value)
		expect(table.isfrozen(value)).toBe(true)
		expect(table.isfrozen(value.a.b)).toBe(true)
		expect(Utils.deepFreeze(5)).toBe(5)
	end)

	it("retries a failing call with backoff until it succeeds", function()
		local calls = 0
		local call = fakes.spawn(Utils.retryWithBackoffAsync, function()
			calls += 1
			if calls < 3 then
				error("try again", 0)
			end
			return "done"
		end, 3, 0.5)
		fakes.advance(0.4)
		expect(calls).toBe(1)
		fakes.advance(2)

		expect(call.ok).toBe(true)
		expect(call.value).toBe("done")
		expect(calls).toBe(3)
	end)

	it("throws the last error once attempts run out", function()
		local calls = 0
		local call = fakes.spawn(Utils.retryWithBackoffAsync, function()
			calls += 1
			error(`failure {calls}`, 0)
		end, 2, 0.1)
		fakes.advance(1)

		expect(call.ok).toBe(false)
		expect(call.value).toBe("failure 2")
	end)

	it("runs tasks together and returns each result in order", function()
		local call = fakes.spawn(Utils.runAllAsync, {
			function()
				task.wait(0.5)
				return 1
			end,
			function()
				error("broken", 0)
			end,
			function()
				return 3
			end,
		})
		fakes.advance(1)

		expect(call.ok).toBe(true)
		expect(call.value).toEqual({
			{ ok = true, result = 1 },
			{ ok = false, result = "broken" :: any },
			{ ok = true, result = 3 },
		})
		expect(Utils.runAllAsync({})).toEqual({})
	end)
end)

describe("NotificationUtils", function()
	it("puts each lobby on one shard in range, spread across shards", function()
		local shards = {}
		for index = 1, 200 do
			local shard = NotificationUtils.getShard(`lobby{index}`)
			expect(shard >= 1 and shard <= Constants.NOTIFICATION_TOPIC_SHARD_COUNT).toBe(true)
			expect(NotificationUtils.getShard(`lobby{index}`)).toBe(shard)
			shards[shard] = true
		end
		local used = 0
		for _ in shards do
			used += 1
		end
		expect(used > Constants.NOTIFICATION_TOPIC_SHARD_COUNT / 2).toBe(true)
	end)

	it("names topics and pair keys per pool, shard, and partition", function()
		expect(NotificationUtils.getTopic("duel", 3)).toBe("mm_notifs_duel_3")
		expect(NotificationUtils.getHeartbeatTopic("duel")).toBe("mm_heartbeats_duel")
		expect(NotificationUtils.getPairKey("a", 1)).never.toBe(NotificationUtils.getPairKey("a", 2))
	end)
end)
