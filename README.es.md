# QuotaPier

**Consulta la cuota restante de tu agente de programación sin salir de la terminal.** QuotaPier muestra cuánto queda disponible, cuándo se reinicia cada ventana y qué tan reciente es la lectura. Lee las cachés locales de Claude Code y Codex en tu Mac, o activa Antigravity opcionalmente mediante su CLI.

[![CI](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml)
[![Licencia MIT](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 o posterior](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · Español · [Français](README.fr.md) · [Deutsch](README.de.md)

![QuotaPier muestra porcentajes restantes y tiempos de reinicio de ejemplo para Claude Code, Codex y Antigravity](docs/assets/quotapier-hero.jpg)

[Demo sin conexión](#demo-sin-conexión) · [Consultar tus cuotas](#consultar-tus-cuotas) · [Integración en la terminal](#integración-en-la-terminal) · [Historial y alertas](#historial-y-alertas) · [Biblioteca Swift](#biblioteca-swift)

## Demo sin conexión

Con macOS 14 o posterior y Swift 6, prueba la CLI con lecturas de ejemplo. Este comando no toca tus archivos de agentes ni requiere claves de API.

```sh
git clone https://github.com/Kilbex/QuotaPier.git
cd QuotaPier
swift run -c release quotapier demo --compact
```

```text
Cl:16% (2h 18m) | Cx:37% (5d 2h) | Ag:72% (4h)
```

¿Por qué Codex muestra 37%? Ejecuta `.build/release/quotapier demo` para ver cada ventana por separado.

```text
AGENT        WINDOW                  BAR           LEFT   RESET             FRESHNESS
-----------------------------------------------------------------------------------------
Claude Code  5-hour                  [########..]  16%    resets in 2h 18m  Cached 3m ago
Claude Code  7-day                   [####......]  59%    resets in 4d 6h   Cached 3m ago
Codex        5-hour                  [###.......]  68%    resets in 3h 40m  Cached 3m ago
Codex        Weekly                  [######....]  37%    resets in 5d 2h   Cached 3m ago
Antigravity  5-hour Gemini 3 Pro     [###.......]  72%    resets in 4h      Cached 3m ago
```

Las barras se llenan a medida que **consumes** cuota; el porcentaje muestra lo que **queda**. El modo compacto elige el porcentaje restante más bajo para cada agente, por lo que la ventana semanal de Codex prevalece sobre su ventana de cinco horas.

## Consultar tus cuotas

Instálalo en `~/.local/bin` y añade ese directorio al `PATH` del shell actual.

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
quotapier
quotapier status --agent codex --json
```

| Fuente | Cómo obtiene QuotaPier una lectura |
| --- | --- |
| Claude Code | Lee los datos de uso en `~/.claude.json` y respeta `CLAUDE_CONFIG_DIR`. |
| Codex | Busca eventos de límite de tasa en las sesiones recientes de `~/.codex/sessions/`, incluidos los archivos `.jsonl.zst`. Un [decodificador Zstandard en Swift](Sources/QuotaPierKit/Zstd.swift) procesa los registros comprimidos. |
| Antigravity | Actívalo con `quotapier status --antigravity` para ejecutar el comando de uso de la CLI `agy` instalada. Usa `--cached-antigravity` para reutilizar una lectura guardada sin iniciar `agy`. |

El comando predeterminado lee solo los archivos locales de Claude Code y Codex. La CLI de Antigravity puede contactar con su proveedor. QuotaPier no requiere ninguna cuenta adicional.

**¿Lectura ausente o desactualizada?** Comprueba la columna de actualidad (`FRESHNESS`) y verifica que el agente haya escrito recientemente una instantánea de uso bajo la misma cuenta de usuario. Un guion indica que la cantidad restante es desconocida. El modo compacto imprime `no-quota` cuando no encuentra lecturas. La hora de reinicio por sí sola no permite determinar el nuevo saldo.

## Integración en la terminal

Prueba primero `quotapier --compact`. Usa la ruta completa del comando si tu multiplexor de terminal o prompt se inicia con un `PATH` distinto.

**tmux** · Añade el comando a `~/.tmux.conf`. Si ya personalizas `status-right`, agrega el segmento `#(...)` a tu formato actual.

```tmux
set -g status-right '#(quotapier --compact) | %H:%M'
```

**Starship** · Añade este módulo a `~/.config/starship.toml`.

```toml
[custom.quotapier]
command = "quotapier --compact"
when = "command -v quotapier >/dev/null"
format = "[$output]($style) "
```

## Historial y alertas

| Comando | Efecto |
| --- | --- |
| `quotapier history --harvest` | Guarda muestras de las sesiones locales de Codex y de la caché actual de Claude, y luego dibuja el historial. |
| `quotapier history --json` | Exporta las muestras guardadas para tu propio gráfico o script. |
| `quotapier check-alerts --dry-run --json` | Previsualiza qué alertas se entregarían, programarían o cancelarían sin actualizar el registro de alertas. |
| `quotapier check-alerts --json` | Registra las decisiones para que las comprobaciones repetidas supriman duplicados. Tu script se encarga de la entrega. |

Usa `--store PATH` para un archivo de historial distinto o `--ledger PATH` para un registro de alertas separado. Revisa los datos exportados antes de publicarlos.

## Estimar costos de API

`quotapier price` lista las tarifas integradas. Para una estimación individual, indica el modelo y los conteos de tokens.

```sh
quotapier price claude-opus-5-5 --input 50000 --output 8000 --cache-read 250000 --json
```

El JSON incluye la versión de la tabla de precios y la estimación en USD. El [catálogo integrado](Sources/QuotaPierKit/Pricing.swift) puede quedar rezagado respecto a cambios del proveedor. Los límites de suscripción y tu factura real son independientes de este cálculo.

## Biblioteca Swift

Añade `https://github.com/Kilbex/QuotaPier.git` como dependencia de paquete Swift y enlaza `QuotaPierKit`. El paquete no tiene dependencias externas de Swift.

```swift
import QuotaPierKit

for reading in QuotaReader.readLocal().readings() {
    print(reading.window.agent.displayName, reading.window.label, reading.remainingLabel)
}
```

Ejecuta `swift test` para probar los lectores locales, la descompresión, las alertas, las tarifas y los datos de localización.

## Localización

QuotaPier admite **English (`en`), 简体中文 (`zh-Hans`), 繁體中文 (`zh-Hant`), 日本語 (`ja`), 한국어 (`ko`), Español (`es`), Français (`fr`) y Deutsch (`de`)**. La CLI sigue automáticamente `QUOTAPIER_LANG`, las variables locales POSIX (`LC_ALL`, `LC_MESSAGES`, `LANG`) o las preferencias de idioma de macOS. Pasa `--lang CODE` en cualquier comando para anularlo (`quotapier demo --lang zh-Hans`), mientras la salida `--json` mantiene un esquema estable en todos los idiomas. Las traducciones viven en el Apple String Catalog estándar en [Localization/Localizable.xcstrings](Localization/Localizable.xcstrings); ejecuta `python3 tools/sync-l10n.py` tras actualizar las entradas.

Consulta [contribuciones](CONTRIBUTING.md), [seguridad](SECURITY.md), [cambios](CHANGELOG.md) y la [licencia MIT](LICENSE) junto con los [avisos](NOTICE).

**Proyectos relacionados** · [Herdway](https://github.com/Kilbex/Herdway) lleva la información de cuotas a la barra de menús de Mac. [MemoPier](https://github.com/Kilbex/MemoPier) transfiere el contexto de trabajo entre agentes. [MCPTare](https://github.com/Kilbex/MCPTare) mide los esquemas de herramientas MCP.
