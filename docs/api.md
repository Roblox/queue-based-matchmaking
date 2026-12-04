# API reference

- [Concepts](#concepts)
- [Functions](#functions)
  - [`QueueBasedMatchmaking.registerAsync`](#queuebasedmatchmakingregisterasyncpoolname-options)
  - [`QueueBasedMatchmaking.getMatchAsync`](#queuebasedmatchmakinggetmatchasyncmatchid)
- [Matchmaker methods](#matchmaker-methods)
  - [`matchmaker:addToPoolAsync`](#matchmakeraddtopoolasyncdata)
  - [`matchmaker:removeFromPoolAsync`](#matchmakerremovefrompoolasyncticketid)
  - [`matchmaker:getStats`](#matchmakergetstats)
  - [`matchmaker:unregisterAsync`](#matchmakerunregisterasync)
- [Types](#types)

## Concepts

- **Pool.** A named set of tickets that match each other, shared by every server that registers it.
- **Ticket.** One entry waiting in a pool, such as a party or an open seat. Its `data` is yours.
- **Match function.** Your function that groups waiting tickets into matches. One server, the leader, runs it every `tickIntervalSeconds`. Each run is a tick.
- **Match.** A proposal from the match function that went through. Each server runs `onMatchFound` once for each of its tickets in the match.

## Functions

<a id="registerasync"></a>

### `QueueBasedMatchmaking.registerAsync(poolName, options)`

```lua
QueueBasedMatchmaking.registerAsync(poolName: string, options: MatchmakerOptions): Matchmaker
```

Returns this server's matchmaker for a pool.

| Parameter | Type | Description |
| --- | --- | --- |
| `poolName` | `string` | 1 to 30 characters. |
| `options` | [`MatchmakerOptions`](#matchmakeroptions) | Kept by the matchmaker. See [Changing options](#changing-options). |

Throws if `poolName` or `options` is invalid, or if this server already registered `poolName` and hasn't finished unregistering it.

Servers with a different [`MatchmakingType`](https://create.roblox.com/docs/reference/engine/enums/MatchmakingType) use separate pools, even with the same `poolName`.

<a id="getmatchasync"></a>

### `QueueBasedMatchmaking.getMatchAsync(matchId)`

```lua
QueueBasedMatchmaking.getMatchAsync(matchId: string): Match
```

Returns the [`Match`](#match). Works on any server, including one that never called `registerAsync`. Throws if the match isn't found. The library keeps each match for 5 minutes.

## Matchmaker methods

<a id="addtopoolasync"></a>

### `matchmaker:addToPoolAsync(data)`

```lua
matchmaker:addToPoolAsync(data: { [string]: any }?): Ticket
```

Adds a ticket and returns it. `data` defaults to `{}`. It must be JSON-serializable and at most 31 KB as JSON. The returned ticket's `data` is a copy decoded from JSON, the same copy other servers see.

The first call can yield for a few seconds while the server subscribes to match messages.

Throws if `data` is invalid or too large, if the pool is unregistered, if subscribing to match notifications fails or times out, or if writing to MemoryStore fails.

<a id="removefrompoolasync"></a>

### `matchmaker:removeFromPoolAsync(ticketId)`

```lua
matchmaker:removeFromPoolAsync(ticketId: string): boolean
```

Cancels a ticket this server holds. This server runs `onTicketFailed` with `"Removed"` before the call returns.

Returns `false` if this server doesn't hold the ticket, for example after it matches or expires. Throws if this server fails to send the removal, and the ticket keeps waiting.

A removal can arrive after the ticket matches. This server then skips `onMatchFound` for it, and the other servers in the match play without that ticket's players.

<a id="getstats"></a>

### `matchmaker:getStats()`

```lua
matchmaker:getStats(): Stats?
```

Returns the pool's [`Stats`](#stats), refreshed about every 10 seconds. Returns `nil` until this server receives a heartbeat from the leader.

When at least one player is on the leader server, the leader also logs the stats to [Creator Analytics](https://create.roblox.com/docs/production/analytics/custom-events) as `MatchmakingLobbyCount`, `MatchmakingTicketCount`, and `MatchmakingTicketsPerSecond`, with `Pool - <poolName>_<MatchmakingType>` in `CustomField01`.

<a id="unregisterasync"></a>

### `matchmaker:unregisterAsync()`

```lua
matchmaker:unregisterAsync()
```

Closes the matchmaker and yields until it has closed. You can then register the pool name again. Matchmakers close on their own at server shutdown.

- This server's tickets stay in the pool, and `onMatchFound` and `"Expired"` `onTicketFailed` callbacks stop running.
- If this server was the leader, another server takes over.
- `addToPoolAsync` throws. `removeFromPoolAsync` still works on tickets this server holds and still runs `onTicketFailed` with `"Removed"`.

## Types

The library freezes every `Ticket`, `Match`, and `Stats` it passes to your callbacks or returns from the matchmaker, including nested tables. `getMatchAsync` returns a `Match` table that is not frozen.

### `MatchmakerOptions`

| Field | Type | Default | Description |
| --- | --- | --- | --- |
| `matchFunction` | [`MatchFunction`](#matchfunction) | required | Groups tickets into matches. |
| `onMatchFound` | `(ticket: Ticket, match: Match) -> ()` | none | Runs once for each ticket this server holds in the match. |
| `onTicketFailed` | `(ticket: Ticket, reason: FailureReason) -> ()` | none | Runs on each server that holds a ticket that left the pool without a match. |
| `tickIntervalSeconds` | `number` | `2` | Seconds between ticks. Above 0 and at most 10. |
| `ticketDurationSeconds` | `number` | `300` | Seconds a ticket waits before it expires. Above 0 and at most 2147482. |
| `logLevel` | [`LogLevel`](#loglevel) | `"Warn"` | The least severe log to write. |

Use the same options on every server. Any server can become the leader, and the leader's `matchFunction` and `tickIntervalSeconds` apply to the whole pool.

<a id="changing-options"></a>

#### Changing options

Assign to the table you passed to `registerAsync`:

```lua
options.tickIntervalSeconds = 1
```

| Option | Takes effect |
| --- | --- |
| `matchFunction` | The next tick. |
| `tickIntervalSeconds` | After the current wait. |
| `ticketDurationSeconds` | For tickets added afterward. |
| `logLevel`, callbacks | The next time they're used. |

An invalid value or unknown field throws and keeps the old value. `registerAsync` sets a locked metatable on the table, so `pairs`, `next`, and `rawget` see an empty table. Use `for key, value in options do` instead.

### `MatchFunction`

```lua
type MatchFunction = (live: { Ticket }) -> { MatchProposal }
```

`live` holds every waiting ticket, in no particular order. A ticket from a failed proposal stays in `live` for the next tick.

The function can yield. If it errors, the tick makes no matches. Return the ticket tables from `live`, not copies.

The leader drops a proposal if it:

- Has no tickets, or `matchData` isn't a JSON-serializable table.
- Names a ticket that isn't in `live`, a copy of one, or a ticket already in another proposal.
- Has an expired ticket.
- Is over 32 KB as JSON, or the save fails.

### `FailureReason`

```lua
type FailureReason = "Expired" | "Removed"
```

| Reason | Meaning |
| --- | --- |
| `"Expired"` | The ticket waited `ticketDurationSeconds` without a match. |
| `"Removed"` | This server removed it with `removeFromPoolAsync`. |

### `LogLevel`

```lua
type LogLevel = "Info" | "Warn" | "None"
```

Logs go through `LogService` under `QueueBasedMatchmaking` and count toward your log quota. `"Info"` logs every tick and ticket. `"Warn"` logs only problems.

### `Ticket`

```lua
type Ticket = {
	id: string,
	createdAtMs: number,
	durationSeconds: number, -- The ticketDurationSeconds it was added with.
	data: { [string]: any },
}
```

### `MatchProposal`

```lua
type MatchProposal = {
	tickets: { Ticket },
	matchData: { [string]: any }, -- Readable by every server with getMatchAsync.
}
```

### `Match`

```lua
type Match = {
	matchId: string, -- A GUID.
	ticketIds: { string },
	matchData: { [string]: any },
}
```

### `Stats`

```lua
type Stats = {
	lobbyCount: number, -- Servers with waiting tickets.
	ticketCount: number, -- Waiting tickets.
	ticketsEnqueuedPerSecond: number?, -- nil on a leader's first tick.
}
```
