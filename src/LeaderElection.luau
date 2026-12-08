--!strict
-- Copyright 2026 Roblox Corporation
--
-- Permission is hereby granted, free of charge, to any person obtaining a copy
-- of this software and associated documentation files (the "Software"), to deal
-- in the Software without restriction, including without limitation the rights
-- to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
-- copies of the Software, and to permit persons to whom the Software is
-- furnished to do so, subject to the following conditions:
--
-- The above copyright notice and this permission notice shall be included in all
-- copies or substantial portions of the Software.
--
-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
-- IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
-- FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
-- AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
-- LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
-- OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
-- SOFTWARE.

local Constants = require(script.Parent.Constants)

local STATE_KEY = "state"
local ELECTION_DURATION_SECONDS = 5
local CLAIM_WINDOW_SECONDS = 5
-- MemoryStore's longest expiration.
local STATE_EXPIRATION_SECONDS = 45 * 24 * 60 * 60
local LEASE_MS = Constants.LEADER_LEASE_SECONDS * 1000

local REGION_PRIORITY: { [string]: number } = {
	ASH = 1,
	CHI = 1,
	DFW = 1,
	IAD = 1,
	LAX = 1,
	LGA = 1,
	MIA = 1,
	ORD = 1,
	PDX = 1,
	SEA = 1,
	SFO = 1,
	AMS = 2,
	CDG = 2,
	DUB = 2,
	FRA = 2,
	GRU = 2,
	LHR = 2,
	BOM = 3,
	NRT = 3,
	SIN = 3,
	SYD = 3,
}
local UNKNOWN_REGION_PRIORITY = 4

-- Stored in MemoryStore, so keys are one letter.
type OpenState = {
	p: "open", -- phase
	e: number, -- era
	i: string, -- electionId
	d: number, -- endsAtMs
	c: string, -- candidateId
	r: number, -- regionPriority
	v: boolean, -- isPrivate
	s: boolean?, -- isRestartScheduled: nil from servers on versions before it was added
}

type LeaseState = {
	p: "leader", -- phase
	e: number, -- era
	i: string, -- electionId
	d: number, -- endsAtMs
	c: string, -- candidateId
}

type State = OpenState | LeaseState

local LeaderElection = {}
LeaderElection.__index = LeaderElection

export type LeaderElection = typeof(setmetatable(
	{} :: {
		jobId: string,
		candidateId: string,
		regionPriority: number,
		isPrivate: boolean,
		isRestartScheduled: boolean,
		stateMap: MemoryStoreSortedMap,
		electionId: string?,
		era: number?,
		httpService: HttpService,
		dateTime: typeof(DateTime),
	},
	LeaderElection
))

function LeaderElection.new(
	poolName: string,
	jobId: string,
	serverRegion: string,
	isPrivate: boolean,
	memoryStoreService: MemoryStoreService,
	httpService: HttpService,
	dateTime: typeof(DateTime)
): LeaderElection
	return setmetatable({
		jobId = jobId,
		candidateId = httpService:GenerateGUID(false),
		regionPriority = REGION_PRIORITY[string.upper(serverRegion)] or UNKNOWN_REGION_PRIORITY,
		isPrivate = isPrivate,
		isRestartScheduled = false,
		stateMap = memoryStoreService:GetSortedMap(`mm_leader_{poolName}`),
		electionId = nil,
		era = nil,
		httpService = httpService,
		dateTime = dateTime,
	}, LeaderElection)
end

local function isOwn(self: LeaderElection, state: State): boolean
	return state.c == self.candidateId
end

local function isOwnLease(self: LeaderElection, state: State, electionId: string): boolean
	return state.p == "leader" and state.i == electionId and isOwn(self, state)
end

local function newCandidate(self: LeaderElection, era: number, electionId: string, endsAtMs: number): OpenState
	return {
		p = "open",
		e = era,
		i = electionId,
		d = endsAtMs,
		c = self.candidateId,
		r = self.regionPriority,
		v = self.isPrivate,
		s = self.isRestartScheduled,
	}
end

local function newLease(self: LeaderElection, era: number, electionId: string, endsAtMs: number): LeaseState
	return { p = "leader", e = era, i = electionId, d = endsAtMs, c = self.candidateId }
end

local function forgetLeadership(self: LeaderElection)
	self.electionId = nil
	self.era = nil
end

