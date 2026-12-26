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
 <summary><code><b>matchmaker:addToPoolAsync</b>(playerData: { [UserId]: { [string]: any } }, ticketData: { [string]: any }): Ticket</code></summary>
 <br>

> Creates a [`Ticket`](#ticket) in the pool with `playerData` and `ticketData` and returns it.
>
> Throws if `ticketData` or `playerData` is not a JSON-serializable table, if `playerData` is not keyed by `UserId`, if a player in `playerData` is not on this server, if the ticket exceeds 31 KB as JSON, if the pool is unregistered, or if an internal error occurs.

**Parameters**

> | Parameter | Type | Description |
> | --- | --- | --- |
> | `playerData` | `{ [UserId]: { [string]: any } }` | A JSON-serializable table for each player on the ticket, keyed by [`UserId`](#userid). Every player must be on this server. Can be empty. |
> | `ticketData` | `{ [string]: any }` | JSON-serializable table for the ticket as a whole. |

**Returns**

> [`Ticket`](#ticket)

</details>

<a id="removefrompoolasync"></a>

<details>
 <summary><code><b>matchmaker:removeFromPoolAsync</b>(ticketId: string): ()</code></summary>
 <br>

> Requests to cancel a waiting ticket that this server added. Once the ticket is cancelled, this server runs `onTicketFailed` with `"Cancelled"`. If the ticket has already matched, this server runs `onMatchFound` instead.
>
> Throws if this server has no waiting ticket with `ticketId`, or if sending the removal fails.

**Parameters**

> | Parameter | Type | Description |
> | --- | --- | --- |
> | `ticketId` | `string` | ID of the waiting ticket to cancel. |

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

> Closes the matchmaker and yields until cleanup finishes. After `unregisterAsync` returns, you can register the same `poolName` again.
>
> After you call `unregisterAsync`:
>
> - This server's tickets with players are removed as if the players left. See [`PlayerLeaveBehavior`](#playerleavebehavior). Its other tickets stay in the pool.
> - This server stops running `onMatchFound` and `onTicketFailed`.
> - `addToPoolAsync` throws. `removeFromPoolAsync` still cancels this server's tickets that stayed in the pool, but doesn't run `onTicketFailed`.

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
> | `matchFunction` | `(live: { Ticket }) -> { MatchProposal }` | required | User-defined function that groups waiting [`Ticket`](#ticket) tables into [`MatchProposal`](#matchproposal) tables. |
> | `onMatchFound` | `(matchId: string, ticket: Ticket) -> ()` | none | Runs once for each ticket that this server added to the match. Call [`getMatchAsync`](#getmatchasync) with `matchId` to read the match. The module does not retry errors, so handle retries and fallbacks inside this callback. |
> | `onTicketFailed` | `(ticket: Ticket, reason: FailureReason) -> ()` | none | Runs once when a ticket that this server added leaves the pool without a match. The module does not retry errors, so handle retries and fallbacks inside this callback. |
> | `tickIntervalSeconds` | `number` | `2` | Seconds from the start of one tick to the start of the next. If a tick takes longer, the next one starts right away. Must be greater than 0 and at most 60. |
> | `ticketDurationSeconds` | `number` | `300` | Seconds a ticket waits before it expires. Must be greater than 0 and at most 2147482. |
> | `logLevel` | [`LogLevel`](#loglevel) | `"Warn"` | Minimum log severity to write. Must be `"Info"`, `"Warn"`, or `"None"`. |
> | `playerLeaveBehavior` | [`PlayerLeaveBehavior`](#playerleavebehavior) | `"RemoveTicket"` | What happens to a ticket when one of its players leaves this server, including when the pool is unregistered. Must be `"RemoveTicket"` or `"None"`. |

**`matchFunction`**

> The module calls `matchFunction` every `tickIntervalSeconds` when at least one ticket waits in the pool. See [Architecture](architecture.md) for details. `live` holds every waiting [`Ticket`](#ticket) in no guaranteed order. Return an array of [`MatchProposal`](#matchproposal) tables.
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
> 	data: { [string]: any }, -- The ticketData passed to addToPoolAsync.
> 	playerData: { [UserId]: { [string]: any } }, -- Each player's data passed to addToPoolAsync, by UserId.
> }
> ```
>
> Tickets are immutable.

</details>

<a id="userid"></a>

<details>
 <summary><code><b>UserId</b></code> <code>number</code></summary>
 <br>

> ```luau
> type UserId = number
> ```
>
> A player's [`Player.UserId`](https://create.roblox.com/docs/reference/engine/classes/Player#UserId).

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
> The module creates a `Match` from each valid [`MatchProposal`](#matchproposal). It generates a `matchId` and records the `id` of each ticket in `proposal.tickets`. Matches are immutable.

</details>

<a id="failurereason"></a>

<details>
 <summary><code><b>FailureReason</b></code> <code>"Expired" | "Cancelled" | "PlayerLeft"</code></summary>
 <br>

> ```luau
> type FailureReason = "Expired" | "Cancelled" | "PlayerLeft"
> ```

**Values**

> | Reason | Meaning |
> | --- | --- |
> | `"Expired"` | The ticket waited `ticketDurationSeconds` without a match. |
> | `"Cancelled"` | This server cancelled the ticket with `removeFromPoolAsync`. |
> | `"PlayerLeft"` | A player on the ticket left this server. See [`PlayerLeaveBehavior`](#playerleavebehavior). |

</details>

<a id="playerleavebehavior"></a>

<details>
 <summary><code><b>PlayerLeaveBehavior</b></code> <code>"RemoveTicket" | "None"</code></summary>
 <br>

> ```luau
> type PlayerLeaveBehavior = "RemoveTicket" | "None"
> ```
>
> What happens to a ticket this server added when a player in its `playerData` leaves this server.

**Values**

> | Behavior | Meaning |
> | --- | --- |
> | `"RemoveTicket"` | The ticket is removed, and `onTicketFailed` runs with `"PlayerLeft"`. |
> | `"None"` | The ticket stays in the pool. |

**`"RemoveTicket"`**

> - A ticket with several players is removed when any one of them leaves.
> - The player who left is no longer in `Players` when `onTicketFailed` runs.
> - `addToPoolAsync` throws if a player on the ticket leaves before the ticket is created.
> - [`unregisterAsync`](#unregisterasync) removes every ticket with players, without running `onTicketFailed`.
> - Players leave when the server shuts down. The module tries to remove their tickets then, but the server can close before the removals are sent.
> - A teleport is a leave.
> - A change to the option applies to players who leave afterward, not to players who already left.
> - If the removal can't be sent, the ticket stays in the pool until it matches or expires.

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
