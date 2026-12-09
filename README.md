# QueueBasedMatchmaking

QueueBasedMatchmaking is a cross-server matchmaking module for Roblox. Your servers submit tickets to a shared pool. You write the function that groups tickets into matches and the callbacks that handle each result.

## Installation

### File system

QueueBasedMatchmaking runs only on the server.

1. Download a release archive from [GitHub Releases](https://github.com/Roblox/queue-based-matchmaking/releases).
2. Copy `src` from the archive into your project as `lib/QueueBasedMatchmaking` and keep `init.luau`.
3. Map that folder into `ServerStorage` as a `ModuleScript` named `QueueBasedMatchmaking` in your [Rojo](https://rojo.space/) project file, such as `default.project.json`:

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

4. Require the module from a server script:

   ```lua
   local ServerStorage = game:GetService("ServerStorage")
   local QueueBasedMatchmaking = require(ServerStorage.QueueBasedMatchmaking)
   ```

### Wally

Installing through [Wally](https://wally.run/) will be supported soon.

## Documentation

- [Quickstart](docs/quickstart.md) builds a 4-player skill-based matchmaking flow across a lobby place and an arena place.
- [Writing a match function](docs/writing-a-match-function.md) covers performance, matching logic, testing, and rollout.
- [Best practices](docs/best-practices.md) covers operating and scaling matchmaking in a live experience.
- [API reference](docs/api.md) documents every function, method, option, and type.
- [Architecture](docs/architecture.md) explains the single-leader design, MemoryStore and MessagingService usage, and scaling trade-offs.

## Releases

During beta, releases will be versioned `v0.x.y`, with `x` bumps including breaking changes and `y` bumps being backwards compatible

View all releases on [GitHub Releases](https://github.com/Roblox/queue-based-matchmaking/releases):

- [v0.1.0](https://github.com/Roblox/queue-based-matchmaking/releases/tag/v0.1.0): initial prerelease.

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) for setup, tests, linting, and pull request guidelines.

## License

MIT. See [LICENSE](LICENSE).
