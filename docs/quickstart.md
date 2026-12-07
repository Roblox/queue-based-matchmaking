# Quickstart

This example builds a simple 4-player skill-based matchmaker. We'll have a Lobby Place where players initially join and wait for matchmaking, and an Arena Place where the actual gameplay occurs. For brevity, error handling has been omitted.

Prerequisite: install the library into `ServerStorage.QueueBasedMatchmaking` in both the Lobby and Arena Places. See [Installation](../README.md#installation).

- [1. Register a pool](#1-register-a-pool)
- [2. Queue players into a pool](#2-queue-players-into-a-pool)
- [3. Match players by skill](#3-match-players-by-skill)
- [4. Teleport matched players to a reserved server](#4-teleport-matched-players-to-a-reserved-server)
- [5. Get the match data on the reserved server](#5-get-the-match-data-on-the-reserved-server)
- [Next steps](#next-steps)

## 1. Register a pool

Create `ServerScriptService/Lobby.server.luau` in your Lobby Place. We'll start with a pool named `"arena"`. Registering a pool does two things:

- Starts running the matchmaking loop, if no other server is already running it.
- Enables this server to add and remove tickets, get notifications when matches are found, and view stats about the pool such as ticket count.

> [!NOTE]
> A ticket is a single matchmaking request in the pool. It contains any data you put in, such as players and their skill levels. The matchmaker matches tickets together.

```lua
-- ServerScriptService/Lobby.server.luau
local Players = game:GetService("Players")
local ServerStorage = game:GetService("ServerStorage")
local TeleportService = game:GetService("TeleportService")
local QBMM = require(ServerStorage.QueueBasedMatchmaking)

-- The core function that matches tickets together
local function matchFunction(live)
	-- TODO: match 4 players by skill. Added in Step 3 below
	return {}
end

-- Callback that fires whenever a match is found for a ticket on this server
local function onMatchFound(ticket, match)
	-- TODO: teleport to reserved server. Added in Step 4 below
	print("found match", match.matchId, "for ticket", ticket.id)
end

-- Callback whenever a ticket fails and will no longer attempt to be matched (expired, removed)
local function onTicketFailed(ticket, reason)
	print("ticket failed", ticket.id, reason)
end

-- Runtime options for the matchmaker
local mmOptions = {
	matchFunction = matchFunction,
	onMatchFound = onMatchFound,
	onTicketFailed = onTicketFailed,
	-- How often the matchmaking loop runs, in seconds
	tickIntervalSeconds = 2,
	-- How long tickets last before they're expired
	ticketDurationSeconds = 5 * 60,
}

-- Create the matchmaker instance for this pool. We'll use this for adding and removing tickets, receiving callbacks, and getting stats
local poolName = "arena"
local matchmaker = QBMM.registerAsync(poolName, mmOptions)
```

## 2. Queue players into a pool

For the match function to get tickets, lobbies need to add players to the pool. You can add players individually or as groups, keeping parties together. Tickets can hold any data you want to represent players and their attributes.

In our example, we'll create each ticket with a number of players and an average skill level.

```lua
local function getSkill(player: Player): number
	-- Out of scope: write your own skill level tracking!
	return 1000
end

-- Called to add players to a pool, for example after a player selects a game mode from a menu in the Lobby
local function queuePlayers(players: { Player })
	-- Compute the average skill for the players
	local totalSkill = 0
	for _, player in players do
		totalSkill += getSkill(player)
	end
	local avgSkill = totalSkill / #players

	-- Keep track of the Player IDs so we can use them later when a match is found
	local playerIds = table.create(#players)
	for i, p in players do
		playerIds[i] = p.UserId
	end

	-- Submit a single ticket for the players
	local ticketData = {
		playerIds = playerIds,
		numPlayers = #playerIds,
		skill = avgSkill,
	}
	matchmaker:addToPoolAsync(ticketData)
end
```

## 3. Match players by skill

Now that we have proper ticket data, we can revisit our placeholder match function. We'll build matches of 4 players that are within 200 average skill of each other. We'll sort tickets and then use a sliding window approach to build matches. We'll also record the min and max skill of the match so that it can be retrieved by the reserved server later.

```lua
local MATCH_SIZE = 4
local MAX_SKILL_DIFF = 200

local function matchFunction(live)
	-- List of match proposals to return
	local proposals = {}

	-- Sort all live tickets by skill level
	table.sort(live, function(a, b)
		return a.data.skill < b.data.skill
	end)

	-- In-progress match being formed. Promoted to proposals when we have 4 players within 200 skill
	local matchTickets = {}
	-- Number of players in the in-progress match
	local playersInMatch = 0

	for _, ticket in live do
		-- Remove any tickets from our match that are out of range with the rest of the live tickets
		while #matchTickets > 0 and ticket.data.skill - matchTickets[1].data.skill > MAX_SKILL_DIFF do
			local removed = table.remove(matchTickets, 1)
			playersInMatch -= removed.data.numPlayers
		end

		-- Add the next ticket if there's enough room for it in the match
		if playersInMatch + ticket.data.numPlayers <= MATCH_SIZE then
			table.insert(matchTickets, ticket)
			playersInMatch += ticket.data.numPlayers

			-- If we have enough players in the match, promote it
			if playersInMatch == MATCH_SIZE then
				-- Record skill window so that we can retrieve it later
				local matchData = {
					minSkill = matchTickets[1].data.skill,
					maxSkill = matchTickets[#matchTickets].data.skill,
				}
				table.insert(proposals, { tickets = matchTickets, matchData = matchData })
				matchTickets = {}
				playersInMatch = 0
			end
		end
	end

	-- Give all the match proposals back to the matchmaker library
	return proposals
end
```

## 4. Teleport matched players to a reserved server

After validating match proposals, the matchmaker will record the matches and fire `onMatchFound` callbacks on each of the servers that submitted tickets. We'll hook into these callbacks to teleport players to a reserved server for the match. Since `match.matchId` is a GUID, we can directly use that as the reserved server ID. Replace the `onMatchFound` we defined earlier.

```lua
local ARENA_PLACE_ID = 1234567890

local function onMatchFound(ticket, match)
	-- Get the players in the ticket
	local matchedPlayers = {}
	for _, id in ticket.data.playerIds do
		table.insert(matchedPlayers, Players:GetPlayerByUserId(id))
	end

	-- Teleport them to a reserved server, using the Match ID as the reserved server's PrivateServerId
	local tpOptions = Instance.new("TeleportOptions")
	tpOptions.ReservedServerId = match.matchId
	TeleportService:TeleportAsync(ARENA_PLACE_ID, matchedPlayers, tpOptions)
end
```

## 5. Get the match data on the reserved server

Earlier, we recorded the min and max skill into `matchData` when proposing a match. We can retrieve those on the reserved server by calling `getMatchAsync`. We need the Match ID, which we've conveniently set to be the `PrivateServerId` when teleporting players.

```lua
-- ServerScriptService/Arena.server.luau
local ServerStorage = game:GetService("ServerStorage")
local QBMM = require(ServerStorage.QueueBasedMatchmaking)

-- game.PrivateServerId was set to the Match ID when teleporting players from lobbies
local match = QBMM.getMatchAsync(game.PrivateServerId)
local matchData = match.matchData

-- Store or load anything you need for the match. We're just using min and max skill for logging here,
-- but you could also include all the playerIds or game mode
print("loaded match", match.matchId, "min/max skill:", matchData.minSkill, "/", matchData.maxSkill)
```

## Next steps

- Read [Best practices](best-practices.md) for guidelines on hardening and scaling this flow for a live experience.
- Read [Writing a match function](writing-a-match-function.md) for guidelines on writing more sophisticated matchmaking.
- Read the [API reference](api.md) for every function, method, option, and type.
- Read [Architecture](architecture.md) for a deep dive on how the library works.
