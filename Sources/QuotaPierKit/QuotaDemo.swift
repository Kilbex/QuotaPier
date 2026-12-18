import Foundation

/// Offline fixture demonstration for QuotaPier (reads or modifies zero user files).
public enum QuotaDemo {
    public struct DemoReport: Codable, Sendable {
        public var mode: String
        public var snapshot: QuotaSnapshot
        public var alerts: QuotaNotifier.Decision
        public var sampleCostUSD: Double?
    }

    public static func makeReport(now: Date = Date()) -> DemoReport {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func futureEpoch(_ offset: TimeInterval) -> TimeInterval {
            ceil(now.addingTimeInterval(offset).timeIntervalSince1970)
        }
        func futureISO(_ offset: TimeInterval) -> String {
            iso.string(from: Date(timeIntervalSince1970: futureEpoch(offset)))
        }
        let fetched = Date(timeIntervalSince1970: floor(now.addingTimeInterval(-180).timeIntervalSince1970))
        let fetchedMs = fetched.timeIntervalSince1970 * 1000
        let claudeDict: [String: Any] = [
            "fetchedAtMs": fetchedMs,
            "utilization": [
                "limits": [
                    [
                        "kind": "session",
                        "group": "session",
                        "percent": 84.0,
                        "severity": "warning",
                        "resets_at": futureISO(2 * 3600 + 18 * 60),
                        "is_active": true,
                    ],
                    [
                        "kind": "weekly_all",
                        "group": "weekly",
                        "percent": 41.0,
                        "severity": "normal",
                        "resets_at": futureISO(4 * 86400 + 6 * 3600),
                        "is_active": false,
                    ],
                ]
            ],
        ]
        let codexBlock: [String: Any] = [
            "plan_type": "pro",
            "limit_id": "codex",
            "primary": [
                "used_percent": 32.0,
                "window_minutes": 300.0,
                "resets_at": futureEpoch(3 * 3600 + 40 * 60),
            ],
            "secondary": [
                "used_percent": 63.0,
                "window_minutes": 10080.0,
                "resets_at": futureEpoch(5 * 86400 + 2 * 3600),
            ],
        ]
        let agyReset = futureISO(4 * 3600)
        let agyJSON = """
        {
          "status": "SUCCESS",
          "num_turns": 0,
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini 3 Pro",
                  "buckets": [
                    {
                      "id": "b1",
                      "window": "5h",
                      "remaining_fraction": 0.72,
                      "reset_time": "\(agyReset)"
                    }
                  ]
                }
              ]
            }
          }
        }
        """
        var windows = QuotaReader.parseClaude(claudeDict, source: "demo://claude.json")
        windows += QuotaReader.parseCodexRateLimits(codexBlock, fetchedAt: fetched, source: "demo://codex-rollout.jsonl")
        if let agyWindows = try? AntigravityQuota.windows(in: Data(agyJSON.utf8), checkedAt: fetched) {
            windows += agyWindows
        }
        let snapshot = QuotaSnapshot(windows: windows, readAt: now, expiredWindows: [])
        let decision = QuotaNotifier.decide(snapshot, ledger: QuotaNoticeLedger(), at: now)
        let sampleCost = Pricing.cost(model: "claude-opus-5-5", input: 50_000, output: 8_000, cacheRead: 250_000, cacheWrite5m: 20_000, cacheWrite1h: 0)
        return DemoReport(mode: "offline-fixture-demo", snapshot: snapshot, alerts: decision, sampleCostUSD: sampleCost)
    }
}
