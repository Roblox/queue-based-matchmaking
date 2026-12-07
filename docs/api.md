# API reference

- [Module functions](#module-functions)
  - [`QueueBasedMatchmaking.registerAsync`](#queuebasedmatchmakingregisterasyncpoolname-options)
  - [`QueueBasedMatchmaking.getMatchAsync`](#queuebasedmatchmakinggetmatchasyncmatchid)
- [Matchmaker methods](#matchmaker-methods)
  - [`matchmaker:addToPoolAsync`](#matchmakeraddtopoolasyncdata)
  - [`matchmaker:removeFromPoolAsync`](#matchmakerremovefrompoolasyncticketid)
  - [`matchmaker:getStats`](#matchmakergetstats)
  - [`matchmaker:unregisterAsync`](#matchmakerunregisterasync)
- [Types](#types)
  - [`MatchmakerOptions`](#matchmakeroptions)
  - [`MatchFunction`](#matchfunction)
  - [`Ticket`](#ticket)
  - [`MatchProposal`](#matchproposal)
  - [`Match`](#match)
  - [`FailureReason`](#failurereason)
  - [`LogLevel`](#loglevel)
  - [`Stats`](#stats)

## Module functions

<a id="registerasync"></a>

### `QueueBasedMatchmaking.registerAsync(poolName, options)`

```lua
QueueBasedMatchmaking.registerAsync(poolName: string, options: MatchmakerOptions): Matchmaker
```

Call `registerAsync` on every server that needs to add tickets, remove tickets, or read pool stats. Returns a [`Matchmaker`](#matchmaker-methods) that provides those methods for the pool.

| Parameter | Type | Description |
| --- | --- | --- |
| `poolName` | `string` | 1 to 30 characters. |
| `options` | [`MatchmakerOptions`](#matchmakeroptions) | Configuration for the matchmaker. See [`MatchmakerOptions`](#matchmakeroptions). |

Throws if `poolName` or `options` is invalid, or if this server already registered `poolName` and hasn't finished unregistering it.

Servers with a different [`MatchmakingType`](https://create.roblox.com/docs/reference/engine/enums/MatchmakingType) use separate pools, even with the same `poolName`.

<a id="getmatchasync"></a>

### `QueueBasedMatchmaking.getMatchAsync(matchId)`

```lua
QueueBasedMatchmaking.getMatchAsync(matchId: string): Match
```

Returns the [`Match`](#match) for `matchId`. Works on any server, including one that never called `registerAsync`. Throws if the match isn't found or if a MemoryStore read fails. The library keeps each match for 5 minutes.

## Matchmaker methods

A `Matchmaker` is a server's interface to a pool. Use it to add tickets, remove tickets, read pool stats, and unregister the pool.

<a id="addtopoolasync"></a>

### `matchmaker:addToPoolAsync(data)`

```lua
matchmaker:addToPoolAsync(data: { [string]: any }?): Ticket
```

Creates a ticket in the pool containing `data` and returns it. If `data` is `nil`, it defaults to `{}`. The returned [`Ticket`](#ticket) is immutable.

Throws if `data` is invalid or over 31 KB, if the pool is unregistered, or on internal errors.

<a id="removefrompoolasync"></a>

### `matchmaker:removeFromPoolAsync(ticketId)`

```lua
matchmaker:removeFromPoolAsync(ticketId: string): boolean
```

Cancels a waiting ticket added by this server. This server runs `onTicketFailed` with `"Removed"` before the call returns.

Does nothing and returns `false` if this server doesn't have a waiting ticket with that ID, for example after the ticket matches, expires, or was added by another server. If sending the removal fails, this method throws and the ticket stays in the pool.

> [!NOTE]
> A removal may be processed after the ticket has already matched. When this happens, this server skips `onMatchFound` for that ticket, and the other servers in the match play without that ticket's players.

<a id="getstats"></a>

### `matchmaker:getStats()`

```lua
matchmaker:getStats(): Stats?
```

Returns the pool's immutable [`Stats`](#stats), refreshed about every 10 seconds. Returns `nil` if this server hasn't received stats yet.

<a id="unregisterasync"></a>

### `matchmaker:unregisterAsync()`

```lua
matchmaker:unregisterAsync()
```

Closes the matchmaker and yields until it has closed. You can then register the pool name again. Matchmakers close on their own at server shutdown.

After you call `unregisterAsync`:

- This server's tickets stay in the pool, and `onMatchFound` and `"Expired"` `onTicketFailed` callbacks stop running.
- `addToPoolAsync` throws. `removeFromPoolAsync` still works on waiting tickets added by this server and still runs `onTicketFailed` with `"Removed"`.

## Types

### `MatchmakerOptions`

| Field | Type | Default | Description |
| --- | --- | --- | --- |
| `matchFunction` | [`MatchFunction`](#matchfunction) | required | User-defined function that groups waiting [`Ticket`](#ticket) tables into [`MatchProposal`](#matchproposal) tables. |
| `onMatchFound` | `(ticket: Ticket, match: Match) -> ()` | none | Runs once for each ticket added by this server in the match and is not retried on error. Handle retries and fallback logic inside this function. Both `ticket` and `match` are immutable. |
| `onTicketFailed` | `(ticket: Ticket, reason: FailureReason) -> ()` | none | Runs once when a ticket added by this server leaves the pool without a match and is not retried on error. Handle retries and fallback logic inside this function. `ticket` is immutable. |
| `tickIntervalSeconds` | `number` | `2` | Seconds between ticks. Must be above 0 and at most 10. |
| `ticketDurationSeconds` | `number` | `300` | Seconds a ticket waits before it expires. Must be above 0 and at most 2147482. |
| `logLevel` | [`LogLevel`](#loglevel) | `"Warn"` | The least severe log to write. Must be `"Info"`, `"Warn"`, or `"None"`. |

> [!NOTE]
> The matchmaker reads the `options` table live, so assigning to its fields updates the pool without a restart. Invalid assignments throw without changing the previous value, and assigning `nil` to an optional field resets it to its default.

### `MatchFunction`

```lua
type MatchFunction = (live: { Ticket }) -> { MatchProposal }
```

The library calls `matchFunction` every `tickIntervalSeconds` whenever at least one ticket is waiting in the pool. See [Architecture](architecture.md) for details. `live` holds every waiting [`Ticket`](#ticket) in no particular order, and each ticket is immutable. Return an array of [`MatchProposal`](#matchproposal) tables.

After `matchFunction` returns on each tick:

1. If `matchFunction` errors or returns a non-table value, the tick makes no matches.
2. Otherwise, the library validates each returned proposal in order and skips any invalid proposal. A proposal is valid when:
   - `tickets` is a nonempty array and `matchData` is a JSON-serializable table.
   - Every entry in `tickets` is an exact ticket table from `live`, not a copy.
   - No ticket appears twice in the same proposal or in an earlier valid proposal from the same tick.
   - No ticket has expired.
   - The resulting [`Match`](#match) fits in 32 KB as JSON.
3. Each valid proposal is published as a [`Match`](#match). Its tickets are removed from the pool, `onMatchFound` runs on each ticket's owning server, and [`getMatchAsync`](#getmatchasync) can read the match.
4. Tickets from invalid proposals stay in the pool for the next tick.

See [Writing a match function](writing-a-match-function.md) for performance and design tips.

### `Ticket`

```lua
type Ticket = {
	id: string, -- A Base64-encoded 8-byte random ID.
	createdAtMs: number,
	durationSeconds: number, -- The ticketDurationSeconds it was added with.
	data: { [string]: any },
}
```

### `MatchProposal`

```lua
type MatchProposal = {
	tickets: { Ticket },
	matchData: { [string]: any },
}
```

Returned in an array by [`MatchFunction`](#matchfunction) to propose a match.

### `Match`

```lua
type Match = {
	matchId: string, -- A GUID.
	ticketIds: { string },
	matchData: { [string]: any },
}
```

Created from a valid [`MatchProposal`](#matchproposal) with a generated `matchId` and the `id` of each ticket in `proposal.tickets`.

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

### `Stats`

```lua
type Stats = {
	lobbyCount: number, -- Servers with waiting tickets.
	ticketCount: number, -- Waiting tickets.
	ticketsEnqueuedPerSecond: number?,
}
```
