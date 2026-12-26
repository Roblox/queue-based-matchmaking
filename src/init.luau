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

local MatchLookup = require(script.MatchLookup)
local Matchmaker = require(script.Matchmaker)
local Options = require(script.Options)
local Services = require(script.Services)
local Types = require(script.Types)
export type FailureReason = Types.FailureReason
export type LogLevel = Types.LogLevel
export type PlayerLeaveBehavior = Types.PlayerLeaveBehavior
export type Match = Types.Match
export type Matchmaker = Types.Matchmaker
export type MatchmakerOptions = Types.MatchmakerOptions
export type MatchProposal = Types.MatchProposal
export type Stats = Types.Stats
export type Ticket = Types.Ticket
export type UserId = Types.UserId

local MAX_POOL_NAME_CHARACTERS = 30
local services = Services.roblox()

local function getRegistrationProblem(poolName: string, options: MatchmakerOptions): string?
	local length = if type(poolName) == "string" then utf8.len(poolName) else nil
	if length == nil or length == 0 or length > MAX_POOL_NAME_CHARACTERS then
		return `poolName must be a nonempty string of at most {MAX_POOL_NAME_CHARACTERS} characters`
	end
	return Options.getProblem(options)
end

local QueueBasedMatchmaking = {}

function QueueBasedMatchmaking.registerAsync(poolName: string, options: MatchmakerOptions): Matchmaker
	local problem = getRegistrationProblem(poolName, options)
	if problem then
		error(problem, 2)
	end
	local ok, result = pcall(Matchmaker.registerAsync, poolName, Options.watch(options), services)
	if not ok then
		error(result, 2)
	end
	return result
end

function QueueBasedMatchmaking.getMatchAsync(matchId: string): Match
	return MatchLookup.new(services.MemoryStoreService):getMatchAsync(matchId)
end

return table.freeze(QueueBasedMatchmaking)
