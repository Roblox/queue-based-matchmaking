# QueueBasedMatchmaking

Cross-server matchmaking running fully on Roblox. Your servers submit tickets to a shared pool, and you decide how to match them and what to do when a match is found.

## Installation

The module runs only on the server. Copy `src` into your project as `lib/QueueBasedMatchmaking` and keep `init.luau`. Map that folder into `ServerStorage` as a `ModuleScript` named `QueueBasedMatchmaking` in your [Rojo](https://rojo.space/) project file, such as `default.project.json`:

```json
{
	"name": "my-place",
	"tree": {
		"$className": "DataModel",
		"ServerStorage": {
			"$className": "ServerStorage",
			"QueueBasedMatchmaking": {
				"$path": "lib/QueueBasedMatchmaking"
			}
		}
	}
}
```

Require the module from a server script:

```lua
local ServerStorage = game:GetService("ServerStorage")
local QueueBasedMatchmaking = require(ServerStorage.QueueBasedMatchmaking)
```

## Documentation

- [Writing a match function](docs/writing-a-match-function.md) covers performance, matching logic, and testing and rollout.
- [API reference](docs/api.md) documents every function, method, option, and type.

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) for setup, tests, linting, and pull request guidelines.

## License

MIT. See [LICENSE](LICENSE).
