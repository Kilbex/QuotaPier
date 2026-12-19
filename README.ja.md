# QuotaPier

**ターミナルを離れずに、コーディングエージェントの残クォータを確認できます。** QuotaPier は残り割合、各枠のリセット時刻、読み取り値の鮮度を表示します。Mac 上の Claude Code と Codex のキャッシュをローカルで読み取るほか、必要に応じて CLI 経由で Antigravity にも対応できます。

[![CI](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml)
[![MIT ライセンス](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 以降](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · 日本語 · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

![QuotaPier が Claude Code、Codex、Antigravity の残り割合とリセット時刻の例を表示する画面](docs/assets/quotapier-hero.jpg)

[オフラインデモ](#オフラインデモ) · [クォータを確認する](#クォータを確認する) · [ターミナル設定](#ターミナル設定) · [履歴とアラート](#履歴とアラート) · [Swift ライブラリ](#swift-ライブラリ)

## オフラインデモ

macOS 14 以降と Swift 6 があれば、サンプルデータを使って CLI をすぐに試せます。このコマンドはエージェントのファイルに一切触れず、API キーも不要です。

```sh
git clone https://github.com/Kilbex/QuotaPier.git
cd QuotaPier
swift run -c release quotapier demo --compact
```

```text
Cl:16% (2h 18m) | Cx:37% (5d 2h) | Ag:72% (4h)
```

なぜ Codex が 37% になっているのでしょうか？`.build/release/quotapier demo` を実行すると、個別の枠ごとの内訳を確認できます。

```text
AGENT        WINDOW                  BAR           LEFT   RESET             FRESHNESS
-----------------------------------------------------------------------------------------
Claude Code  5-hour                  [########..]  16%    resets in 2h 18m  Cached 3m ago
Claude Code  7-day                   [####......]  59%    resets in 4d 6h   Cached 3m ago
Codex        5-hour                  [###.......]  68%    resets in 3h 40m  Cached 3m ago
Codex        Weekly                  [######....]  37%    resets in 5d 2h   Cached 3m ago
Antigravity  5-hour Gemini 3 Pro     [###.......]  72%    resets in 4h      Cached 3m ago
```

バーはクォータを**消費する**ほど埋まっていき、パーセンテージは**残り**を示します。コンパクトモードでは各エージェントの中で最も残りが少ない枠が選ばれるため、Codex では 5 時間枠よりも週間枠が優先表示されます。

## クォータを確認する

`~/.local/bin` にインストールし、現在のシェルの `PATH` にそのディレクトリを追加します。

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
quotapier
quotapier status --agent codex --json
```

| ソース | QuotaPier による取得方法 |
| --- | --- |
| Claude Code | `~/.claude.json` の使用量データを読み取ります（`CLAUDE_CONFIG_DIR` に対応）。 |
| Codex | 最近の `~/.codex/sessions/` ロールアウト（`.jsonl.zst` ファイルを含む）からレート制限イベントを探します。圧縮レコードは内蔵の [Swift Zstandard デコーダー](Sources/QuotaPierKit/Zstd.swift)で展開します。 |
| Antigravity | `quotapier status --antigravity` で明示的に有効化すると、インストール済みの `agy` CLI の使用量コマンドを実行します。`--cached-antigravity` を使えば `agy` を起動せず保存済みの読み取り値を再利用できます。 |

デフォルトのコマンドはローカルの Claude Code と Codex のファイルのみを読み取ります。Antigravity の CLI はプロバイダーに通信する場合があります。QuotaPier 用の別アカウントは不要です。

**値が欠落している、または古い場合**は、鮮度（`FRESHNESS`）列を確認し、同じユーザーアカウントでエージェントが最近使用量スナップショットを書き出しているか確認してください。ダッシュは残量不明を表します。コンパクトモードでは読み取り値が見つからないときに `no-quota` を出力します。リセット時刻だけでは新しい残量を確定できません。

## ターミナル設定

まずは `quotapier --compact` を試してください。ターミナルマルチプレクサやプロンプトが異なる `PATH` で起動する場合は、コマンドのフルパスを指定してください。

**tmux** · `~/.tmux.conf` に以下を追加します。すでに `status-right` をカスタマイズしている場合は、既存のフォーマットに `#(...)` 部分を追加してください。

```tmux
set -g status-right '#(quotapier --compact) | %H:%M'
```

**Starship** · `~/.config/starship.toml` に次のモジュールを追加します。

```toml
[custom.quotapier]
command = "quotapier --compact"
when = "command -v quotapier >/dev/null"
format = "[$output]($style) "
```

## 履歴とアラート

| コマンド | 効果 |
| --- | --- |
| `quotapier history --harvest` | ローカルの Codex ロールアウトと現在の Claude キャッシュからサンプルを保存し、履歴をプロットします。 |
| `quotapier history --json` | 独自のグラフやスクリプト向けに保存済みサンプルをエクスポートします。 |
| `quotapier check-alerts --dry-run --json` | アラート台帳を更新せず、どのアラートを送信・予約・キャンセルするかをプレビューします。 |
| `quotapier check-alerts --json` | 判定結果を記録し、繰り返しチェック時の重複通知を抑制します。実際の配信は利用者のスクリプトで行います。 |

履歴ファイルを分ける場合は `--store PATH`、アラート台帳を分ける場合は `--ledger PATH` を指定してください。エクスポートしたデータを公開する前には内容を確認してください。

## API コストを見積もる

`quotapier price` は同梱の料金表を一覧表示します。単一の見積もりを計算するには、モデル名とトークン数を指定してください。

```sh
quotapier price claude-opus-5-5 --input 50000 --output 8000 --cache-read 250000 --json
```

JSON には料金表バージョンと米ドル（USD）での見積もり額が含まれます。[同梱カタログ](Sources/QuotaPierKit/Pricing.swift)はプロバイダーの改定より遅れる場合があり、サブスクリプション上限や実際の請求額はこの計算とは別個です。

## Swift ライブラリ

`https://github.com/Kilbex/QuotaPier.git` を Swift Package の依存関係として追加し、`QuotaPierKit` をリンクしてください。外部 Swift パッケージへの依存はありません。

```swift
import QuotaPierKit

for reading in QuotaReader.readLocal().readings() {
    print(reading.window.agent.displayName, reading.window.label, reading.remainingLabel)
}
```

ローカルリーダー、展開処理、アラート、料金計算、ローカライズのテストフィクスチャを実行するには `swift test` を実行します。

## ローカライズ

QuotaPier は **English (`en`)、简体中文 (`zh-Hans`)、繁體中文 (`zh-Hant`)、日本語 (`ja`)、한국어 (`ko`)、Español (`es`)、Français (`fr`)、Deutsch (`de`)** に対応しています。CLI は `QUOTAPIER_LANG`、POSIX ロケール環境変数（`LC_ALL`、`LC_MESSAGES`、`LANG`）、または macOS の言語設定に自動で従います。任意のコマンドに `--lang CODE` を渡して上書きできます（例: `quotapier demo --lang zh-Hans`）。`--json` 出力のスキーマはすべてのロケールで安定して維持されます。翻訳は標準の Apple String Catalog（[Localization/Localizable.xcstrings](Localization/Localizable.xcstrings)）にあり、エントリを更新したら `python3 tools/sync-l10n.py` を実行してください。

[コントリビューションガイド](CONTRIBUTING.md)、[セキュリティ](SECURITY.md)、[変更履歴](CHANGELOG.md)、[MIT ライセンス](LICENSE)および[サードパーティ通知](NOTICE)もあわせて参照してください。

**関連プロジェクト** · [Herdway](https://github.com/Kilbex/Herdway) はクォータ情報を Mac のメニューバーに表示します。[MemoPier](https://github.com/Kilbex/MemoPier) はエージェント間で作業を引き継ぎます。[MCPTare](https://github.com/Kilbex/MCPTare) は MCP ツールスキーマを計測します。
