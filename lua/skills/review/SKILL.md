---
name: review
description: Review a change for concrete regressions and missing checks. Report findings without editing the project.
---
# Review

Establish the intended behavior and the exact change under review. For local changes inspect staged,
unstaged and untracked files. Read the surrounding code and the tests that rely on it. Leave the files
and index alone.

For independent areas, give each reviewer a separate question and the relevant requirements. When a
reviewer needs to run commands that write files, use a copy and supply the diff separately since the
copy has no project history. Verify each finding against the current code yourself.

Lead with reproducible regressions in order of impact. For each, give the file and line, triggering
input, observed behavior and expected behavior. Separate confirmed defects from open questions. If
there are no findings, say so and name any gaps in coverage.
