# Best practices

Follow these practices to keep your matchmaking pools reliable and within Roblox service limits.

## Scale

QueueBasedMatchmaking shares `MemoryStoreService` and `MessagingService` quotas with the rest of your experience. See [Architecture](architecture.md) for how the module uses both services.

To stay within those quotas, you can do the following:

- **Limit the number of pools.** Each pool adds `MemoryStoreService` and `MessagingService` overhead. Before adding a new pool to isolate tickets, enforce that separation inside `matchFunction`.
- **Keep payloads small.** Each `Ticket` allows up to 31 KB as JSON, and each `Match` allows up to 32 KB as JSON. Include only the fields your matcher and game servers need, and keep both `ticket.data` and `matchData` below a few hundred bytes. Smaller payloads use less MemoryStore quota, serialize faster, and increase the matchmaking throughput the module can support.
- **Rate-limit client requests.** If a client triggers `addToPoolAsync` or `removeFromPoolAsync`, such as through a `RemoteEvent` for a queue button, enforce server-side cooldowns. Without cooldowns, one client can spam requests and exhaust your MemoryStore quota.

## Live option updates

The matchmaker reads the `options` table passed to `registerAsync` live. Assigning to its fields updates the pool at runtime. See [`MatchmakerOptions`](api.md#matchmakeroptions) for how option updates behave.

- To update settings such as `tickIntervalSeconds`, `ticketDurationSeconds`, or `logLevel` at runtime, or to toggle between match functions in your place, use [`ConfigService`](https://create.roblox.com/docs/reference/engine/classes/ConfigService).
- To swap `matchFunction` or callbacks without publishing a new place version, load a versioned `ModuleScript` with [`InsertService`](https://create.roblox.com/docs/reference/engine/classes/InsertService).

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
> During a rollout, each server applies option updates as it refreshes its config. One server runs `matchFunction` and `tickIntervalSeconds` for the pool, while each ticket's owning server applies `ticketDurationSeconds`, `playerLeaveBehavior`, `onMatchFound`, and `onTicketFailed`. See [Architecture](architecture.md) for details.

## Metrics and observability

Pool [`Stats`](api.md#stats) refresh about every 10 seconds. Use them in these ways:

- **Show live pool state.** Call [`matchmaker:getStats()`](api.md#getstats) on any registered server to read waiting ticket counts, active lobby counts, and the enqueue rate for lobby UI or debugging.
- **Track built-in Creator Analytics events.** When at least one player is on the server running matchmaking, the module logs `MatchmakingLobbyCount`, `MatchmakingTicketCount`, and `MatchmakingTicketsPerSecond` to [Creator Analytics](https://create.roblox.com/docs/production/analytics/custom-events) with `CustomField01` set to `Pool - <poolName>_<MatchmakingType>`.
- **Log custom metrics.** To track extra values such as match wait times or metrics from `matchFunction`, log them directly to [Creator Analytics](https://create.roblox.com/docs/production/analytics/custom-events) from `matchFunction` or your callbacks.

## Player disconnects and teleports

QueueBasedMatchmaking tracks tickets, not the players or parties stored inside them. The [`playerLeaveBehavior`](api.md#playerleavebehavior) option controls whether the module removes a ticket when one of its players leaves the server. The module does not detect party changes or teleport failures. Track player state yourself on the server that called `addToPoolAsync`.

You can respond to queue and party events with the methods in the [API reference](api.md). Below are some common ways to do so:

- **Player cancels or server shuts down.** Call `removeFromPoolAsync` when a player leaves the queue or when the server shuts down in `game:BindToClose`. Wrap the call in `pcall`, because it throws if the ticket is no longer waiting.
- **Player disconnects.** Choose what happens with [`playerLeaveBehavior`](api.md#playerleavebehavior):
  - `"RemoveTicket"` (default): the module removes the player's ticket and runs `onTicketFailed` with `"PlayerLeft"`. For a party ticket, requeue the remaining players there if they can still match, as in the example below.
  - `"None"`: the ticket stays in the pool. Handle `Players.PlayerRemoving` yourself, for example to keep a party ticket waiting or to call `removeFromPoolAsync`.
- **Teleport fails.** If `TeleportService:TeleportAsync` fails or `TeleportInitFailed` fires, retry the teleport, requeue the affected players, or let the match continue without them.

With `"RemoveTicket"`, this example requeues the rest of a party after one of its players disconnects. `onTicketFailed` receives the whole ticket, and a player who left is no longer on the server:

```lua
local Players = game:GetService("Players")

local options = {
	matchFunction = matchFunction,
	onTicketFailed = function(ticket, reason)
		if reason ~= "PlayerLeft" then
			return
		end
		local remaining = {}
		for userId in ticket.playerData do
			local player = Players:GetPlayerByUserId(userId)
			if player then
				table.insert(remaining, player)
			end
		end
		if #remaining > 0 then
			queuePlayers(remaining)
		end
	end,
}
```

## Backwards compatibility

During a place update, older and newer servers share the same pool. An older server can submit a ticket that a newer server matches, and a newer server can submit a ticket that an older server matches. The same version mix applies to `matchData` in `onMatchFound` and `getMatchAsync`.

Keep `ticket.data`, `matchFunction`, `matchData`, and callbacks compatible in both directions as you update them:

- Treat every new field as optional and fall back to a default when it is `nil`.
- Keep old fields working until all older servers shut down. First, update `matchFunction` and callbacks to accept both the old shape and the new shape. Once every live server accepts the new shape, you can remove the old fields in a later release.

For example, if you add a `role` field to `ticket.data` and rename `map` to `mapId` in `matchData`, accept both shapes while older servers still run:

```lua
-- Default fields that older servers do not send yet.
local role = ticket.data.role or "flex"

-- Accept old and new matchData fields in onMatchFound or the game server.
local mapId = match.matchData.mapId or match.matchData.map
```

## Backfill

When you teleport matched players to a separate game server, some players may disconnect before arriving or leave during the match.

To fill open slots in a running match, submit a backfill ticket from the game server with information about that server so `matchFunction` can pair it with waiting players. Handle backfill tickets either in your main pool or in a dedicated backfill pool. When `matchFunction` pairs a backfill ticket with waiting players, set `matchData` so `onMatchFound` teleports those players into the running game. If slots remain open, submit a new backfill ticket and repeat.
