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
local JestGlobals = require(ReplicatedStorage.DevPackages.JestGlobals)
local QueueBasedMatchmaking = require(ReplicatedStorage.QueueBasedMatchmaking)

local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it

local function matchFunction()
	return {}
end

local function register(poolName: any, options: any)
	return function()
		QueueBasedMatchmaking.registerAsync(poolName, options)
	end
end

describe("registerAsync", function()
	it("rejects a bad pool name", function()
		expect(register("", { matchFunction = matchFunction })).toThrow("poolName")
		expect(register(string.rep("x", 31), { matchFunction = matchFunction })).toThrow("poolName")
	end)

	it("rejects bad options before touching any service", function()
		expect(register("pool", {})).toThrow("matchFunction is required")
		expect(register("pool", { matchFunction = matchFunction, unknown = 1 })).toThrow("unknown is not an option")
		expect(register("pool", { matchFunction = matchFunction, tickIntervalSeconds = 0 })).toThrow(
			"tickIntervalSeconds"
		)
		expect(register("pool", { matchFunction = matchFunction, tickIntervalSeconds = 11 })).toThrow(
			"tickIntervalSeconds"
		)
		expect(register("pool", { matchFunction = matchFunction, logLevel = "Debug" })).toThrow("logLevel")
		expect(register("pool", setmetatable({ matchFunction = matchFunction }, {}))).toThrow("metatable")
	end)
end)
