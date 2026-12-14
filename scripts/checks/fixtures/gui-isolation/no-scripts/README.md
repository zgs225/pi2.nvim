# no-scripts

A tree with no `.agents/skills/develop/scripts/` directory at all.

The rule cannot tell a plugin tree from any other tree without it, so it refuses
the input with a `CheckError` (exit 2) instead of reporting a clean tree — the
`expect_error=True` fixture direction of `make check-selftest`.
