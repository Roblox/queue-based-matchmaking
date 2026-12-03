-- Runs every check CI runs before the tests. If this passes locally, it passes in CI.
local run = require("./utils/run")

run({ "wally", "install" })

-- selene.toml uses Roblox's std, which rejects lute's string requires, so .lute is format-checked only.
run({ "selene", "src", "test", "scripts" })
run({ "stylua", "-c", "src", "test", "scripts", ".lute" })

-- Tag matches luau-lsp in rokit.toml. --platform=roblox does not load these types.
run({
	"curl",
	"-sSfL",
	"-o",
	"globalTypes.d.luau",
	"https://raw.githubusercontent.com/JohnnyMorganz/luau-lsp/1.70.1/scripts/globalTypes.d.luau",
})
run({ "rojo", "sourcemap", "test.project.json", "-o", "sourcemap.json" })
run({
	"luau-lsp",
	"analyze",
	"--platform=roblox",
	"--definitions=globalTypes.d.luau",
	"--sourcemap=sourcemap.json",
	"--ignore=**/DevPackages/**",
	"src",
	"test",
	"scripts",
})

run({ "rojo", "build", "default.project.json", "-o", "check.rbxm" })