-- The winner needs time to see the election closed and claim the lease.
local function isVacant(state: State, nowMs: number): boolean
	if state.p == "leader" then
		return nowMs >= state.d
	end
	return nowMs >= state.d + CLAIM_WINDOW_SECONDS * 1000
end

-- Public servers first, then servers without a restart scheduled, since those would hand leadership over again
-- soon, then region.
local function outranks(self: LeaderElection, incumbent: OpenState): boolean
	local isIncumbentRestartScheduled = incumbent.s == true
	if self.isPrivate ~= incumbent.v then
		return not self.isPrivate
	elseif self.isRestartScheduled ~= isIncumbentRestartScheduled then
		return not self.isRestartScheduled
	end
	return self.regionPriority < incumbent.r
end

local function joinElectionAsync(self: LeaderElection): State?
	local joined: State? = nil
	self.stateMap:UpdateAsync(STATE_KEY, function(current: State?): State?
		local nowMs = self.dateTime.now().UnixTimestampMillis
		joined = nil
		if current == nil or isVacant(current, nowMs) then
			local era = if current then current.e else 0
			local electionId = self.httpService:GenerateGUID(false)
			joined = newCandidate(self, era, electionId, nowMs + ELECTION_DURATION_SECONDS * 1000)
			return joined
		elseif not isOwn(self, current) then
			if current.p == "open" and nowMs < current.d and outranks(self, current) then
				joined = newCandidate(self, current.e, current.i, current.d)
				return joined
			end
			return nil
		elseif current.p == "leader" then
			joined = newLease(self, current.e, current.i, nowMs + LEASE_MS)
			return joined
		end
		joined = current
		return nil
	end, STATE_EXPIRATION_SECONDS)
	return joined
end

local function claimElectionAsync(self: LeaderElection, electionId: string): number?
	local era: number? = nil
	self.stateMap:UpdateAsync(STATE_KEY, function(current: State?): State?
		era = nil
		if current == nil or current.i ~= electionId or not isOwn(self, current) then
			return nil
		elseif current.p == "leader" then
			era = current.e
			return nil
		end
		local nowMs = self.dateTime.now().UnixTimestampMillis
		if nowMs < current.d then
			return nil
		end
		local claimedEra = current.e + 1
		era = claimedEra
		return newLease(self, claimedEra, electionId, nowMs + LEASE_MS)
	end, STATE_EXPIRATION_SECONDS)
	return era
end

function LeaderElection.tryAcquireAsync(self: LeaderElection): number?
	local state = joinElectionAsync(self)
	local era: number? = nil
	if state and state.p == "leader" then
		era = state.e
	elseif state then
		local waitMs = state.d - self.dateTime.now().UnixTimestampMillis
		if waitMs > 0 then
			task.wait(waitMs / 1000)
		end
		era = claimElectionAsync(self, state.i)
	end
	if state == nil or era == nil then
		forgetLeadership(self)
		return nil
	end
	self.electionId = state.i
	self.era = era
	return era
end

function LeaderElection.renewAsync(self: LeaderElection): number?
	local electionId, era = self.electionId, self.era
	if electionId == nil or era == nil then
		return nil
	end
	local renewed = false
	self.stateMap:UpdateAsync(STATE_KEY, function(current: State?): State?
		renewed = false
		if current == nil or not isOwnLease(self, current, electionId) then
			return nil
		end
		renewed = true
		return newLease(self, era, electionId, self.dateTime.now().UnixTimestampMillis + LEASE_MS)
	end, STATE_EXPIRATION_SECONDS)
	if not renewed then
		forgetLeadership(self)
		return nil
	end
	return era
end

-- Takes effect from this server's next election. A lease it already holds is kept until the server closes.
function LeaderElection.markRestartScheduled(self: LeaderElection)
	self.isRestartScheduled = true
end

-- Ends the lease now, so the next leader doesn't wait for it to expire.
function LeaderElection.tryReleaseAsync(self: LeaderElection): boolean
	local electionId = self.electionId
	forgetLeadership(self)
	if electionId == nil then
		return false
	end
	local released = false
	self.stateMap:UpdateAsync(STATE_KEY, function(current: State?): State?
		released = false
		if current == nil or not isOwnLease(self, current, electionId) then
			return nil
		end
		released = true
		return newLease(self, current.e, electionId, self.dateTime.now().UnixTimestampMillis)
	end, STATE_EXPIRATION_SECONDS)
	return released
end

return LeaderElection
