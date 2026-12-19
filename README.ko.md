# QuotaPier

**터미널을 벗어나지 않고 코딩 에이전트의 남은 할당량을 확인하세요.** QuotaPier는 남은 비율, 각 창이 초기화되는 시각, 그리고 데이터의 갱신 시점을 보여줍니다. Mac에 저장된 Claude Code와 Codex 캐시를 로컬에서 읽거나, 필요 시 CLI를 통해 Antigravity도 함께 조회할 수 있습니다.

[![CI](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml/badge.svg)](https://github.com/Kilbex/QuotaPier/actions/workflows/ci.yml)
[![MIT 라이선스](https://img.shields.io/badge/license-MIT-167963)](LICENSE)
![macOS 14 이상](https://img.shields.io/badge/macOS-14%2B-252936)
![Swift 6](https://img.shields.io/badge/Swift-6-e6532c)

[English](README.md) · [简体中文](README.zh-CN.md) · [繁體中文](README.zh-TW.md) · [日本語](README.ja.md) · 한국어 · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md)

![QuotaPier가 Claude Code, Codex, Antigravity의 예시 잔여 비율과 초기화 시각을 보여주는 화면](docs/assets/quotapier-hero.jpg)

[오프라인 데모](#오프라인-데모) · [할당량 확인](#할당량-확인) · [터미널 설정](#터미널-설정) · [기록 및 알림](#기록-및-알림) · [Swift 라이브러리](#swift-라이브러리)

## 오프라인 데모

macOS 14 이상과 Swift 6만 있으면 샘플 데이터를 이용해 CLI를 바로 체험할 수 있습니다. 이 명령은 에이전트 파일을 건드리지 않으며 API 키도 필요하지 않습니다.

```sh
git clone https://github.com/Kilbex/QuotaPier.git
cd QuotaPier
swift run -c release quotapier demo --compact
```

```text
Cl:16% (2h 18m) | Cx:37% (5d 2h) | Ag:72% (4h)
```

왜 Codex가 37%로 표시될까요? `.build/release/quotapier demo`를 실행하면 개별 창별 상세 내역을 확인할 수 있습니다.

```text
AGENT        WINDOW                  BAR           LEFT   RESET             FRESHNESS
-----------------------------------------------------------------------------------------
Claude Code  5-hour                  [########..]  16%    resets in 2h 18m  Cached 3m ago
Claude Code  7-day                   [####......]  59%    resets in 4d 6h   Cached 3m ago
Codex        5-hour                  [###.......]  68%    resets in 3h 40m  Cached 3m ago
Codex        Weekly                  [######....]  37%    resets in 5d 2h   Cached 3m ago
Antigravity  5-hour Gemini 3 Pro     [###.......]  72%    resets in 4h      Cached 3m ago
```

막대는 할당량을 **사용할수록** 채워지며, 백분율은 **남은 양**을 나타냅니다. 컴팩트 모드는 각 에이전트에서 잔여 비율이 가장 낮은 창을 선택하므로 Codex의 5시간 창보다 주간 창이 우선 표시됩니다.

## 할당량 확인

`~/.local/bin`에 설치하고 해당 디렉터리를 현재 셸의 `PATH`에 추가하세요.

```sh
sh tools/install.sh
export PATH="$HOME/.local/bin:$PATH"
quotapier
quotapier status --agent codex --json
```

| 소스 | QuotaPier가 데이터를 읽는 방식 |
| --- | --- |
| Claude Code | `~/.claude.json`에서 사용량 데이터를 읽으며 `CLAUDE_CONFIG_DIR`을 지원합니다. |
| Codex | 최근 `~/.codex/sessions/` 롤아웃(`.jsonl.zst` 파일 포함)에서 속도 제한 이벤트를 찾습니다. 압축 레코드는 내장 [Swift Zstandard 디코더](Sources/QuotaPierKit/Zstd.swift)로 처리합니다. |
| Antigravity | `quotapier status --antigravity`로 명시적으로 활성화하여 설치된 `agy` CLI의 사용량 명령을 실행합니다. `--cached-antigravity`를 사용하면 `agy`를 실행하지 않고 저장된 값을 재사용합니다. |

기본 명령은 로컬 Claude Code와 Codex 파일만 읽습니다. Antigravity CLI는 공급자에 네트워크 요청을 보낼 수 있습니다. QuotaPier 자체에는 별도 계정이 필요하지 않습니다.

**데이터가 없거나 오래되었나요?** 갱신 시점(`FRESHNESS`) 열을 확인하고, 동일한 사용자 계정에서 에이전트가 최근 사용량 스냅샷을 기록했는지 점검하세요. 대시(`-`)는 잔여량을 알 수 없음을 의미합니다. 컴팩트 모드는 읽을 값이 없을 때 `no-quota`를 출력합니다. 초기화 시각만으로는 새 잔여량을 확정할 수 없습니다.

## 터미널 설정

먼저 `quotapier --compact`를 실행해 보세요. 터미널 멀티플렉서나 프롬프트가 다른 `PATH` 환경으로 시작한다면 명령의 전체 경로를 지정하세요.

**tmux** · `~/.tmux.conf`에 아래 설정을 추가합니다. 이미 `status-right`를 사용자 지정하고 있다면 기존 형식에 `#(...)` 구간만 덧붙이세요.

```tmux
set -g status-right '#(quotapier --compact) | %H:%M'
```

**Starship** · `~/.config/starship.toml`에 다음 모듈을 추가하세요.

```toml
[custom.quotapier]
command = "quotapier --compact"
when = "command -v quotapier >/dev/null"
format = "[$output]($style) "
```

## 기록 및 알림

| 명령 | 동작 |
| --- | --- |
| `quotapier history --harvest` | 로컬 Codex 롤아웃과 현재 Claude 캐시에서 샘플을 수집·저장하고 이력을 그래프로 출력합니다. |
| `quotapier history --json` | 자체 차트나 스크립트에서 활용할 수 있도록 저장된 샘플을 내보냅니다. |
| `quotapier check-alerts --dry-run --json` | 알림 원장을 갱신하지 않고 어떤 알림이 발송, 예약 또는 취소될지 미리 확인합니다. |
| `quotapier check-alerts --json` | 반복 검사 시 중복 알림을 억제하도록 판정 결과를 기록합니다. 실제 전달은 사용자 스크립트가 담당합니다. |

별도의 기록 파일은 `--store PATH`, 별도의 알림 원장은 `--ledger PATH`로 지정할 수 있습니다. 내보낸 데이터를 공개하기 전에 내용을 먼저 점검하세요.

## API 비용 추정

`quotapier price`는 내장 요금표를 출력합니다. 단일 비용을 추정하려면 모델 이름과 토큰 수를 전달하세요.

```sh
quotapier price claude-opus-5-5 --input 50000 --output 8000 --cache-read 250000 --json
```

JSON 출력에는 가격표 버전과 USD 기준 추정 금액이 포함됩니다. [내장 카탈로그](Sources/QuotaPierKit/Pricing.swift)는 공급자의 요금 변경보다 늦을 수 있으며, 구독 한도와 실제 청구서는 이 계산과 별개입니다.

## Swift 라이브러리

`https://github.com/Kilbex/QuotaPier.git`을 Swift 패키지 의존성으로 추가한 뒤 `QuotaPierKit`을 링크하세요. 외부 Swift 패키지 의존성은 없습니다.

```swift
import QuotaPierKit

for reading in QuotaReader.readLocal().readings() {
    print(reading.window.agent.displayName, reading.window.label, reading.remainingLabel)
}
```

로컬 리더, 압축 해제, 알림, 가격 계산 및 현지화 픽스처를 검증하려면 `swift test`를 실행하세요.

## 현지화

QuotaPier는 **English (`en`), 简体中文 (`zh-Hans`), 繁體中文 (`zh-Hant`), 日本語 (`ja`), 한국어 (`ko`), Español (`es`), Français (`fr`), Deutsch (`de`)**를 지원합니다. CLI는 `QUOTAPIER_LANG`, POSIX 로캘 변수(`LC_ALL`, `LC_MESSAGES`, `LANG`) 또는 macOS 언어 설정을 자동으로 따릅니다. 어느 명령에서나 `--lang CODE`를 전달해 언어를 덮어쓸 수 있으며(`quotapier demo --lang zh-Hans`), `--json` 출력은 모든 로캘에서 동일한 스키마를 유지합니다. 번역은 표준 Apple String Catalog인 [Localization/Localizable.xcstrings](Localization/Localizable.xcstrings)에 저장되며, 항목을 수정한 뒤에는 `python3 tools/sync-l10n.py`를 실행하세요.

[기여 가이드](CONTRIBUTING.md), [보안 정책](SECURITY.md), [변경 내역](CHANGELOG.md), [MIT 라이선스](LICENSE) 및 [고지 사항](NOTICE)도 참고하세요.

**관련 프로젝트** · [Herdway](https://github.com/Kilbex/Herdway)는 할당량 정보를 Mac 메뉴 막대에 표시합니다. [MemoPier](https://github.com/Kilbex/MemoPier)는 에이전트 간 작업을 이어줍니다. [MCPTare](https://github.com/Kilbex/MCPTare)는 MCP 도구 스키마 크기를 측정합니다.
