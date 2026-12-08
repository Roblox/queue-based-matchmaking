# Writing a match function

Every tick, the pool's leader passes all waiting tickets to your `matchFunction` and creates matches from the proposals it returns. For the function signature, ticket fields, proposal validation, and limits, read the [API reference](api.md).

Keep three areas in mind when writing `matchFunction`:

- **Performance.** Keep each run of `matchFunction` as quick and resource-efficient as possible.
- **Matching logic.** Implement your game's rules for grouping waiting tickets into match proposals.
- **Testing and rollout.** Verify your function locally and ship changes safely while older servers are still live.

## Performance

The library uses a single-leader model where one server runs `matchFunction` for the entire pool. See [Architecture](architecture.md) for details.

The leader holds a 30-second lease and renews it on each tick. If a tick takes longer than 30 seconds, the leader loses its lease, drops that tick's matches, and triggers a new election that delays matching. For a smooth experience, ensure your `matchFunction` finishes within 30 seconds.

Even when a tick stays under 30 seconds, an inefficient `matchFunction` could hurt your experience in two ways. First, the leader is a live game server, so a heavy `matchFunction` takes CPU away from players on that server. Second, slower ticks delay match creation and increase player wait times. As a result, it is advised to have your `matchFunction` run as quickly as possible.

Below are strategies to keep `matchFunction` fast and responsive.

### Yield during long runs

`matchFunction` runs on a live game server alongside your gameplay scripts. While `matchFunction` runs without yielding, other Luau scripts on that server are blocked. Even a few milliseconds of continuous work can cause frame hitches for players on the server doing matching.

If a loop can run continuously for more than a few milliseconds, call `task.wait()` periodically, such as after a fixed number of tickets or every few milliseconds. Yielding lets the server finish its frame while keeping the full tick well within the 30-second lease.

### Avoid network calls and extra work

Avoid slow external calls, such as `DataStoreService` or `HttpService` requests, inside `matchFunction`. Network calls add unpredictable latency that can push a tick past the 30-second lease. Put every value the matcher needs into `ticket.data` when you call `addToPoolAsync`, so no extra computation is needed at match time.

### Index tickets across ticks

`live` is an unordered array of every waiting ticket. Many matchmaking scenarios, such as skill-based matchmaking, rely on sorted tickets. Sorting all of `live` from scratch on every tick repeats work for tickets that have already been waiting.

Because the same server stays leader across ticks, keep an index outside `matchFunction` and update it incrementally from `live`. Leadership can move to another server at any time, so make sure any state kept outside `matchFunction` can be rebuilt from `live` alone rather than storing non-recoverable state such as custom wait counters or match history.

Each tick, `live` contains only tickets still waiting. Insert only tickets not yet in your index, drop any indexed ticket missing from `live`, and match directly from the sorted array:

```lua
-- Persisted on the leader across ticks.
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

For pools grouped by discrete attributes such as mode or region, partitioning tickets into buckets by key keeps inserts and lookups constant time.

## Matching logic

Most match functions combine a few core patterns:

- **Prioritize longest-waiting or scarce tickets.** Start building each match from the oldest ticket so players who have waited longest do not starve while newer tickets keep matching. In asymmetric modes, such as 1v4 or role-based queues, pick the scarcer role first and fill the rest of the match around it.
- **Match parties as a single ticket.** Store a party's `userIds` in one ticket so every player in the party always lands in the same match. In `matchFunction`, you can also assign a ticket's players to the same in-game group, such as a team, and write those assignments into `matchData`.
- **Allow flexible match sizes.** Prefer a full match while tickets are fresh, then accept a smaller match once the oldest ticket passes a wait threshold.
- **Share a pool across compatible modes.** If players can queue for multiple maps or modes at once, keep them in one pool with a `modes` list in `ticket.data` so each player can match into whichever mode fills first.
- **Widen constraints as players wait.** Use `ticket.createdAtMs` to compute wait time, then relax thresholds such as skill gap over time:

```lua
local function maxSkillGap(ticket, nowMs: number): number
	local waitedSeconds = math.max(0, (nowMs - ticket.createdAtMs) / 1000)
	local steps = math.floor(waitedSeconds / 15)
	return math.min(100 + steps * 50, 500)
end
```

> [!NOTE]
> An unhandled error on a single ticket causes the entire tick to make no matches. Guard against missing or unexpected fields in `ticket.data`, especially during rollouts. See [Backwards compatibility](best-practices.md#backwards-compatibility).

## Testing and rollout

Matchmaking requirements for a pool can change over time, so you may need to update `matchFunction`. To avoid breaking a live experience, test changes locally before publishing and roll them out behind a flag.

### Local testing

Unit test `matchFunction` with mock tickets to verify that tickets group as expected. Cover edge cases such as empty or single-ticket pools, wait-time expansion, oversized parties, and checking that returned proposals reference exact ticket tables from `live` without duplicates.

Copy the `Ticket` shape from `src/Types.luau`, freeze each mock ticket so accidental writes throw as they do in production, and assert on the returned proposals:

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

Use a [ConfigService](https://create.roblox.com/docs/reference/engine/classes/ConfigService) flag to switch between your old and new match functions at runtime. If a rollout causes problems, flip the flag back in Creator Hub to roll back without restarting servers. To swap `options.matchFunction` without publishing a new place version, see [Live option updates](best-practices.md#live-option-updates).

Fetch and refresh the config snapshot outside `matchFunction` so each tick only reads a local boolean:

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
