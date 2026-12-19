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
local Utils = require(script.Parent.Utils)

local EXPIRATION_SECONDS = 5 * 60

-- Matches this server's tickets were in, so reading one back needs no request.
local cachedMatchById: { [string]: Types.Match } = {}

local MatchLookup = {}
MatchLookup.__index = MatchLookup

export type MatchLookup = typeof(setmetatable(
	{} :: {
		memoryStoreService: MemoryStoreService,
	},
	MatchLookup
))

function MatchLookup.new(memoryStoreService: MemoryStoreService): MatchLookup
	return setmetatable({
		memoryStoreService = memoryStoreService,
	}, MatchLookup)
end

local function getLookupMap(self: MatchLookup): MemoryStoreHashMap
	return self.memoryStoreService:GetHashMap("mm_match_lookup")
end

function MatchLookup.writeAsync(self: MatchLookup, match: Types.Match)
	cachedMatchById[match.matchId] = Utils.deepFreeze(match)
	task.delay(EXPIRATION_SECONDS, function()
		cachedMatchById[match.matchId] = nil
	end)
	getLookupMap(self):SetAsync(match.matchId, match, EXPIRATION_SECONDS)
end

function MatchLookup.getMatchAsync(self: MatchLookup, matchId: string): Types.Match
	local cachedMatch = cachedMatchById[matchId]
	if cachedMatch then
		return cachedMatch
	end
	local match = getLookupMap(self):GetAsync(matchId)
	if match == nil then
		error(`match {matchId} not found`)
	end
	return Utils.deepFreeze(match)
end

return MatchLookup
