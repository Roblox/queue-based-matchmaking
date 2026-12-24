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

return table.freeze({
	-- Lobbies are spread across this many match topics, so a server only receives some of the match messages.
	NOTIFICATION_TOPIC_SHARD_COUNT = 3,
	MAX_MEMORY_STORE_VALUE_BYTES = 32 * 1024,
	MAX_MESSAGING_SERVICE_MESSAGE_BYTES = 1024,
	LEADER_LEASE_SECONDS = 30,
	HEARTBEAT_INTERVAL_SECONDS = 10,
	-- How long match notifications can be read back from the archive.
	NOTIFICATION_ARCHIVE_SECONDS = 120,
	-- Longer than NOTIFICATION_ARCHIVE_SECONDS, since partitions are written before the notifications that name them.
	MATCH_RESULTS_SECONDS = 130,
})
