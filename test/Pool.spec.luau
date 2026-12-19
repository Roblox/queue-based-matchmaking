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
local Pool = require(ReplicatedStorage.QueueBasedMatchmaking.Pool)

local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it

local function poolTicket(id: string)
	return { ticket = { id = id, createdAtMs = 0, durationSeconds = 10, data = {}, playerData = {} }, lobbyId = "a" }
end

describe("Pool", function()
	it("adds a ticket once and freezes it", function()
		local pool = Pool.new()
		local entry = poolTicket("t")
		expect(pool:add(entry, 0)).toBe("Added")
		expect(pool:add(poolTicket("t"), 0)).toBe("Duplicate")
		expect(table.isfrozen(entry.ticket.data)).toBe(true)
	end)

	it("rejects an expired ticket", function()
		expect(Pool.new():add(poolTicket("t"), 10000)).toBe("Expired")
	end)

	it("ignores an add after the ticket's removal until the ticket expires", function()
		local pool = Pool.new()
		pool:add(poolTicket("t"), 0)
		expect(pool:remove("t", 10000)).toEqual(expect.anything())
		expect(pool:add(poolTicket("t"), 0)).toBe("Tombstoned")
		pool:pruneTombstones(10000)
		expect(pool:add(poolTicket("t"), 0)).toBe("Added")
	end)

	it("tombstones a removal that arrives before its add until the expiry it's given", function()
		local pool = Pool.new()
		expect(pool:remove("t", 60000)).toBeNil()
		expect(pool:add(poolTicket("t"), 0)).toBe("Tombstoned")
		pool:pruneTombstones(59999)
		expect(pool:add(poolTicket("t"), 0)).toBe("Tombstoned")
		pool:pruneTombstones(60000)
		expect(pool:add(poolTicket("t"), 0)).toBe("Added")
	end)

	it("reports a removed ticket as tombstoned until its tombstone ends", function()
		local pool = Pool.new()
		expect(pool:isTombstoned("t")).toBe(false)
		pool:remove("t", 10000)
		expect(pool:isTombstoned("t")).toBe(true)
		pool:pruneTombstones(10000)
		expect(pool:isTombstoned("t")).toBe(false)
	end)

	it("expires tickets past their duration", function()
		local pool = Pool.new()
		pool:add(poolTicket("t"), 0)
		expect(#pool:expireTickets(9999)).toBe(0)
		expect(#pool:expireTickets(10000)).toBe(1)
		expect(pool:getTicket("t")).toBeNil()
	end)
end)
