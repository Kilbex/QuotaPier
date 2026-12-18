# Contributing to QuotaPier

Use macOS 14 or later with a Swift 6 toolchain. QuotaPier has zero external Swift package dependencies and needs no API keys, live sessions, or network access for tests.

```sh
swift test
sh tools/build.sh
.build/release/quotapier demo
.build/release/quotapier demo --json
.build/release/quotapier demo --compact
```

## Guidelines

- Never invent or forecast undocumented vendor limits; mirror only what the agent cached or reported, with explicit freshness timestamps.
- Keep `quotapier status` strictly read-only on agent files (never write to `~/.claude.json` or `~/.codex/`).
- Guard every number and timestamp read from agent files against NaN, infinity, and out-of-range dates.
- Report security issues privately via [SECURITY.md](SECURITY.md).
