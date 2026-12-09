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

local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local BloomFilter = require(ReplicatedStorage.QueueBasedMatchmaking.BloomFilter)
local JestGlobals = require(ReplicatedStorage.DevPackages.JestGlobals)

local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it

describe("BloomFilter", function()
	-- The publisher's density: 3 keys per 6 bytes.
	it("contains every key and few others at full capacity", function()
		local keys = {}
		for _ = 1, 200 do
			table.insert(keys, `{HttpService:GenerateGUID(false)}/1`)
		end
		local bits = BloomFilter.build(keys, 400)
		for _, key in keys do
			expect(BloomFilter.contains(bits, key)).toBe(true)
		end
		local falsePositives = 0
		for _ = 1, 10000 do
			if BloomFilter.contains(bits, `{HttpService:GenerateGUID(false)}/1`) then
				falsePositives += 1
			end
		end
		expect(falsePositives / 10000).toBeLessThan(0.002)
	end)

	-- 48 bytes is the smallest bloom the publisher sends. A key whose probes land on the same bit
	-- leaves the filter with fewer bits to tell it apart from other keys.
	it("sets a distinct bit for almost every probe of a key in the smallest bloom", function()
		local byteCount = 48
		local keysWithEveryBit = 0
		for index = 1, 1000 do
			local bits = BloomFilter.build({ `key{index}` }, byteCount)
			local setBits = 0
			for position = 0, byteCount * 8 - 1 do
				setBits += buffer.readbits(bits, position, 1)
			end
			if setBits == 8 then
				keysWithEveryBit += 1
			end
		end
		expect(keysWithEveryBit / 1000).toBeGreaterThanOrEqual(0.97)
	end)
end)
