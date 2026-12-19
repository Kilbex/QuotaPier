# QuotaPier

**Vérifiez le quota restant de votre agent de codage sans quitter le terminal.** QuotaPier affiche ce qu'il reste, l'heure de réinitialisation de chaque fenêtre et l'ancienneté du relevé. Lisez les caches locaux de Claude Code et Codex sur votre Mac, ou activez Antigravity via sa CLI.

[![CI](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml)
[![Licence MIT](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 ou ultérieur](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Español](README.es.md) · Français · [Deutsch](README.de.md)

![QuotaPier affiche des exemples de pourcentages restants et d'heures de réinitialisation pour Claude Code, Codex et Antigravity](docs/assets/quotapier-hero.jpg)

[Démo hors ligne](#démo-hors-ligne) · [Consulter vos quotas](#consulter-vos-quotas) · [Configuration du terminal](#configuration-du-terminal) · [Historique et alertes](#historique-et-alertes) · [Bibliothèque Swift](#bibliothèque-swift)

## Démo hors ligne

Avec macOS 14 ou ultérieur et Swift 6, essayez la CLI à l'aide de relevés d'exemple. Cette commande ne touche pas aux fichiers de vos agents et ne nécessite aucune clé API.

```sh
git clone https://github.com/Kilbex/QuotaPier.git
cd QuotaPier
swift run -c release quotapier demo --compact
```

```text
Cl:16% (2h 18m) | Cx:37% (5d 2h) | Ag:72% (4h)
```

Pourquoi Codex affiche-t-il 37 % ? Exécutez `.build/release/quotapier demo` pour voir le détail de chaque fenêtre.

```text
AGENT        WINDOW                  BAR           LEFT   RESET             FRESHNESS
-----------------------------------------------------------------------------------------
Claude Code  5-hour                  [########..]  16%    resets in 2h 18m  Cached 3m ago
Claude Code  7-day                   [####......]  59%    resets in 4d 6h   Cached 3m ago
Codex        5-hour                  [###.......]  68%    resets in 3h 40m  Cached 3m ago
Codex        Weekly                  [######....]  37%    resets in 5d 2h   Cached 3m ago
Antigravity  5-hour Gemini 3 Pro     [###.......]  72%    resets in 4h      Cached 3m ago
```

Les barres se remplissent au fur et à mesure que vous **consommez** votre quota. Le pourcentage indique ce qu'il **reste**. Le mode compact sélectionne le pourcentage restant le plus bas pour chaque agent : la fenêtre hebdomadaire de Codex a donc priorité sur sa fenêtre de cinq heures.

## Consulter vos quotas

Installez l'outil dans `~/.local/bin` et ajoutez ce répertoire au `PATH` du shell courant.

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
quotapier
quotapier status --agent codex --json
```

| Source | Comment QuotaPier obtient un relevé |
| --- | --- |
| Claude Code | Lit les données d'utilisation dans `~/.claude.json` et respecte `CLAUDE_CONFIG_DIR`. |
| Codex | Recherche les événements de limite de débit dans les sessions récentes sous `~/.codex/sessions/`, y compris les fichiers `.jsonl.zst`. Un [décodeur Zstandard en Swift](Sources/QuotaPierKit/Zstd.swift) traite les enregistrements compressés. |
| Antigravity | Activez-le avec `quotapier status --antigravity` pour exécuter la commande d'utilisation de la CLI `agy` installée. Utilisez `--cached-antigravity` pour réutiliser un relevé enregistré sans lancer `agy`. |

La commande par défaut lit uniquement les fichiers locaux de Claude Code et Codex. La CLI d'Antigravity peut contacter son fournisseur. QuotaPier ne requiert aucun compte séparé.

**Relevé manquant ou obsolète ?** Vérifiez la colonne de fraîcheur (`FRESHNESS`) et assurez-vous que l'agent a récemment écrit un instantané d'utilisation sous le même compte utilisateur. Un tiret indique que le solde restant est inconnu. Le mode compact affiche `no-quota` lorsqu'aucun relevé n'est trouvé. L'heure de réinitialisation ne suffit pas à établir le nouveau solde.

## Configuration du terminal

Testez d'abord `quotapier --compact`. Indiquez le chemin complet de la commande si votre multiplexeur de terminal ou votre invite démarre avec un `PATH` différent.

**tmux** · Ajoutez la commande dans `~/.tmux.conf`. Si vous personnalisez déjà `status-right`, ajoutez simplement le segment `#(...)` à votre format existant.

```tmux
set -g status-right '#(quotapier --compact) | %H:%M'
```

**Starship** · Ajoutez ce module à `~/.config/starship.toml`.

```toml
[custom.quotapier]
command = "quotapier --compact"
when = "command -v quotapier >/dev/null"
format = "[$output]($style) "
```

## Historique et alertes

| Commande | Effet |
| --- | --- |
| `quotapier history --harvest` | Enregistre des échantillons issus des sessions locales Codex et du cache Claude actuel, puis trace l'historique. |
| `quotapier history --json` | Exporte les échantillons enregistrés pour votre propre graphique ou script. |
| `quotapier check-alerts --dry-run --json` | Prévisualise les alertes à envoyer, planifier ou annuler sans mettre à jour le registre d'alertes. |
| `quotapier check-alerts --json` | Consigne les décisions afin que les vérifications répétées suppriment les doublons. Votre script assure l'envoi. |

Utilisez `--store PATH` pour un fichier d'historique distinct ou `--ledger PATH` pour un registre d'alertes séparé. Vérifiez les données exportées avant de les publier.

## Estimer les coûts API

`quotapier price` liste les tarifs intégrés. Pour une estimation ponctuelle, fournissez le modèle et les volumes de jetons.

```sh
quotapier price claude-opus-5-5 --input 50000 --output 8000 --cache-read 250000 --json
```

Le JSON inclut la version du barème et l'estimation en USD. Le [catalogue intégré](Sources/QuotaPierKit/Pricing.swift) peut avoir du retard sur les évolutions des fournisseurs. Les limites d'abonnement et votre facture réelle sont indépendantes de ce calcul.

## Bibliothèque Swift

Ajoutez `https://github.com/Kilbex/QuotaPier.git` comme dépendance de paquet Swift, puis liez `QuotaPierKit`. Le paquet n'a aucune dépendance Swift externe.

```swift
import QuotaPierKit

for reading in QuotaReader.readLocal().readings() {
    print(reading.window.agent.displayName, reading.window.label, reading.remainingLabel)
}
```

Exécutez `swift test` pour valider les lecteurs locaux, la décompression, les alertes, les tarifs et les jeux de tests de localisation.

## Localisation

QuotaPier prend en charge **English (`en`), 简体中文 (`zh-Hans`), 繁體中文 (`zh-Hant`), 日本語 (`ja`), 한국어 (`ko`), Español (`es`), Français (`fr`) et Deutsch (`de`)**. La CLI suit automatiquement `QUOTAPIER_LANG`, les variables locales POSIX (`LC_ALL`, `LC_MESSAGES`, `LANG`) ou les préférences linguistiques de macOS. Passez `--lang CODE` sur n'importe quelle commande pour forcer la langue (`quotapier demo --lang zh-Hans`), tandis que la sortie `--json` reste stable en schéma dans toutes les langues. Les traductions résident dans le catalogue de chaînes Apple standard [Localization/Localizable.xcstrings](Localization/Localizable.xcstrings) ; exécutez `python3 tools/sync-l10n.py` après toute mise à jour.

Consultez les [contributions](CONTRIBUTING.md), la [sécurité](SECURITY.md), les [changements](CHANGELOG.md) ainsi que la [licence MIT](LICENSE) et les [mentions](NOTICE).

**Projets associés** · [Herdway](https://github.com/Kilbex/Herdway) place les informations de quota dans la barre des menus macOS. [MemoPier](https://github.com/Kilbex/MemoPier) transfère le travail d'un agent à l'autre. [MCPTare](https://github.com/Kilbex/MCPTare) mesure la taille des schémas d'outils MCP.
