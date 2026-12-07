# Best practices

Follow these practices to keep your matchmaking pools reliable and within Roblox service limits.

## Scale

QueueBasedMatchmaking shares `MemoryStoreService` and `MessagingService` quotas with the rest of your experience. See [Architecture](architecture.md) for how the library uses both services.

- **Keep the number of pools small.** Each pool adds `MemoryStoreService` and `MessagingService` overhead. If you need to isolate groups of tickets, enforce that separation inside `matchFunction` before adding another pool. Adding a pool is typically done w
- **Keep payloads small.** `ticket.data` allows up to 31 KB and each `Match` allows up to 32 KB as JSON, but put only the fields your matcher and game servers need. As a guideline, keep both `ticket.data` and `matchData` below a few hundred bytes. Smaller payloads use less MemoryStore quota, serialize faster, and increase pool throughput.
- **Rate-limit client requests.** If a client can trigger `addToPoolAsync` or `removeFromPoolAsync`, such as a player clicking a queue button through a `RemoteEvent`, enforce server-side cooldowns so one client cannot spam requests and exhaust your MemoryStore quota.

## Live option updates

The matchmaker reads the `options` table you pass to `registerAsync` live, so assigning to its fields updates the pool without restarting servers.

- Use [`ConfigService`](https://create.roblox.com/docs/reference/engine/classes/ConfigService) to update settings such as `tickIntervalSeconds`, `ticketDurationSeconds`, or `logLevel` at runtime.
- Use [`InsertService`](https://create.roblox.com/docs/reference/engine/classes/InsertService) to load a versioned `ModuleScript` if you need to swap `matchFunction` or callbacks live without publishing a new place version.

```lua
local ConfigService = game:GetService("ConfigService")
local InsertService = game:GetService("InsertService")

local options = {
	matchFunction = defaultMatchFunction,
	tickIntervalSeconds = 2,
}
local matchmaker = QueueBasedMatchmaking.registerAsync("arena", options)

local loadedAssetId: number? = nil

local function applyConfig(config)
	options.tickIntervalSeconds = config:GetValue("TickIntervalSeconds")

	local assetId = config:GetValue("MatchFunctionAssetId")
	if typeof(assetId) == "number" and assetId ~= loadedAssetId then
		local model = InsertService:LoadAsset(assetId)
		local module = model:FindFirstChildWhichIsA("ModuleScript")
		if module then
			options.matchFunction = require(module)
			loadedAssetId = assetId
		end
	end
end

local ok, config = pcall(ConfigService.GetConfigAsync, ConfigService)
if ok then
	pcall(applyConfig, config)
	config.UpdateAvailable:Connect(function()
		config:Refresh()
		pcall(applyConfig, config)
	end)
end
```

> [!NOTE]
> Matchmaking is distributed across your servers. See [Architecture](architecture.md) for details. During a rollout, option updates take effect per server as each server refreshes its config. `matchFunction` and `tickIntervalSeconds` come from the current leader. `ticketDurationSeconds`, `onMatchFound`, and `onTicketFailed` come from each server that owns a ticket. See [Backwards compatibility](#backwards-compatibility) to keep mixed server versions working together.

## Metrics and observability

About every 10 seconds, the leader broadcasts pool [`Stats`](api.md#stats) to every server in a heartbeat message. You can use these stats to monitor pools and display live queue state:

- **Show live pool state in your experience.** Call [`matchmaker:getStats()`](api.md#getstats) on any registered server to read waiting ticket counts, active lobby counts, and enqueue rate for lobby UI or debugging.
- **Track built-in Creator Analytics events.** When at least one player is on the leader server, the library logs `MatchmakingLobbyCount`, `MatchmakingTicketCount`, and `MatchmakingTicketsPerSecond` to [Creator Analytics](https://create.roblox.com/docs/production/analytics/custom-events) with `CustomField01` set to `Pool - <poolName>_<MatchmakingType>`.
- **Add custom pool metrics if you need them.** To track extra values such as average wait time or metrics from `matchFunction`, add the field to `Stats` in [`src/Types.luau`](../src/Types.luau), compute it in `updateStats` in [`src/Leader.luau`](../src/Leader.luau), and log it in `logStats` in [`src/NotificationPublisher.luau`](../src/NotificationPublisher.luau). Keep `Stats` under about 700 bytes as JSON so the full heartbeat stays within the 1 KB `MessagingService` limit. See [Architecture](architecture.md) for details.

## Player disconnects and teleports

QueueBasedMatchmaking tracks tickets, not the data stored inside them such as players or parties. It does not detect disconnects, party changes, teleport failures, or server shutdowns, so track any player state yourself on the server that called `addToPoolAsync`.

Depending on how you want to handle queues and parties, here are common ways to respond using the methods in the [API reference](api.md):

- **Player cancels or server shuts down.** You can call `removeFromPoolAsync` when a player leaves the queue and when the server shuts down in `game:BindToClose`.
- **Player disconnects.** In `Players.PlayerRemoving`, you can call `removeFromPoolAsync` for a solo ticket. For a party ticket, you might leave the ticket in the pool if the remaining players can still match, cancel it with `removeFromPoolAsync` and requeue the remaining players, or cancel it without requeuing.
- **Teleport fails.** If `TeleportService:TeleportAsync` fails or `TeleportInitFailed` fires, you can retry the teleport, requeue the affected players, or do nothing and let the match continue without them.

`onMatchFound` and `onTicketFailed` run once per ticket and do not retry on failure. Build any retry or fallback logic, such as teleport retries or requeuing, inside those callbacks.

## Backwards compatibility

During a place update, older and newer servers share the same pool. An older server can submit a ticket that a newer leader matches, and a newer server can submit a ticket that an older leader matches. The same mix happens with `matchData` passed to `onMatchFound` and returned by `getMatchAsync`.

Keep `ticket.data`, `matchFunction`, `matchData`, and callbacks compatible in both directions across rollouts:

- **Default missing fields.** Treat any newly added field as optional and fall back to a default when it is `nil`.
- **Change schemas across releases.** Keep old fields working until older servers shut down. First, update `matchFunction` and callbacks to accept both the old and new shapes. Once every live server accepts the new shape, switch writers to it, then remove the old fallback in a later release.

For example, when adding a `role` field to `ticket.data` and renaming `map` to `mapId` in `matchData`, accept both shapes while older servers are still running:

```lua
-- Default fields that older servers do not send yet.
local role = ticket.data.role or "flex"

-- Accept old and new matchData fields in onMatchFound or the game server.
local mapId = match.matchData.mapId or match.matchData.map
```

## Backfill

When you teleport matched players to a separate game server, some players may disconnect before arriving or leave during the match.

To fill open slots in running matches, a game server can submit a backfill ticket with its open slot count and server identifier in `ticket.data`. You can handle backfill tickets in your main pool or in a dedicated backfill pool, depending on how you want to isolate them. When `matchFunction` pairs a backfill ticket with waiting players, configure `matchData` so `onMatchFound` teleports those players into the running game.