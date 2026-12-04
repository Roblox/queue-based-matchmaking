# QueueBasedMatchmaking

Cross-server matchmaking for Roblox. Servers add tickets to a shared pool. Your match function groups the tickets, and your callback runs once for each of your tickets in a match.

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

- [Quickstart](docs/quickstart.md) builds a 4-player skill-based matchmaking flow across a lobby and arena place.
- [API reference](docs/api.md) documents every function, method, and type.
- [Writing a match function](docs/writing-a-match-function.md) covers tick constraints, indexing `live`, common patterns, backfill, and local testing.
- [Best practices](docs/best-practices.md) covers scale and quotas, custom metrics, live updates, and player tracking.

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) for setup, tests, linting, and pull request guidelines.

## License

MIT. See [LICENSE](LICENSE).
