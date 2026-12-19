# QuotaPier

**無需離開終端機，就能查看程式開發代理程式的剩餘額度。** QuotaPier 會顯示剩餘比例、各視窗的重設時間以及讀數的新鮮度。你可以直接讀取 Mac 上本機的 Claude Code 與 Codex 快取，或選擇透過 CLI 查詢 Antigravity。

[![CI](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml)
[![MIT 授權條款](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 或更新版本](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · 繁體中文 · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

![QuotaPier 顯示 Claude Code、Codex 與 Antigravity 的範例剩餘百分比及重設時間](docs/assets/quotapier-hero.jpg)

[離線示範](#離線示範) · [讀取目前額度](#讀取目前額度) · [終端機設定](#終端機設定) · [歷史紀錄與警示](#歷史紀錄與警示) · [Swift 函式庫](#swift-函式庫)

## 離線示範

只要有 macOS 14 或更新版本與 Swift 6，就能先用範例讀數體驗 CLI。此指令不會碰觸你的代理程式檔案，也不需要任何 API 金鑰。

```sh
git clone https://github.com/Kilbex/QuotaPier.git
cd QuotaPier
swift run -c release quotapier demo --compact
```

```text
Cl:16% (2h 18m) | Cx:37% (5d 2h) | Ag:72% (4h)
```

為什麼 Codex 顯示 37%？執行 `.build/release/quotapier demo` 即可檢視各個獨立視窗的明細。

```text
AGENT        WINDOW                  BAR           LEFT   RESET             FRESHNESS
-----------------------------------------------------------------------------------------
Claude Code  5-hour                  [########..]  16%    resets in 2h 18m  Cached 3m ago
Claude Code  7-day                   [####......]  59%    resets in 4d 6h   Cached 3m ago
Codex        5-hour                  [###.......]  68%    resets in 3h 40m  Cached 3m ago
Codex        Weekly                  [######....]  37%    resets in 5d 2h   Cached 3m ago
Antigravity  5-hour Gemini 3 Pro     [###.......]  72%    resets in 4h      Cached 3m ago
```

進度條會隨著你**消耗**額度而填滿，百分比則代表**剩餘**額度。精簡模式會為每個代理程式挑選剩餘百分比最低的視窗，因此 Codex 的每週視窗會優先於 5 小時視窗顯示。

## 讀取目前額度

安裝到 `~/.local/bin`，並將該目錄加入目前 Shell 的 `PATH`。

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
quotapier
quotapier status --agent codex --json
```

| 來源 | QuotaPier 如何取得讀數 |
| --- | --- |
| Claude Code | 讀取 `~/.claude.json` 中的用量資料，並遵循 `CLAUDE_CONFIG_DIR`。 |
| Codex | 在 `~/.codex/sessions/` 最近的紀錄檔中尋找速率限制事件（包含 `.jsonl.zst` 檔案），由內建的 [Swift Zstandard 解碼器](Sources/QuotaPierKit/Zstd.swift)處理壓縮資料。 |
| Antigravity | 使用 `quotapier status --antigravity` 明確啟用，以執行已安裝的 `agy` CLI 用量指令。加上 `--cached-antigravity` 可在不啟動 `agy` 的情況下重用先前儲存的讀數。 |

預設指令只會讀取本機的 Claude Code 與 Codex 檔案。Antigravity 的 CLI 可能會連線至其服務供應商。QuotaPier 不需要另外註冊帳號。

**讀數遺失或過期？** 請查看新鮮度（`FRESHNESS`）欄位，並確認代理程式最近已在相同使用者帳號下寫入用量快照。破折號表示剩餘量未知；精簡模式找不到任何讀數時會輸出 `no-quota`。僅憑重設時間無法推斷新的可用餘額。

## 終端機設定

建議先執行 `quotapier --compact` 確認輸出。如果你的終端機多工器或提示字元在啟動時使用不同的 `PATH`，請改用指令的完整路徑。

**tmux** · 將以下設定加入 `~/.tmux.conf`。如果你原本就有自訂 `status-right`，將 `#(...)` 片段附加到現有格式即可。

```tmux
set -g status-right '#(quotapier --compact) | %H:%M'
```

**Starship** · 將此模組加入 `~/.config/starship.toml`。

```toml
[custom.quotapier]
command = "quotapier --compact"
when = "command -v quotapier >/dev/null"
format = "[$output]($style) "
```

## 歷史紀錄與警示

| 指令 | 效果 |
| --- | --- |
| `quotapier history --harvest` | 從本機 Codex 紀錄與目前 Claude 快取收集樣本，並繪製歷史圖表。 |
| `quotapier history --json` | 匯出已儲存的樣本，供你自己的圖表或腳本使用。 |
| `quotapier check-alerts --dry-run --json` | 預覽哪些警示會被送出、排程或取消，且不會更新警示帳本。 |
| `quotapier check-alerts --json` | 記錄判斷結果，使重複檢查時可抑制重複通知；實際傳送由你的腳本負責。 |

可使用 `--store PATH` 指定獨立的歷史檔案，或使用 `--ledger PATH` 指定獨立的警示帳本。公開分享匯出的資料前，請先檢查內容。

## 估算 API 費用

`quotapier price` 會列出內建費率。若要估算單次費用，請提供模型名稱與 Token 數量。

```sh
quotapier price claude-opus-5-5 --input 50000 --output 8000 --cache-read 250000 --json
```

JSON 輸出包含價格表版本與美元估算金額。[內建費率目錄](Sources/QuotaPierKit/Pricing.swift)可能會落後於供應商的價格調整；訂閱方案上限與實際帳單皆獨立於此計算之外。

## Swift 函式庫

將 `https://github.com/Kilbex/QuotaPier.git` 加入 Swift Package 相依項目，並連結 `QuotaPierKit`。此套件沒有任何外部 Swift 相依性。

```swift
import QuotaPierKit

for reading in QuotaReader.readLocal().readings() {
    print(reading.window.agent.displayName, reading.window.label, reading.remainingLabel)
}
```

執行 `swift test` 以驗證本機讀取器、解壓縮、警示、定價與在地化測試資料。

## 在地化

QuotaPier 支援 **English (`en`)、简体中文 (`zh-Hans`)、繁體中文 (`zh-Hant`)、日本語 (`ja`)、한국어 (`ko`)、Español (`es`)、Français (`fr`) 與 Deutsch (`de`)**。CLI 會自動遵循 `QUOTAPIER_LANG`、POSIX 語系變數（`LC_ALL`、`LC_MESSAGES`、`LANG`）或 macOS 語言偏好設定。任何指令皆可傳入 `--lang CODE` 覆寫語系（例如 `quotapier demo --lang zh-Hans`），同時 `--json` 輸出的結構在各語系下都保持穩定一致。譯文存放在標準的 Apple String Catalog [Localization/Localizable.xcstrings](Localization/Localizable.xcstrings)；更新項目後請執行 `python3 tools/sync-l10n.py`。

請參閱[貢獻指南](CONTRIBUTING.md)、[安全性說明](SECURITY.md)、[變更紀錄](CHANGELOG.md)，以及 [MIT 授權條款](LICENSE)與[第三方聲明](NOTICE)。

**相關專案** · [Herdway](https://github.com/Kilbex/Herdway) 將額度資訊帶進 Mac 選單列。[MemoPier](https://github.com/Kilbex/MemoPier) 在各代理程式之間銜接工作。[MCPTare](https://github.com/Kilbex/MCPTare) 量測 MCP 工具 Schema 的大小。
