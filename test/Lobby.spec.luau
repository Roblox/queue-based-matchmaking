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

local EncodingService = game:GetService("EncodingService")
local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Ingest = require(ReplicatedStorage.QueueBasedMatchmaking.Ingest)
local JestGlobals = require(ReplicatedStorage.DevPackages.JestGlobals)
local Lobby = require(ReplicatedStorage.QueueBasedMatchmaking.Lobby)
local MatchLookup = require(ReplicatedStorage.QueueBasedMatchmaking.MatchLookup)
local fakes = require(script.Parent.fakes)

local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it

local function newLogger(warnings)
	return {
		Info = function() end,
		Warn = function(_, message)
			table.insert(warnings, message)
		end,
	}
end

-- A lobby on server "b".
local function newLobby(cloud, warnings)
	local logger = newLogger(warnings)
	local store = cloud.MemoryStoreService
	return Lobby.new(
		{ ticketDurationSeconds = 300 } :: any,
		Ingest.new("pool", store, fakes.DateTime, logger),
		MatchLookup.new(store),
		{ onTicketsUpdated = function() end },
		"b",
		HttpService,
		EncodingService,
		fakes.DateTime,
		logger
	)
end

-- Drains era 1 the way its leader would, and returns each ticket id it received with the lobby its matches go to.
local function receivedByLeader(cloud)
	local ingest = Ingest.new("pool", cloud.MemoryStoreService, fakes.DateTime, newLogger({}))
	local originByTicketId = {}
	for _, event in ingest:drainAsync(1, 0) do
		if event.t == "TicketAdd" then
			originByTicketId[event.a.i] = event.o
		elseif event.t == "TicketAddBatch" then
			for _, ticket in event.a do
				originByTicketId[ticket.i] = event.o
			end
		end
	end
	return originByTicketId
end

