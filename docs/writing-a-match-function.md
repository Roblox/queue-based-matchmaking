# Writing a match function

On each run, the module passes all waiting tickets to your `matchFunction` and creates matches from the proposals it returns. For the function signature, ticket fields, proposal validation, and limits, read the [API reference](api.md).

Focus on three areas when writing `matchFunction`:

- **Performance.** Keep each run of `matchFunction` fast and responsive.
- **Matching logic.** How you want to group waiting tickets into match proposals based on your game's needs.
- **Testing and rollout.** Verify your function locally and safely roll out changes.

## Performance

In this module, one server is responsible for running `matchFunction` for all tickets in the pool (see [Architecture](architecture.md) for details). Because it runs on a live game server, performance is important. A poorly written `matchFunction` can cause several issues:

- A CPU-intensive `matchFunction` takes CPU away from other scripts on that server.
- A `matchFunction` that does not yield can stall the server game loop and drop server heartbeat.
- A `matchFunction` that takes a long time delays match creation and makes players wait longer to join a game.
- If a run takes longer than 30 seconds, its matches are dropped and matching is delayed. If runs repeatedly exceed 30 seconds, matching stalls completely.

Use these strategies to keep each run quick and responsive.

### Yield during execution

`matchFunction` runs on a live game server alongside your gameplay scripts. While `matchFunction` runs without yielding, it blocks other Luau scripts on that server. Even a few milliseconds of continuous work can delay gameplay updates and cause lag for players on that server.

