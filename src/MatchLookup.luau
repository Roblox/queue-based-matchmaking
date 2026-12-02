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

local EXPIRATION_SECONDS = 5 * 60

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
	getLookupMap(self):SetAsync(match.matchId, match.matchData, EXPIRATION_SECONDS)
end

function MatchLookup.getMatchDataAsync(self: MatchLookup, matchId: string): { [string]: any }
	local matchData = getLookupMap(self):GetAsync(matchId)
	if matchData == nil then
		error(`match data for {matchId} not found`)
	end
	return matchData
end

return MatchLookup
