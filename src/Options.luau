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

local Types = require(script.Parent.Types)

local LOG_LEVELS = { "Info", "Warn", "None" }
local PLAYER_LEAVE_BEHAVIORS = { "RemoveTicket", "None" }
local FUNCTION_OPTIONS = { matchFunction = true, onMatchFound = true, onTicketFailed = true }
local MAX_BY_NUMBER_OPTION = {
	tickIntervalSeconds = 60,
	ticketDurationSeconds = 2147482,
}
local DEFAULT_OPTIONS = {
	tickIntervalSeconds = 2,
	ticketDurationSeconds = 5 * 60,
	logLevel = "Warn",
	playerLeaveBehavior = "RemoveTicket",
}

local watchedOptions: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any

local function getOptionProblem(name: any, value: any): string?
	local max = MAX_BY_NUMBER_OPTION[name]
	if value == nil then
		return if name == "matchFunction" then "matchFunction is required" else nil
	elseif FUNCTION_OPTIONS[name] then
		return if type(value) == "function" then nil else `{name} must be a function`
	elseif max then
		local isValid = type(value) == "number" and value > 0 and value <= max
		return if isValid then nil else `{name} must be a number above 0 and at most {max}`
	elseif name == "logLevel" then
		local isValid = table.find(LOG_LEVELS, value) ~= nil
		return if isValid then nil else `logLevel must be "Info", "Warn", or "None"`
	elseif name == "playerLeaveBehavior" then
		local isValid = table.find(PLAYER_LEAVE_BEHAVIORS, value) ~= nil
		return if isValid then nil else `playerLeaveBehavior must be "RemoveTicket" or "None"`
	end
	return `{tostring(name)} is not an option`
end

local function storeOption(values: { [any]: any }, name: any, value: any)
	values[name] = if value == nil then (DEFAULT_OPTIONS :: any)[name] else value
end

local Options = {}

function Options.getProblem(options: any): string?
	if type(options) ~= "table" or (getmetatable(options) ~= nil and not watchedOptions[options]) then
		return "options must be a table without a metatable"
	end
	for name, value in options :: { [any]: any } do
		local problem = getOptionProblem(name, value)
		if problem then
			return problem
		end
	end
	return getOptionProblem("matchFunction", options.matchFunction)
end

-- Fills in defaults and checks every later assignment, so the matchmaker can read options live.
function Options.watch(options: any): Types.Options
	if watchedOptions[options] then
		return options
	end
	local values = table.clone(DEFAULT_OPTIONS) :: { [any]: any }
	for name, value in options do
		storeOption(values, name, value)
	end
	if table.isfrozen(options) then
		return table.freeze(values) :: any
	end
	table.clear(options)
	setmetatable(options, {
		__index = values,
		__newindex = function(_, name, value)
			local problem = getOptionProblem(name, value)
			if problem then
				error(problem, 2)
			end
			storeOption(values, name, value)
		end,
		__iter = function()
			return next, values
		end,
		__metatable = "The metatable is locked",
	})
	watchedOptions[options] = true
	return options :: any
end

return table.freeze(Options)
