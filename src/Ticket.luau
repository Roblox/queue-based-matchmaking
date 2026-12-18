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
	Developers see a ticket's playerData keyed by UserId. JSON and MemoryStore only keep string keys in a
	dictionary, so a ticket is sent with playerData keyed by tostring(UserId), and translated back when it is read.
--]]

local Types = require(script.Parent.Types)
local Utils = require(script.Parent.Utils)

local MAX_TICKET_AND_PLAYER_DATA_BYTES = 31 * 1024

local Ticket = {}

-- Errors for anything that isn't a table of tables keyed by Player.
local function keyPlayerDataByUserIdString(
	playerDataByPlayer: { [Player]: { [string]: any } }
): { [string]: { [string]: any } }
	local playerDataByUserIdString = {}
	for player, data in playerDataByPlayer do
		assert(type(player.UserId) == "number" and type(data) == "table", "not a Player's data")
		playerDataByUserIdString[tostring(player.UserId)] = data
	end
	return playerDataByUserIdString
end

-- Errors without a position, so the caller can rethrow at its caller.
function Ticket.new(
	id: string,
	createdAtMs: number,
	durationSeconds: number,
	ticketData: { [string]: any },
	playerData: { [Player]: { [string]: any } },
	httpService: HttpService
): Types.Ticket
	local isKeyedByPlayer, playerDataByUserIdString = pcall(keyPlayerDataByUserIdString, playerData)
	if type(ticketData) ~= "table" then
		error("ticketData must be a table", 0)
	elseif not isKeyedByPlayer then
		error("playerData must be a table of tables keyed by Player", 0)
	end
	local jsonEncodable = { data = ticketData, playerData = playerDataByUserIdString }
	local ok, json = pcall(httpService.JSONEncode, httpService, jsonEncodable)
	if not ok then
		error(`ticketData and playerData must be JSON-serializable: {json}`, 0)
	elseif #json > MAX_TICKET_AND_PLAYER_DATA_BYTES then
		error(
			`ticketData and playerData must be at most {MAX_TICKET_AND_PLAYER_DATA_BYTES} bytes as JSON, got {#json}`,
			0
		)
	end
	-- Decoding gives the ticket a copy in the same form other servers will see.
	local copy = httpService:JSONDecode(json)
	return Utils.deepFreeze(Ticket.fromJsonEncodableTicket({
		i = id,
		c = createdAtMs,
		s = durationSeconds,
		d = copy.data,
		p = copy.playerData,
	}))
end

function Ticket.toJsonEncodableTicket(ticket: Types.Ticket): Types.JsonEncodableTicket
	local playerDataByUserIdString = {}
	for userId, data in ticket.playerData do
		playerDataByUserIdString[tostring(userId)] = data
	end
	return {
		i = ticket.id,
		c = ticket.createdAtMs,
		s = ticket.durationSeconds,
		d = ticket.data,
		p = playerDataByUserIdString,
	}
end

function Ticket.fromJsonEncodableTicket(jsonEncodableTicket: Types.JsonEncodableTicket): Types.Ticket
	local playerData = {}
	for userIdString, data in jsonEncodableTicket.p do
		playerData[tonumber(userIdString) :: number] = data
	end
	return {
		id = jsonEncodableTicket.i,
		createdAtMs = jsonEncodableTicket.c,
		durationSeconds = jsonEncodableTicket.s,
		data = jsonEncodableTicket.d,
		playerData = playerData,
	}
end

return Ticket
