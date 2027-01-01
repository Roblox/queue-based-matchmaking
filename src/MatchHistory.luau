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

local Constants = require(script.Parent.Constants)
local Services = require(script.Parent.Services)
local Types = require(script.Parent.Types)
local Utils = require(script.Parent.Utils)

local MAX_ITEMS_PER_RANGE = 200
local MAX_HISTORY_PAGES = 10

-- Zero-padded so keys sort by era, then gen.
local function getEntryKey(era: number, gen: number, entryNumber: number): string
	return string.format("%010d_%010d_%04d", era, gen, entryNumber)
end

local MatchHistory = {}
MatchHistory.__index = MatchHistory

-- Stored in MemoryStore, so keys are one letter.
type HistoryEntry = {
	t: { string }, -- closedTicketIds: matched, cancelled or expired
	c: { Types.ShardCursor }?, -- cursors
	i: number?, -- ingestShardCount
	u: number, -- untilMs: when the last of the closed tickets expires
}

export type History = {
	closedTicketIds: { string },
	-- When the last loaded ticket expires.
	untilMs: number,
	cursors: { Types.ShardCursor }?,
	ingestShardCount: number?,
}

export type MatchHistory = typeof(setmetatable(
	{} :: {
		map: MemoryStoreSortedMap,
		lastIngestShardCount: number?,
		httpService: HttpService,
		dateTime: typeof(DateTime),
		logger: Services.Logger,
	},
	MatchHistory
))

function MatchHistory.new(
	poolName: string,
	memoryStoreService: MemoryStoreService,
	httpService: HttpService,
	dateTime: typeof(DateTime),
	logger: Services.Logger
): MatchHistory
	return setmetatable({
		map = memoryStoreService:GetSortedMap(`mm_history_{poolName}`),
		lastIngestShardCount = nil,
		httpService = httpService,
		dateTime = dateTime,
		logger = logger,
	}, MatchHistory)
end

local function pack(
	self: MatchHistory,
	closedTicketIds: { string },
	cursors: { Types.ShardCursor },
	ingestShardCount: number,
	untilMs: number
): { HistoryEntry }
	local entry: HistoryEntry = { t = {}, u = untilMs }
	local entries: { HistoryEntry } = { entry }
	local bytes = Utils.getJsonBytes(entry, self.httpService)
	for _, ticketId in closedTicketIds do
		local idBytes = Utils.getJsonBytes({ ticketId }, self.httpService) - 1
		if bytes + idBytes > Constants.MAX_MEMORY_STORE_VALUE_BYTES then
			entry = { t = {}, u = untilMs } :: HistoryEntry
			table.insert(entries, entry)
			bytes = Utils.getJsonBytes(entry, self.httpService)
		end
		table.insert(entry.t, ticketId)
		bytes += idBytes
	end
	local last: HistoryEntry = {
		t = entry.t,
		c = if #cursors > 0 then cursors else nil,
		i = ingestShardCount,
		u = untilMs,
	}
	if Utils.getJsonBytes(last, self.httpService) > Constants.MAX_MEMORY_STORE_VALUE_BYTES then
		last.t = {}
		table.insert(entries, last)
	else
		entries[#entries] = last
	end
	return entries
end

function MatchHistory.writeAsync(
	self: MatchHistory,
	era: number,
	gen: number,
	closedTicketIds: { string },
	cursors: { Types.ShardCursor },
	ingestShardCount: number,
	expirationSeconds: number
)
	-- Cursors only move when a ticket closed, so this tick has nothing new to record.
	if #closedTicketIds == 0 and ingestShardCount == self.lastIngestShardCount then
		return
	end
	local untilMs = self.dateTime.now().UnixTimestampMillis + expirationSeconds * 1000
	local tasks = {}
	for entryNumber, entry in pack(self, closedTicketIds, cursors, ingestShardCount, untilMs) do
		local key = getEntryKey(era, gen, entryNumber)
		table.insert(tasks, function()
			self.map:SetAsync(key, entry, expirationSeconds)
			self.logger:Info(`wrote entry {key}`)
		end)
	end
	local allWritten = true
	for _, result in Utils.runAllAsync(tasks) do
		if not result.ok then
			allWritten = false
			self.logger:Warn(`failed to write match history for era {era}, gen {gen}: {result.result}`)
		end
	end
	if allWritten then
		self.lastIngestShardCount = ingestShardCount
	end
end

function MatchHistory.loadAsync(self: MatchHistory): History
	local closedTicketIds = {}
	local untilMs = 0
	local cursors: { Types.ShardCursor }? = nil
	local ingestShardCount: number? = nil
	local upper: { key: string }? = nil
	for page = 1, MAX_HISTORY_PAGES do
		local items = self.map:GetRangeAsync(Enum.SortDirection.Descending, MAX_ITEMS_PER_RANGE, nil, upper)
		for _, item in items do
			local entry: HistoryEntry = item.value
			table.move(entry.t, 1, #entry.t, #closedTicketIds + 1, closedTicketIds)
			untilMs = math.max(untilMs, entry.u)
			if cursors == nil and entry.c then
				cursors = entry.c
			end
			if ingestShardCount == nil and entry.i ~= nil then
				ingestShardCount = entry.i
			end
		end
		if #items < MAX_ITEMS_PER_RANGE then
			break
		end
		if page == MAX_HISTORY_PAGES then
			self.logger:Warn(`match history exceeds {MAX_HISTORY_PAGES} pages, dropping older entries`)
		end
		local oldest = items[#items]
		upper = { key = oldest.key }
	end
	return {
		closedTicketIds = closedTicketIds,
		untilMs = untilMs,
		cursors = cursors,
		ingestShardCount = ingestShardCount,
	}
end

return MatchHistory
