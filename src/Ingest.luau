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
	The leader scales the shard count up with load to keep each queue under MemoryStore's per-partition request
	limit. It never scales down: a lobby writes to the old count until it hears the new one, and only increasing
	keeps the old shards inside the new range, so every shard a lobby writes to is always read.
--]]

local Services = require(script.Parent.Services)
local Types = require(script.Parent.Types)
local Utils = require(script.Parent.Utils)

local MAX_INVISIBILITY_SECONDS = 2147483
local MAX_ITEMS_PER_READ = 100
local MAX_READS = 16
local MIN_SHARD_COUNT = 1
local MAX_SHARD_COUNT = 32
local MAX_PARTITION_REQUEST_UNITS_PER_MINUTE = 30000
local REQUEST_UNITS_PER_EVENT = 3
local MAX_EVENTS_PER_SECOND_PER_PARTITION = MAX_PARTITION_REQUEST_UNITS_PER_MINUTE / 60 / REQUEST_UNITS_PER_EVENT
local TARGET_PARTITION_UTILIZATION = 0.8
local TARGET_EVENTS_PER_SECOND_PER_SHARD = MAX_EVENTS_PER_SECOND_PER_PARTITION * TARGET_PARTITION_UTILIZATION
local SMOOTHING_SECONDS = 20

local Ingest = {}
Ingest.__index = Ingest

export type Ingest = typeof(setmetatable(
	{} :: {
		poolName: string,
		memoryStoreService: MemoryStoreService,
		dateTime: typeof(DateTime),
		logger: Services.Logger,
		shardCount: number,
		totalPerSecond: number,
		lastDrainAtMs: number?,
	},
	Ingest
))

function Ingest.new(
	poolName: string,
	memoryStoreService: MemoryStoreService,
	dateTime: typeof(DateTime),
	logger: Services.Logger
): Ingest
	return setmetatable({
		poolName = poolName,
		memoryStoreService = memoryStoreService,
		dateTime = dateTime,
		logger = logger,
		shardCount = MIN_SHARD_COUNT,
		totalPerSecond = 0,
		lastDrainAtMs = nil,
	}, Ingest)
end

function Ingest.reset(self: Ingest, shardCount: number?)
	self.shardCount = math.clamp(shardCount or MIN_SHARD_COUNT, MIN_SHARD_COUNT, MAX_SHARD_COUNT)
	self.totalPerSecond = 0
	self.lastDrainAtMs = nil
end

-- The count lobbies should write with. Events written with any smaller count are still drained.
function Ingest.getShardCount(self: Ingest): number
	return self.shardCount
end

local function getQueue(self: Ingest, era: number, shard: number): MemoryStoreQueue
	return self.memoryStoreService:GetQueue(`mm_ingest_tickets_{self.poolName}_{era}_{shard}`, MAX_INVISIBILITY_SECONDS)
end

-- Sharded by ticket id, so a ticket's add and removal go to the same queue. A requeue batch goes to its first
-- ticket's queue, so its other tickets' removals can be drained first; the pool's tombstones cover that. A lobby
-- that hasn't heard from a leader passes nil and uses MIN_SHARD_COUNT, where every leader starts.
function Ingest.addAsync(
	self: Ingest,
	era: number,
	event: Types.IngestEvent,
	expirationSeconds: number,
	shardCount: number?
)
	local ticketId = if event.t == "TicketAdd"
		then event.a.id
		elseif event.t == "TicketAddBatch" then event.a[1].id
		else event.r
	local shard = Utils.hash(ticketId, shardCount or MIN_SHARD_COUNT) + 1
	getQueue(self, era, shard):AddAsync(event, expirationSeconds)
end

local function readShardAsync(self: Ingest, era: number, shard: number): { Types.IngestEvent }
	local queue = getQueue(self, era, shard)
	local events = {}
	local ok, err: any = pcall(function()
		for _ = 1, MAX_READS do
			local read, readId = queue:ReadAsync(MAX_ITEMS_PER_READ, false, 0)
			-- An empty queue returns nil, not an empty table.
			read = read or {}
			table.move(read, 1, #read, #events + 1, events)
			if readId and #read > 0 then
				queue:RemoveAsync(readId)
			end
			if #read < MAX_ITEMS_PER_READ then
				return
			end
		end
	end)
	if not ok then
		self.logger:Warn(`error while draining ingest shard {shard} in era {era}: {err}`)
	end
	return events
end

local function updateLoad(self: Ingest, eventCount: number, nowMs: number)
	local lastDrainAtMs = self.lastDrainAtMs
	self.lastDrainAtMs = nowMs
	if lastDrainAtMs == nil or nowMs <= lastDrainAtMs then
		return
	end
	local elapsedSeconds = (nowMs - lastDrainAtMs) / 1000
	local weight = 1 - math.exp(-elapsedSeconds / SMOOTHING_SECONDS)
	self.totalPerSecond += (eventCount / elapsedSeconds - self.totalPerSecond) * weight
end

local function getTargetShardCount(self: Ingest): number
	return math.ceil(self.totalPerSecond / TARGET_EVENTS_PER_SECOND_PER_SHARD)
end

function Ingest.getIdealShardCount(self: Ingest): number
	return math.clamp(getTargetShardCount(self), MIN_SHARD_COUNT, MAX_SHARD_COUNT)
end

local function rescale(self: Ingest, eventCount: number, nowMs: number)
	updateLoad(self, eventCount, nowMs)
	self.shardCount = math.clamp(getTargetShardCount(self), self.shardCount, MAX_SHARD_COUNT)
end

function Ingest.drainAsync(self: Ingest, era: number, nowMs: number): { Types.IngestEvent }
	local tasks = {}
	for shard = 1, self.shardCount do
		table.insert(tasks, function()
			return readShardAsync(self, era, shard)
		end)
	end
	local drained = {}
	for _, result in Utils.runAllAsync(tasks) do
		local events: { Types.IngestEvent } = result.result
		table.move(events, 1, #events, #drained + 1, drained)
	end
	rescale(self, #drained, nowMs)
	return drained
end

return Ingest
