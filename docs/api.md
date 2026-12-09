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

Registers this server with `poolName` and returns a [`Matchmaker`](#matchmaker-methods) for that pool. Call `registerAsync` on every server that adds tickets, removes tickets, or reads pool stats.

| Parameter | Type | Description |
| --- | --- | --- |
| `poolName` | `string` | 1 to 30 characters. |
| `options` | [`MatchmakerOptions`](#matchmakeroptions) | Configuration for the matchmaker. |

Throws if `poolName` or `options` is invalid, or if this server already registered `poolName` and has not finished unregistering it.

Servers with different [`MatchmakingType`](https://create.roblox.com/docs/reference/engine/enums/MatchmakingType) values use separate pools, even when they pass the same `poolName`.

<a id="getmatchasync"></a>

### `QueueBasedMatchmaking.getMatchAsync(matchId)`

```lua
QueueBasedMatchmaking.getMatchAsync(matchId: string): Match
```

Returns the [`Match`](#match) for `matchId` from any server, including servers that never called `registerAsync`. The library keeps each match for 5 minutes. Throws if no match exists for `matchId` or reading the match fails.

## Matchmaker methods

A `Matchmaker` is a server's interface to a pool. Use it to add tickets, remove tickets, read pool stats, and unregister the pool.

<a id="addtopoolasync"></a>

### `matchmaker:addToPoolAsync(data)`

```lua
matchmaker:addToPoolAsync(data: { [string]: any }): Ticket
```

Creates an immutable [`Ticket`](#ticket) in the pool with `data` and returns it.

Throws if `data` is not a JSON-serializable table, if `data` exceeds 31 KB as JSON, if the pool is unregistered, or if an internal error occurs.

<a id="removefrompoolasync"></a>

### `matchmaker:removeFromPoolAsync(ticketId)`

```lua
matchmaker:removeFromPoolAsync(ticketId: string): boolean
```

Cancels a waiting ticket that this server added and returns `true`. Before the call returns, this server runs `onTicketFailed` with `"Removed"`.

Returns `false` and does nothing if this server has no waiting ticket with `ticketId`, such as when the ticket already matched, expired, or belongs to another server. If sending the removal fails, `removeFromPoolAsync` throws and the ticket stays in the pool.

> [!NOTE]
> The leader can process a removal after the ticket already matched. In that case, this server skips `onMatchFound` for that ticket, and the other servers in the match continue without that ticket's players.

<a id="getstats"></a>

### `matchmaker:getStats()`

```lua
matchmaker:getStats(): Stats?
```

Returns the pool's immutable [`Stats`](#stats), which the leader refreshes about every 10 seconds. Returns `nil` if this server has not received stats yet.

<a id="unregisterasync"></a>

### `matchmaker:unregisterAsync()`

```lua
matchmaker:unregisterAsync()
```

Closes the matchmaker and yields until cleanup finishes. After `unregisterAsync` returns, you can register the same `poolName` again. Matchmakers close automatically when the server shuts down.

After you call `unregisterAsync`:

- This server's tickets stay in the pool, and this server stops running `onMatchFound` and `"Expired"` `onTicketFailed` callbacks.
- `addToPoolAsync` throws. `removeFromPoolAsync` still cancels waiting tickets that this server added and runs `onTicketFailed` with `"Removed"`.

## Types

### `MatchmakerOptions`

| Field | Type | Default | Description |
| --- | --- | --- | --- |
| `matchFunction` | [`MatchFunction`](#matchfunction) | required | User-defined function that groups waiting [`Ticket`](#ticket) tables into [`MatchProposal`](#matchproposal) tables. |
| `onMatchFound` | `(ticket: Ticket, match: Match) -> ()` | none | Runs once for each ticket that this server added to the match. The library does not retry errors, so handle retries and fallbacks inside this callback. Both `ticket` and `match` are immutable. |
| `onTicketFailed` | `(ticket: Ticket, reason: FailureReason) -> ()` | none | Runs once when a ticket that this server added leaves the pool without a match. The library does not retry errors, so handle retries and fallbacks inside this callback. `ticket` is immutable. |
| `tickIntervalSeconds` | `number` | `2` | Seconds between ticks. Must be greater than 0 and at most 10. |
| `ticketDurationSeconds` | `number` | `300` | Seconds a ticket waits before it expires. Must be greater than 0 and at most 2147482. |
| `logLevel` | [`LogLevel`](#loglevel) | `"Warn"` | Minimum log severity to write. Must be `"Info"`, `"Warn"`, or `"None"`. |

> [!NOTE]
> The matchmaker reads the `options` table live, so assigning to its fields updates the pool without a restart. Invalid assignments throw and leave the previous value unchanged. Assigning `nil` to an optional field resets it to its default.

### `MatchFunction`

```lua
type MatchFunction = (live: { Ticket }) -> { MatchProposal }
```

The library calls `matchFunction` every `tickIntervalSeconds` when at least one ticket waits in the pool. See [Architecture](architecture.md) for details. `live` holds every waiting [`Ticket`](#ticket) in no guaranteed order, and each ticket is immutable. Return an array of [`MatchProposal`](#matchproposal) tables.

After `matchFunction` returns on each tick:

1. If `matchFunction` errors or returns a non-table value, the tick makes no matches.
2. Otherwise, the library validates each returned proposal in order and skips any invalid proposal. A proposal is valid when all of these conditions hold:
   - `tickets` is a nonempty array and `matchData` is a JSON-serializable table.
   - Every entry in `tickets` is an exact ticket table from `live`, not a copy.
   - No ticket appears twice in the same proposal or in an earlier valid proposal from the same tick.
   - No ticket has expired.
   - The resulting [`Match`](#match) fits within 32 KB as JSON.
3. The library publishes each valid proposal as a [`Match`](#match), removes its tickets from the pool, runs `onMatchFound` on each ticket's owning server, and makes the match readable through [`getMatchAsync`](#getmatchasync).
4. Tickets from invalid proposals stay in the pool for the next tick.

See [Writing a match function](writing-a-match-function.md) for performance and design guidance.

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

`MatchFunction` returns an array of `MatchProposal` tables to propose matches.

### `Match`

```lua
type Match = {
	matchId: string, -- A GUID.
	ticketIds: { string },
	matchData: { [string]: any },
}
```

The library creates a `Match` from each valid [`MatchProposal`](#matchproposal). It generates a `matchId` and records the `id` of each ticket in `proposal.tickets`.

### `FailureReason`

```lua
type FailureReason = "Expired" | "Removed"
```

| Reason | Meaning |
| --- | --- |
| `"Expired"` | The ticket waited `ticketDurationSeconds` without a match. |
| `"Removed"` | This server removed the ticket with `removeFromPoolAsync`. |

### `LogLevel`

```lua
type LogLevel = "Info" | "Warn" | "None"
```

Logs go through `LogService` under `QueueBasedMatchmaking` and count toward your log quota. `"Info"` logs every tick and ticket. `"Warn"` logs only warnings. `"None"` disables logging.

### `Stats`

```lua
type Stats = {
	lobbyCount: number, -- Number of servers with waiting tickets.
	ticketCount: number, -- Number of waiting tickets.
	ticketsEnqueuedPerSecond: number?, -- Rate of tickets enqueued per second.
}
```
