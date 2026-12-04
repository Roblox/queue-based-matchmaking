# Quickstart

Build a 4-player skill-based matchmaking flow across two Roblox places. Parties join a lobby server, match by skill, teleport into a shared reserved server in an arena place, and load the match on the arena server. Each step builds on the previous one.

Install the library into `ServerStorage.QueueBasedMatchmaking` in both places before you start. See [Installation](../README.md#installation).

- [1. Register a pool](#1-register-a-pool)
- [2. Queue and cancel parties](#2-queue-and-cancel-parties)
- [3. Match parties by skill](#3-match-parties-by-skill)
- [4. Teleport matched players to a reserved server](#4-teleport-matched-players-to-a-reserved-server)
- [5. Read the match on the arena server](#5-read-the-match-on-the-arena-server)
- [Next steps](#next-steps)

| Script | Place | Steps |
| --- | --- | --- |
| `ServerScriptService/Lobby.server.luau` | Lobby | 1 to 4 |
| `ServerScriptService/Arena.server.luau` | Arena | 5 |

## 1. Register a pool

Create `ServerScriptService/Lobby.server.luau` in your lobby place. Start with a pool named `"arena"` that pairs waiting tickets two at a time.

```lua
-- ServerScriptService/Lobby.server.luau
local Players = game:GetService("Players")
local ServerStorage = game:GetService("ServerStorage")
local TeleportService = game:GetService("TeleportService")
local QueueBasedMatchmaking = require(ServerStorage.QueueBasedMatchmaking)

local matchmaker = QueueBasedMatchmaking.registerAsync("arena", {
	-- Runs on the leader every tick. Pair waiting tickets two at a time.
	matchFunction = function(live)
		local proposals = {}
		for i = 2, #live, 2 do
			table.insert(proposals, { tickets = { live[i - 1], live[i] }, matchData = {} })
		end
		return proposals
	end,
	-- Runs once for each ticket this server holds in the match.
	onMatchFound = function(ticket, match)
		print("found match", match.matchId, "for ticket", ticket.id)
	end,
	-- Runs when a ticket held by this server expires or is removed.
	onTicketFailed = function(ticket, reason)
		print("ticket failed", ticket.id, reason)
	end,
	tickIntervalSeconds = 2,
	ticketDurationSeconds = 5 * 60,
})
```

Once we add tickets in Step 2, two waiting tickets print `found match <matchId> for ticket <ticketId>` in the Output window within a few seconds.

## 2. Queue and cancel parties

QueueBasedMatchmaking tracks tickets, not players. Each ticket holds a party, with its member `UserId`s stored in `ticket.data.userIds`.

Next, we track each waiting player's ticket in `arenaTickets`, add `queuePlayers` and `cancelTickets` functions that your lobby can trigger however you like, and clean up tickets when players leave or the server shuts down.

Place this code above `QueueBasedMatchmaking.registerAsync`. Declare `local matchmaker` above the functions, and change Step 1's `local matchmaker =` to `matchmaker =`.

```lua
local MAX_PARTY_SIZE = 2

local isShuttingDown = false
-- Each waiting player's ticket in the arena pool, keyed by UserId.
local arenaTickets: { [number]: any } = {}
local matchmaker

local function getSkill(player: Player): number
	return 1000
end

local function remember(ticket)
	for _, userId in ticket.data.userIds do
		arenaTickets[userId] = ticket
	end
end

local function forget(ticket)
	for _, userId in ticket.data.userIds do
		if arenaTickets[userId] == ticket then
			arenaTickets[userId] = nil
		end
	end
end

local function isRemembered(ticket): boolean
	for _, userId in ticket.data.userIds do
		if arenaTickets[userId] == ticket then
			return true
		end
	end
	return false
end

-- Returns players on the ticket who are still on this server, skipping `leaving`.
local function playersOnTicket(ticket, leaving: Player?): { Player }
	local players = {}
	for _, userId in ticket.data.userIds do
		local player = Players:GetPlayerByUserId(userId)
		if player and player ~= leaving then
			table.insert(players, player)
		end
	end
	return players
end

-- Call this function to queue one or more players as a party.
-- Trigger it however your experience works, such as from a RemoteEvent or lobby pad.
local function queuePlayers(players: { Player })
	if isShuttingDown or #players == 0 or #players > MAX_PARTY_SIZE then
		return
	end
	local userIds, totalSkill = {}, 0
	for _, player in players do
		table.insert(userIds, player.UserId)
		totalSkill += getSkill(player)
	end
	local ok, ticket = pcall(matchmaker.addToPoolAsync, matchmaker, {
		userIds = userIds,
		skill = totalSkill / #players,
	})
	if not ok then
		warn(`could not queue players: {ticket}`)
		return
	end
	-- addToPoolAsync yields. Check whether anyone left while it was in flight.
	for _, player in players do
		if player.Parent == nil then
			local removedOk, removed = pcall(matchmaker.removeFromPoolAsync, matchmaker, ticket.id)
			if removedOk and removed then
				queuePlayers(playersOnTicket(ticket))
			end
			return
		end
	end
	remember(ticket)
end

-- Call this function to cancel waiting tickets for one or more players.
-- Trigger it however your experience works, such as from a Cancel button RemoteEvent.
local function cancelTickets(players: { Player })
	for _, player in players do
		local ticket = arenaTickets[player.UserId]
		if ticket == nil then
			continue
		end
		forget(ticket)
		pcall(matchmaker.removeFromPoolAsync, matchmaker, ticket.id)
	end
end

Players.PlayerRemoving:Connect(function(player)
	local ticket = arenaTickets[player.UserId]
	if ticket == nil then
		return
	end
	-- Forget first so onTicketFailed lets this handler requeue the remaining players.
	forget(ticket)
	local ok, removed = pcall(matchmaker.removeFromPoolAsync, matchmaker, ticket.id)
	if ok and removed then
		queuePlayers(playersOnTicket(ticket, player))
	end
end)
```

Now update `onTicketFailed` inside `registerAsync` so expired tickets requeue players who are still in the lobby:

```lua
	onTicketFailed = function(ticket, reason)
		print("ticket failed", ticket.id, reason)
		if not isRemembered(ticket) then
			return
		end
		forget(ticket)
		queuePlayers(playersOnTicket(ticket))
	end,
```

Add a `BindToClose` handler at the bottom of `Lobby.server.luau` to cancel waiting tickets when the server shuts down:

```lua
game:BindToClose(function()
	isShuttingDown = true
	local tickets = {}
	for _, ticket in arenaTickets do
		tickets[ticket.id] = ticket
	end
	local pending = 0
	for _, ticket in tickets do
		pending += 1
		task.spawn(function()
			pcall(matchmaker.removeFromPoolAsync, matchmaker, ticket.id)
			forget(ticket)
			pending -= 1
		end)
	end
	while pending > 0 do
		task.wait()
	end
end)
```

Wire `queuePlayers` and `cancelTickets` to your lobby trigger, then start a local test in Studio. Once two party tickets are waiting, the Output window prints `found match` twice, once for each matched ticket. Calling `cancelTickets({ player })` or leaving before a match forms prints `ticket failed <ticketId> Removed`.

For more leave, teleport, and shutdown edge cases, read [Player tracking](best-practices.md#player-tracking).

## 3. Match parties by skill

Right now `matchFunction` pairs any two tickets regardless of party size or skill. Next, we sort `live` by skill and form 4-player matches from parties whose skill difference stays within `MAX_SKILL_GAP`.

Add this code above `registerAsync`, then pass `matchFunction = matchBySkill`:

```lua
local MATCH_SIZE = 4
local MAX_SKILL_GAP = 100

local function newMatchData(tickets)
	local userIds, totalSkill = {}, 0
	for _, ticket in tickets do
		table.move(ticket.data.userIds, 1, #ticket.data.userIds, #userIds + 1, userIds)
		totalSkill += ticket.data.skill * #ticket.data.userIds
	end
	return { userIds = userIds, skill = totalSkill / #userIds }
end

local function matchBySkill(live)
	table.sort(live, function(a, b)
		if a.data.skill ~= b.data.skill then
			return a.data.skill < b.data.skill
		end
		return a.id < b.id
	end)

	local proposals = {}
	local used: { [string]: boolean } = {}

	for i, first in live do
		if used[first.id] then
			continue
		end
		local group = { first }
		local playerCount = #first.data.userIds

		for j = i + 1, #live do
			local candidate = live[j]
			if candidate.data.skill - first.data.skill > MAX_SKILL_GAP then
				break
			end
			if not used[candidate.id] and playerCount + #candidate.data.userIds <= MATCH_SIZE then
				table.insert(group, candidate)
				playerCount += #candidate.data.userIds
				if playerCount == MATCH_SIZE then
					break
				end
			end
		end

		if playerCount == MATCH_SIZE then
			for _, ticket in group do
				used[ticket.id] = true
			end
			table.insert(proposals, { tickets = group, matchData = newMatchData(group) })
		end
	end

	return proposals
end
```

Now parties combine into 4-player matches when their skill values are within 100 points of each other. For tick limits, indexing large pools, wait-time widening, and backfill, read [Writing a match function](writing-a-match-function.md).

## 4. Teleport matched players to a reserved server

Each `match.matchId` is a GUID. Every lobby in the match can assign `match.matchId` to `TeleportOptions.ReservedServerId`, so every player in the match teleports to the same reserved server without any server calling `ReserveServer`.

Replace `ARENA_PLACE_ID` with your arena place's ID, and add this code above `registerAsync`:

```lua
local ARENA_PLACE_ID = 1234567890 -- Replace with your arena place ID.

local sentToMatch: { [Player]: boolean } = {}

local function teleportTicket(reservedServerId: string, ticket)
	local sending = {}
	for _, player in playersOnTicket(ticket) do
		if sentToMatch[player] == nil then
			sentToMatch[player] = true
			table.insert(sending, player)
		end
	end
	if #sending == 0 then
		return
	end
	local teleportOptions = Instance.new("TeleportOptions")
	teleportOptions.ReservedServerId = reservedServerId
	local ok, err = pcall(TeleportService.TeleportAsync, TeleportService, ARENA_PLACE_ID, sending, teleportOptions)
	if not ok then
		warn(`teleport failed: {err}`)
		for _, player in sending do
			sentToMatch[player] = nil
		end
		queuePlayers(sending)
	end
end

TeleportService.TeleportInitFailed:Connect(function(player)
	if sentToMatch[player] then
		sentToMatch[player] = nil
		queuePlayers({ player })
	end
end)
```

Add `sentToMatch[player] = nil` at the top of your `Players.PlayerRemoving` handler so disconnected players do not stay in `sentToMatch`. Then replace `onMatchFound` inside `registerAsync`:

```lua
	onMatchFound = function(ticket, match)
		forget(ticket)
		teleportTicket(match.matchId, ticket)
	end,
```

Publish both places, join the lobby with 4 accounts, and queue them with `queuePlayers`. All 4 players teleport into the same reserved arena server.

## 5. Read the match on the arena server

Because the lobby used `match.matchId` as `ReservedServerId`, `game.PrivateServerId` on the arena server equals `match.matchId`. Create `ServerScriptService/Arena.server.luau` in your arena place and call `QueueBasedMatchmaking.getMatchAsync` to read the match:

```lua
-- ServerScriptService/Arena.server.luau
local Players = game:GetService("Players")
local ServerStorage = game:GetService("ServerStorage")
local QueueBasedMatchmaking = require(ServerStorage.QueueBasedMatchmaking)

local match = QueueBasedMatchmaking.getMatchAsync(game.PrivateServerId)
local matchData = match.matchData
print("loaded match", match.matchId, "expecting", #matchData.userIds, "players")

local isStarted = false

local function startMatch()
	if isStarted then
		return
	end
	isStarted = true
	print("match started with average skill", matchData.skill)
end

local function onPlayerAdded()
	if #Players:GetPlayers() >= #matchData.userIds then
		startMatch()
	end
end

Players.PlayerAdded:Connect(onPlayerAdded)
onPlayerAdded()

-- Start even if a matched player disconnects before arriving.
task.delay(30, startMatch)
```

When the matched players land in the arena place, the arena server prints `loaded match <matchId> expecting 4 players`, followed by `match started with average skill <skill>` once all 4 join.

## Next steps

- Read [Best practices](best-practices.md) for guidelines on hardening and scaling this flow for a live experience.
- Read the [API reference](api.md) for every function, option, limit, and type.
