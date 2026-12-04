# Contributing to QueueBasedMatchmaking

[![Open for community contributions, click to learn more](./.github/assets/open-for-community-contributions.svg)](https://devforum.roblox.com/t/evolving-luau-oss-community-contributions-more/4566806)

## Ways to contribute

- **Bug reports.** Open a [GitHub Issue](https://github.com/Roblox/queue-based-matchmaking/issues/new) with a clear description and reproduction steps.
- **Feature requests.** Open an issue with your idea and rationale.
- **Code contributions.** Fork this repository, create a branch, and submit a PR.

We are unlikely to accept changes that are large in scope or specific to one game. If you need custom logic, fork this repository and keep your own version.

## Repository structure

Source code lives under `src/` and tests live under `test/`:

```
src/        # The library
test/       # Jest specs (*.spec.luau), fakes, and jest.config.luau
scripts/    # run-tests.luau, the entry point CI runs to execute the specs
.lute/      # Local task scripts (analyze, test), run with `lute run <task>`
```

`default.project.json` describes the library layout. `test.project.json` defines the development place for type checking and tests. It mounts `src`, `test`, and `DevPackages`.

Edit only files under `src/` and `test/`. If you want to change the repo tooling, such as `rokit.toml`, `wally.toml`, or the CI workflows, open an issue and ask the maintainers first.

## Code guidelines

Install the CLI tools with [Rokit](https://github.com/rojo-rbx/rokit) and install dev dependencies with Wally:

```bash
rokit install
wally install
```

Format all Luau code with [StyLua](https://github.com/JohnnyMorganz/StyLua), lint it with [Selene](https://kampfkarren.github.io/selene/), and type check it with [luau-lsp](https://github.com/JohnnyMorganz/luau-lsp). Run the full local pipeline with:

```bash
lute run analyze
```

`.lute/analyze.luau` runs `wally install`, Selene, a StyLua check, sourcemap generation, type checking, and a Rojo build. CI runs the same command, so a local pass matches CI. Run StyLua to fix formatting, and fix Selene and luau-lsp diagnostics by hand:

```bash
stylua src test scripts .lute
```

Every behavior change needs tests in `test/`. Tests run in CI via [rocale-cli](https://github.com/Roblox/rocale-cli). See the [rocale-cli repository](https://github.com/Roblox/rocale-cli) for local setup.

To run tests locally after you set up your API key and place IDs, run:

```bash
wally install
export ROBLOX_API_KEY="your generated OCALE API key"
export ROBLOX_UNIVERSE_ID="your test universe id"
export ROBLOX_PLACE_ID="your test place id"
lute run test
```

### Write tests

A test is a `ModuleScript` in `test/` whose name ends in `.spec`, such as `Pool.spec.luau`. Require `describe`, `it`, `expect`, and `jest` from `ReplicatedStorage.DevPackages.JestGlobals`. Specs run against in-memory MemoryStore and MessagingService fakes, so they never touch real data. `test/fakes.luau` provides the shared helpers:

- `fakes.newCloud()` returns an in-memory MemoryStoreService and MessagingService. `failNext` makes calls error, `waitNext` delays a call, and `dropNext` drops messages.
- `fakes.newServer(cloud, jobId)` returns a game server with its own copy of the library. `register` records each `onMatchFound` call in `found` as `{ ticket, match }` and each `onTicketFailed` call in `failed` as `{ ticket, reason }`. It keeps the options table in `options` so a test can change options live. `shutdown` runs its `BindToClose` callbacks.
- `fakes.advance(seconds)` advances Jest's fake clock, and `fakes.spawn` runs a yielding call so the test can keep advancing the clock. Call `jest.useFakeTimers()` in `beforeEach`.

## Set up a fork

1. Create a fork of this repository on GitHub.
2. Generate an OCALE API key if you do not have one:
	- Create a new experience.
	- Open your experience, select **Places**, and note your universe ID and place ID.
	- Open the **API Keys** tab.
	- Create an API key with write access to your experience for `luau-execution-sessions` and `universe-places`.
3. Export the key and IDs to run tests locally. To run CI on pushes to `main` in your fork, add `ROBLOX_API_KEY`, `ROBLOX_UNIVERSE_ID`, and `ROBLOX_PLACE_ID` under **Settings > Secrets and variables > Actions**.

## Pull request guidelines

1. Create a feature branch from `main`.
2. Pass lint, format, and type checks before you open a PR.
3. Write a PR title that describes the change from a user's perspective.
4. Wait for the `Analyze` and `Test` workflows to pass before merging. On fork PRs, `Test` runs only after a maintainer approves it.

## Licensing

By providing code in an issue or opening a pull request, you agree to license that code under the MIT License and state that you have the legal right to do so.
