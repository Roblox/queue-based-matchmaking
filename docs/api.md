# API reference

- [Module functions](#module-functions)
- [Matchmaker methods](#matchmaker-methods)
- [Types](#types)

## Module functions

<a id="registerasync"></a>

<details>
 <summary><code><b>QueueBasedMatchmaking.registerAsync</b>(poolName: string, options: MatchmakerOptions): Matchmaker</code></summary>
 <br>

> Registers this server with `poolName` and returns a [`Matchmaker`](#matchmaker-methods) for that pool. Call `registerAsync` on every server that adds tickets, removes tickets, or reads pool stats.
>
> Servers with different [`MatchmakingType`](https://create.roblox.com/docs/reference/engine/enums/MatchmakingType) values use separate pools, even when they pass the same `poolName`.
>
> Throws if `poolName` or `options` is invalid, or if this server already registered `poolName` and has not finished unregistering it.

**Parameters**

> | Parameter | Type | Description |
> | --- | --- | --- |
> | `poolName` | `string` | 1 to 30 characters. |
> | `options` | [`MatchmakerOptions`](#matchmakeroptions) | Configuration for the matchmaker. |

**Returns**

> [`Matchmaker`](#matchmaker-methods)

</details>

<a id="getmatchasync"></a>

<details>
 <summary><code><b>QueueBasedMatchmaking.getMatchAsync</b>(matchId: string): Match</code></summary>
 <br>

> Returns the [`Match`](#match) for `matchId` from any server, including servers that never called `registerAsync`. The module keeps each match for 5 minutes.
>
> Throws if no match exists for `matchId` or reading the match fails.

**Parameters**

> | Parameter | Type | Description |
> | --- | --- | --- |
> | `matchId` | `string` | The match GUID. |

**Returns**

> [`Match`](#match)

</details>

## Matchmaker methods

A `Matchmaker` is a server's interface to a pool. Use it to add tickets, remove tickets, read pool stats, and unregister the pool.

<a id="addtopoolasync"></a>

<details>
 <summary><code><b>matchmaker:addToPoolAsync</b>(data: { [string]: any }): Ticket</code></summary>
 <br>

> Creates a [`Ticket`](#ticket) in the pool with `data` and returns it.
>
> Throws if `data` is not a JSON-serializable table, if `data` exceeds 31 KB as JSON, if the pool is unregistered, or if an internal error occurs.

**Parameters**

> | Parameter | Type | Description |
> | --- | --- | --- |
> | `data` | `{ [string]: any }` | JSON-serializable table, at most 31 KB as JSON. |

**Returns**

> [`Ticket`](#ticket)

</details>

<a id="removefrompoolasync"></a>

<details>
 <summary><code><b>matchmaker:removeFromPoolAsync</b>(ticketId: string): boolean</code></summary>
 <br>

> Cancels a waiting ticket that this server added and returns `true`. Before the call returns, this server runs `onTicketFailed` with `"Removed"`.
>
> Returns `false` and does nothing if this server has no waiting ticket with `ticketId`, such as when the ticket already matched, expired, or belongs to another server.
>
> The module can process a removal after the ticket already matched. In that case, this server skips `onMatchFound` for that ticket, and the other servers in the match continue without that ticket's players.
>
> If sending the removal fails, `removeFromPoolAsync` throws and the ticket stays in the pool.

**Parameters**

> | Parameter | Type | Description |
> | --- | --- | --- |
> | `ticketId` | `string` | ID of the waiting ticket to cancel. |

**Returns**

> `boolean`

</details>

<a id="getstats"></a>

<details>
 <summary><code><b>matchmaker:getStats</b>(): Stats?</code></summary>
 <br>

> Returns the pool's [`Stats`](#stats), refreshed about every 10 seconds. Returns `nil` if this server has not received stats yet.

**Returns**

> [`Stats`](#stats)`?`

</details>

<a id="unregisterasync"></a>

<details>
 <summary><code><b>matchmaker:unregisterAsync</b>(): ()</code></summary>
 <br>

> Closes the matchmaker and yields until cleanup finishes. After `unregisterAsync` returns, you can register the same `poolName` again. Matchmakers close automatically when the server shuts down.
>
> After you call `unregisterAsync`:
>
> - This server's tickets stay in the pool, and this server stops running `onMatchFound` and `"Expired"` `onTicketFailed` callbacks.
> - `addToPoolAsync` throws. `removeFromPoolAsync` still cancels waiting tickets that this server added and runs `onTicketFailed` with `"Removed"`.

</details>

## Types

<a id="matchmakeroptions"></a>

<details>
 <summary><code><b>MatchmakerOptions</b></code></summary>
 <br>

> The matchmaker reads the `options` table live, so assigning to its fields updates the pool without a restart. Invalid assignments throw and leave the previous value unchanged. Assigning `nil` to an optional field resets it to its default.

**Fields**

> | Field | Type | Default | Description |
> | --- | --- | --- | --- |
> | `matchFunction` | [`MatchFunction`](#matchfunction) | required | User-defined function that groups waiting [`Ticket`](#ticket) tables into [`MatchProposal`](#matchproposal) tables. |
> | `onMatchFound` | `(ticket: Ticket, match: Match) -> ()` | none | Runs once for each ticket that this server added to the match. The module does not retry errors, so handle retries and fallbacks inside this callback. |
> | `onTicketFailed` | `(ticket: Ticket, reason: FailureReason) -> ()` | none | Runs once when a ticket that this server added leaves the pool without a match. The module does not retry errors, so handle retries and fallbacks inside this callback. |
> | `tickIntervalSeconds` | `number` | `2` | Seconds from the start of one tick to the start of the next. If a tick takes longer, the next one starts right away. Must be greater than 0 and at most 60. |
> | `ticketDurationSeconds` | `number` | `300` | Seconds a ticket waits before it expires. Must be greater than 0 and at most 2147482. |
> | `logLevel` | [`LogLevel`](#loglevel) | `"Warn"` | Minimum log severity to write. Must be `"Info"`, `"Warn"`, or `"None"`. |

</details>

<a id="matchfunction"></a>

<details>
 <summary><code><b>MatchFunction</b></code> <code>(live: { Ticket }, added: { Ticket }, removed: { Ticket }) -&gt; { MatchProposal }</code></summary>
 <br>

> ```luau
> type MatchFunction = (live: { Ticket }, added: { Ticket }, removed: { Ticket }) -> { MatchProposal }
> ```
>
> The module calls `matchFunction` every `tickIntervalSeconds`. See [Architecture](architecture.md) for details. `live` holds every waiting [`Ticket`](#ticket) in no guaranteed order. Return an array of [`MatchProposal`](#matchproposal) tables.
>
> `added` and `removed` hold the tickets added to and removed from the pool since this server's previous tick, including matched tickets.
>
> After `matchFunction` returns on each tick:
>
> 1. If `matchFunction` errors or returns a non-table value, the tick makes no matches.
> 2. Otherwise, the module validates each returned proposal in order and skips any invalid proposal. A proposal is valid when all of these conditions hold:
>    - `tickets` is a nonempty array and `matchData` is a JSON-serializable table.
>    - Every entry in `tickets` is an exact ticket table from `live`, not a copy.
>    - No ticket appears twice in the same proposal or in an earlier valid proposal from the same tick.
>    - No ticket has expired.
>    - The resulting [`Match`](#match) fits within 32 KB as JSON.
> 3. The module publishes each valid proposal as a [`Match`](#match), removes its tickets from the pool, runs `onMatchFound` on each ticket's owning server, and makes the match readable through [`getMatchAsync`](#getmatchasync).
> 4. Tickets from invalid proposals stay in the pool for the next tick.
>
> See [Writing a match function](writing-a-match-function.md) for performance and design guidance.

</details>

<a id="ticket"></a>

<details>
 <summary><code><b>Ticket</b></code></summary>
 <br>

> ```luau
> type Ticket = {
> 	id: string, -- A Base64-encoded 8-byte random ID.
> 	createdAtMs: number, -- Unix timestamp in milliseconds when the ticket was created.
> 	durationSeconds: number, -- The ticketDurationSeconds it was added with.
> 	data: { [string]: any }, -- Developer-defined data passed to addToPoolAsync.
> }
> ```
>
> Tickets are immutable.

</details>

<a id="matchproposal"></a>

<details>
 <summary><code><b>MatchProposal</b></code></summary>
 <br>

> ```luau
> type MatchProposal = {
> 	tickets: { Ticket }, -- Exact Ticket tables from live to group into this match.
> 	matchData: { [string]: any }, -- Developer-defined data for the proposed match.
> }
> ```

</details>

<a id="match"></a>

<details>
 <summary><code><b>Match</b></code></summary>
 <br>

> ```luau
> type Match = {
> 	matchId: string, -- A GUID for the match.
> 	ticketIds: { string }, -- IDs of the tickets in the match.
> 	matchData: { [string]: any }, -- Developer-defined data from the MatchProposal.
> }
> ```
>
> The module creates a `Match` from each valid [`MatchProposal`](#matchproposal). It generates a `matchId` and records the `id` of each ticket in `proposal.tickets`. Matches passed to `onMatchFound` are immutable.

</details>

<a id="failurereason"></a>

<details>
 <summary><code><b>FailureReason</b></code> <code>"Expired" | "Removed"</code></summary>
 <br>

> ```luau
> type FailureReason = "Expired" | "Removed"
> ```

**Values**

> | Reason | Meaning |
> | --- | --- |
> | `"Expired"` | The ticket waited `ticketDurationSeconds` without a match. |
> | `"Removed"` | This server removed the ticket with `removeFromPoolAsync`. |

</details>

<a id="loglevel"></a>

<details>
 <summary><code><b>LogLevel</b></code> <code>"Info" | "Warn" | "None"</code></summary>
 <br>

> ```luau
> type LogLevel = "Info" | "Warn" | "None"
> ```
>
> Logs go through `LogService` under `QueueBasedMatchmaking` and count toward your log quota. `"Info"` logs every tick and ticket. `"Warn"` logs only warnings. `"None"` disables logging.

</details>

<a id="stats"></a>

<details>
 <summary><code><b>Stats</b></code></summary>
 <br>

> ```luau
> type Stats = {
> 	lobbyCount: number, -- Number of servers with waiting tickets.
> 	ticketCount: number, -- Number of waiting tickets.
> 	ticketsEnqueuedPerSecond: number?, -- Rate of tickets enqueued per second.
> }
> ```
>
> Stats tables are immutable.

</details>
