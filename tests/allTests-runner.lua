-- selene: allow(incorrect_standard_library_use)
local ProcessService = game:GetService("ProcessService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local JestGlobals = require(ReplicatedStorage.Packages.Dev.JestGlobals)
local TestEZ = JestGlobals.TestEZ

local function prune(instance: Instance?)
	if instance then
		for _, descendant in ipairs(instance:GetDescendants()) do
			if descendant.Name:match("%.spec$") or descendant.Name:match("%.story$") then
				descendant:Destroy()
			end
		end
	end
end

local build = ReplicatedStorage:FindFirstChildOfClass("ModuleScript")

-- Prune any developments files that we do not have ownership of
prune(build.Packages)

-- selene: allow(global_usage)
local reporter = if _G.USE_LOUD_REPORTING then TestEZ.Reporters.TextReporter else TestEZ.Reporters.TextReporterQuiet

local results = TestEZ.TestBootstrap:run({ build }, reporter)

ProcessService:ExitAsync(if results.failureCount == 0 then 0 else 1)
