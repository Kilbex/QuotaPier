# QuotaPier

**无需离开终端，即可查看编程智能体的剩余额度。** QuotaPier 会展示当前余量、各个窗口的重置时间以及读数的新鲜度。它可直接读取 Mac 上本地的 Claude Code 和 Codex 缓存，也可按需通过 CLI 读取 Antigravity。

[![CI](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml)
[![MIT 许可证](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 或更高版本](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · 简体中文 · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

![QuotaPier 展示 Claude Code、Codex 和 Antigravity 的剩余额度百分比与重置时间示例](docs/assets/quotapier-hero.jpg)

[离线演示](#离线演示) · [查看当前额度](#查看当前额度) · [终端集成](#终端集成) · [历史记录与告警](#历史记录与告警) · [Swift 库](#swift-库)

## 离线演示

在 macOS 14 或更高版本及 Swift 6 环境下，可先用示例读数体验 CLI。该命令不会触碰你本地的智能体文件，也不需要 API 密钥。

```sh
git clone https://github.com/Kilbex/QuotaPier.git
cd QuotaPier
swift run -c release quotapier demo --compact
```

```text
Cl:16% (2h 18m) | Cx:37% (5d 2h) | Ag:72% (4h)
```

为什么 Codex 显示为 37%？运行 `.build/release/quotapier demo` 可以查看各个独立窗口的明细。

```text
AGENT        WINDOW                  BAR           LEFT   RESET             FRESHNESS
-----------------------------------------------------------------------------------------
Claude Code  5-hour                  [########..]  16%    resets in 2h 18m  Cached 3m ago
Claude Code  7-day                   [####......]  59%    resets in 4d 6h   Cached 3m ago
Codex        5-hour                  [###.......]  68%    resets in 3h 40m  Cached 3m ago
Codex        Weekly                  [######....]  37%    resets in 5d 2h   Cached 3m ago
Antigravity  5-hour Gemini 3 Pro     [###.......]  72%    resets in 4h      Cached 3m ago
```

进度条会随着你**消耗**额度而填充，百分比则表示**剩余**比例。紧凑模式会为每个智能体挑选剩余比例最低的窗口，因此 Codex 的每周窗口优先于 5 小时窗口显示。

## 查看当前额度

将命令安装到 `~/.local/bin`，并把该目录加入当前 Shell 的 `PATH`。

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
quotapier
quotapier status --agent codex --json
```

| 数据源 | QuotaPier 如何获取读数 |
| --- | --- |
| Claude Code | 读取 `~/.claude.json` 中的用量数据，并遵循 `CLAUDE_CONFIG_DIR`。 |
| Codex | 在 `~/.codex/sessions/` 最近的会话记录中查找速率限制事件，支持 `.jsonl.zst` 压缩文件，由内置的 [Swift Zstandard 解码器](Sources/QuotaPierKit/Zstd.swift)处理。 |
| Antigravity | 使用 `quotapier status --antigravity` 显式启用，通过调用已安装的 `agy` CLI 用量命令获取；使用 `--cached-antigravity` 可在不启动 `agy` 的情况下复用已缓存的读数。 |

默认命令仅读取本地的 Claude Code 和 Codex 文件。Antigravity 的 CLI 可能会联系其服务提供商。QuotaPier 本身不需要额外账号。

**读数缺失或已过期？** 请查看新鲜度（`FRESHNESS`）列，并确认对应智能体最近已在同一用户账号下写入过用量快照。破折号表示剩余额度未知；紧凑模式在找不到任何读数时会输出 `no-quota`。仅靠重置时间本身无法推算出新的余额。

## 终端集成

先试运行 `quotapier --compact`。如果你的终端复用器或提示符启动时使用了不同的 `PATH`，请改为填写该命令的完整路径。

**tmux** · 将下面的配置加入 `~/.tmux.conf`。如果你已经自定义了 `status-right`，只需将 `#(...)` 片段追加到现有格式中。

```tmux
set -g status-right '#(quotapier --compact) | %H:%M'
```

**Starship** · 将此模块添加到 `~/.config/starship.toml`。

```toml
[custom.quotapier]
command = "quotapier --compact"
when = "command -v quotapier >/dev/null"
format = "[$output]($style) "
```

## 历史记录与告警

| 命令 | 作用 |
| --- | --- |
| `quotapier history --harvest` | 从本地 Codex 会话记录与当前 Claude 缓存中采集样本，并绘制历史趋势图。 |
| `quotapier history --json` | 导出已保存的样本数据，供自定义图表或脚本使用。 |
| `quotapier check-alerts --dry-run --json` | 预览哪些告警会被发送、预约或取消，且不更新告警账本。 |
| `quotapier check-alerts --json` | 记录告警判定结果，以便后续重复检查时自动去重；实际推送由你的脚本负责。 |

可通过 `--store PATH` 指定独立的历史数据文件，或通过 `--ledger PATH` 指定独立的告警账本文件。对外公开导出的数据前，请先检查内容。

## 估算 API 费用

`quotapier price` 会列出内置费率表。若要估算单次调用费用，请提供模型名称和各类 Token 数量。

```sh
quotapier price claude-opus-5-5 --input 50000 --output 8000 --cache-read 250000 --json
```

JSON 输出包含价格表版本号以及按美元计的估算费用。[内置费率目录](Sources/QuotaPierKit/Pricing.swift)可能会滞后于服务商的调价；订阅额度与你的实际账单均与此项计算相互独立。

## Swift 库

将 `https://github.com/Kilbex/QuotaPier.git` 添加为 Swift Package 依赖，然后链接 `QuotaPierKit`。该包不依赖任何外部 Swift 包。

```swift
import QuotaPierKit

for reading in QuotaReader.readLocal().readings() {
    print(reading.window.agent.displayName, reading.window.label, reading.remainingLabel)
}
```

运行 `swift test` 可执行本地读取器、Zstandard 解压、告警、定价与本地化测试套件。

## 本地化

QuotaPier 支持 **English (`en`)、简体中文 (`zh-Hans`)、繁體中文 (`zh-Hant`)、日本語 (`ja`)、한국어 (`ko`)、Español (`es`)、Français (`fr`) 和 Deutsch (`de`)**。CLI 会自动遵循 `QUOTAPIER_LANG`、POSIX 区域环境变量（`LC_ALL`、`LC_MESSAGES`、`LANG`）或 macOS 语言偏好。任何命令都可通过 `--lang CODE` 覆盖默认语言（如 `quotapier demo --lang zh-Hans`），同时 `--json` 输出的字段结构在所有语言下保持完全稳定。译文存放在标准的 Apple String Catalog 文件 [Localization/Localizable.xcstrings](Localization/Localizable.xcstrings) 中；更新词条后请运行 `python3 tools/sync-l10n.py`。

另请参阅[贡献指南](CONTRIBUTING.md)、[安全说明](SECURITY.md)、[变更日志](CHANGELOG.md)以及 [MIT 许可证](LICENSE)与[第三方声明](NOTICE)。

**相关项目** · [Herdway](https://github.com/Kilbex/Herdway) 将额度信息直接带入 Mac 菜单栏。[MemoPier](https://github.com/Kilbex/MemoPier) 在不同智能体之间衔接工作上下文。[MCPTare](https://github.com/Kilbex/MCPTare) 用于称重测量 MCP 工具 Schema。
