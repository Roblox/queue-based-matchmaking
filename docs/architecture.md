# Architecture Design

# Overview

This library exposes a `QueueBasedMatchmaking` module. Developers create a matchmaker instance with `registerAsync`, specifying a `poolName` that is used for pooling tickets and a `matchFunction` that proposes matches from those tickets. Players are added to pools with `addToPoolAsync` and get notified when a match for a user on the current server is found with `onMatchFound` callbacks. Devs can teleport all matched players to the same reserved server via a `matchId` and retrieve info for that reserved server via `getMatchAsync`

The library implements a leader-elected matchmaker, with one leader per pool x `MatchmakingType`. Lobbies will push tickets into Memory Stores, Leaders will synchronize tickets from Memory Stores into a local cache, run the MatchFunction in-memory on the entire pool of tickets, and broadcast results back to Lobbies via Memory Stores \+ Messaging Service. *On paper*, each pool will have a max throughput of \~5k tickets/sec

# Library Interface

The library exposes the following interface

```lua
type QueueBasedMatchmaking = {
    registerAsync: (poolName: string, options: MatchmakerOptions) -> Matchmaker, -- Register this lobby for matchmaking on the given pool. Lobbies can call this multiple times to register for multiple pools. Developers should call this on startup for every lobby server to every pool 
    getMatchAsync: (matchId: string) -> Match, -- Retrieve the Match info for the given MatchId (Ticket IDs, custom MatchData, etc). Typically called by reserved servers on startup
}

type Matchmaker = {
    addToPoolAsync: (self: Matchmaker, data: {[string]: any}?) -> Ticket, -- Add a Ticket to the pool with the given developer-defined data
    removeFromPoolAsync: (self: Matchmaker, ticketId: string) -> boolean, -- Attempts to cancel a ticket. Returns false if ticket was already matched. Returns true if the ticket hasn't been matched, but does not guarantee cancelation will be processed before a match has been found
    getStats: (self: Matchmaker) -> Stats?, -- Returns cached stats for the current matchmaker - number of tickets, avg wait time, etc
    unregisterAsync: (self: Matchmaker) -> (), -- Clean up when server is shutting down
}

type MatchProposal = {
    tickets: {Ticket}, -- List of tickets that comprise the proposed match
    matchData: {[string]: any}, -- Developer-defined data for the proposed match
}

type MatchmakerOptions = {
    matchFunction: (live: {Ticket}) -> {MatchProposal}, -- The core function to use for matching tickets together. Given all live tickets in the pool, return match proposals from those tickets. Unmatched tickets remain in the pool
    onMatchFound: ((ticket: Ticket, match: Match) -> ())?, -- Callback whenever a ticket on this server has been matched
    onTicketFailed: ((ticket: Ticket, reason: "Expired" | "Removed") -> ())?, -- Callback whenever a ticket is no longer attempting to be matched
    tickIntervalSeconds: number?, -- [default: 2] Frequency the matchmaker runs its loop, in seconds between ticks
    ticketDurationSeconds: number?, -- [default: 300] Number of seconds a ticket lasts before expiring
    logLevel: ("Info" | "Warn" | "None")?, -- Logging verbosity
}

type Ticket = {
    id: string, -- ID assigned at creation (base64 encoded 8-byte random)
    createdAtMs: number, -- Unix milliseconds timestamp when this ticket was created
    durationSeconds: number, -- Ticket TTL
    data: {[string]: any}, -- Developer-defined data to be used for matchmaking
}

type Match = {
    matchId: string, -- A GUID for the match. Can be used as a reserved server teleport destination
    ticketIds: {string}, -- List of ticketIds that are part of the match
    matchData: {[string]: any}, -- Developer-defined data for the match
}
```

# Library Architecture

![Tick phases: Gather, Match, Broadcast](./images/architecture-tick.png)
![Architectural overview](./images/architecture-overview.png)

Architecture diagram for a Tick with Gather, Match, and Broadcast phases. Omitted: Leader election & lease (`mm_leader`), Leader bootstrapping (`mm_history`), and getMatchAsync support (`mm_match_lookup`)

## Overview

To solve Queue-Based Matchmaking (QBMM) there’s three major problems:

1. How to gather state (tickets) from a large number of source servers  
2. How to run the logic itself that matches tickets together  
3. How to broadcast the results of those matches back to the source servers

Terminology:

