# QuotaPier

**Check your coding agent’s remaining quota without leaving the terminal.** QuotaPier shows how much is left, when each window resets and how old the reading is. Read Claude Code and Codex caches on your Mac, or opt in to Antigravity through its CLI.

[![CI](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml)
[![MIT license](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 or later](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

English · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

![QuotaPier shows example remaining percentages and reset times for Claude Code, Codex and Antigravity](docs/assets/quotapier-hero.jpg)

[Offline demo](#offline-demo) · [Read your quotas](#read-your-quotas) · [Terminal setup](#terminal-setup) · [History and alerts](#history-and-alerts) · [Swift library](#swift-library)

## Offline demo

With macOS 14 or later and Swift 6, try the CLI using sample readings. This command leaves your agent files alone and needs no API keys.

```sh
git clone https://github.com/Kilbex/QuotaPier.git
cd QuotaPier
swift run -c release quotapier demo --compact
```

```text
Cl:16% (2h 18m) | Cx:37% (5d 2h) | Ag:72% (4h)
```

Why does Codex show 37%? Run `.build/release/quotapier demo` to see the individual windows.

```text
AGENT        WINDOW                  BAR           LEFT   RESET             FRESHNESS
-----------------------------------------------------------------------------------------
Claude Code  5-hour                  [########..]  16%    resets in 2h 18m  Cached 3m ago
Claude Code  7-day                   [####......]  59%    resets in 4d 6h   Cached 3m ago
Codex        5-hour                  [###.......]  68%    resets in 3h 40m  Cached 3m ago
Codex        Weekly                  [######....]  37%    resets in 5d 2h   Cached 3m ago
Antigravity  5-hour Gemini 3 Pro     [###.......]  72%    resets in 4h      Cached 3m ago
```

The bars fill as you **spend** quota. The percentage shows what’s **left**. Compact mode picks the lowest remaining percentage for each agent, so the weekly Codex window takes priority over its five-hour window.

## Read your quotas

Install in `~/.local/bin` and put that directory on the current shell’s path.

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
quotapier
quotapier status --agent codex --json
```

| Source | How QuotaPier obtains a reading |
| --- | --- |
| Claude Code | Reads usage data in `~/.claude.json` and respects `CLAUDE_CONFIG_DIR`. |
| Codex | Looks for rate-limit events in recent `~/.codex/sessions/` rollouts, including `.jsonl.zst` files. A [Swift Zstandard decoder](Sources/QuotaPierKit/Zstd.swift) handles compressed records. |
| Antigravity | Opt in with `quotapier status --antigravity` to run the installed `agy` CLI’s usage command. Use `--cached-antigravity` to reuse a saved reading without starting `agy`. |

The default command reads local Claude Code and Codex files. Antigravity’s CLI may contact its provider. QuotaPier needs no separate account.

**Missing or stale reading?** Check the freshness column and confirm the agent has recently written a usage snapshot under the same user account. A dash means the remaining amount is unknown. Compact mode prints `no-quota` when it finds no readings. A reset time alone cannot establish the new balance.

## Terminal setup

Try `quotapier --compact` first. Use the command’s full path if your terminal multiplexer or prompt starts with a different `PATH`.

**tmux** · Add the command to `~/.tmux.conf`. If you already customize `status-right`, append the `#(...)` segment to your existing format.

```tmux
set -g status-right '#(quotapier --compact) | %H:%M'
```

**Starship** · Add this module to `~/.config/starship.toml`.

```toml
[custom.quotapier]
command = "quotapier --compact"
when = "command -v quotapier >/dev/null"
format = "[$output]($style) "
```

## History and alerts

| Command | Effect |
| --- | --- |
| `quotapier history --harvest` | Saves samples from local Codex rollouts and the current Claude cache, then plots the history. |
| `quotapier history --json` | Exports saved samples for your own chart or script. |
| `quotapier check-alerts --dry-run --json` | Previews which alerts to deliver, schedule or cancel without updating the alert ledger. |
| `quotapier check-alerts --json` | Records decisions so repeated checks can suppress duplicates. Your script handles delivery. |

Use `--store PATH` for a separate history file or `--ledger PATH` for a separate alert ledger. Inspect exported data before posting it publicly.

## Estimate API costs

`quotapier price` lists the bundled rates. For a single estimate, supply the model and token counts.

```sh
quotapier price claude-opus-5-5 --input 50000 --output 8000 --cache-read 250000 --json
```

The JSON includes the pricing table version and the estimate in USD. The [bundled catalog](Sources/QuotaPierKit/Pricing.swift) can lag provider changes. Subscription limits and your actual invoice are separate from this calculation.

## Swift library

Add `https://github.com/Kilbex/QuotaPier.git` as a Swift package dependency, then link `QuotaPierKit`. The package has no external Swift dependencies.

```swift
import QuotaPierKit

for reading in QuotaReader.readLocal().readings() {
    print(reading.window.agent.displayName, reading.window.label, reading.remainingLabel)
}
```

Run `swift test` to exercise the local readers, decompression, alerts, pricing and localization fixtures.

## Localization

QuotaPier supports **English (`en`), Simplified Chinese (`zh-Hans`), Traditional Chinese (`zh-Hant`), Japanese (`ja`), Korean (`ko`), Spanish (`es`), French (`fr`), and German (`de`)**. The CLI automatically follows `QUOTAPIER_LANG`, POSIX locale variables (`LC_ALL`, `LC_MESSAGES`, `LANG`), or macOS language preferences. Pass `--lang CODE` on any command to override (`quotapier demo --lang zh-Hans`), while `--json` output stays schema-stable across locales. Translations live in the standard Apple String Catalog at [Localization/Localizable.xcstrings](Localization/Localizable.xcstrings); run `python3 tools/sync-l10n.py` after updating entries.

See [contributing](CONTRIBUTING.md), [security](SECURITY.md), [changes](CHANGELOG.md) and the [MIT license](LICENSE) with [notices](NOTICE).

**Related projects** · [Herdway](https://github.com/Kilbex/Herdway) puts quota information in the Mac menu bar. [MemoPier](https://github.com/Kilbex/MemoPier) carries work between agents. [MCPTare](https://github.com/Kilbex/MCPTare) measures MCP tool schemas.