Roblox servers have a 60 FPS [server heartbeat](https://create.roblox.com/docs/performance-optimization/identify#server-compute) cap. To maintain that rate, each frame has to run in ~16.7 ms for the engine, your gameplay scripts, and `matchFunction`. Any script (like `matchFunction`) that causes the frame duration to exceed 16.7 ms drops the server's frame rate. If a loop can run continuously for more than a few milliseconds, call `task.wait()` periodically, such as after a fixed number of tickets or every 1 to 2 ms. Yielding prevents `matchFunction` from blocking the server from advancing to the next frame:

```lua
local SLICE_SECONDS = 0.002 -- Yield after 2 ms of work.

local function matchFunction(live)
	local proposals = {}
	local sliceStart = os.clock()

	for _, ticket in live do
		if os.clock() - sliceStart >= SLICE_SECONDS then
			task.wait()
			sliceStart = os.clock()
		end

		-- Process ticket and append matches to proposals.
	end

	return proposals
end
```

### Avoid extra work and network calls

Put every value the matcher needs into `ticket.data` when you call `addToPoolAsync` so `matchFunction` does no extra lookups at match time. Avoid making external calls, such as `DataStoreService` or `HttpService` requests, inside `matchFunction`. Network calls add unpredictable latency that can push a run past the 30-second limit.

### Index tickets

The input to the `matchFunction` is an unordered array of every waiting ticket. There are many cases, such as skill-based matchmaking, which need the tickets to be sorted in a specific way. Sorting all of `live` from scratch on every `matchFunction` run is inefficient.

Instead, you can maintain an index outside `matchFunction` and update it incrementally from the input instead of rebuilding it from scratch on every run. However, `matchFunction` can move to a different server at any time as servers start and stop. You shoud make sure you can rebuild your indexes on any server given the list of tickets.

On each run, `live` holds only the tickets still waiting. Insert only tickets missing from your index, drop any indexed ticket missing from `live`, and match directly from the sorted array:

```lua
-- Cached across runs.
local indexed: { [string]: boolean } = {}
local sorted = {}

local function matchFunction(live)
	local seen: { [string]: boolean } = {}
	for _, ticket in live do
		seen[ticket.id] = true
		if not indexed[ticket.id] then
			indexed[ticket.id] = true
			insertByRating(sorted, ticket) -- Insert in sorted order by ticket.data.rating.
		end
	end

	-- Any ticket missing from live has matched, expired, or been removed.
	local nextSorted = {}
	for _, ticket in sorted do
		if seen[ticket.id] then
			table.insert(nextSorted, ticket)
		else
			indexed[ticket.id] = nil
		end
	end
	sorted = nextSorted

	-- Match directly from sorted.
	return buildProposals(sorted)
end
```

For pools grouped by discrete attributes such as mode or region, partition tickets into buckets by key so inserts and lookups run in constant time.

## Matching logic

Most match functions combine a few core patterns:

- **Prioritize longest-waiting or scarce tickets.** Start each match from the oldest ticket so players who waited longest do not starve while newer tickets match. In asymmetric modes, such as 1v4 or role-based queues, pick the scarcer role first and fill the remaining slots around it.
- **Match parties as a single ticket.** Store a party's `userIds` in one ticket so every player in the party lands in the same match. Inside `matchFunction`, you can also assign a ticket's players to a team and write those assignments into `matchData`.
- **Allow flexible match sizes.** Prefer a full match while tickets are fresh, then accept a smaller match once the oldest ticket passes a wait threshold.
- **Share a pool across compatible modes.** If players can queue for multiple maps or modes at once, keep them in one pool with a `modes` list in `ticket.data` so each player matches into whichever mode fills first.
- **Widen constraints as players wait.** Compute wait time from `ticket.createdAtMs`, then relax thresholds such as the maximum skill gap over time:

```lua
local function maxSkillGap(ticket, nowMs: number): number
	local waitedSeconds = math.max(0, (nowMs - ticket.createdAtMs) / 1000)
	local steps = math.floor(waitedSeconds / 15)
	return math.min(100 + steps * 50, 500)
end
```

> [!NOTE]
> An unhandled error on a single ticket causes the entire run to make no matches. Guard against missing or unexpected fields in `ticket.data`, especially during rollouts. See [Backwards compatibility](best-practices.md#backwards-compatibility).

## Testing and rollout

Matchmaking rules change over time, so test updates to `matchFunction` locally before publishing and roll them out behind a flag.

### Local testing

Unit test `matchFunction` with mock tickets to verify how it groups players. Cover empty pools, single-ticket pools, wait-time expansion, and oversized parties. Also verify that returned proposals reference exact ticket tables from `live` with no duplicates.

Use the [`Ticket`](api.md#ticket) type from the API reference, freeze each mock ticket so accidental writes throw as they do in production, and assert on the returned proposals:

```lua
-- Matches the Ticket type in docs/api.md.
type Ticket = {
	id: string,
	createdAtMs: number,
	durationSeconds: number,
	data: { [string]: any },
}

local function makeTicket(id: string, data: { [string]: any }, waitedSeconds: number?): Ticket
	local nowMs = DateTime.now().UnixTimestampMillis
	-- Production freezes nested tables in data too. Freeze any nested tables your matcher reads.
	return table.freeze({
		id = id,
		createdAtMs = nowMs - (waitedSeconds or 0) * 1000,
		durationSeconds = 300,
		data = table.freeze(table.clone(data)),
	})
end

local a = makeTicket("a", { rating = 1000 })
local b = makeTicket("b", { rating = 1050 })
local c = makeTicket("c", { rating = 1500 })

local proposals = matchFunction({ c, a, b })
assert(#proposals == 1, "expected one match")
assert(proposals[1].tickets[1] == a and proposals[1].tickets[2] == b, "expected a and b to match")
```

### Feature flags

Use a [`ConfigService`](https://create.roblox.com/docs/reference/engine/classes/ConfigService) flag to switch between your old match function and your new match function at runtime. If a rollout causes problems, flip the flag back in Creator Hub to roll back without restarting servers. To swap `options.matchFunction` without publishing a new place version, see [Live option updates](best-practices.md#live-option-updates).

Fetch and refresh the config snapshot outside `matchFunction` so each run reads only a local boolean:

```lua
local ConfigService = game:GetService("ConfigService")

local useMatchV2 = false

local ok, config = pcall(ConfigService.GetConfigAsync, ConfigService)
if ok then
	useMatchV2 = config:GetValue("UseMatchV2") == true
	config.UpdateAvailable:Connect(function()
		config:Refresh()
		useMatchV2 = config:GetValue("UseMatchV2") == true
	end)
end

local function matchV1(live)
	-- Existing matching logic.
	return {}
end

local function matchV2(live)
	-- New matching logic behind the flag.
	return {}
end

local function matchFunction(live)
	if useMatchV2 then
		return matchV2(live)
	end
	return matchV1(live)
end
```
