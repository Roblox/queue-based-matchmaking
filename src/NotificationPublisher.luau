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

local BloomFilter = require(script.Parent.BloomFilter)
local Constants = require(script.Parent.Constants)
local NotificationArchive = require(script.Parent.NotificationArchive)
local NotificationUtils = require(script.Parent.NotificationUtils)
local Services = require(script.Parent.Services)
local Types = require(script.Parent.Types)
local Utils = require(script.Parent.Utils)

local ARCHIVE_ATTEMPTS = 2
local ARCHIVE_RETRY_DELAY_SECONDS = 0.5
-- Base64 turns every 3 bytes into 4 characters, so a bloom sized in multiples of 3 bytes has no "=" padding.
local BASE64_GROUP_BYTES = 3
local BASE64_GROUP_CHARACTERS = 4
local BLOOM_BITS_PER_KEY = 16
local BLOOM_MIN_BYTES = 48

local NotificationPublisher = {}
NotificationPublisher.__index = NotificationPublisher

export type Plan = {
	era: number,
	gen: number,
	ingestShardCount: number,
	messagesByShard: { [number]: { Types.MatchNotification } },
	cursors: { Types.ShardCursor },
}

export type NotificationPublisher = typeof(setmetatable(
	{} :: {
		poolName: string,
		jobId: string,
		lastKeyByShard: { [number]: Types.MessageKey },
		heartbeatCursors: { Types.ShardCursor },
		archive: NotificationArchive.NotificationArchive,
		messagingService: MessagingService,
		analyticsService: AnalyticsService,
		players: Players,
		httpService: HttpService,
		encodingService: any,
		dateTime: typeof(DateTime),
		logger: Services.Logger,
	},
	NotificationPublisher
))

function NotificationPublisher.new(
	poolName: string,
	jobId: string,
	archive: NotificationArchive.NotificationArchive,
	messagingService: MessagingService,
	analyticsService: AnalyticsService,
	players: Players,
	httpService: HttpService,
	encodingService: any,
	dateTime: typeof(DateTime),
	logger: Services.Logger
): NotificationPublisher
	return setmetatable({
		poolName = poolName,
		jobId = jobId,
		lastKeyByShard = {},
		heartbeatCursors = {},
		archive = archive,
		messagingService = messagingService,
		analyticsService = analyticsService,
		players = players,
		httpService = httpService,
		encodingService = encodingService,
		dateTime = dateTime,
		logger = logger,
	}, NotificationPublisher)
end

type Pair = { partitionNumber: number, key: string }

local function getMaxBloomKeys(self: NotificationPublisher, header: Types.MatchNotification): number
	local available = Constants.MAX_MESSAGING_SERVICE_MESSAGE_BYTES - Utils.getJsonBytes(header, self.httpService)
	local maxBytes = available // BASE64_GROUP_CHARACTERS * BASE64_GROUP_BYTES
	assert(maxBytes >= BLOOM_MIN_BYTES, "notification header leaves no room for the bloom")
	return maxBytes * 8 // BLOOM_BITS_PER_KEY
end

