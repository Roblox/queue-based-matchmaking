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
local Services = require(script.Parent.Services)
local Types = require(script.Parent.Types)
local Utils = require(script.Parent.Utils)

local SUBSCRIBE_RETRY_SECONDS = 1
local MAX_SUBSCRIBE_RETRY_SECONDS = 30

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

function NotificationUtils.compareMessageKeys(a: Types.MessageKey, b: Types.MessageKey): number
	if a.e ~= b.e then
		return a.e - b.e
	elseif a.g ~= b.g then
		return a.g - b.g
	end
	return a.n - b.n
end

-- Retries until it subscribes or shouldContinue returns false, which returns nil.
function NotificationUtils.subscribeWithRetryAsync(
	messagingService: MessagingService,
	logger: Services.Logger,
	topicName: string,
	onMessage: (any) -> (),
	shouldContinue: () -> boolean,
	onFailed: ((err: string) -> ())?
): RBXScriptConnection?
	local delaySeconds = SUBSCRIBE_RETRY_SECONDS
	while shouldContinue() do
		local ok, result = pcall(messagingService.SubscribeAsync, messagingService, topicName, function(message)
			onMessage(message.Data)
		end)
		if ok then
			logger:Info(`subscribed to {topicName}`)
			return result
		end
		if onFailed then
			onFailed(tostring(result))
		end
		logger:Warn(`failed to subscribe to {topicName}: {result}`)
		task.wait(delaySeconds)
		delaySeconds = math.min(delaySeconds * 2, MAX_SUBSCRIBE_RETRY_SECONDS)
	end
	return nil
end

return NotificationUtils
