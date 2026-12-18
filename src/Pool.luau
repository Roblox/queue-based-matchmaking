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

--[[
	The pool keeps a removed ticket's id until the ticket would have expired, so an add or a second removal that
	arrives after its removal is ignored.
--]]

local Types = require(script.Parent.Types)
local Utils = require(script.Parent.Utils)

local Pool = {}
Pool.__index = Pool

export type AddResult = "Added" | "Duplicate" | "Tombstoned" | "Expired"

export type Pool = typeof(setmetatable(
	{} :: {
		ticketById: { [string]: Types.PoolTicket },
		tombstoneUntilMsByTicketId: { [string]: number },
	},
	Pool
))

function Pool.new(): Pool
	return setmetatable({
		ticketById = {},
		tombstoneUntilMsByTicketId = {},
	}, Pool)
end

function Pool.add(self: Pool, poolTicket: Types.PoolTicket, nowMs: number): AddResult
	local ticket = poolTicket.ticket
	if self.tombstoneUntilMsByTicketId[ticket.id] then
		return "Tombstoned"
	end
	if self.ticketById[ticket.id] then
		return "Duplicate"
	end
	if nowMs >= ticket.createdAtMs + ticket.durationSeconds * 1000 then
		return "Expired"
	end
	Utils.deepFreeze(ticket)
	self.ticketById[ticket.id] = poolTicket
	return "Added"
end

-- expiresAtMs is when the ticket expires. After that, add rejects the ticket as Expired, so the tombstone can end.
function Pool.remove(self: Pool, ticketId: string, expiresAtMs: number): Types.PoolTicket?
	local poolTicket = self.ticketById[ticketId]
	self.ticketById[ticketId] = nil
	self.tombstoneUntilMsByTicketId[ticketId] = expiresAtMs
	return poolTicket
end

function Pool.isTombstoned(self: Pool, ticketId: string): boolean
	return self.tombstoneUntilMsByTicketId[ticketId] ~= nil
end

function Pool.getTicket(self: Pool, ticketId: string): Types.PoolTicket?
	return self.ticketById[ticketId]
end

function Pool.getTickets(self: Pool): { [string]: Types.PoolTicket }
	return self.ticketById
end

function Pool.expireTickets(self: Pool, nowMs: number): { Types.PoolTicket }
	local expired = {}
	for ticketId, poolTicket in self.ticketById do
		if nowMs >= poolTicket.ticket.createdAtMs + poolTicket.ticket.durationSeconds * 1000 then
			table.insert(expired, poolTicket)
			self.ticketById[ticketId] = nil
		end
	end
	return expired
end

function Pool.pruneTombstones(self: Pool, nowMs: number)
	for ticketId, untilMs in self.tombstoneUntilMsByTicketId do
		if nowMs >= untilMs then
			self.tombstoneUntilMsByTicketId[ticketId] = nil
		end
	end
end

return Pool
