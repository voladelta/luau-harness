# AGENTS.md

## Style

Adapted from TigerStyle (safety, performance, developer experience — in that order):

- **Assertions**: Distinguish programmer errors (assert and crash) from operating errors (I/O, network, user or model
  input — handle explicitly). In C++, use always-on `HX_ASSERT(cond)` from `src/sys.h` (never stripped by `NDEBUG`)
  for preconditions, postconditions, Lua stack balance, and paired invariants (before/after serialization, rule
  construction, and permission round-trips). Split compound checks (`HX_ASSERT(a); HX_ASSERT(b);`), use `static_assert`
  for constant and layout invariants, and prefer assertions over comments for non-obvious invariants.
- **Control flow and bounds**: Keep control flow simple and explicit. No recursion (enforced by `misc-no-recursion` in
  `.clang-tidy` for C++). Bound all loops, queues, retries, and sizes explicitly; event/poll loops terminate on explicit
  EOF, signal, or deadline. State invariants positively (`index < count`), split complex compound boolean conditions,
  and cover both positive and negative spaces.
- **Functions (~70 lines)**: Keep functions at or under 70 lines. Centralize branching in the parent function and keep
  leaf helpers pure ("push `if`s up, `for`s down"). Declare variables at the smallest scope, close to use.
- **Naming and signatures**: Use `snake_case`, avoid abbreviations (beyond loop counters and standard `L`/`fd`), and
  use big-endian names with units or qualifiers last (`timeout_secs`, `latency_ms_max`, `size_bytes`,
  `output_tokens_max`). Keep `index`, `count`, and `size` distinct. Prefix single-caller helpers with the caller's name.
  Use named option structs or tables when adjacent parameters share a type; prefer simpler return types (`void` over
  `bool` over optional over expected).
- **Types and formatting**: Use fixed-width integers (`std::uint32_t`, `std::int64_t`) for config, persisted, protocol,
  and limit fields; keep `int` and `std::size_t` at POSIX, Lua C API, and STL boundaries. C++ uses 4-space indentation,
  100-column limit, and braces on every `if`/loop (`clang-format`). Luau uses tabs, `--!strict`, and a 100-column target
  (exempting line-1 extension headers and long prompt literals).
- **Tooling and dependencies**: Keep dependencies minimal; prefer `hx --run` Luau scripts for new project tooling and
  tests.

## Comments

Ban comments. Code says what it does through names and structure; the why goes in the commit message.

Allowed only when a tool or hx itself parses them:

- the first line of a public (non-`_`) extension in `lua/ext/` or `.hx/ext/`, which the system prompt shows
- directives: `--!strict`, `NOLINT`, shebangs
- a Python module docstring that the script prints as its usage

## Tests

Unit tests are replaced by Deterministic Simulation Tests (`tests/dst/`).

- While working: run DST with `build/hx --run tests/dst/run.luau` (or `--suite NAME --seed N`), or one end-to-end test
  with `python3 tests/agent_test.py build/hx AgentTest.test_name`.
- Once, before push: the full `ctest --preset release`.
- Before/after probes for a change are fine to write and delete. Do not delete or weaken an existing end-to-end test
  to get green or save time; the wall fails open quietly, and only a kept test catches it.
