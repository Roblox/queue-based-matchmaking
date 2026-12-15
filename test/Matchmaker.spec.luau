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
	expect(call.value).toEqual(expect.anything())
	return call.value
end

describe("Matchmaker across servers", function()
	beforeEach(function()
		jest.useFakeTimers()
		jest.setEngineFrameTime(1000 / 60)
	end)

	afterEach(function()
		jest.useRealTimers()
	end)

	it("matches tickets added on different servers", function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		a.register(fakes.pairUp)
		b.register(fakes.pairUp)

		local ticketA, ticketB = addTicket(a), addTicket(b)
		fakes.advance(15)

		expect(#a.found).toBe(1)
		expect(#b.found).toBe(1)
		expect(a.found[1].match.matchId).toBe(b.found[1].match.matchId)
		expect(a.found[1].ticket.id).toBe(ticketA.id)
		expect(b.found[1].ticket.id).toBe(ticketB.id)
		expect(table.isfrozen(a.found[1].match)).toBe(true)
		expect(a.warnings).toEqual({})
		expect(b.warnings).toEqual({})
	end)

	it("recovers a dropped match message from the archive", function()
		local cloud = fakes.newCloud()
		cloud.dropNext("mm_notifs_")
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		a.register(fakes.pairUp)
		b.register(fakes.pairUp)

		addTicket(a)
		addTicket(b)
		fakes.advance(40)

		expect(#a.found).toBe(1)
		expect(#b.found).toBe(1)
	end)

	it("hands leadership over when the leader's server shuts down", function()
		local cloud = fakes.newCloud()
		local a, b, c = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b"), fakes.newServer(cloud, "c")
		a.register(fakes.pairUp)
		b.register(fakes.pairUp)
		c.register(fakes.pairUp)

		-- Only servers holding tickets run for leader, so a leads.
		addTicket(a)
		fakes.advance(10)
		a.shutdown()
		fakes.advance(1)

		addTicket(b)
		addTicket(c)
		fakes.advance(15)

		expect(#a.found).toBe(0)
		expect(#b.found).toBe(1)
		expect(#c.found).toBe(1)
		expect(b.found[1].match.matchId).toBe(c.found[1].match.matchId)
	end)

	it("lets another server lead when the first one to run has a restart scheduled", function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		a.register(fakes.pairUp)
		b.register(fakes.pairUp)
		a.scheduleRestart()

		-- a runs for leader first, then b joins the same election.
		addTicket(a)
		addTicket(b)
		fakes.advance(15)

		expect(a.matchmaker.leader.isLeader).toBe(false)
		expect(b.matchmaker.leader.isLeader).toBe(true)
		expect(#a.found).toBe(1)
		expect(#b.found).toBe(1)
	end)

	it("retries the election after a failed write", function()
		local cloud = fakes.newCloud()
		cloud.failNext("UpdateAsync", 2)
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		a.register(fakes.pairUp)
		b.register(fakes.pairUp)

		addTicket(a)
		addTicket(b)
		fakes.advance(60)

		expect(#a.found).toBe(1)
		expect(#b.found).toBe(1)
	end)

	it("keeps a ticket waiting, and throws, when its removal can't be sent", function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		a.register(fakes.pairUp)
		b.register(fakes.pairUp)
		local ticket = addTicket(a)
		fakes.advance(10)

		cloud.failNext("AddAsync")
		local remove = fakes.spawn(a.matchmaker.removeFromPoolAsync, a.matchmaker, ticket.id)
		fakes.advance(1)
		expect(remove.isDone).toBe(true)
		expect(remove.ok).toBe(false)
		expect(remove.value).toBe("fake AddAsync failure")

		addTicket(b)
		fakes.advance(15)
		expect(#a.found).toBe(1)
		expect(a.found[1].ticket.id).toBe(ticket.id)
	end)

	it("returns true from only one of two overlapping removals", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never)
		local ticket = addTicket(a)
		fakes.advance(10)

		cloud.waitNext("AddAsync", 1)
		local first = fakes.spawn(a.matchmaker.removeFromPoolAsync, a.matchmaker, ticket.id)
		local second = fakes.spawn(a.matchmaker.removeFromPoolAsync, a.matchmaker, ticket.id)
		expect(first.isDone).toBe(false)
		expect(second.value).toBe(true)
		fakes.advance(2)

		expect(first.value).toBe(false)
		expect(#a.failed).toBe(1)
		expect(a.failed[1].reason).toBe("Removed")
	end)

	it("runs onMatchFound and returns false when the ticket matches while its removal is being sent", function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		a.register(fakes.pairUp)
		b.register(fakes.pairUp)
		local ticket = addTicket(a)
		fakes.advance(10)

		cloud.waitNext("AddAsync", 15)
		local remove = fakes.spawn(a.matchmaker.removeFromPoolAsync, a.matchmaker, ticket.id)
		addTicket(b)
		fakes.advance(10)
		expect(remove.isDone).toBe(false)
		expect(#a.found).toBe(1)
		fakes.advance(10)

		expect(remove.ok).toBe(true)
		expect(remove.value).toBe(false)
		expect(a.found[1].ticket.id).toBe(ticket.id)
	end)

	it("fails an unmatched ticket with Expired", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never, { ticketDurationSeconds = 5 })

		local ticket = addTicket(a)
		fakes.advance(10)

		expect(#a.failed).toBe(1)
		expect(a.failed[1].ticket.id).toBe(ticket.id)
		expect(a.failed[1].reason).toBe("Expired")
	end)

	it("logs the stats to analytics on the leader's heartbeats only", function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		local player = { Name = "player" }
		a.players = { player }
		b.players = { { Name = "other" } }
		a.register(never)
		b.register(never)

		-- Only servers holding tickets run for leader, so a leads.
		addTicket(a)
		fakes.advance(50)

		local valueByEventName = {}
		for _, event in a.analyticsEvents do
			expect(event.player).toBe(player)
			expect(event.fields).toEqual({ CustomField01 = "Pool - pool_Default" })
			valueByEventName[event.name] = event.value
		end
		expect(valueByEventName.MatchmakingLobbyCount).toBe(1)
		expect(valueByEventName.MatchmakingTicketCount).toBe(1)
		expect(b.analyticsEvents).toEqual({})
		expect(a.warnings).toEqual({})
	end)

	it("skips analytics when the leader's server has no players", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never)

		addTicket(a)
		fakes.advance(15)

		expect(a.analyticsEvents).toEqual({})
		expect(a.warnings).toEqual({})
	end)

	it("keeps the last leader's stats until a new leader's pool has filled", function()
		local cloud = fakes.newCloud()
		local a, b, c = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b"), fakes.newServer(cloud, "c")
		a.register(never)
		b.register(never)
		c.register(never)

		addTicket(a)
		fakes.advance(10)
		addTicket(b)
		addTicket(c)
		fakes.advance(30)
		expect(c.matchmaker:getStats().ticketCount).toBe(3)
		expect(c.matchmaker:getStats().lobbyCount).toBe(3)

		a.shutdown()
		local lowestTicketCount = math.huge
		for _ = 1, 100 do
			fakes.advance(0.1)
			lowestTicketCount =
				math.min(lowestTicketCount, b.matchmaker:getStats().ticketCount, c.matchmaker:getStats().ticketCount)
		end
		expect(b.matchmaker.leader.isLeader or c.matchmaker.leader.isLeader).toBe(true)
		expect(lowestTicketCount).toBe(3)

		fakes.advance(45)
		for _, server in { b, c } do
			expect(server.matchmaker:getStats().ticketCount).toBe(2)
			expect(server.matchmaker:getStats().lobbyCount).toBe(2)
		end
	end)

	it("reports the average wait of tickets matched in the last minute", function()
		local a = fakes.newServer(fakes.newCloud(), "a")
		a.register(fakes.pairUp)

		addTicket(a)
		addTicket(a)
		local averageMatchWaitSeconds = nil
		for _ = 1, 60 do
			fakes.advance(1)
			local stats = a.matchmaker:getStats()
			averageMatchWaitSeconds = averageMatchWaitSeconds or (stats and stats.averageMatchWaitSeconds)
		end

		expect(#a.found).toBe(2)
		expect(averageMatchWaitSeconds).toBeGreaterThan(4)
		expect(averageMatchWaitSeconds).toBeLessThan(12)

		fakes.advance(80)
		expect(a.matchmaker:getStats().averageMatchWaitSeconds).toBeNil()
	end)
end)
