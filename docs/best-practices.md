# Best practices

Guidelines and patterns for running QueueBasedMatchmaking in a live experience. For signatures, limits, and types, read the [API reference](api.md). For match function design, indexing, backfill, and local testing, read [Writing a match function](writing-a-match-function.md).

- [Scale and quotas](#scale-and-quotas)
  - [Pool count](#pool-count)
  - [Payload sizes](#payload-sizes)
  - [Ways to reduce MemoryStore usage](#ways-to-reduce-memorystore-usage)
- [Custom metrics](#custom-metrics)
- [Live updates](#live-updates)
  - [Tune options with `ConfigService`](#tune-options-with-configservice)
  - [Replace `matchFunction` with `InsertService`](#replace-matchfunction-with-insertservice)
  - [Backward-compatible ticket and match formats](#backward-compatible-ticket-and-match-formats)
- [Player tracking](#player-tracking)
  - [Update a waiting ticket](#update-a-waiting-ticket)
  - [Server example](#server-example)

## Scale and quotas

QueueBasedMatchmaking shares your experience's [MemoryStore](https://create.roblox.com/docs/cloud-services/memory-stores#limits-and-quotas) and [MessagingService](https://create.roblox.com/docs/reference/engine/classes/MessagingService) quotas. Each pool has one leader, scales from 1 to 32 MemoryStore ingest queues, and uses one heartbeat topic plus three match topic shards.

### Pool count

Every registered pool adds fixed overhead on every server, even when idle. Keeping pool count low reduces quota usage, and you can separate modes, maps, regions, ranked tiers, rulesets, or [backfill seats](writing-a-match-function.md#backfill-running-matches) inside `matchFunction` using `ticket.data`.

Common reasons to add another pool:

- One leader hits its CPU or ingest limit.
- Two queues need different `tickIntervalSeconds` or `ticketDurationSeconds`.
- You migrate to a breaking ticket format under a new name, such as `"duel_v2"`.

### Payload sizes

Keeping `ticket.data` and `matchData` compact reduces MemoryStore traffic. A common approach is to store IDs in tickets and matches, then load full player profiles from a DataStore on the destination server.

| Payload | Hard limit | Guideline |
| --- | --- | --- |
| `ticket.data` | 31 KB as JSON | Under 1 KB. Smaller payloads give higher throughput. |
| `matchData` | 32 KB per `Match` | Under 1 KB. Smaller payloads give higher throughput. |

### Ways to reduce MemoryStore usage

If you need more quota headroom, these levers reduce request rates and memory usage:

- **Shorter `ticketDurationSeconds`.** Match history stays in MemoryStore and removal tombstones stay in leader memory for that duration. Shorter values use less memory and speed up handovers, at the trade-off of expiring waiting tickets sooner.
- **Fewer queue writes.** Adding and removing tickets only when player state changes avoids extra MemoryStore requests.
- **Server-side rate limits.** If players can trigger queuing and dequeuing themselves, per-player cooldowns on join and cancel remotes keep repeated clicks or abusive clients from exhausting quota.
- **Quota monitoring.** Watch the [MemoryStore observability dashboard](https://create.roblox.com/docs/cloud-services/memory-stores/observability) and [`matchmaker:getStats()`](api.md#matchmakergetstats). Depending on which quota is hit, exceeding limits can cause `addToPoolAsync` or `removeFromPoolAsync` to throw, delay or drop matches, fail leader lease renewals, or stop heartbeats and stats.

## Custom metrics

[`matchmaker:getStats()`](api.md#matchmakergetstats) returns `lobbyCount`, `ticketCount`, and `ticketsEnqueuedPerSecond` by default. Feel free to add your own pool-wide stats in `src/Types.luau` and compute them in `updateStats` in `src/Leader.luau`.

Stats travel inside a 1 KB `MessagingService` heartbeat message. As a guideline, keep custom fields small, under 0.5 KB as JSON, such as counts or averages. If a heartbeat exceeds 1024 bytes, `PublishAsync` fails and servers stop receiving heartbeats and stats.

```lua
-- src/Types.luau
export type Stats = {
	lobbyCount: number,
	ticketCount: number,
	ticketsEnqueuedPerSecond: number?,
	averageWaitSeconds: number?,
}
```

```lua
-- Inside updateStats in src/Leader.luau
local totalWaitMs = 0
for ticketId, poolTicket in self.pool:getTickets() do
	if not isMatched[ticketId] then
		ticketCount += 1
		totalWaitMs += math.max(nowMs - poolTicket.ticket.createdAtMs, 0)
		if not lobbyIds[poolTicket.lobbyId] then
			lobbyIds[poolTicket.lobbyId] = true
			lobbyCount += 1
		end
	end
end
-- Add alongside the existing fields on self.stats:
averageWaitSeconds = if ticketCount > 0 then (totalWaitMs / ticketCount) / 1000 else nil,
```

Every server receives your new fields from `matchmaker:getStats()` on the next heartbeat.

## Live updates

Assigning to the options table passed to `registerAsync` updates the matchmaker without a restart. See [Changing options](api.md#changing-options) for when each field takes effect. Invalid values throw and keep the old value, so wrapping assignments in `pcall` avoids uncaught errors.

### Tune options with `ConfigService`

You can use [ConfigService](https://create.roblox.com/docs/reference/engine/classes/ConfigService) to update options and match-function thresholds from Creator Hub without restarting servers:

```lua
local config = game:GetService("ConfigService"):GetConfigAsync()
local options = {
	matchFunction = matchFunction,
	tickIntervalSeconds = config:GetValue("TickIntervalSeconds") or 2,
}
local matchmaker = QueueBasedMatchmaking.registerAsync("duel", options)

config.UpdateAvailable:Connect(function()
	config:Refresh()
	pcall(function()
		options.tickIntervalSeconds = config:GetValue("TickIntervalSeconds") or 2
	end)
end)
```

`config:GetValue()` reads a local snapshot, so `matchFunction` can read thresholds every tick without network calls.

### Replace `matchFunction` with `InsertService`

You can also update `options.matchFunction` on running servers by publishing the match module as a model asset, storing its asset ID in `ConfigService`, and loading it with [InsertService](https://create.roblox.com/docs/reference/engine/classes/InsertService):

```lua
local InsertService = game:GetService("InsertService")
local currentAssetId: number? = nil

local function tryUpdateMatchFunction(options)
	local assetId = config:GetValue("MatchFunctionAssetId")
	if type(assetId) ~= "number" or assetId <= 0 or assetId == currentAssetId then
		return
	end
	local ok, model = pcall(InsertService.LoadAsset, InsertService, assetId)
	if not ok or not model then
		return
	end
	local moduleScript = model:FindFirstChildWhichIsA("ModuleScript", true)
	local reqOk, loaded = false, nil
	if moduleScript then
		reqOk, loaded = pcall(require, moduleScript)
	end
	model:Destroy()
	if reqOk and type(loaded) == "function" then
		local setOk = pcall(function()
			options.matchFunction = loaded
		end)
		if setOk then
			currentAssetId = assetId
		end
	end
end

config.UpdateAvailable:Connect(function()
	config:Refresh()
	tryUpdateMatchFunction(options)
end)
```

Things to account for with asset updates:

- Old and new match functions run side by side during rollouts, so formats need to stay backward-compatible.
- Your experience's creator or group must own the asset for `InsertService:LoadAsset` to succeed.
- Bundling a fallback `matchFunction` in your place keeps servers matching if loading fails.

### Backward-compatible ticket and match formats

During a rolling deploy or asset update, old and new servers share the pool and either version can lead. To change `ticket.data`, `matchData`, or `matchFunction` without breaking running servers:

1. Add new fields instead of renaming or removing existing ones while old servers run.
2. Default missing fields when reading tickets and `matchData` from old servers.
3. Validate required fields in `matchFunction` and skip unreadable tickets instead of throwing.
4. To rename a field or change its type, write both formats in one deploy. Once you are sure old servers and tickets are gone, delete the old fields and fallback checks to save payload space.

```lua
local function readTicket(ticket)
	local d = ticket.data
	if type(d) ~= "table" or type(d.userIds) ~= "table" or #d.userIds == 0 then
		return nil
	end
	return {
		userIds = d.userIds,
		region = if type(d.region) == "string" then d.region else "any",
		skill = if type(d.skill) == "number" then d.skill else 1000,
	}
end

local function matchFunction(live)
	local valid = {}
	for _, ticket in live do
		local parsed = readTicket(ticket)
		if parsed then
			table.insert(valid, { ticket = ticket, data = parsed })
		end
	end

	local proposals = {}
	for i = 2, #valid, 2 do
		local a, b = valid[i - 1], valid[i]
		if a.data.region == b.data.region or a.data.region == "any" or b.data.region == "any" then
			table.insert(proposals, {
				tickets = { a.ticket, b.ticket },
				-- Keep fields old servers expect alongside newly added fields.
				matchData = { map = "Arena1", mode = "duel" },
			})
		end
	end
	return proposals
end
```

For breaking changes that cannot coexist, you can register a new pool name such as `"duel_v2"` or restart all servers.

## Player tracking

QueueBasedMatchmaking tracks tickets, not players. Tickets stay in the pool after players leave or teleport, so your server code tracks which players belong to each ticket:

| What happens | What the library does | Ways to handle it |
| --- | --- | --- |
| A waiting player leaves | Nothing | Remove the ticket, then either requeue the remaining party members if `removeFromPoolAsync` returns `true` or drop the party from queue. |
| A waiting party teleports elsewhere | Nothing | Remove their ticket before teleporting, then queue them again on the destination server if they stay in queue. |
| A ticket matches | Runs `onMatchFound(ticket, match)` | Forget the ticket and teleport the players still on this server, or skip teleporting if everyone left. |
| Teleport to the match fails | Nothing | In `TeleportService.TeleportInitFailed`, requeue the player, retry the teleport, or notify them to queue again. |
| A matched player never arrives | Nothing | [Backfill](writing-a-match-function.md#backfill-running-matches) the open seat, start with fewer players, add a bot, or cancel the match. |
| A ticket expires or is removed | Runs `onTicketFailed(ticket, reason)` | Requeue the remaining players or notify them, skipping tickets your own code already removed. |
| The server shuts down | Leaves tickets in the pool and closes the matchmaker | Cancel waiting tickets in `game:BindToClose`, or let them expire on their own. |
| The server crashes | Nothing | Handle no-shows on destination match servers, such as starting after a timeout or [backfilling](writing-a-match-function.md#backfill-running-matches) open seats. |

### Update a waiting ticket

Tickets are immutable. To update one, call `removeFromPoolAsync` and add a new ticket only if it returns `true`. If your match function sorts by wait time, storing the original timestamp as `queuedAtMs` in `ticket.data` lets re-queued tickets keep their place.

### Server example

For a full lobby script, see the [Quickstart](quickstart.md). These handlers cover the main lifecycle edge cases:

```lua
-- Cancel a player's old ticket before adding a new one so they cannot match twice.
local function cancelExisting(player: Player)
	local ticket = ticketByUserId[player.UserId]
	if ticket then
		forget(ticket)
		pcall(matchmaker.removeFromPoolAsync, matchmaker, ticket.id)
	end
end

Players.PlayerRemoving:Connect(function(player)
	local ticket = ticketByUserId[player.UserId]
	if not ticket then
		return
	end
	forget(ticket)
	local ok, removed = pcall(matchmaker.removeFromPoolAsync, matchmaker, ticket.id)
	if ok and removed then
		queuePlayers(activePlayersFor(ticket, player))
	end
end)

TeleportService.TeleportInitFailed:Connect(function(player)
	if player.Parent and not ticketByUserId[player.UserId] then
		queuePlayers({ player })
	end
end)

game:BindToClose(function()
	isShuttingDown = true
	local pending = 0
	for _, ticket in uniqueTickets(ticketByUserId) do
		pending += 1
		task.spawn(function()
			pcall(matchmaker.removeFromPoolAsync, matchmaker, ticket.id)
			pending -= 1
		end)
	end
	while pending > 0 do
		task.wait()
	end
end)
```

Three edge cases to watch for when tracking tickets:

- Canceling a player's old ticket before adding a new one prevents them from matching twice.
- Wrapping `removeFromPoolAsync` in `pcall` handles transient failures, where the ticket stays waiting.
- Guarding re-queues with a shutdown flag keeps `PlayerRemoving` from calling `addToPoolAsync` during shutdown.
