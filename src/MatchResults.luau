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

-- Partitioned so receivers read only the partitions their notification's bloom filter points to.

local Constants = require(script.Parent.Constants)
local Services = require(script.Parent.Services)
local Types = require(script.Parent.Types)
local Utils = require(script.Parent.Utils)

-- Bounds how many lobbies read one partition per notification, keeping its key under MemoryStore's per-key read limit.
local MAX_TICKETS_PER_PARTITION = 500

local MatchResults = {}
MatchResults.__index = MatchResults

export type MatchResults = typeof(setmetatable(
	{} :: {
		poolName: string,
		memoryStoreService: MemoryStoreService,
		httpService: HttpService,
		logger: Services.Logger,
	},
	MatchResults
))

function MatchResults.new(
	poolName: string,
	memoryStoreService: MemoryStoreService,
	httpService: HttpService,
	logger: Services.Logger
): MatchResults
	return setmetatable({
		poolName = poolName,
		memoryStoreService = memoryStoreService,
		httpService = httpService,
		logger = logger,
	}, MatchResults)
end

local function getResultMap(self: MatchResults, era: number, gen: number): MemoryStoreHashMap
	return self.memoryStoreService:GetHashMap(`mm_match_{self.poolName}_{era}_{gen}`)
end

local function partitionResults(
	self: MatchResults,
	matches: { Types.Match },
	cancelledTicketIds: { string },
	playerLeftTicketIds: { string }
): ({ Types.Partition }, { Types.Match })
	local emptyPartitionBytes = Utils.getJsonBytes({ m = {}, c = {}, p = {} }, self.httpService)
	local partitions: { Types.Partition } = {}
	local oversized = {}
	local bytes, ticketCount = 0, 0
	local function reserve(item: any, itemTicketCount: number): Types.Partition?
		local itemBytes = Utils.getJsonBytes(item, self.httpService)
		if emptyPartitionBytes + itemBytes > Constants.MAX_MEMORY_STORE_VALUE_BYTES then
			return nil
		end
		local current = partitions[#partitions]
		if
			current
			and bytes + 1 + itemBytes <= Constants.MAX_MEMORY_STORE_VALUE_BYTES
			and ticketCount + itemTicketCount <= MAX_TICKETS_PER_PARTITION
		then
			bytes += 1 + itemBytes
			ticketCount += itemTicketCount
			return current
		end
		local partition: Types.Partition = { matches = {}, cancelled = {}, playerLeft = {} }
		table.insert(partitions, partition)
		bytes = emptyPartitionBytes + itemBytes
		ticketCount = itemTicketCount
		return partition
	end
	for _, match in matches do
		local partition = reserve(match, #match.ticketIds)
		if partition then
			table.insert(partition.matches, match)
		else
			table.insert(oversized, match)
		end
	end
	-- A ticket id always fits.
	for _, ticketId in cancelledTicketIds do
		table.insert((reserve(ticketId, 1) :: Types.Partition).cancelled, ticketId)
	end
	for _, ticketId in playerLeftTicketIds do
		table.insert((reserve(ticketId, 1) :: Types.Partition).playerLeft, ticketId)
	end
	return partitions, oversized
end

local function writePartitionAsync(
	self: MatchResults,
	era: number,
	gen: number,
	partitionNumber: number,
	partition: Types.Partition
)
	-- m: matches, c: cancelled, p: playerLeft
	getResultMap(self, era, gen):SetAsync(
		tostring(partitionNumber),
		{ m = partition.matches, c = partition.cancelled, p = partition.playerLeft },
		Constants.MATCH_RESULTS_SECONDS
	)
end

-- Returns the partitions that were written, by partition number. Tickets in the other matches stay in the pool.
function MatchResults.writeAsync(
	self: MatchResults,
	era: number,
	gen: number,
	matches: { Types.Match },
	cancelledTicketIds: { string },
	playerLeftTicketIds: { string }
): { [number]: Types.Partition }
	local partitions, oversized = partitionResults(self, matches, cancelledTicketIds, playerLeftTicketIds)
	for _, match in oversized do
		self.logger:Warn(`dropping match {match.matchId}: it doesn't fit in one 32KB partition`)
	end
	local tasks = {}
	for partitionNumber, partition in partitions do
		table.insert(tasks, function()
			writePartitionAsync(self, era, gen, partitionNumber, partition)
		end)
	end
	local written: { [number]: Types.Partition } = {}
	local writtenCount = 0
	for partitionNumber, result in Utils.runAllAsync(tasks) do
		if result.ok then
			written[partitionNumber] = partitions[partitionNumber]
			writtenCount += 1
		else
			self.logger:Warn(`failed to write partition {partitionNumber} for era {era}, gen {gen}: {result.result}`)
		end
	end
	if #partitions > 0 then
		self.logger:Info(`wrote {writtenCount} of {#partitions} partitions for era {era}, gen {gen}`)
	end
	return written
end

-- Returns nil once the partition has expired. Notifications only name partitions that were written.
function MatchResults.getPartitionAsync(
	self: MatchResults,
	era: number,
	gen: number,
	partitionNumber: number
): Types.Partition?
	local value = getResultMap(self, era, gen):GetAsync(tostring(partitionNumber))
	return if value then { matches = value.m, cancelled = value.c, playerLeft = value.p } else nil
end

return MatchResults
