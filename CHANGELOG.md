# Changelog

## 0.1.0 — 2026-12-17

- Extracted `QuotaPierKit` and the standalone `quotapier` CLI from Herdway.
- Added Claude Code (`~/.claude.json`), Codex (`.jsonl` and pure-Swift RFC 8878 `.jsonl.zst`), and opt-in Antigravity (`agy /usage`) quota readers.
- Added `QuotaHistory` (deduplicated v2 JSON store + Codex backfill), `QuotaNotifier` (once-per-period low/exhausted/reset alerts with reset-jitter tolerance), and multi-vendor `Pricing` (table v9: Claude + fast/batch/US/long-prompt, OpenAI, Gemini).
- Added `quotapier status`, `--compact` statusline mode, `history`, `check-alerts`, `price`, and offline `demo` commands.