-- The ticket ids of the removals era's leader would drain.
local function removalsInEra(cloud, era: number): { string }
	local ingest = Ingest.new("pool", cloud.MemoryStoreService, fakes.DateTime, newLogger({}))
	local ticketIds = {}
	for _, event in ingest:drainAsync(era, fakes.DateTime.now().UnixTimestampMillis) do
		if event.t == "TicketRemoval" then
			table.insert(ticketIds, event.r)
		elseif event.t == "TicketRemovalBatch" then
			table.move(event.r, 1, #event.r, #ticketIds + 1, ticketIds)
		end
	end
	return ticketIds
end

describe("Lobby", function()
	it("requeues every ticket it holds for a new leader, addressed to this lobby", function()
		local cloud, warnings = fakes.newCloud(), {}
		local lobby = newLobby(cloud, warnings)
		local first, second = lobby:addToPoolAsync({}, {}), lobby:addToPoolAsync({}, {})

		lobby:observeIngestShardCount(1)
		lobby:observeEra(1)

		expect(receivedByLeader(cloud)).toEqual({ [first.id] = "b", [second.id] = "b" })
		expect(warnings).toEqual({})
	end)

	it("requeues tickets with large data", function()
		local cloud, warnings = fakes.newCloud(), {}
		local lobby = newLobby(cloud, warnings)
		local expected = {}
		for _ = 1, 6 do
			expected[lobby:addToPoolAsync({ padding = string.rep("x", 10 * 1024) }, {}).id] = "b"
		end

		lobby:observeIngestShardCount(1)
		lobby:observeEra(1)

		expect(receivedByLeader(cloud)).toEqual(expected)
		expect(warnings).toEqual({})
	end)

	it("stores each player's data by user id, and rejects anything that isn't data keyed by Player", function()
		local lobby = newLobby(fakes.newCloud(), {})
		local alice: any, bob: any = { UserId = 1 }, { UserId = 2345678901 }

		local ticket = lobby:addToPoolAsync({}, { [alice] = { skill = 5 }, [bob] = { skill = 7 } })
		expect(ticket.playerData).toEqual({ [1] = { skill = 5 }, [2345678901] = { skill = 7 } })
		expect(lobby:addToPoolAsync({}, {}).playerData).toEqual({})

		local notPlayerData: { any } = { false, { 1 }, { [alice] = 1 }, { notAPlayer = {} } }
		for _, playerData in notPlayerData do
			expect(function()
				lobby:addToPoolAsync({}, playerData)
			end).toThrow("playerData must be a table of tables keyed by Player")
		end
		expect(function()
			lobby:addToPoolAsync(
				{ padding = string.rep("x", 20 * 1024) },
				{ [alice] = { padding = string.rep("x", 12 * 1024) } }
			)
		end).toThrow("ticketData and playerData must be at most")
	end)

	it("rejects ticket data that is not a small JSON table", function()
		local lobby = newLobby(fakes.newCloud(), {})

		local notTables: { any } = { false, "text", 1 }
		for _, data in notTables do
			expect(function()
				lobby:addToPoolAsync(data, {})
			end).toThrow("ticketData must be a table")
		end
		expect(function()
			lobby:addToPoolAsync(nil :: any, {})
		end).toThrow("ticketData must be a table")
		local cyclic: { [string]: any } = {}
		cyclic.self = cyclic
		expect(function()
			lobby:addToPoolAsync(cyclic, {})
		end).toThrow("ticketData and playerData must be JSON-serializable")
		expect(function()
			lobby:addToPoolAsync({ padding = string.rep("x", 32 * 1024) }, {})
		end).toThrow("ticketData and playerData must be at most")
		expect(lobby:hasTickets()).toBe(false)
	end)

	it("removes a ticket once, and throws for a ticket it doesn't hold", function()
		local lobby = newLobby(fakes.newCloud(), {})
		local ticket = lobby:addToPoolAsync({}, {})

		lobby:removeFromPoolAsync(ticket.id)
		expect(lobby:hasTickets()).toBe(false)
		expect(function()
			lobby:removeFromPoolAsync(ticket.id)
		end).toThrow("isn't waiting on this server")
		expect(function()
			lobby:removeFromPoolAsync("never-added")
		end).toThrow("isn't waiting on this server")
	end)

	it("sends nothing for a ticket removed before the first era", function()
		local cloud = fakes.newCloud()
		local lobby = newLobby(cloud, {})
		local ticket = lobby:addToPoolAsync({}, {})

		lobby:removeFromPoolAsync(ticket.id)
		lobby:observeIngestShardCount(1)
		lobby:observeEra(1)

		expect(receivedByLeader(cloud)).toEqual({})
		expect(removalsInEra(cloud, 1)).toEqual({})
	end)

	it("sends the removal of a ticket the leader has", function()
		local cloud = fakes.newCloud()
		local lobby = newLobby(cloud, {})
		lobby:observeIngestShardCount(1)
		lobby:observeEra(1)
		local ticket = lobby:addToPoolAsync({}, {})

		lobby:removeFromPoolAsync(ticket.id)

		expect(removalsInEra(cloud, 1)).toEqual({ ticket.id })
	end)

	it("requeues a ticket it asked to cancel as a cancellation, and retries it like a ticket", function()
		local cloud, warnings = fakes.newCloud(), {}
		local lobby = newLobby(cloud, warnings)
		lobby:observeIngestShardCount(1)
		lobby:observeEra(1)
		local cancelling, waiting = lobby:addToPoolAsync({}, {}), lobby:addToPoolAsync({}, {})
		lobby:removeFromPoolAsync(cancelling.id)

		-- Both of the requeue's requests fail, so the next message from the leader starts it again.
		cloud.failNext("AddAsync", 2)
		lobby:observeEra(2)
		expect(#warnings).toBe(2)
		lobby:observeEra(2)

		local addedIds, cancelledIds = {}, {}
		local ingest = Ingest.new("pool", cloud.MemoryStoreService, fakes.DateTime, newLogger({}))
		for _, event in ingest:drainAsync(2, fakes.DateTime.now().UnixTimestampMillis) do
			if event.t == "TicketAddBatch" then
				for _, ticket in event.a do
					table.insert(addedIds, ticket.i)
				end
			elseif event.t == "TicketRemovalBatch" then
				table.move(event.r, 1, #event.r, #cancelledIds + 1, cancelledIds)
			end
		end
		expect(addedIds).toEqual({ waiting.id })
		expect(cancelledIds).toEqual({ cancelling.id })
	end)

	it("resends a removal to an era that started while it was sending", function()
		local cloud = fakes.newCloud()
		local lobby = newLobby(cloud, {})
		lobby:observeIngestShardCount(1)
		lobby:observeEra(1)
		local ticket = lobby:addToPoolAsync({}, {})
		local ingest = lobby.ingest :: any
		local addAsync = ingest.addAsync
		ingest.addAsync = function(self, era, event, expirationSeconds, shardCount)
			if event.t == "TicketRemoval" and era == 1 then
				-- Era 2's requeue carries the ticket over.
				lobby:observeEra(2)
			end
			addAsync(self, era, event, expirationSeconds, shardCount)
		end

		lobby:removeFromPoolAsync(ticket.id)

		expect(removalsInEra(cloud, 1)).toEqual({ ticket.id })
		expect(removalsInEra(cloud, 2)).toEqual({ ticket.id })
	end)
end)
