# QuotaPier

**Prüfen Sie das verbleibende Kontingent Ihrer Coding-Agenten, ohne das Terminal zu verlassen.** QuotaPier zeigt, wie viel übrig ist, wann jedes Zeitfenster zurückgesetzt wird und wie aktuell der Messwert ist. Lesen Sie Claude-Code- und Codex-Caches lokal auf Ihrem Mac aus oder binden Sie Antigravity optional über dessen CLI ein.

[![CI](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml)
[![MIT-Lizenz](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 oder neuer](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · [Français](README.fr.md) · Deutsch

![QuotaPier zeigt beispielhafte Restkontingente und Reset-Zeiten für Claude Code, Codex und Antigravity](docs/assets/quotapier-hero.jpg)

[Offline-Demo](#offline-demo) · [Kontingente auslesen](#kontingente-auslesen) · [Terminal-Einrichtung](#terminal-einrichtung) · [Verlauf und Warnungen](#verlauf-und-warnungen) · [Swift-Bibliothek](#swift-bibliothek)

## Offline-Demo

Mit macOS 14 oder neuer und Swift 6 können Sie die CLI direkt mit Beispielwerten testen. Dieser Befehl lässt Ihre Agenten-Dateien unberührt und benötigt keine API-Schlüssel.

```sh
git clone https://github.com/Kilbex/QuotaPier.git
cd QuotaPier
swift run -c release quotapier demo --compact
```

```text
Cl:16% (2h 18m) | Cx:37% (5d 2h) | Ag:72% (4h)
```

Warum zeigt Codex 37 % an? Führen Sie `.build/release/quotapier demo` aus, um die einzelnen Fenster zu sehen.

```text
AGENT        WINDOW                  BAR           LEFT   RESET             FRESHNESS
-----------------------------------------------------------------------------------------
Claude Code  5-hour                  [########..]  16%    resets in 2h 18m  Cached 3m ago
Claude Code  7-day                   [####......]  59%    resets in 4d 6h   Cached 3m ago
Codex        5-hour                  [###.......]  68%    resets in 3h 40m  Cached 3m ago
Codex        Weekly                  [######....]  37%    resets in 5d 2h   Cached 3m ago
Antigravity  5-hour Gemini 3 Pro     [###.......]  72%    resets in 4h      Cached 3m ago
```

Die Balken füllen sich, während Sie Kontingent **verbrauchen**; die Prozentzahl zeigt an, wie viel noch **übrig** ist. Der Kompaktmodus wählt pro Agent den niedrigsten verbleibenden Prozentwert, sodass bei Codex das Wochenfenster Vorrang vor dem 5-Stunden-Fenster hat.

## Kontingente auslesen

Installieren Sie das Tool in `~/.local/bin` und nehmen Sie das Verzeichnis in den `PATH` der aktuellen Shell auf.

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
quotapier
quotapier status --agent codex --json
```

| Quelle | Wie QuotaPier einen Messwert ermittelt |
| --- | --- |
| Claude Code | Liest Nutzungsdaten aus `~/.claude.json` und berücksichtigt `CLAUDE_CONFIG_DIR`. |
| Codex | Sucht nach Rate-Limit-Ereignissen in aktuellen Rollouts unter `~/.codex/sessions/`, einschließlich `.jsonl.zst`-Dateien. Ein [Swift-Zstandard-Decoder](Sources/QuotaPierKit/Zstd.swift) verarbeitet komprimierte Einträge. |
| Antigravity | Aktivieren Sie die Abfrage explizit mit `quotapier status --antigravity`, um das Nutzungs-Kommando der installierten `agy`-CLI auszuführen. Mit `--cached-antigravity` wird ein gespeicherter Wert wiederverwendet, ohne `agy` zu starten. |

Der Standardbefehl liest ausschließlich lokale Dateien von Claude Code und Codex. Die Antigravity-CLI kann ihren Anbieter kontaktieren. QuotaPier benötigt kein eigenes Benutzerkonto.

**Fehlender oder veralteter Wert?** Prüfen Sie die Spalte für die Aktualität (`FRESHNESS`) und stellen Sie sicher, dass der Agent kürzlich unter demselben Benutzerkonto einen Nutzungs-Snapshot geschrieben hat. Ein Bindestrich bedeutet, dass der Restbestand unbekannt ist. Der Kompaktmodus gibt `no-quota` aus, wenn keine Werte gefunden werden. Eine Reset-Zeit allein genügt nicht, um das neue Guthaben zu bestimmen.

## Terminal-Einrichtung

Probieren Sie zuerst `quotapier --compact` aus. Verwenden Sie den vollständigen Pfad zum Befehl, falls Ihr Terminal-Multiplexer oder Prompt mit einem anderen `PATH` startet.

**tmux** · Fügen Sie die Zeile zu `~/.tmux.conf` hinzu. Wenn Sie `status-right` bereits anpassen, hängen Sie das `#(...)`-Segment an Ihr bestehendes Format an.

```tmux
set -g status-right '#(quotapier --compact) | %H:%M'
```

**Starship** · Fügen Sie dieses Modul zu `~/.config/starship.toml` hinzu.

```toml
[custom.quotapier]
command = "quotapier --compact"
when = "command -v quotapier >/dev/null"
format = "[$output]($style) "
```

## Verlauf und Warnungen

| Befehl | Wirkung |
| --- | --- |
| `quotapier history --harvest` | Speichert Messpunkte aus lokalen Codex-Rollouts und dem aktuellen Claude-Cache und stellt den Verlauf grafisch dar. |
| `quotapier history --json` | Exportiert gespeicherte Messpunkte für eigene Diagramme oder Skripte. |
| `quotapier check-alerts --dry-run --json` | Zeigt als Vorschau, welche Warnungen ausgeliefert, geplant oder storniert würden, ohne das Warnungsprotokoll zu ändern. |
| `quotapier check-alerts --json` | Speichert Entscheidungen, sodass wiederholte Prüfungen Duplikate unterdrücken. Die eigentliche Zustellung übernimmt Ihr Skript. |

Verwenden Sie `--store PATH` für eine separate Verlaufsdatei oder `--ledger PATH` für ein separates Warnungsprotokoll. Prüfen Sie exportierte Daten vor einer Veröffentlichung.

## API-Kosten schätzen

`quotapier price` listet die mitgelieferten Tarife auf. Für eine einzelne Schätzung geben Sie Modell und Token-Zahlen an.

```sh
quotapier price claude-opus-5-5 --input 50000 --output 8000 --cache-read 250000 --json
```

Die JSON-Ausgabe enthält die Version der Preistabelle und die Schätzung in USD. Der [mitgelieferte Katalog](Sources/QuotaPierKit/Pricing.swift) kann Preisänderungen der Anbieter hinterherhinken. Abo-Limits und Ihre tatsächliche Rechnung sind von dieser Berechnung unabhängig.

## Swift-Bibliothek

Fügen Sie `https://github.com/Kilbex/QuotaPier.git` als Swift-Paketabhängigkeit hinzu und linken Sie `QuotaPierKit`. Das Paket hat keine externen Swift-Abhängigkeiten.

```swift
import QuotaPierKit

for reading in QuotaReader.readLocal().readings() {
    print(reading.window.agent.displayName, reading.window.label, reading.remainingLabel)
}
```

Führen Sie `swift test` aus, um die Test-Fixtures für lokale Reader, Dekompression, Warnungen, Preisberechnung und Lokalisierung laufen zu lassen.

## Lokalisierung

QuotaPier unterstützt **English (`en`), 简体中文 (`zh-Hans`), 繁體中文 (`zh-Hant`), 日本語 (`ja`), 한국어 (`ko`), Español (`es`), Français (`fr`) und Deutsch (`de`)**. Die CLI richtet sich automatisch nach `QUOTAPIER_LANG`, POSIX-Locale-Variablen (`LC_ALL`, `LC_MESSAGES`, `LANG`) oder den macOS-Spracheinstellungen. Mit `--lang CODE` lässt sich die Sprache für jeden Befehl überschreiben (`quotapier demo --lang zh-Hans`), während die `--json`-Ausgabe über alle Sprachen hinweg schemastabil bleibt. Übersetzungen liegen im standardmäßigen Apple String Catalog unter [Localization/Localizable.xcstrings](Localization/Localizable.xcstrings); führen Sie nach Änderungen `python3 tools/sync-l10n.py` aus.

Siehe [Mitwirken](CONTRIBUTING.md), [Sicherheit](SECURITY.md), [Änderungen](CHANGELOG.md) sowie die [MIT-Lizenz](LICENSE) samt [Hinweisen](NOTICE).

**Verwandte Projekte** · [Herdway](https://github.com/Kilbex/Herdway) bringt Kontingentdaten in die Mac-Menüleiste. [MemoPier](https://github.com/Kilbex/MemoPier) überträgt Arbeit zwischen Agenten. [MCPTare](https://github.com/Kilbex/MCPTare) misst MCP-Tool-Schemas.
