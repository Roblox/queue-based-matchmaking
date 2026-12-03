--!strict
--!native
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

local Utils = require(script.Parent.Utils)

local HASH_COUNT = 8

local BloomFilter = {}

local function getProbeStart(key: string, bitCount: number): (number, number)
	local hash = Utils.hash32(key)
	-- A step of 0, or one that shares a factor with the bit count, walks the same few bits over and over.
	local step = hash // bitCount % (bitCount - 1) + 1
	return hash % bitCount, step
end

function BloomFilter.build(keys: { string }, byteCount: number): buffer
	assert(byteCount > 0, "bloom byte count must be positive")
	local bitCount = byteCount * 8
	local bits = buffer.create(byteCount)
	for _, key in keys do
		local position, step = getProbeStart(key, bitCount)
		for i = 0, HASH_COUNT - 1 do
			buffer.writebits(bits, position, 1, 1)
			position = (position + step) % bitCount
			step = (step + i) % bitCount
		end
	end
	return bits
end

function BloomFilter.contains(bits: buffer, key: string): boolean
	local bitCount = buffer.len(bits) * 8
	local position, step = getProbeStart(key, bitCount)
	for i = 0, HASH_COUNT - 1 do
		if buffer.readbits(bits, position, 1) == 0 then
			return false
		end
		position = (position + step) % bitCount
		step = (step + i) % bitCount
	end
	return true
end

return BloomFilter
