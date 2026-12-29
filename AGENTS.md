# AGENTS.md

## Comments

Ban comments. Code says what it does through names and structure; the why goes in the commit message.

Allowed only when a tool or hx itself parses them:

- the first line of a public (non-`_`) extension in `lua/ext/` or `.hx/ext/`, which the system prompt shows
- directives: `--!strict`, `NOLINT`, shebangs
- a Python module docstring that the script prints as its usage

## Tests

Unit tests are removed in favor of Deterministic Simulation Tests.

- While working: run one end-to-end test with `python3 tests/agent_test.py build/hx AgentTest.test_name`.
- Once, before push: the full `ctest --preset release`.
- Before/after probes for a change are fine to write and delete. Do not delete or weaken an existing end-to-end test
  to get green or save time; the wall fails open quietly, and only a kept test catches it.
