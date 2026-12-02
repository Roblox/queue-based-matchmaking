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

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local JestGlobals = require(ReplicatedStorage.DevPackages.JestGlobals)
local Services = require(ReplicatedStorage.QueueBasedMatchmaking.Services)

local describe = JestGlobals.describe
local expect = JestGlobals.expect
local it = JestGlobals.it

-- Records each log as "level component message".
local function newLogService(logs)
	local function newLogger(component)
		local logger = {}
		function logger:GetLogger(name)
			return newLogger(name)
		end
		function logger:Info(message)
			table.insert(logs, `Info {component} {message}`)
		end
		function logger:Warn(message)
			table.insert(logs, `Warn {component} {message}`)
		end
		return logger
	end
	return newLogger("root")
end

describe("Services.logger", function()
	it("prefixes the pool name and logs under the component", function()
		local logs = {}
		local logger = Services.logger(newLogService(logs), { logLevel = "Info" } :: any, "duel", "Leader")
		logger:Info("hello")
		expect(logs).toEqual({ "Info Leader [duel] hello" })
	end)

	it("drops logs below logLevel and reads it on every log", function()
		local logs = {}
		local options = { logLevel = "Warn" } :: any
		local logger = Services.logger(newLogService(logs), options, "duel", "Lobby")
		logger:Info("skipped")
		logger:Warn("kept")
		options.logLevel = "None"
		logger:Warn("skipped")
		options.logLevel = "Info"
		logger:Info("kept")
		expect(logs).toEqual({ "Warn Lobby [duel] kept", "Info Lobby [duel] kept" })
	end)
end)
