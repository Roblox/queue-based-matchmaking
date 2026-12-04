# Writing a match function

Guidelines and patterns for writing `matchFunction` in QueueBasedMatchmaking. For signatures, limits, and types, read the [API reference](api.md).

- [Tick budget and constraints](#tick-budget-and-constraints)
- [Indexing tickets from `live`](#indexing-tickets-from-live)
- [Common patterns](#common-patterns)
- [Backfill running matches](#backfill-running-matches)
- [Local testing](#local-testing)

## Tick budget and constraints

The leader runs `matchFunction` each tick and renews its 30-second lease after the tick finishes. That 30-second window also covers sleeping for `tickIntervalSeconds`, draining ingest queues, writing match partitions, archiving notifications, and MemoryStore retries. Do not let `matchFunction` get close to 30 seconds. Aim for a few milliseconds so the leader does not lose its lease, drop that tick's matches, and trigger a new election.

Key constraints and guidelines for `matchFunction`:

- Avoid yielding or network calls. Putting needed values in `ticket.data` keeps ticks fast and avoids delaying other waiting tickets.
- Do not write to tickets. Ticket tables are frozen, so a write throws and drops every match in that tick.
- Return the exact ticket tables from `live`. The leader drops proposals with copies, duplicates, or expired tickets.
- Handle malformed tickets without throwing. An uncaught error produces no matches until that ticket expires.

## Indexing tickets from `live`

`live` is an unordered array of every waiting ticket. For larger pools, you can persist a sorted index on the leader, check whether each ticket is already stored, prune tickets that left `live`, and match directly from the sorted list:

```lua
-- Persisted on the leader across ticks.
local indexed: { [string]: any } = {}
local sorted: { any } = {}

local function matchFunction(live)
	local seen, changed = {}, false
	for _, ticket in live do
		seen[ticket.id] = true
		if not indexed[ticket.id] then
			indexed[ticket.id] = ticket
			table.insert(sorted, ticket)
			changed = true
		end
	end

	for i = #sorted, 1, -1 do
		if not seen[sorted[i].id] then
			indexed[sorted[i].id] = nil
			table.remove(sorted, i)
		end
	end
	if changed then
		table.sort(sorted, function(a, b)
			return (a.data.skill or 0) < (b.data.skill or 0)
		end)
	end

	local proposals, i = {}, 1
	while i < #sorted do
		local a, b = sorted[i], sorted[i + 1]
		if (b.data.skill or 0) - (a.data.skill or 0) <= 100 then
			table.insert(proposals, { tickets = { a, b }, matchData = {} })
			i += 2
		else
			i += 1
		end
	end
	return proposals
end
```

Only the current leader holds `indexed` and `sorted`. Syncing against `live` on each tick removes matched, expired, and canceled tickets and rebuilds the index after a leader handover.

## Common patterns

Depending on your game, match functions often combine patterns like these:

- **Widening over wait time.** A capped linear widen works well for continuous limits such as skill gap. A step schedule fits discrete rules such as region tiers or minimum player counts.
- **Choosing whose wait controls a rule.** Anchor wait fits general skill ranges. `math.min(waitA, waitB)` protects both sides for rules like cross-region play. `math.max(waitA, waitB)` fits soft cooldowns like repeat-opponent avoidance.
- **Anchoring on the oldest ticket or scarce side.** Sorting by `ticket.data.queuedAtMs or ticket.createdAtMs` with `ticket.id` as a tie-breaker prioritizes long waits. In asymmetric modes such as 1v4 or [backfill](#backfill-running-matches), starting from the scarce side avoids wasted scans.
- **Multi-mode queuing in one pool.** Storing a `modes` list in `ticket.data` inside one pool avoids the race where two pools match the same party in one tick.
- **Role checks while filling.** With multi-select roles, checking feasibility after each addition keeps partial groups seatable.
- **Party-preserving team splits.** For small matches such as 3v3 or 5v5, scoring every party-preserving split on skill gap, role fit, and premade balance lets you pick the lowest cost. For mixed-skill parties, weighting toward the highest-rated member reduces skill skew.
- **Flexible match sizes.** Low-supply queues can lower required player counts on a step schedule, start partial matches after a timeout, or fill empty slots with bots via `botCount` in `matchData`.
- **Match decisions in `matchData`.** Writing teams, roles, map, mode, bot count, or host server ID into `matchData` lets the destination server read them with [`getMatchAsync`](api.md#queuebasedmatchmakinggetmatchasyncmatchid) instead of trusting client teleport data.

```lua
local function widen(start: number, perSecond: number, cap: number, waitSeconds: number): number
	return math.min(start + perSecond * waitSeconds, cap)
end

-- steps sorted ascending, for example { { after = 0, value = 0 }, { after = 30, value = 1 } }
local function step(steps: { { after = number, value = number } }, waitSeconds: number): number
	local value = steps[1].value
	for _, entry in steps do
		if waitSeconds >= entry.after then
			value = entry.value
		end
	end
	return value
end
```

On the destination match server, read `matchData` by `matchId`:

```lua
local ok, match = pcall(QueueBasedMatchmaking.getMatchAsync, matchId)
if ok then
	loadMap(match.matchData.map)
end
```

## Backfill running matches

A running match server can add a seat ticket for open slots when a player leaves or never arrives. Two common setups:

- **One shared pool.** Seat tickets and player tickets share a pool, and `matchFunction` fills open seats before forming new matches. This avoids double-matching and uses less quota.
- **A separate `"backfill"` pool.** Useful when backfill needs its own options. Lobbies queue solo players in both pools, cancel the other ticket on match, and teleport only if `removeFromPoolAsync` returns `true`.

Because a cancellation can race with a tick, these safeguards help:

- Include a `closesAtMs` deadline in `ticket.data` and skip expired seats in `matchFunction`.
- Call `removeFromPoolAsync` when backfill closes and in `game:BindToClose`.
- Allow partial fills and add a new seat ticket for remaining slots.
- Let players opt out with a `joinInProgress` flag in `ticket.data`.

```lua
-- Seat ticket:   { seats = 2, serverId = game.PrivateServerId, closesAtMs = cutoffMs }
-- Player ticket: { userIds = { 101 }, joinInProgress = true }
local function matchSeatsFirst(live, nowMs: number)
	local seats, players = {}, {}
	for _, ticket in live do
		if ticket.data.seats and nowMs < (ticket.data.closesAtMs or 0) then
			table.insert(seats, ticket)
		elseif ticket.data.joinInProgress then
			table.insert(players, ticket)
		end
	end

	local proposals, used = {}, {}
	for _, seat in seats do
		local group, filled = { seat }, 0
		for _, ticket in players do
			local size = #ticket.data.userIds
			if not used[ticket.id] and filled + size <= seat.data.seats then
				table.insert(group, ticket)
				used[ticket.id] = true
				filled += size
				if filled == seat.data.seats then
					break
				end
			end
		end
		if filled > 0 then
			table.insert(proposals, {
				tickets = group,
				matchData = { backfill = true, reservedServerId = seat.data.serverId },
			})
		end
	end
	return proposals, used
end
```

When `onMatchFound` runs with `match.matchData.backfill == true`, teleport the player with `teleportOptions.ReservedServerId = match.matchData.reservedServerId`. On the match server, clear the old seat ticket and add a new one if slots remain.

## Local testing

You can test `matchFunction` locally in Studio or Jest with frozen synthetic tickets to verify changes before rollout. Useful cases include empty pools, single tickets, malformed data, mixed ticket versions during a schema change, expired tickets, and large pools. In live servers, logs warn on `dropping match` and `matchFunction errored`.

```lua
-- Copied from src/Types.luau in QueueBasedMatchmaking.
type Ticket = {
	id: string,
	createdAtMs: number,
	durationSeconds: number,
	data: { [string]: any },
}

local function deepFreeze(t: any): any
	if type(t) == "table" and not table.isfrozen(t) then
		for _, v in t do
			deepFreeze(v)
		end
		table.freeze(t)
	end
	return t
end

local function makeTicket(id: string, createdAtMs: number, data: { [string]: any }): Ticket
	local ticket: Ticket = { id = id, createdAtMs = createdAtMs, durationSeconds = 300, data = data }
	return deepFreeze(ticket)
end

local nowMs = DateTime.now().UnixTimestampMillis
local live: { Ticket } = {
	makeTicket("old", nowMs - 20_000, { skill = 1200 }),
	makeTicket("new", nowMs - 5_000, { skill = 1240, region = "US" }),
	makeTicket("bad", nowMs - 1_000, {}),
}

local startedAt = os.clock()
assert(#matchFunction(live) == 1)
assert(os.clock() - startedAt < 0.05)
```
