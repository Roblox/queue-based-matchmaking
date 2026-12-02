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
local Utils = require(script.Parent.Utils)

local NotificationUtils = {}

function NotificationUtils.getShard(lobbyId: string): number
	return Utils.hash(lobbyId, Constants.NOTIFICATION_TOPIC_SHARD_COUNT) + 1
end

function NotificationUtils.getTopic(poolName: string, shard: number): string
	return `mm_notifs_{poolName}_{shard}`
end

function NotificationUtils.getHeartbeatTopic(poolName: string): string
	return `mm_heartbeats_{poolName}`
end

function NotificationUtils.getPairKey(lobbyId: string, partitionNumber: number): string
	return `{lobbyId}/{partitionNumber}`
end

return NotificationUtils
