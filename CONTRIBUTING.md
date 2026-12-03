# Contributing to QueueBasedMatchmaking

[![Open for community contributions, click to learn more](./.github/assets/open-for-community-contributions.svg)](https://devforum.roblox.com/t/evolving-luau-oss-community-contributions-more/4566806)

Thanks for your interest in contributing! This document covers how to set up the project locally, run checks, and submit changes.

## Ways to Contribute

- **Bug Reports:** Open a [GitHub Issue](https://github.com/Roblox/queue-based-matchmaking/issues/new) with a clear description and reproduction steps.
- **Feature Requests:** Open an issue with your idea and rationale.
- **Code Contributions:** Fork this repository, create a branch, and submit a PR (see below for PR guidelines).

## Repository Structure

The repository is a single [Wally](https://wally.run/) package. Source code lives under `src/` and tests under `test/`.

```
src/        # The library, published to Wally
test/       # Jest specs (*.spec.luau), fakes, and jest.config.luau
scripts/    # run-tests.luau, the entry point CI runs to execute the specs
.lute/      # Local task scripts (analyze, test), run with `lute run <task>`
```

`default.project.json` describes the published package layout. `test.project.json` is the development place used for type checking and tests; it mounts `src`, `test`, and `DevPackages`.

Please only make modifications in `src/` and `test/`. If you want to add or modify any of the repo tooling (e.g. `rokit.toml`, `wally.toml`, or the CI workflow), please open an issue and reach out to the maintainers for assistance.

## Code Guidelines

All CLI tools are installed via [Rokit](https://github.com/rojo-rbx/rokit):

```bash
rokit install
wally install
```

Contributions should follow existing code styling. In support of this, we use the following tools:

- All Luau code should be formatted with [StyLua](https://github.com/JohnnyMorganz/StyLua) and pass [Selene](https://kampfkarren.github.io/selene/) linting.
- Static analysis uses [luau-lsp](https://github.com/JohnnyMorganz/luau-lsp). Run the full local pipeline (wally install, Selene, StyLua check, sourcemap, type check, build) with:

```bash
lute run analyze
```

This is defined in `.lute/analyze.luau` and is the same pipeline CI runs — if it passes locally, it passes in CI. StyLua can fix formatting for you; Selene and luau-lsp report problems for you to fix by hand:

```bash
stylua src test scripts .lute
```

Additionally:

1. Every functionality change should come with tests that express the desired behavior of the code being added.
2. Tests live in `test/` and run in CI via [rocale-cli](https://github.com/Roblox/rocale-cli). See the [rocale-cli repository](https://github.com/Roblox/rocale-cli) for instructions on setting up local test execution.
3. Small, incremental contributions are preferred over sweeping changes.

To run tests in Studio without an API key, follow [Testing](README.md#testing) in the README.

Running tests through Open Cloud, as CI does (see [Setting up a Fork](#setting-up-a-fork) for the API key and IDs):

```bash
wally install
export ROBLOX_API_KEY="your generated OCALE API key"
export ROBLOX_UNIVERSE_ID="your test universe id"
export ROBLOX_PLACE_ID="your test place id"
lute run test
```

## Setting up a Fork

1. Create a fork of the repository using the GitHub UI.
2. Generate an API key for OCALE (skip if you already have this):
	- Create a new experience.
	- Go to your newly created experience, click on Places, and get your universe and place ID.
	- Navigate to the API Keys tab.
	- Create a new API key with write access to your experience for `luau-execution-sessions` and `universe-places`.
3. Export the key and IDs to run tests locally. To also run CI on your fork when you push to its `main`, add them under Settings → Secrets and variables → Actions:
	- `ROBLOX_API_KEY`
	- `ROBLOX_UNIVERSE_ID`
	- `ROBLOX_PLACE_ID`

## Pull Request Guidelines

When submitting a pull request:

1. Create a feature branch from `main`.
2. Ensure lint, format, and type checks pass before opening a PR.
3. Write a clear PR title that describes the change from a user's perspective.
4. All pull requests must pass the `CI` workflow before merging. CI runs on fork PRs only after a maintainer approves them, so expect a short wait.

## Licensing

By providing code in an issue or opening a pull request, you agree to license that code under the MIT License, and indicate that you have the legal right to do so.
