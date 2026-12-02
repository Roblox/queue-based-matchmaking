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
local Types = require(script.Parent.Types)

local NotificationArchive = {}
NotificationArchive.__index = NotificationArchive

export type NotificationArchive = typeof(setmetatable(
	{} :: {
		poolName: string,
		memoryStoreService: MemoryStoreService,
	},
	NotificationArchive
))

function NotificationArchive.new(poolName: string, memoryStoreService: MemoryStoreService): NotificationArchive
	return setmetatable({
		poolName = poolName,
		memoryStoreService = memoryStoreService,
	}, NotificationArchive)
end

local function getArchiveMap(self: NotificationArchive, key: Types.MessageKey): MemoryStoreHashMap
	return self.memoryStoreService:GetHashMap(`mm_notifs_archive_{self.poolName}_{key.e}_{key.g}`)
end

local function getEntryKey(shard: number, key: Types.MessageKey): string
	return `{shard}_{key.n}`
end

function NotificationArchive.writeAsync(self: NotificationArchive, shard: number, notification: Types.MatchNotification)
	getArchiveMap(self, notification.k):SetAsync(
		getEntryKey(shard, notification.k),
		notification,
		Constants.NOTIFICATION_ARCHIVE_SECONDS
	)
end

function NotificationArchive.readAsync(
	self: NotificationArchive,
	shard: number,
	key: Types.MessageKey
): Types.MatchNotification?
	return getArchiveMap(self, key):GetAsync(getEntryKey(shard, key))
end

return NotificationArchive
