-- Runs the Jest suite in your test place through Open Cloud, as CI does.
local fs = require("@std/fs")
local json = require("@std/json")
local net = require("@lute/net")
local process = require("@std/process")
local run = require("./utils/run")

local function requireEnv(name: string): string
	local value = process.env[name]
	assert(value and #value > 0, `Missing {name} env var`)
	return value
end

local apiKey = requireEnv("ROBLOX_API_KEY")
local universeId = requireEnv("ROBLOX_UNIVERSE_ID")
local placeId = requireEnv("ROBLOX_PLACE_ID")

run({ "wally", "install" })
run({ "rojo", "build", "test.project.json", "-o", "tests.rbxl" })

-- CI runs share one test place, so run against the version this run publishes,
-- not whatever version is latest when the task starts.
local response = net.client.request(
	`https://apis.roblox.com/universes/v1/{universeId}/places/{placeId}/versions?versionType=Saved`,
	{
		method = "POST",
		headers = {
			["x-api-key"] = apiKey,
			["Content-Type"] = "application/xml",
			["Accept"] = "application/json",
		},
		body = fs.readFileToString("tests.rbxl"),
	}
)
if not response.ok then
	error(`Publishing tests.rbxl failed: {response.status} {response.body}`)
end
local version = json.deserialize(response.body).versionNumber
assert(type(version) == "number", `Publish response had no versionNumber: {response.body}`)

run({
	"rocale-cli",
	"run",
	"--universeId",
	universeId,
	"--placeId",
	placeId,
	"--load.version",
	tostring(version),
	"--script",
	"scripts/run-tests.luau",
	"--verbose",
})
