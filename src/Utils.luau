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

local Types = require(script.Parent.Types)

local Utils = {}

-- Not cryptographic. Gives the same result on every server, so servers agree on shards.
function Utils.hash32(value: string): number
	local hash = 5381
	for i = 1, #value do
		hash = (hash * 33 + string.byte(value, i) * i) % 4294967296
	end
	return bit32.bxor(hash, bit32.rshift(hash, 16))
end

function Utils.hash(value: string, modulus: number): number
	return Utils.hash32(value) % modulus
end

function Utils.getJsonBytes(value: any, httpService: HttpService): number
	return #httpService:JSONEncode(value)
end

function Utils.deepFreeze<T>(value: T): T
	if type(value) == "table" and not table.isfrozen(value) then
		for _, child in value :: any do
			Utils.deepFreeze(child)
		end
		table.freeze(value)
	end
	return value
end

function Utils.retryWithBackoffAsync<T...>(callback: () -> T..., attempts: number, initialDelaySeconds: number): T...
	local delaySeconds = initialDelaySeconds
	for _ = 2, attempts do
		local results = table.pack(pcall(callback :: () -> ...any))
		if results[1] then
			return table.unpack(results, 2, results.n)
		end
		task.wait(delaySeconds)
		delaySeconds *= 2
	end
	return callback()
end

-- Like pcall: result is the task's return value when ok, or the error it raised when not.
export type TaskResult = { ok: boolean, result: any }

function Utils.runAllAsync(tasks: { () -> ...any }): { TaskResult }
	local results = table.create(#tasks) :: { TaskResult }
	local remaining = #tasks
	local waiter: thread? = nil
	for index, run in tasks do
		task.spawn(function()
			local ok, result = pcall(run)
			results[index] = { ok = ok, result = result }
			remaining -= 1
			if remaining == 0 and waiter then
				task.spawn(waiter)
			end
		end)
	end
	if remaining > 0 then
		waiter = coroutine.running()
		coroutine.yield()
	end
	return results
end

local function rekey(dictionary: { [any]: any }, convert: (any) -> any): { [any]: any }
	local rekeyed = {}
	for key, value in dictionary do
		rekeyed[convert(key)] = value
	end
	return rekeyed
end

function Utils.toStoredTicket(ticket: Types.Ticket): Types.StoredTicket
	local stored = table.clone(ticket) :: any
	stored.playerData = rekey(ticket.playerData, tostring)
	return stored
end

function Utils.fromStoredPlayerData(playerData: { [string]: { [string]: any } }): { [number]: { [string]: any } }
	return rekey(playerData, tonumber)
end

function Utils.fromStoredTicket(stored: Types.StoredTicket): Types.Ticket
	local ticket = table.clone(stored) :: any
	ticket.playerData = Utils.fromStoredPlayerData(stored.playerData)
	return ticket
end

return Utils
