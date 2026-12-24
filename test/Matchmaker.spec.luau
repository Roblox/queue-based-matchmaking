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
local NotificationUtils = require(ReplicatedStorage.QueueBasedMatchmaking.NotificationUtils)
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

-- Pairs the tickets added on servers a and b, and leaves every other ticket waiting.
local function pairAAndB(live)
	local ticketByServer = {}
	for _, ticket in live do
		ticketByServer[ticket.data.server] = ticket
	end
	if ticketByServer.a and ticketByServer.b then
		return { { tickets = { ticketByServer.a, ticketByServer.b }, matchData = {} } }
	end
	return {}
end

-- a's ticket has 4 of its 60 seconds left when b's ticket joins, the leader matches the two, and the message that
-- tells a about the match is lost. c holds a ticket that never matches, so it leads and keeps ticking.
local function matchTicketAsItExpiresAndDropTheMessage()
	local cloud = fakes.newCloud()
	local a, b, c = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b"), fakes.newServer(cloud, "c")
	a.register(pairAAndB, { ticketDurationSeconds = 60 })
	b.register(pairAAndB)
	c.register(pairAAndB)
	fakes.spawn(c.matchmaker.addToPoolAsync, c.matchmaker, { server = "c" })
	fakes.advance(20)
	local add = fakes.spawn(a.matchmaker.addToPoolAsync, a.matchmaker, { server = "a" })
	fakes.advance(56)
	cloud.dropNext(NotificationUtils.getTopic("pool_Default", NotificationUtils.getShard("a")))
	fakes.spawn(b.matchmaker.addToPoolAsync, b.matchmaker, { server = "b" })
	return a, b, add.value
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

	it("hands leadership over when the leader's server shuts down, and keeps its tickets", function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		a.register(fakes.pairUp)
		b.register(fakes.pairUp)

		-- Only servers holding tickets run for leader, so a leads.
		addTicket(a)
		fakes.advance(10)
		a.shutdown()
		fakes.advance(1)

		addTicket(b)
		fakes.advance(20)

		expect(a.matchmaker.leader.isLeader).toBe(false)
		expect(b.matchmaker.leader.isLeader).toBe(true)
		expect(#a.found).toBe(1)
		expect(#b.found).toBe(1)
		expect(a.found[1].match.matchId).toBe(b.found[1].match.matchId)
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

	it("fails a removed ticket only once the leader confirms the removal", function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		a.register(never)
		b.register(never)
		addTicket(a)
		fakes.advance(10)
		local ticket = addTicket(b)
		fakes.advance(5)

		local remove = fakes.spawn(b.matchmaker.removeFromPoolAsync, b.matchmaker, ticket.id)
		expect(remove.ok).toBe(true)
		expect(b.failed).toEqual({})
		fakes.advance(5)

		expect(#b.failed).toBe(1)
		expect(b.failed[1].ticket.id).toBe(ticket.id)
		expect(b.failed[1].reason).toBe("Removed")
		expect(a.failed).toEqual({})
		expect(a.warnings).toEqual({})
		expect(b.warnings).toEqual({})
	end)

	it("cancels a ticket on the next tick when the tick that cancelled it couldn't be stored", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never)
		local ticket = addTicket(a)
		fakes.advance(10)

		-- The next write is the partition that lists the ticket as cancelled.
		cloud.failNext("SetAsync")
		local remove = fakes.spawn(a.matchmaker.removeFromPoolAsync, a.matchmaker, ticket.id)
		fakes.advance(6)

		expect(remove.ok).toBe(true)
		expect(#a.warnings).toBe(1)
		expect((string.find(a.warnings[1], "failed to write partition", 1, true))).never.toBeNil()
		expect(#a.failed).toBe(1)
		expect(a.failed[1].ticket.id).toBe(ticket.id)
		expect(a.failed[1].reason).toBe("Removed")
	end)

	it("asks a new leader to cancel a ticket the previous leader never cancelled", function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		a.register(never)
		b.register(never)
		addTicket(a)
		fakes.advance(10)
		local ticket = addTicket(b)
		fakes.advance(5)

		-- The leader stops ticking before it reads the removal.
		a.shutdown()
		local remove = fakes.spawn(b.matchmaker.removeFromPoolAsync, b.matchmaker, ticket.id)
		expect(remove.ok).toBe(true)
		expect(b.failed).toEqual({})
		fakes.advance(30)

		expect(b.matchmaker.leader.isLeader).toBe(true)
		expect(#b.failed).toBe(1)
		expect(b.failed[1].ticket.id).toBe(ticket.id)
		expect(b.failed[1].reason).toBe("Removed")
	end)

	it("fails a ticket once when it is removed twice", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never)
		local ticket = addTicket(a)
		fakes.advance(10)

		cloud.waitNext("AddAsync", 1)
		local first = fakes.spawn(a.matchmaker.removeFromPoolAsync, a.matchmaker, ticket.id)
		local second = fakes.spawn(a.matchmaker.removeFromPoolAsync, a.matchmaker, ticket.id)
		expect(first.isDone).toBe(false)
		expect(second.ok).toBe(true)
		fakes.advance(5)

		expect(first.isDone).toBe(true)
		expect(first.ok).toBe(true)
		expect(#a.failed).toBe(1)
		expect(a.failed[1].reason).toBe("Removed")
	end)

	it("runs onMatchFound when the ticket matches while its removal is being sent", function()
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

	it("holds an expired ticket that was sent for a late match, then fails it with Expired", function()
		local a = fakes.newServer(fakes.newCloud(), "a")
		a.register(never)
		-- The first ticket starts an era, so the next one is sent to the leader.
		addTicket(a)
		fakes.advance(15)
		a.options.ticketDurationSeconds = 5

		local ticket = addTicket(a)
		-- addTicket used 1 of the ticket's 5 seconds. The hold lasts one 2 second tick, one 10 second heartbeat and
		-- 5 seconds more, and the expiration loop looks every half second.
		fakes.advance(4 + 16.5)
		expect(a.failed).toEqual({})
		fakes.advance(1.5)

		expect(#a.failed).toBe(1)
		expect(a.failed[1].ticket.id).toBe(ticket.id)
		expect(a.failed[1].reason).toBe("Expired")
	end)

	it("runs onMatchFound for a ticket matched just before it expired, when the match message was dropped", function()
		local a, b = matchTicketAsItExpiresAndDropTheMessage()
		fakes.advance(60)

		expect(#b.found).toBe(1)
		expect(#b.found[1].match.ticketIds).toBe(2)
		expect(a.failed).toEqual({})
		expect(#a.found).toBe(1)
		expect(a.found[1].match.matchId).toBe(b.found[1].match.matchId)
	end)

	it("throws for a removal after the ticket expired, and still runs onMatchFound for a match made before", function()
		local a, b, ticket = matchTicketAsItExpiresAndDropTheMessage()
		-- 2 seconds after a's ticket expired. The match is made, and a has not heard of it yet.
		fakes.advance(6)
		expect(#b.found).toBe(1)
		expect(a.found).toEqual({})
		expect(a.failed).toEqual({})

		local remove = fakes.spawn(a.matchmaker.removeFromPoolAsync, a.matchmaker, ticket.id)
		expect(remove.isDone).toBe(true)
		expect(remove.ok).toBe(false)
		expect((string.find(remove.value, "isn't waiting on this server", 1, true))).never.toBeNil()
		fakes.advance(54)

		expect(a.failed).toEqual({})
		expect(#a.found).toBe(1)
		expect(a.found[1].ticket.id).toBe(ticket.id)
		expect(a.found[1].match.matchId).toBe(b.found[1].match.matchId)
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
		fakes.advance(25)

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
end)
