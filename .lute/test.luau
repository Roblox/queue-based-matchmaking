-- Runs the Jest suite in your test place through Open Cloud, as CI does.
local process = require("@std/process")
local run = require("./utils/run")

local function requireEnv(name: string): string
	local value = process.env[name]
	assert(value and #value > 0, `Missing {name} env var`)
	return value
end

requireEnv("ROBLOX_API_KEY")

run({
	"rocale-cli",
	"run",
	"--universeId",
	requireEnv("ROBLOX_UNIVERSE_ID"),
	"--placeId",
	requireEnv("ROBLOX_PLACE_ID"),
	"--load.project",
	"test.project.json",
	"--script",
	"scripts/run-tests.luau",
	"--verbose",
})
