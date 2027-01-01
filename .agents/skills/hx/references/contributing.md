# Modifying hx's own source

In hx's repository, `AGENTS.md`, `README.md`, and `docs/` are the authoritative specs (see `docs/development.md` for the complete file map and prerequisites). Update the matching `docs/` paragraph whenever a change alters documented behavior.

## Key edit points

| To change | Edit |
|---|---|
| Agent loop, prompt, functions, turns, compaction, skills | `lua/loop.luau` |
| What `hx --init` writes | `lua/overlay.luau` |
| Built-in extensions and internal helpers (`_agents`, `_board`, `_climb`, `_swarm`, `_provider_*`, etc.) | `lua/ext/NAME.luau` |
| This skill (`hx`): `SKILL.md` is compiled into the binary; `references/*.md` are read from disk | `.agents/skills/hx/SKILL.md`, `.agents/skills/hx/references/*.md` |
| Built-in workflow skills (`rpi`, `review`, `context`, `climb`, `board`) and initializers | `lua/skills/NAME/SKILL.md`, `lua/skills/NAME/init.luau` |
| Host primitives, VM, providers, CLI, config, sandbox, ChatGPT helper | `src/*.cpp`, `src/*.h`, `docs/host.md`, `docs/providers.md` |

## Build, test, and lint

```sh
cmake --preset release && cmake --build --preset release
cmake --preset dev && cmake --build --preset dev && ctest --preset dev  # ASan, UBSan, -Werror
```

- **Fast loop while working**:
  - Deterministic Simulation Tests: `build/hx --run tests/dst/run.luau` (or `--suite NAME --seed N`).
  - Targeted end-to-end test: `python3 tests/agent_test.py build/hx AgentTest.test_name`.
- **Required before push**: rebuild after any C++, Luau, or `SKILL.md` edit (Luau sources and built-in `SKILL.md` files are compiled into the binary; `references/*.md` edits need no rebuild) and run `ctest --preset release`.
- **Recommended linters**:
  - `clang-format --dry-run --Werror src/*.cpp src/*.h`
  - `clang-tidy -p build-dev --quiet src/*.cpp`
  - `luau-analyze lua/*.luau lua/ext/*.luau lua/skills/*/init.luau tests/dst/*.luau`

## Repository rules

- Follow `AGENTS.md` (TigerStyle): always-on `HX_ASSERT(cond)` in C++, explicit bounds, no recursion (`misc-no-recursion`), functions <= 70 lines, fixed-width integers for config/protocol fields.
- Use `--!strict` in Luau files (on line 2 for public extensions, since line 1 is the prompt description).
- Write self-documenting code with zero comments; only machine-parsed directives (`--!strict`, `NOLINT`, shebangs, public extension line-1 descriptions, Python CLI usage docstrings) stay.
- Keep existing end-to-end tests in `tests/agent_test.py` intact; they verify the Landlock wall and real process/HTTP behavior.
- Write plain-sentence commit messages stating what is true now (`loop: an edit in a \r\n file keeps its line ends`).
