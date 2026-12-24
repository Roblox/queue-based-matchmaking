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
local Options = require(ReplicatedStorage.QueueBasedMatchmaking.Options)
local fakes = require(script.Parent.fakes)

local afterEach = JestGlobals.afterEach
local beforeEach = JestGlobals.beforeEach
local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it
local jest = JestGlobals.jest

local function never()
	return {}
end

local function addTicket(server)
	local call = fakes.spawn(server.matchmaker.addToPoolAsync, server.matchmaker, {})
	fakes.advance(1)
	expect(call.isDone).toBe(true)
	expect(call.ok).toBe(true)
	return call.value
end

describe("watched options", function()
	it("fills in defaults", function()
		local options: any = Options.watch({ matchFunction = never })

		expect(options.matchFunction).toBe(never)
		expect(options.tickIntervalSeconds).toBe(2)
		expect(options.ticketDurationSeconds).toBe(300)
		expect(options.logLevel).toBe("Warn")
	end)

	it("throws on a bad assignment and keeps the old value", function()
		local options: any = Options.watch({ matchFunction = never, tickIntervalSeconds = 3 })

		expect(function()
			options.tickIntervalSeconds = 0
		end).toThrow("tickIntervalSeconds")
		expect(function()
			options.logLevel = "Debug"
		end).toThrow("logLevel")
		expect(function()
			options.matchFunction = nil
		end).toThrow("matchFunction is required")
		expect(function()
			options.unknown = 1
		end).toThrow("unknown is not an option")

		expect(options.tickIntervalSeconds).toBe(3)
		expect(options.logLevel).toBe("Warn")
		expect(options.matchFunction).toBe(never)
		expect(options.unknown).toBe(nil)
	end)

	it("resets an option to its default when assigned nil", function()
		local options: any = Options.watch({ matchFunction = never, tickIntervalSeconds = 5 })

		options.tickIntervalSeconds = nil

		expect(options.tickIntervalSeconds).toBe(2)
	end)

	it("iterates over the current values, though pairs sees an empty table", function()
		local options: any = Options.watch({ matchFunction = never })
		options.logLevel = "None"

		local seen = {}
		for name, value in options do
			table.insert(seen, `{name}={value}`)
		end

		expect(table.find(seen, "logLevel=None")).never.toBe(nil)
		expect(table.find(seen, "tickIntervalSeconds=2")).never.toBe(nil)
		expect(next(options)).toBe(nil)
	end)

	it("locks the metatable and accepts the same table again", function()
		local options: any = Options.watch({ matchFunction = never })

		expect(getmetatable(options)).toBe("The metatable is locked")
		expect(Options.getProblem(options)).toBe(nil)
		expect(Options.watch(options)).toBe(options)
	end)

	it("returns a frozen copy with defaults for a frozen table", function()
		local frozen = table.freeze({ matchFunction = never })
		local options: any = Options.watch(frozen)

		expect(options).never.toBe(frozen)
		expect(table.isfrozen(options)).toBe(true)
		expect(options.tickIntervalSeconds).toBe(2)
	end)
end)

describe("changing options live", function()
	beforeEach(function()
		jest.useFakeTimers()
		jest.setEngineFrameTime(1000 / 60)
	end)

	afterEach(function()
		jest.useRealTimers()
	end)

	it("runs a new matchFunction from the next tick", function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		a.register(never)
		b.register(never)
		addTicket(a)
		addTicket(b)
		fakes.advance(15)
		expect(a.found).toEqual({})

		a.options.matchFunction = fakes.pairUp
		b.options.matchFunction = fakes.pairUp
		fakes.advance(5)

		expect(#a.found).toBe(1)
		expect(#b.found).toBe(1)
	end)

	it("waits the new tickIntervalSeconds after the current wait", function()
		local calls = 0
		local function counting()
			calls += 1
			return {}
		end
		local a = fakes.newServer(fakes.newCloud(), "a")
		a.register(counting)
		addTicket(a)
		fakes.advance(15)

		calls = 0
		fakes.advance(20)
		expect(calls).toBeGreaterThanOrEqual(8)

		a.options.tickIntervalSeconds = 10
		fakes.advance(10)
		calls = 0
		fakes.advance(30)
		expect(calls).toBeLessThanOrEqual(4)
	end)

	it("gives only tickets added afterward the new ticketDurationSeconds", function()
		local a = fakes.newServer(fakes.newCloud(), "a")
		a.register(never)
		local before = addTicket(a)

		a.options.ticketDurationSeconds = 20
		local after = addTicket(a)
		fakes.advance(45)

		expect(before.durationSeconds).toBe(300)
		expect(after.durationSeconds).toBe(20)
		expect(#a.failed).toBe(1)
		expect(a.failed[1].ticket.id).toBe(after.id)
		expect(a.failed[1].reason).toBe("Expired")
	end)

	it("keeps the hold of a ticket that already expired when tickIntervalSeconds changes", function()
		local a = fakes.newServer(fakes.newCloud(), "a")
		a.register(never)
		-- The first ticket starts an era, so the next one is sent to the leader and held after it expires.
		addTicket(a)
		fakes.advance(15)
		a.options.ticketDurationSeconds = 5
		addTicket(a)
		-- 2 seconds after the second ticket expired. Its hold for a late match ends 17 seconds after the expiry.
		fakes.advance(6)

		a.options.tickIntervalSeconds = 60
		fakes.advance(14.5)
		expect(a.failed).toEqual({})
		fakes.advance(1.5)

		expect(#a.failed).toBe(1)
		expect(a.failed[1].reason).toBe("Expired")
	end)

	it("runs a new callback the next time it's used", function()
		local a = fakes.newServer(fakes.newCloud(), "a")
		a.register(never, { ticketDurationSeconds = 5 })
		addTicket(a)

		local reasons = {}
		a.options.onTicketFailed = function(_, reason)
			table.insert(reasons, reason)
		end
		fakes.advance(10)

		expect(reasons).toEqual({ "Expired" })
		expect(a.failed).toEqual({})
	end)
end)
