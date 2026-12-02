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

-- Modules take services as arguments instead of calling GetService, so tests can pass fakes.

local Types = require(script.Parent.Types)

export type ServicesTable = {
	AnalyticsService: any,
	MemoryStoreService: any,
	MessagingService: any,
	HttpService: any,
	EncodingService: any,
	LogService: any,
	Players: any,
	DateTime: any,
	game: any,
}

local Services = {}

function Services.roblox(): ServicesTable
	return {
		AnalyticsService = game:GetService("AnalyticsService"),
		MemoryStoreService = game:GetService("MemoryStoreService"),
		MessagingService = game:GetService("MessagingService"),
		HttpService = game:GetService("HttpService"),
		EncodingService = game:GetService("EncodingService"),
		LogService = game:GetService("LogService"),
		Players = game:GetService("Players"),
		DateTime = DateTime,
		game = game,
	}
end

export type Logger = {
	Info: (self: Logger, message: string) -> (),
	Warn: (self: Logger, message: string) -> (),
}

local SEVERITY_BY_LOG_LEVEL: { [Types.LogLevel]: number } = { Info = 1, Warn = 2, None = 3 }

-- Reads options.logLevel on every log, so changing it takes effect right away.
function Services.logger(logService: any, options: Types.Options, poolName: string, component: string): Logger
	local inner = logService:GetLogger("QueueBasedMatchmaking"):GetLogger(component)
	local prefix = `[{poolName}] `
	local function isEnabled(level: Types.LogLevel): boolean
		return SEVERITY_BY_LOG_LEVEL[level] >= SEVERITY_BY_LOG_LEVEL[options.logLevel]
	end
	return {
		Info = function(_, message)
			if isEnabled("Info") then
				inner:Info(prefix .. message)
			end
		end,
		Warn = function(_, message)
			if isEnabled("Warn") then
				inner:Warn(prefix .. message)
			end
		end,
	}
end

return Services
