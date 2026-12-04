# Writing a match function

Every tick, the pool's leader passes all waiting tickets to your `matchFunction` and creates matches from the proposals it returns. For the function signature, ticket fields, and limits, read the [API reference](api.md).

Writing a good `matchFunction` has three parts:

- **Performance.** Keep each run of `matchFunction` as fast as possible.
- **Matching logic.** Implement your game's rules for grouping waiting tickets into match proposals.
- **Testing and rollout.** Verify your function locally and ship changes safely while older servers are still live.

## Performance

The library uses a single-leader model where one server runs `matchFunction` for the entire pool. See [Architecture](architecture.md) for details.

The leader holds a 30-second lease and renews it on each tick. If a tick takes longer than 30 seconds, the leader loses its lease, drops that tick's matches, and triggers a new election. Every election delays matching, and if elections happen often enough, tickets may never match. Your real budget for `matchFunction` is much smaller than 30 seconds. The same lease covers sleeping for `tickIntervalSeconds`, getting new tickets, broadcasting matches, and retrying failed MemoryStore calls. Aim for `matchFunction` to run in milliseconds.

Even when a tick stays under the lease, slow matching hurts your experience in two ways. First, the leader is a live game server, so a heavy `matchFunction` takes CPU away from players on that server. Second, slower ticks delay match creation and increase player wait times.

Below are some strategies to keep `matchFunction` fast.

### Avoid heavy operations

Keep `matchFunction` lightweight and synchronous. Avoid yielding or making network calls, such as `DataStoreService` or `HttpService` requests, inside `matchFunction`. Put every value the matcher needs into `ticket.data` when you call `addToPoolAsync`, so no additional computation runs at match time.

### Index tickets across ticks

`live` is an unordered array of every waiting ticket. Many matchmaking scenarios, such as skill-based matchmaking, rely on sorted tickets. Sorting all of `live` from scratch on every tick repeats work for tickets that have already been waiting.

Because the same server stays leader across ticks, keep an index outside `matchFunction` and update it incrementally from `live`. Each tick, `live` contains only tickets still waiting. Insert only tickets not yet in your index, drop any indexed ticket missing from `live`, and match directly from the sorted array:

```lua
-- Persisted on the leader across ticks.
local indexed: { [string]: boolean } = {}
local sorted: { any } = {}

local function matchFunction(live: { any })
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

For pools grouped by discrete attributes like mode or region, partitioning tickets into buckets by key keeps inserts and lookups constant time.

## Matching logic

Your `matchFunction` receives every waiting ticket in `live` and returns an array of `MatchProposal` tables. See [`MatchFunction`](api.md#matchfunction) for proposal validation rules.

Most match functions combine a few core patterns:

- **Prioritize longest-waiting or scarce tickets.** Start building each match from the oldest ticket so players who have waited longest do not starve while newer tickets keep matching. In asymmetric modes, such as 1v4 or role-based queues, pick the scarcer role first and fill the rest of the match around it.
- **Keep parties together.** Store party size or `userIds` in `ticket.data`. Sum player counts across tickets rather than counting tickets, keep each ticket on a single team, and write the team assignments into `matchData`.
- **Allow flexible match sizes.** Prefer a full match while tickets are fresh, then accept a smaller match or fill remaining slots with bots once the oldest ticket passes a wait threshold.
- **Share a pool across compatible modes.** If players can queue for multiple maps or modes at once, keep them in one pool with a `modes` list in `ticket.data` so each player can match into whichever mode fills first.
- **Widen constraints as players wait.** Use `ticket.createdAtMs` to compute wait time, then relax thresholds like skill gap over time:

```lua
local function maxSkillGap(ticket: any, nowMs: number): number
	local waitedSeconds = math.max(0, (nowMs - ticket.createdAtMs) / 1000)
	local steps = math.floor(waitedSeconds / 15)
	return math.min(100 + steps * 50, 500)
end
```

## Testing and rollout

Matchmaking requirements for a pool change over time, so you will need to update `matchFunction`. To avoid breaking a live experience, test changes locally before publishing and roll them out behind a flag.

### Local testing

Unit test `matchFunction` with mock tickets to verify that tickets group as expected. Copy the `Ticket` shape from `src/Types.luau`, freeze each mock ticket so accidental writes throw as they do in production, and assert on the returned proposals:

```lua
-- Copied from src/Types.luau.
type Ticket = {
	id: string,
	createdAtMs: number,
	durationSeconds: number,
	data: { [string]: any },
}

local function makeTicket(id: string, data: { [string]: any }, waitedSeconds: number?): Ticket
	local nowMs = DateTime.now().UnixTimestampMillis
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

### Rollout flagging

Use a [ConfigService](https://create.roblox.com/docs/reference/engine/classes/ConfigService) flag to switch between your old and new match functions at runtime. If a rollout causes problems, flip the flag back in Creator Hub to roll back without restarting servers.

Fetch and refresh the config snapshot outside `matchFunction` so each tick only reads a local boolean:

```lua
local ConfigService = game:GetService("ConfigService")

local useNewMatchFunction = false

local ok, config = pcall(ConfigService.GetConfigAsync, ConfigService)
if ok then
	useNewMatchFunction = config:GetValue("UseNewMatchFunction") == true
	config.UpdateAvailable:Connect(function()
		config:Refresh()
		useNewMatchFunction = config:GetValue("UseNewMatchFunction") == true
	end)
end

local function matchV1(live)
	-- Existing matching logic.
	return {}
end

local function newMatchFunction(live)
	-- New matching logic behind the flag.
	return {}
end

local function matchFunction(live)
	if useNewMatchFunction then
		return newMatchFunction(live)
	end
	return matchV1(live)
end
```
