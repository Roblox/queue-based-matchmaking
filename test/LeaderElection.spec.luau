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
local Constants = require(ReplicatedStorage.QueueBasedMatchmaking.Constants)
local JestGlobals = require(ReplicatedStorage.DevPackages.JestGlobals)
local LeaderElection = require(ReplicatedStorage.QueueBasedMatchmaking.LeaderElection)
local fakes = require(script.Parent.fakes)

local afterEach = JestGlobals.afterEach
local beforeEach = JestGlobals.beforeEach
local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it
local jest = JestGlobals.jest

local function newCandidate(cloud, jobId: string, region: string?, isPrivate: boolean?)
	return LeaderElection.new(
		"pool",
		jobId,
		region or "",
		isPrivate or false,
		cloud.MemoryStoreService,
		HttpService,
		fakes.DateTime
	)
end

local function acquire(election)
	local call = fakes.spawn(election.tryAcquireAsync, election)
	return call
end

describe("LeaderElection", function()
	beforeEach(function()
		jest.useFakeTimers()
		jest.setEngineFrameTime(1000 / 60)
	end)

	afterEach(function()
		jest.useRealTimers()
	end)

	it("gives a lone candidate era 1 after the election closes", function()
		local cloud = fakes.newCloud()
		local call = acquire(newCandidate(cloud, "a"))
		fakes.advance(4)
		expect(call.isDone).toBe(false)
		fakes.advance(2)

		expect(call.ok).toBe(true)
		expect(call.value).toBe(1)
	end)

	it("turns other candidates away while the lease is held, and renews it", function()
		local cloud = fakes.newCloud()
		local a, b = newCandidate(cloud, "a"), newCandidate(cloud, "b")
		acquire(a)
		fakes.advance(6)

		local second = acquire(b)
		fakes.advance(6)
		expect(second.value).toBeNil()
		expect(a:renewAsync()).toBe(1)
	end)

	it("lets another candidate take over with the next era after a release", function()
		local cloud = fakes.newCloud()
		local a, b = newCandidate(cloud, "a"), newCandidate(cloud, "b")
		acquire(a)
		fakes.advance(6)

		expect(a:tryReleaseAsync()).toBe(true)
		expect(a:renewAsync()).toBeNil()
		local second = acquire(b)
		fakes.advance(6)
		expect(second.value).toBe(2)
	end)

	it("lets another candidate take over once an unrenewed lease runs out", function()
		local cloud = fakes.newCloud()
		local a, b = newCandidate(cloud, "a"), newCandidate(cloud, "b")
		acquire(a)
		fakes.advance(6 + Constants.LEADER_LEASE_SECONDS)

		local second = acquire(b)
		fakes.advance(6)
		expect(second.value).toBe(2)
		expect(a:renewAsync()).toBeNil()
	end)

	it("prefers public servers, then US regions, among candidates in one election", function()
		local cloud = fakes.newCloud()
		local private = acquire(newCandidate(cloud, "private", "SEA", true))
		fakes.advance(1)
		local far = acquire(newCandidate(cloud, "far", "SYD"))
		fakes.advance(1)
		local near = acquire(newCandidate(cloud, "near", "SEA"))
		fakes.advance(6)

		expect(private.value).toBeNil()
		expect(far.value).toBeNil()
		expect(near.value).toBe(1)
	end)

	it("prefers a server without a restart scheduled, even in a farther region", function()
		local cloud = fakes.newCloud()
		local restarting = newCandidate(cloud, "restarting", "SEA")
		restarting:markRestartScheduled()
		local restartingCall = acquire(restarting)
		fakes.advance(1)
		local far = acquire(newCandidate(cloud, "far", "SYD"))
		fakes.advance(6)

		expect(restartingCall.value).toBeNil()
		expect(far.value).toBe(1)
	end)

	it("doesn't let a server with a restart scheduled take over a running election", function()
		local cloud = fakes.newCloud()
		local far = acquire(newCandidate(cloud, "far", "SYD"))
		fakes.advance(1)
		local restarting = newCandidate(cloud, "restarting", "SEA")
		restarting:markRestartScheduled()
		local restartingCall = acquire(restarting)
		fakes.advance(6)

		expect(restartingCall.value).toBeNil()
		expect(far.value).toBe(1)
	end)

	it("prefers a public server with a restart scheduled over a private one", function()
		local cloud = fakes.newCloud()
		local private = acquire(newCandidate(cloud, "private", "SEA", true))
		fakes.advance(1)
		local restarting = newCandidate(cloud, "restarting", "SYD")
		restarting:markRestartScheduled()
		local restartingCall = acquire(restarting)
		fakes.advance(6)

		expect(private.value).toBeNil()
		expect(restartingCall.value).toBe(1)
	end)
end)
