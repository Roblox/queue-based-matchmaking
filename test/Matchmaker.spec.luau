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

local function addTicket(server, playerData: { [number]: { [string]: any } }?)
	local call = fakes.spawn(server.matchmaker.addToPoolAsync, server.matchmaker, playerData or {}, {})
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
		expect(a.found[1].matchId).toBe(b.found[1].matchId)
		expect(a.found[1].ticket.id).toBe(ticketA.id)
		expect(b.found[1].ticket.id).toBe(ticketB.id)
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
		expect(a.found[1].matchId).toBe(b.found[1].matchId)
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

	it("gives the match function each player's data by numeric user id", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		local playerData
		a.register(function(live)
			for _, ticket in live do
				playerData = ticket.playerData
			end
			return {}
		end)
		local add = fakes.spawn(a.matchmaker.addToPoolAsync, a.matchmaker, { [123] = { skill = 5 } }, {})
		fakes.advance(10)

		expect(add.ok).toBe(true)
		expect(playerData).toEqual({ [123] = { skill = 5 } })
	end)

	it("removes the tickets a leaving player is on, and keeps the rest", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never)
		local party = addTicket(a, { [1] = {}, [2] = {} })
		addTicket(a, { [3] = {} })
		addTicket(a)
		fakes.advance(10)

		a.removePlayer(2)
		expect(a.failed).toEqual({})
		fakes.advance(5)

		expect(#a.failed).toBe(1)
		expect(a.failed[1].ticket.id).toBe(party.id)
		expect(a.failed[1].reason).toBe("PlayerLeft")
		expect(a.warnings).toEqual({})
	end)

	it("throws when a player on the ticket leaves while it is being added", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never)

		-- The add is still waiting to subscribe when the player leaves.
		cloud.waitNext("SubscribeAsync", 0.5)
		local add = fakes.spawn(a.matchmaker.addToPoolAsync, a.matchmaker, { [1] = {}, [2] = {} }, {})
		expect(add.isDone).toBe(false)
		a.removePlayer(2)
		fakes.advance(1)

		expect(add.ok).toBe(false)
		expect(add.value).toBe("a player on the ticket left while it was being added")
		expect(a.matchmaker.lobby:hasTickets()).toBe(false)
		a.addPlayer(2)
		addTicket(a, { [2] = {} })
	end)

	it("throws when a player on the ticket isn't on the server, whatever playerLeaveBehavior is", function()
		for _, playerLeaveBehavior in { "RemoveTicket", "None" } do
			local cloud = fakes.newCloud()
			local a = fakes.newServer(cloud, "a")
			a.register(never, { playerLeaveBehavior = playerLeaveBehavior })
			a.removePlayer(2)

			local add = fakes.spawn(a.matchmaker.addToPoolAsync, a.matchmaker, { [1] = {}, [2] = {} }, {})
			fakes.advance(1)

			expect(add.ok).toBe(false)
			expect(add.value).toBe("player 2 is not on this server")
			expect(a.matchmaker.lobby:hasTickets()).toBe(false)
		end
	end)

	it("only fails the add that the leaving player is on", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never)

		cloud.waitNext("SubscribeAsync", 0.5)
		local withLeaver = fakes.spawn(a.matchmaker.addToPoolAsync, a.matchmaker, { [1] = {} }, {})
		local withoutLeaver = fakes.spawn(a.matchmaker.addToPoolAsync, a.matchmaker, { [2] = {} }, {})
		a.removePlayer(1)
		fakes.advance(1)

		expect(withLeaver.ok).toBe(false)
		expect(withoutLeaver.ok).toBe(true)
	end)

	it("ignores a player leaving while an add with invalid playerData is waiting", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never)

		cloud.waitNext("SubscribeAsync", 0.5)
		local add = fakes.spawn(a.matchmaker.addToPoolAsync, a.matchmaker, 5 :: any, {})
		expect(add.isDone).toBe(false)
		a.removePlayer(1)
		fakes.advance(1)

		expect(add.ok).toBe(false)
		expect(add.value).toBe("playerData must be a table of tables keyed by UserId")
	end)

	it("fails a leaving player's ticket that was never sent, once the player is gone from the server", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		local sawTicket = false
		local wasLeaverOnServer = nil
		a.register(function(live)
			sawTicket = sawTicket or #live > 0
			return {}
		end, {
			onTicketFailed = function(ticket, reason)
				wasLeaverOnServer = a.leftUserIds[1] ~= true
				table.insert(a.failed, { ticket = ticket, reason = reason })
			end,
		})
		-- No leader has been elected yet, so the ticket is still waiting to be sent.
		local ticket = addTicket(a, { [1] = {} })

		a.removePlayer(1)
		fakes.advance(0.1)
		expect(wasLeaverOnServer).toBe(false)
		expect(#a.failed).toBe(1)
		expect(a.failed[1].ticket.id).toBe(ticket.id)
		expect(a.failed[1].reason).toBe("PlayerLeft")

		fakes.advance(15)
		expect(sawTicket).toBe(false)
		expect(#a.failed).toBe(1)
	end)

	it("removes a leaving player's ticket that is still being sent", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never)
		addTicket(a)
		fakes.advance(10)

		-- The removal is sent while the add is slow, so it reaches the leader first.
		cloud.waitNext("AddAsync", 3)
		local add = fakes.spawn(a.matchmaker.addToPoolAsync, a.matchmaker, { [1] = {} }, {})
		expect(add.isDone).toBe(false)
		a.removePlayer(1)
		fakes.advance(10)

		expect(add.ok).toBe(true)
		expect(#a.failed).toBe(1)
		expect(a.failed[1].ticket.id).toBe(add.value.id)
		expect(a.failed[1].reason).toBe("PlayerLeft")
	end)

	it("removes a leaving player's ticket when the cancellation that was pending fails", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never)
		local ticket = addTicket(a, { [1] = {} })
		fakes.advance(10)

		-- The cancellation is slow. The player leaves meanwhile, and then the cancellation fails.
		cloud.waitNext("AddAsync", 1)
		local remove = fakes.spawn(a.matchmaker.removeFromPoolAsync, a.matchmaker, ticket.id)
		a.removePlayer(1)
		fakes.advance(0.1)
		cloud.failNext("AddAsync")
		fakes.advance(10)

		expect(remove.ok).toBe(false)
		expect(#a.failed).toBe(1)
		expect(a.failed[1].ticket.id).toBe(ticket.id)
	end)

	it("keeps a leaving player's ticket, and warns, when its removal can't be sent", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never)
		addTicket(a, { [1] = {} })
		fakes.advance(10)

		cloud.failNext("AddAsync")
		a.removePlayer(1)
		fakes.advance(5)

		expect(a.failed).toEqual({})
		expect(a.matchmaker.lobby:hasTickets()).toBe(true)
		expect(table.concat(a.warnings, "\n")).toContain("failed to send removal")
	end)

	it('keeps a leaving player\'s ticket while playerLeaveBehavior is "None"', function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never, { playerLeaveBehavior = "None" })
		local ticket = addTicket(a, { [1] = {} })
		fakes.advance(10)

		a.removePlayer(1)
		fakes.advance(5)
		expect(a.failed).toEqual({})

		a.options.playerLeaveBehavior = "RemoveTicket"
		a.removePlayer(1)
		fakes.advance(5)
		expect(#a.failed).toBe(1)
		expect(a.failed[1].ticket.id).toBe(ticket.id)
	end)

	it("removes tickets with players when the pool is unregistered, and keeps the rest", function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		local liveIds = {}
		a.register(function(live)
			liveIds = {}
			for _, ticket in live do
				liveIds[ticket.id] = true
			end
			return {}
		end)
		b.register(never)
		local leaderTicket = addTicket(a)
		fakes.advance(10)
		local withPlayer, withoutPlayers = addTicket(b, { [1] = {} }), addTicket(b)
		fakes.advance(5)
		expect(liveIds[withPlayer.id]).toBe(true)

		local unregister = fakes.spawn(b.matchmaker.unregisterAsync, b.matchmaker)
		fakes.advance(5)

		expect(unregister.isDone).toBe(true)
		expect(liveIds).toEqual({ [leaderTicket.id] = true, [withoutPlayers.id] = true })
		expect(b.failed).toEqual({})
		expect(b.warnings).toEqual({})
	end)

	it('keeps tickets with players when the pool is unregistered while playerLeaveBehavior is "None"', function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		local liveIds = {}
		a.register(function(live)
			liveIds = {}
			for _, ticket in live do
				liveIds[ticket.id] = true
			end
			return {}
		end)
		b.register(never, { playerLeaveBehavior = "None" })
		addTicket(a)
		fakes.advance(10)
		local withPlayer = addTicket(b, { [1] = {} })
		fakes.advance(5)

		fakes.spawn(b.matchmaker.unregisterAsync, b.matchmaker)
		fakes.advance(5)

		expect(liveIds[withPlayer.id]).toBe(true)
	end)

	it("retries sending its removals when the pool is unregistered", function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		local liveIds = {}
		a.register(function(live)
			liveIds = {}
			for _, ticket in live do
				liveIds[ticket.id] = true
			end
			return {}
		end)
		b.register(never)
		addTicket(a)
		fakes.advance(10)
		local withPlayer = addTicket(b, { [1] = {} })
		fakes.advance(5)
		expect(liveIds[withPlayer.id]).toBe(true)

		cloud.failNext("AddAsync")
		local unregister = fakes.spawn(b.matchmaker.unregisterAsync, b.matchmaker)
		fakes.advance(5)

		expect(unregister.isDone).toBe(true)
		expect(liveIds[withPlayer.id]).toBeNil()
		expect(b.warnings).toEqual({})
	end)

	it("doesn't run onTicketFailed for a ticket removed after the pool is unregistered", function()
		local cloud = fakes.newCloud()
		local a = fakes.newServer(cloud, "a")
		a.register(never)
		-- No leader has been elected yet, so removing the ticket fails it right away.
		local ticket = addTicket(a)

		local unregister = fakes.spawn(a.matchmaker.unregisterAsync, a.matchmaker)
		fakes.advance(5)
		expect(unregister.isDone).toBe(true)
		a.matchmaker:removeFromPoolAsync(ticket.id)

		expect(a.failed).toEqual({})
		expect(a.matchmaker.lobby:hasTickets()).toBe(false)
	end)

	it("throws from an add whose ticket the pool removed by unregistering", function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		a.register(never)
		b.register(never)
		addTicket(a)
		fakes.advance(10)
		addTicket(b)
		fakes.advance(5)

		cloud.waitNext("AddAsync", 3)
		local add = fakes.spawn(b.matchmaker.addToPoolAsync, b.matchmaker, { [1] = {} }, {})
		expect(add.isDone).toBe(false)
		fakes.spawn(b.matchmaker.unregisterAsync, b.matchmaker)
		fakes.advance(10)

		expect(add.ok).toBe(false)
		expect(add.value).toBe("the pool was unregistered while the ticket was being added")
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
		expect(b.failed[1].reason).toBe("Cancelled")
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
		expect(a.failed[1].reason).toBe("Cancelled")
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
		expect(b.failed[1].reason).toBe("Cancelled")
	end)

	it("asks a new leader to remove a leaving player's ticket the previous leader never removed", function()
		local cloud = fakes.newCloud()
		local a, b = fakes.newServer(cloud, "a"), fakes.newServer(cloud, "b")
		a.register(never)
		b.register(never)
		addTicket(a)
		fakes.advance(10)
		local ticket = addTicket(b, { [1] = {} })
		fakes.advance(5)

		-- The leader stops ticking before it reads the removal.
		a.shutdown()
		b.removePlayer(1)
		expect(b.failed).toEqual({})
		fakes.advance(30)

		expect(b.matchmaker.leader.isLeader).toBe(true)
		expect(#b.failed).toBe(1)
		expect(b.failed[1].ticket.id).toBe(ticket.id)
		expect(b.failed[1].reason).toBe("PlayerLeft")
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
		expect(a.failed[1].reason).toBe("Cancelled")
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
