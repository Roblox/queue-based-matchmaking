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

export type UserId = number

export type Ticket = {
	id: string,
	createdAtMs: number,
	durationSeconds: number,
	data: { [string]: any },
	playerData: { [UserId]: { [string]: any } },
}

-- A ticket as it is sent between servers, with playerData keyed by tostring(UserId) because JSON and MemoryStore only keep string keys in a dictionary.
export type JsonEncodableTicket = {
	i: string, -- id
	c: number, -- createdAtMs
	s: number, -- durationSeconds
	d: { [string]: any }, -- data
	p: { [string]: { [string]: any } }, -- playerData, by tostring(UserId)
}

export type PoolTicket = {
	ticket: Ticket,
	lobbyId: string,
}

export type MatchProposal = {
	tickets: { Ticket },
	matchData: { [string]: any },
}

export type Match = {
	matchId: string,
	ticketIds: { string },
	matchData: { [string]: any },
}

export type FailureReason = "Expired" | "Cancelled" | "PlayerLeft"

export type LogLevel = "Info" | "Warn" | "None"

export type PlayerLeaveBehavior = "RemoveTicket" | "None"

export type MatchmakerOptions = {
	matchFunction: (live: { Ticket }) -> { MatchProposal },
	onMatchFound: ((matchId: string, ticket: Ticket) -> ())?,
	onTicketFailed: ((ticket: Ticket, reason: FailureReason) -> ())?,
	tickIntervalSeconds: number?,
	ticketDurationSeconds: number?,
	logLevel: LogLevel?,
	playerLeaveBehavior: PlayerLeaveBehavior?,
}

export type Options = {
	matchFunction: (live: { Ticket }) -> { MatchProposal },
	onMatchFound: ((matchId: string, ticket: Ticket) -> ())?,
	onTicketFailed: ((ticket: Ticket, reason: FailureReason) -> ())?,
	tickIntervalSeconds: number,
	ticketDurationSeconds: number,
	logLevel: LogLevel,
	playerLeaveBehavior: PlayerLeaveBehavior,
}

export type Stats = {
	lobbyCount: number,
	ticketCount: number,
	ticketsEnqueuedPerSecond: number?,
}

export type Matchmaker = {
	addToPoolAsync: (
		self: Matchmaker,
		playerData: { [UserId]: { [string]: any } },
		ticketData: { [string]: any }
	) -> Ticket,
	removeFromPoolAsync: (self: Matchmaker, ticketId: string) -> (),
	getStats: (self: Matchmaker) -> Stats?,
	unregisterAsync: (self: Matchmaker) -> (),
}

-- Types stored in MemoryStore or sent on MessagingService use one-letter keys to save bytes.

--[[
	Orders notifications. era counts leader terms, gen counts ticks within a term, and messageNumber
	counts a tick's messages on one shard, starting at 1. Heartbeats use messageNumber 0.
--]]
export type MessageKey = {
	e: number, -- era
	g: number, -- gen
	n: number, -- messageNumber
}

export type ShardCursor = {
	s: number, -- shard
	k: MessageKey, -- key: the shard's last message key
}

-- Published on a match topic.
export type MatchNotification = {
	k: MessageKey, -- key
	-- previousKey: the shard's last key before this gen, so a receiver can find messages it missed.
	p: MessageKey?,
	f: number, -- firstPartition
	l: number, -- lastPartition
	i: number, -- ingestShardCount
	-- bloom: Base64 bloom filter of "{lobbyId}/{partitionNumber}" for each lobby with a ticket in that partition.
	b: string,
}

-- Published on the heartbeat topic.
export type Heartbeat = {
	k: MessageKey, -- key
	c: { ShardCursor }, -- cursors
	-- stats: only heartbeats carry stats, so match messages have more room for the bloom.
	s: Stats,
	i: number, -- ingestShardCount
	-- isReleased: the leader stepped down, so another server can take over without waiting out the lease.
	r: boolean,
	j: string, -- leaderJobId
}

export type TicketAdd = {
	t: "TicketAdd", -- type
	a: JsonEncodableTicket, -- ticket
	o: string, -- lobbyId
}

-- Requeues a server's tickets for a new leader.
export type TicketAddBatch = {
	t: "TicketAddBatch", -- type
	a: { JsonEncodableTicket }, -- tickets
	o: string, -- lobbyId
}

export type TicketRemoval = {
	t: "TicketRemoval", -- type
	r: string, -- ticketId
	-- expiresAtMs: when the removed ticket expires, so the removal outlives the ticket's add.
	e: number,
	o: string, -- lobbyId
	b: boolean, -- shouldBroadcast: whether the leader publishes the removal to the lobby
	f: FailureReason?, -- failureReason: what onTicketFailed gets once the removal is broadcast
}

-- Several of a server's removals in one event: its unanswered removals for a new leader, or the tickets it removes
-- by unregistering.
export type TicketRemovalBatch = {
	t: "TicketRemovalBatch", -- type
	r: { string }, -- ticketIds
	p: { string }, -- playerLeftTicketIds: removed because a player left
	e: number, -- expiresAtMs: when the last of the removed tickets expires
	o: string, -- lobbyId
	b: boolean, -- shouldBroadcast: whether the leader publishes the removals to the lobby
}

export type IngestEvent = TicketAdd | TicketAddBatch | TicketRemoval | TicketRemovalBatch

-- A chunk of a tick's matches and removed tickets that fits in one MemoryStore value.
export type Partition = {
	matches: { Match },
	cancelled: { string }, -- ticket ids removed with removeFromPoolAsync
	playerLeft: { string }, -- ticket ids removed because a player left
}

return {}