local function encodeBloom(self: NotificationPublisher, keys: { string }): string
	local byteCount = math.max(math.ceil(#keys * BLOOM_BITS_PER_KEY / 8), BLOOM_MIN_BYTES)
	byteCount = math.ceil(byteCount / BASE64_GROUP_BYTES) * BASE64_GROUP_BYTES
	local bits = BloomFilter.build(keys, byteCount)
	return buffer.tostring(self.encodingService:Base64Encode(bits))
end

local function buildMessages(
	self: NotificationPublisher,
	pairs: { Pair },
	era: number,
	gen: number,
	previousKey: Types.MessageKey?,
	ingestShardCount: number
): { Types.MatchNotification }
	local messages: { Types.MatchNotification } = {}
	local first = 1
	while first <= #pairs do
		local notification: Types.MatchNotification = {
			k = { e = era, g = gen, n = #messages + 1 },
			p = previousKey,
			f = pairs[first].partitionNumber,
			l = pairs[#pairs].partitionNumber,
			i = ingestShardCount,
			b = "",
		}
		local last = math.min(first + getMaxBloomKeys(self, notification) - 1, #pairs)
		local keys = {}
		for index = first, last do
			table.insert(keys, pairs[index].key)
		end
		notification.l = pairs[last].partitionNumber
		notification.b = encodeBloom(self, keys)
		table.insert(messages, notification)
		first = last + 1
	end
	return messages
end

-- Cursors include quiet shards because match history hands them to the next leader.
function NotificationPublisher.plan(
	self: NotificationPublisher,
	era: number,
	gen: number,
	partitions: { [number]: Types.Partition },
	lobbyIdByTicketId: { [string]: string },
	ingestShardCount: number
): Plan
	local plan: Plan = {
		era = era,
		gen = gen,
		ingestShardCount = ingestShardCount,
		messagesByShard = {},
		cursors = {},
	}
	local messagesByShard = plan.messagesByShard
	local pairsByShard: { [number]: { Pair } } = {}
	-- In order, because each message names the range of partitions its bloom covers.
	local partitionNumbers = {}
	for partitionNumber in partitions do
		table.insert(partitionNumbers, partitionNumber)
	end
	table.sort(partitionNumbers)
	for _, partitionNumber in partitionNumbers do
		local partition = partitions[partitionNumber]
		local seen: { [string]: boolean } = {}
		local function addPair(lobbyId: string)
			if not seen[lobbyId] then
				seen[lobbyId] = true
				local shard = NotificationUtils.getShard(lobbyId)
				pairsByShard[shard] = pairsByShard[shard] or {}
				table.insert(pairsByShard[shard], {
					partitionNumber = partitionNumber,
					key = NotificationUtils.getPairKey(lobbyId, partitionNumber),
				})
			end
		end
		for _, match in partition.matches do
			for _, ticketId in match.ticketIds do
				addPair(lobbyIdByTicketId[ticketId])
			end
		end
		for _, ticketId in partition.cancelled do
			addPair(lobbyIdByTicketId[ticketId])
		end
		for _, ticketId in partition.expired do
			addPair(lobbyIdByTicketId[ticketId])
		end
	end
	for shard, pairs in pairsByShard do
		messagesByShard[shard] = buildMessages(self, pairs, era, gen, self.lastKeyByShard[shard], ingestShardCount)
	end
	for shard = 1, Constants.NOTIFICATION_TOPIC_SHARD_COUNT do
		local messages = messagesByShard[shard]
		local key = if messages then messages[#messages].k else self.lastKeyByShard[shard]
		if key then
			table.insert(plan.cursors, { s = shard, k = key })
		end
	end
	return plan
end

function NotificationPublisher.archiveAsync(self: NotificationPublisher, plan: Plan): boolean
	local tasks = {}
	for shard, messages in plan.messagesByShard do
		for _, notification in messages do
			table.insert(tasks, function()
				Utils.retryWithBackoffAsync(function()
					self.archive:writeAsync(shard, notification)
				end, ARCHIVE_ATTEMPTS, ARCHIVE_RETRY_DELAY_SECONDS)
			end)
		end
	end
	local allArchived = true
	for _, result in Utils.runAllAsync(tasks) do
		if not result.ok then
			allArchived = false
			self.logger:Warn(`failed to archive a notification for era {plan.era}, gen {plan.gen}: {result.result}`)
		end
	end
	return allArchived
end

local function publish(self: NotificationPublisher, topic: string, message: Types.MatchNotification | Types.Heartbeat)
	local service = self.messagingService
	local ok, err = pcall(service.PublishAsync, service, topic, message)
	if not ok then
		self.logger:Warn(`failed to publish on {topic}: {err}`)
	end
end

local function getCursors(self: NotificationPublisher): { Types.ShardCursor }
	local cursors = {}
	for shard, key in self.lastKeyByShard do
		table.insert(cursors, { s = shard, k = key })
	end
	return cursors
end

-- LogCustomEvent needs a player, so the stats go under any player on this server, and are skipped with none.
local function logStats(self: NotificationPublisher, stats: Types.Stats)
	local player: Player? = self.players:GetPlayers()[1]
	if player == nil then
		return
	end
	local valueByEventName: { [string]: number } = {
		MatchmakingLobbyCount = stats.lobbyCount,
		MatchmakingTicketCount = stats.ticketCount,
	}
	if stats.ticketsEnqueuedPerSecond then
		valueByEventName.MatchmakingTicketsPerSecond = stats.ticketsEnqueuedPerSecond
	end
	local fields = {
		[Enum.AnalyticsCustomFieldKeys.CustomField01.Name] = `Pool - {self.poolName}`,
	}
	local ok, err: any = pcall(function()
		for eventName, value in valueByEventName do
			self.analyticsService:LogCustomEvent(player, eventName, value, fields)
		end
	end)
	if not ok then
		self.logger:Warn(`failed to log stats to analytics: {err}`)
	end
end

local function publishHeartbeat(
	self: NotificationPublisher,
	era: number,
	gen: number,
	stats: Types.Stats,
	ingestShardCount: number,
	isReleased: boolean,
	cursors: { Types.ShardCursor }
)
	local heartbeat: Types.Heartbeat = {
		k = { e = era, g = gen, n = 0 },
		c = cursors,
		s = stats,
		i = ingestShardCount,
		r = isReleased,
		j = self.jobId,
	}
	publish(self, NotificationUtils.getHeartbeatTopic(self.poolName), heartbeat)
	logStats(self, stats)
end

function NotificationPublisher.publishHeartbeatAsync(
	self: NotificationPublisher,
	era: number,
	gen: number,
	stats: Types.Stats,
	ingestShardCount: number
)
	publishHeartbeat(self, era, gen, stats, ingestShardCount, false, self.heartbeatCursors)
end

function NotificationPublisher.publishAsync(self: NotificationPublisher, plan: Plan)
	-- Last tick's cursors, so receivers don't start recovering this tick's messages while they're in flight.
	self.heartbeatCursors = getCursors(self)
	for _, cursor in plan.cursors do
		self.lastKeyByShard[cursor.s] = cursor.k
	end
	local tasks = {}
	for shard, messages in plan.messagesByShard do
		table.insert(tasks, function()
			local topic = NotificationUtils.getTopic(self.poolName, shard)
			for _, notification in messages do
				publish(self, topic, notification)
			end
		end)
	end
	Utils.runAllAsync(tasks)
end

function NotificationPublisher.publishReleaseAsync(
	self: NotificationPublisher,
	era: number,
	gen: number,
	stats: Types.Stats,
	ingestShardCount: number
)
	publishHeartbeat(self, era, gen, stats, ingestShardCount, true, getCursors(self))
end

-- Continues from the previous leader's keys, so receivers can follow previousKey across leaders.
function NotificationPublisher.restoreCursors(self: NotificationPublisher, cursors: { Types.ShardCursor })
	table.clear(self.lastKeyByShard)
	self.heartbeatCursors = cursors
	for _, cursor in cursors do
		self.lastKeyByShard[cursor.s] = cursor.k
	end
end

return NotificationPublisher