* Tick: one loop of matchmaker logic on the leader. By default, once every 2 sec. Each Tick has Gather, Match, and Broadcast steps  
* Generation: the number of loops that have run on a given leader
* Era: the number of leader elections that have run
* Ticket: a single entry in the matchmaking pool. Represents a single user or group’s intent to be matchmade  
* TicketId: a randomly generated 8-byte number that uniquely identifies a ticket. Typically base64 encoded
* Lobby: a server that submits a ticket and waits for a match notification
* Leader: the server that is running the matchmaking loop (Tick)

## Prereq: Rate Limits

A significant portion of the architecture is to work within the limits of Memory Stores and Messaging Service. Most relevant limits are \-

[Memory Stores](https://create.roblox.com/docs/cloud-services/memory-stores#limits-and-quotas):

* Works on a “Request Unit” system. Generally, each item read or written counts as a unit  
* 30k/min request units per partition. SortedMap and Queue always live on a single partition (single key), HashMaps live on many partitions (many keys)
* SortedMap and Queue have no individual rate limits. Instead, they’re capped by the shared per-partition limit above  
* HashMaps are limited to 5k/min writes and 15k/min reads for a single key  
* Max 32KB for any individual entry in SortedMap, Queue, and HashMap  
* Universe-wide: 1k \+ 120\*CCU /min. We assume up to 20% of players are in a pool when checking against quota usage in this design

[Messaging Service](https://create.roblox.com/docs/reference/engine/classes/MessagingService):

* No defined limit on the number of topics and subscriptions per topic across a Universe  
* Max 1KB per message  
* Publishing: 600 \+ 240\*ServerPlayerCount messages /min. We assume worst case of only 1 player in the Leader server in this design (14/sec)  
* Receiving (entire Universe): 400 \+ 200\*NumServers /min  
* Receiving (per topic): 40 \+ 80\*NumServers /min  

Servers:

* 100 requests/sec. There's no actual limit, but we shouldn’t expect a single server to be able to make hundreds/thousands of round trips per sec, even if those requests are parallelized

## Gathering State

We will use event ingestion Memory Store Queues to communicate from Lobbies to Leaders, keyed on `mm_ingest_tickets_<Pool>_<Era>_<Shard>`. When a Lobby calls library method `addToPoolAsync()` it will create a ticket that contains all the information that was passed in, chooses a shard based on a hash of the ticket’s ID, and puts it in the appropriate Queue as a `TicketAdd` event. When a Lobby calls library method `removeFromPoolAsync()` it will put that ticket’s ID into a `TicketRemoval` event of the same Queue.

Leaders will drain all events from the Queues and maintain an in-memory cache of all live tickets in the pool. In each Tick they will call `ReadAsync(100, false, 0)`, up to 16x per Queue shard, and add or remove tickets from cache as specified by the events

Scalability:

* `mm_ingest_tickets`: Queue is limited by the 30k/min per-partition limit. Every entry will be created once, read once, and deleted once. This limits each Queue to a throughput of \~167 tickets/sec. By sharding, we raise the throughput to 167/sec x NumShards, at the cost of a small increase in round trips   
* Sharding is dynamic, based on the historical rate of events. NumShards starts at 1 and the Leader scales this up whenever it detects a pool's ingest is close to throttling
* Only bulk operations are used on the leader to minimize round trips. 1k tickets /sec with 10% cancelations requires \~44 round trips per Tick

## Matching Tickets

Leaders will call `matchFunction` with the list of live Tickets. The returned value is a list of match proposals, where each proposal contains the Tickets to match together and some custom metadata (ex: selected map or game mode for the match). Leaders will validate results such as ensuring no ticket appears in multiple proposals, etc

Because pools are split by `MatchmakingType`, only tickets with eligible platform / cross-play restrictions will be matched

All valid match proposals get a GUID MatchId and move on to broadcasting

Scalability:

* Validity checks are simple and in-memory. The hard part is avoiding n^2 (or worse) matchmaking logic that won’t scale. For large pools with multi-dimensional matching, the expectation is to take advantage of Leaders being stateful and maintain incremental secondary indices over tickets

## Broadcasting Matches

Broadcasting match results from leaders back to lobbies is tricky. Leaders need to work around limited Messaging Service throughput, unreliable Messaging Service delivery, a lack of bulk Memory Store write APIs, and the per-key Memory Store HashMap limit

The library uses an approach where heavy data is stored in Memory Stores and Messaging Service is only used as a “you have a result ready \- go fetch it” ping

Leaders start by batching Matches into partitions. Each partition holds Matches for up to 500 tickets or 32KB, whichever is hit first. Leaders store partitions into Memory Store HashMap entries keyed by `mm_match_<Pool>_<Era>_<Generation>_<Partition>`

Leaders then construct messages to send via Messaging Service. Messages are limited to 1KB. We use \~100 bytes for communicating metadata like era, generation, ingest shard count, etc, and \~900 bytes for communicating the list of tickets present in each partition. Assuming the worst case of only 1 player in the leader server, publishing is limited to 14 msg/sec. If we published a CSV of base64 encoded ticketIds (12 chars each \+ ‘,’), a single leader would be limited to publishing \~60 tickets/msg or \~850 tickets/sec. To break past this barrier, we introduce a Bloom Filter. (Background: a [Bloom Filter](https://en.wikipedia.org/wiki/Bloom_filter) allows you to compress a large set of objects into a dense lossy binary format. You can query the filter and ask “is this object in the set” and either get an answer “maybe” or “definitely not”). With Bloom filters, we can encode 450 tickets into 900 bytes (12 bits per ticketId \+ base64 encoding overhead. \~0.3% false positive query rate), increasing our worst-case throughput to 450 tickets/msg, 6.3k tickets/sec. Better yet, since the size of the filter is independent of the original size of individual elements, we can encode Lobby Job IDs + partition number rather than ticket IDs, allowing us to increase throughput if lobbies are tracking multiple tickets

Each message is only relevant to a subset of servers \- the servers that have results in the given message. To reduce Messaging Service quota usage, topics are sharded by the Lobby Job ID of the ticket. Each lobby will subscribe to the topic shard that its Job ID hashes to. Leaders dual-write messages: to Messaging Service topics `mm_notifs_<Pool>_<Shard>` and to Memory Store HashMap entries `mm_notifs_archive_<Pool>_<Era>_<Generation>_<Shard>_<MessageNum>` (see Missed Message Detection). To further reduce Messaging Service quota usage, Lobbies only subscribe to the notifications topic while they are tracking a Ticket.

After broadcasting messages, Leaders write the current notification cursors and full list of matched Ticket IDs into a Memory Store SortedMap entry `mm_history_<Pool>_<Era>_<Generation>_<Entry>`. They write up to ~2.5k Ticket IDs per entry and split a generation’s matched TicketIds across multiple entries if needed. This will be used for Leader Re-Election bootstrapping (see below)

Once a lobby receives a message, it tests its Job ID on the Bloom Filter in the message. For every hit, it grabs the relevant `mm_match` partition and searches through it to confirm tracked tickets appear in a match. Once found, it calls `onMatchFound` with the Match. It also records the match in a HashMap entry `mm_match_lookup_<MatchId>` so that future `getMatchAsync` calls can retrieve the match details

Scalability:

* Devs should keep Match.matchData small to avoid filling the 32KB limit for a partition's HashMap value. A 2v2 game gets ~120 bytes of MatchData before hitting the 32KB limit at 500 tickets. Larger MatchData will require splitting results across more partitions, increasing Memory Store writes
* In the worst case, each partition will be fetched once per ticket from lobbies (plus some bloom filter false positive reads). By limiting to 200 tickets per partition, we limit how hot a single key can get
* Bloom filter pressure test. Imagine 5k tickets/sec, 120sec avg match time (600k active tickets in pool with each one coming from a different lobby), about a third of notifications have multiple partitions, and a 0.3% false positive rate: There will be 600k \*0.003 * 1.33 \=\> 2.4k extra reads per partition, which is still below the 15k/min rate limit for a single key  
* Messages received per topic scales with the total number of servers. Assuming only a subset of lobbies have live Tickets, The Leader publish limit will be hit significantly sooner

## Heartbeats

Leaders have another Messaging Service topic, `mm_heartbeats_<Pool>`, which publishes one message every ten seconds. Messages contain some duplicate information from match notifications (era, generation, etc - used for Missed Message Detection below), live stats like pool ticket count, and runtime information like ingest shard count and whether the leader is about to shut down (see Leader Election below). All Lobbies subscribe to heartbeats. The library won't use the full 1 KB message size, allowing developers to add their own custom live stats if desired

## Missed Message Detection

Lobbies keep track of which messages they have seen: a single "I have seen every message up to this point" cursor (`checkedUpToKey`) and individual "I have seen these messages" entries (`seen`) for messages after the cursor. Match notifications and heartbeats contain keys pointing to the last generation/era/messageNum. Lobbies check these keys against their message tracking to make sure they haven't missed any messages. If they did, they can fetch a copy from `mm_notifs_archive`. Those archived messages also contain pointers to previous keys, forming a chain that lobbies can walk through to ensure multiple consecutive missed messages can be recovered 

Note: this strategy is designed to protect against a random 1% drop in Messaging Service messages. Messaging Service outages will cause an outage in the matchmaker

## Leader Election and Re-Election

**Election**  

Leader election takes place over 5 seconds. The goal is to find a Lobby which will live for a long time (public server with no shutdown scheduled) and is located near Roblox's core datacenters (minimize cloud services round trip latency). Lobbies read/write to a shared Memory Store key `mm_leader_<Pool>`. If they read the key and see that they have a higher priority, they write themselves in as the next Leader. Once the election phase is complete, the winning Lobby writes itself as the Leader into that key and assumes the Leader role, incrementing the era

In order to not throttle the Memory Store key, Lobbies jitter their reads over `lobbyCount / 150` seconds (with `lobbyCount` coming from the most recent heartbeat stats). This limits to 150 reads/sec against the key and keeps it from getting rate limited, with the trade-off that not all Lobbies can participate in election

**Handoff**  
Occasionally, the Leader server will be shut down and will need to hand off state to the next leader. The impact depends on whether it was a Clean Shutdown with BindToClose or a Hard Crash (note: the vast majority of servers have Clean Shutdowns)

*Clean Shutdown.* BindToClose has 30 seconds to complete. If a Tick is in progress, the Leader will let it complete. It will then release its lease on being the leader and send a final heartbeat with a flag indicating that it is stepping down as leader. This lets a new leader election process start immediately and get a new leader elected in 5 seconds

*Hard Crash.* The process could be at any point during a crash and there won’t be any handoff state. Worst case scenario: a crash in the middle of writing archive entries can result in only a subset of matched tickets getting notified of their match, leading to partial games. It will also take up to 35 seconds for a new Leader to be elected (30 seconds leader lease TTL + 5 seconds election process), during which no matches will be formed. While unfortunate, these are temporary blips that will recover on their own

**Bootstrap**  
When a new Leader comes up, the pool cache needs to be rebuilt. New Leaders start by reading `mm_history` data to understand the state of the pool (previously matched Ticket IDs, last `previousKey`, etc). They broadcast a heartbeat to notify Lobbies that a new leader has been elected (i.e. era has incremented). Lobbies will re-enqueue all live tickets into a new set of Memory Store Queues intended for the new Leader. Each lobby only needs to submit a single batch event for all live tickets it’s tracking, reducing Queue usage from O(tickets) to O(lobbies). Leaders can drop tickets which have already been matched (from `mm_history`) but the Lobbies hadn’t become aware of yet

# FAQ

**Why not a multi-leader architecture?**  
There’s two key problems:

* Multi-leader requires a conflict resolution step. The typical architecture would be to have a ticket\_state HashMap and record Pending \| Locked \| Matched for each ticket, using UpdateAsync to ensure a ticket only moves from Pending \-\> Locked and Locked \-\> Matched. When a leader has a match proposal, it would need to update the state of all tickets one by one to Pending \-\> Locked, then one by one again to Locked \-\> Matched. If any ticket can’t be moved from Pending \-\> Locked, it would have to roll back all other tickets from Locked \-\> Pending. If there’s zero contention, this would add 5 Memory Store request units per ticket (1 Create \+ 2 Update) and 3xNumTicket requests for leaders to deal with  
* Developers must be intentional about reducing contention. Running the same logic with the same data on multiple leaders concurrently is guaranteed to cause contention. Developers would need to create a different algorithm per leader to increase the chances that match proposals have distinct sets of tickets, which greatly increases implementation complexity

Ultimately, if a dev wants multiple leaders, the easiest solution is to partition players across pools and avoid contention altogether. This is supported by the library, since pools can be arbitrarily created. Developers can decide how to partition their players (e.g. by Game Mode, Region, or randomly distributed if their scale is high enough)

**What happens to server frame rate on the Leader?**  

This is something devs will have to manage. There is no way to run a “background thread” on servers (parallel luau is close, but it still requires the code to finish before the current frame can end). The MatchFunction needs to yield periodically to allow the current frame to end. The library can provide stats / logging / warnings for MatchFunction timing and impact on heartbeat
