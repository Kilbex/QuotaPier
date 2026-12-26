import Foundation
import Testing
@testable import QuotaPierKit

@Suite("QuotaPierKit")
struct QuotaPierTests {
    @Test("Claude limits array, legacy fallback, and account mismatch filtering")
    func claudeParsing() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let state: [String: Any] = [
            "oauthAccount": ["accountUuid": "acct-A"],
            "cachedUsageUtilization": [
                "accountUuid": "acct-B",
                "fetchedAtMs": now.timeIntervalSince1970 * 1000,
                "utilization": ["five_hour": ["utilization": 50.0]],
            ],
        ]
        #expect(QuotaReader.claudeSnapshot(in: state).isEmpty)

        let valid: [String: Any] = [
            "accountUuid": "acct-A",
            "fetchedAtMs": now.timeIntervalSince1970 * 1000,
            "utilization": [
                "limits": [
                    [
                        "kind": "session",
                        "group": "session",
                        "percent": 82.4,
                        "severity": "warning",
                        "resets_at": "2026-12-17T20:00:00Z",
                        "is_active": true,
                    ],
                    [
                        "kind": "weekly_scoped",
                        "group": "weekly",
                        "percent": 31.0,
                        "severity": "normal",
                        "scope": ["model": ["display_name": "Opus"]],
                        "resets_at": "2026-12-22T00:00:00Z",
                    ],
                ],
                "five_hour": ["utilization": 99.0],
            ],
        ]
        let windows = QuotaReader.parseClaude(valid, source: "~/.claude.json")
        #expect(windows.count == 2)
        #expect(windows[0].label == "5-hour")
        #expect(windows[0].usedPercentWhole == 83)
        #expect(windows[0].severity == .medium)
        #expect(windows[1].label == "7-day · Opus")
        #expect(windows[1].isScoped)

        // Legacy fallback when `limits` is absent (five_hour, seven_day, seven_day_opus/sonnet)
        let legacy: [String: Any] = [
            "accountUuid": "acct-A",
            "fetchedAtMs": now.timeIntervalSince1970 * 1000,
            "utilization": [
                "five_hour": ["utilization": 45.0, "resets_at": "2026-12-17T20:00:00Z", "locked_reason": "cooldown"],
                "seven_day": ["utilization": 20.0, "resets_at": "2026-12-22T00:00:00Z"],
                "seven_day_opus": ["utilization": 15.0, "resets_at": "2026-12-22T00:00:00Z"],
                "seven_day_sonnet": ["utilization": 0.0],
            ],
        ]
        let legacyWindows = QuotaReader.parseClaude(legacy, source: "~/.claude.json")
        #expect(legacyWindows.count == 3)
        #expect(legacyWindows[0].label == "5-hour")
        #expect(legacyWindows[0].note == "cooldown")
        #expect(legacyWindows[0].fetchedAt != nil)
        #expect(legacyWindows[1].label == "7-day")
        #expect(legacyWindows[2].label == "7-day Opus")
        #expect(legacyWindows[2].scopeLabel == "Opus")

        // Duplicate entries in `limits` are deduplicated by window ID (QP-10)
        let dupLimits: [String: Any] = [
            "fetchedAtMs": now.timeIntervalSince1970 * 1000,
            "utilization": [
                "limits": [
                    ["kind": "session", "group": "session", "percent": 50.0],
                    ["kind": "session", "group": "session", "percent": 90.0],
                    ["kind": "weekly_scoped", "group": "weekly", "percent": 10.0, "scope": ["model": ["display_name": ""]]],
                    ["kind": "weekly_scoped", "group": "weekly", "percent": 20.0, "scope": ["model": ["display_name": "   "]]],
                ]
            ],
        ]
        let deduped = QuotaReader.parseClaude(dupLimits, source: "~/.claude.json")
        #expect(deduped.count == 2)
        #expect(Set(deduped.map(\.id)).count == deduped.count)
        #expect(deduped[0].usedPercent == 50.0)
    }

    @Test("Codex primary/secondary merge preserves both windows across rollouts and drops expired windows")
    func codexMerge() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let older: [String: Any] = [
            "plan_type": "pro",
            "limit_id": "codex",
            "primary": ["used_percent": 40.0, "window_minutes": 300.0, "resets_at": now.timeIntervalSince1970 + 3600],
            "secondary": ["used_percent": 50.0, "window_minutes": 10080.0, "resets_at": now.timeIntervalSince1970 + 86400],
        ]
        let newerWeeklyOnly: [String: Any] = [
            "plan_type": "pro",
            "limit_id": "codex",
            "primary": ["used_percent": 55.0, "window_minutes": 10080.0, "resets_at": now.timeIntervalSince1970 + 86400],
        ]
        let expiredBlock: [String: Any] = [
            "plan_type": "plus",
            "limit_id": "codex",
            "primary": ["used_percent": 90.0, "window_minutes": 300.0, "resets_at": now.timeIntervalSince1970 - 60],
        ]
        let merged = QuotaReader.mergeCodex([
            .init(rateLimits: older, at: now.addingTimeInterval(-600), source: "a.jsonl"),
            .init(rateLimits: newerWeeklyOnly, at: now.addingTimeInterval(-60), source: "b.jsonl"),
            .init(rateLimits: expiredBlock, at: now.addingTimeInterval(-120), source: "c.jsonl"),
        ], now: now)

        #expect(merged.windows.count == 2)
        #expect(merged.windows.first(where: { $0.label == "5-hour" })?.usedPercent == 40.0)
        #expect(merged.windows.first(where: { $0.label == "Weekly" })?.usedPercent == 55.0)
        #expect(merged.expired.count == 1)
    }

    @Test("Codex prefers newer timestamps per window and uses file order for ties or missing dates",
          arguments: [false, true])
    func codexNewestTimestampWithinRollout(compressed: Bool) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-order-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: compressed ? "rollout.jsonl.zst" : "rollout.jsonl")
        let data = Data("""
        {"payload":{"rate_limits":{"primary":{"used_percent":99}}}}
        {"timestamp":"2027-01-15T08:00:00Z","payload":{"rate_limits":{"primary":{"used_percent":24}}}}
        {"timestamp":"2027-01-15T08:00:00Z","payload":{"rate_limits":{"primary":{"used_percent":85},"secondary":{"used_percent":42}}}}
        {"timestamp":"2027-01-15T07:00:00Z","payload":{"rate_limits":{"primary":{"used_percent":12}}}}
        {"timestamp":"bad","payload":{"rate_limits":{"secondary":{"used_percent":11}}}}
        """.utf8)
        try (compressed ? Self.makeRawZstdFrame(data) : data).write(to: file)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let result = QuotaReader.readCodex(candidates: [], recentRollouts: [file], now: now)
        #expect(result.windows.map(\.usedPercent) == [85, 11])
        #expect(result.windows.map(\.fetchedAt) == [now, nil])
    }

    @Test("RFC3339 zero-alloc parser handles Z, fractional seconds, and timezone offsets")
    func rfc3339Parser() {
        let a = QuotaReader.parseRFC3339("2026-12-17T15:00:00Z")
        let b = QuotaReader.parseRFC3339("2026-12-17T10:00:00-05:00")
        let c = QuotaReader.parseRFC3339("2026-12-17T15:00:00.250Z")
        #expect(a != nil && b != nil && c != nil)
        #expect(a == b)
        #expect(abs((c!.timeIntervalSince1970 - a!.timeIntervalSince1970) - 0.25) < 0.0001)
    }

    @Test("AntigravityQuota parses /usage JSON and enforces cooldown and failure backoff")
    func antigravityParsingAndPolicy() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let payload = Data("""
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
                    { "id": "five_hour", "window": "5h", "remaining_fraction": 0.25, "reset_time": "2027-01-15T12:00:00Z" }
                  ]
                }
              ]
            }
          }
        }
        """.utf8)
        let windows = try AntigravityQuota.windows(in: payload, checkedAt: now)
        #expect(windows.count == 1)
        #expect(windows[0].agent == .antigravity)
        #expect(windows[0].usedPercent == 75.0)
        #expect(windows[0].label == "5-hour · Gemini 3 Pro")

        var policy = AntigravityQuotaPolicy()
        #expect(policy.shouldRefresh(trigger: .surfaceOpened, enabled: true, firstLaunchDone: true, privacyMode: false, hasExecutable: true, isChecking: false, now: now))
        policy.recordSuccess(at: now)
        #expect(!policy.shouldRefresh(trigger: .surfaceOpened, enabled: true, firstLaunchDone: true, privacyMode: false, hasExecutable: true, isChecking: false, now: now.addingTimeInterval(300)))
        #expect(policy.shouldRefresh(trigger: .surfaceOpened, enabled: true, firstLaunchDone: true, privacyMode: false, hasExecutable: true, isChecking: false, now: now.addingTimeInterval(1000)))
        policy.recordFailure(at: now)
        #expect(!policy.shouldRefresh(trigger: .surfaceOpened, enabled: true, firstLaunchDone: true, privacyMode: false, hasExecutable: true, isChecking: false, now: now.addingTimeInterval(1800)))
    }

    @Test("QuotaHistory deduplicates by minute, persists, and sets aside unreadable files")
    func historyStore() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: QuotaHistory.fileName)

        let store = QuotaHistory(file: file)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let s1 = QuotaSample(window: "claude|session", at: t0, usedPercent: 42, resetsAt: t0.addingTimeInterval(3600))
        let s2 = QuotaSample(window: "claude|session", at: t0.addingTimeInterval(10), usedPercent: 42, resetsAt: t0.addingTimeInterval(3600))
        let s3 = QuotaSample(window: "claude|session", at: t0.addingTimeInterval(120), usedPercent: 50, resetsAt: t0.addingTimeInterval(3600))
        let snap = await store.record([s1, s2, s3])
        #expect(snap.samples(for: "claude|session").count == 2)

        // Corrupt file should be set aside cleanly rather than losing recovery trail.
        try Data("not json".utf8).write(to: file)
        let freshStore = QuotaHistory(file: file)
        let recovered = await freshStore.load()
        #expect(recovered.sampleCount == 0)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.contains { $0.hasPrefix(QuotaHistory.unreadablePrefix) })
    }

    @Test("Retrying a failed history write merges pending samples with another writer's changes")
    func historyRetryAfterConcurrentWrite() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-merge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: QuotaHistory.fileName)
        let history = QuotaHistory(file: file)
        _ = await history.load()
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = QuotaSample(window: "claude|session", at: now, usedPercent: 25, resetsAt: nil)
        let second = QuotaSample(window: first.window, at: now.addingTimeInterval(120), usedPercent: 50, resetsAt: nil)
        _ = await history.record([first])
        #expect(await history.lastPersistenceError() != nil)
        try FileManager.default.removeItem(at: file)
        _ = await QuotaHistory(file: file).record([second])
        #expect(await history.load().samples(for: first.window) == [first, second])
        _ = await history.record([])
        #expect(await history.lastPersistenceError() == nil)
        let saved = await QuotaHistory(file: file).load()
        #expect(saved.samples(for: first.window) == [first, second])
        #expect(saved.firstSeen[first.window] == first.at)
    }

    @Test("An explicit CLI history path never moves or overwrites an unrelated file")
    func unrelatedCLIHistoryFile() async throws {
        final class TestBundle {}
        let bin = Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent().appending(path: "quotapier")
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-path-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let env = ["HOME": dir.path, "CLAUDE_CONFIG_DIR": dir.path, "CODEX_HOME": dir.path, "QUOTAPIER_LANG": "en"]
        let state = #"{"cachedUsageUtilization":{"fetchedAtMs":1800000000000,"utilization":{"five_hour":{"utilization":20}}}}"#
        try Data(state.utf8).write(to: dir.appending(path: ".claude.json"))
        let target = dir.appending(path: "config.json")
        let original = Data(#"{"unrelated":"keep me"}"#.utf8)
        let args = ["history", "--agent", "claude", "--store", target.path, "--json"]
        for flags in [[], ["--harvest"]] {
            try original.write(to: target)
            let result = try await QuotaSupport.runCommand(bin.path, args + flags, cwd: dir.path, env: env)
            #expect(result.status == 1)
            #expect(try Data(contentsOf: target) == original)
        }
        // An empty temporary file remains a valid starting point for a new store.
        try Data().write(to: target)
        let result = try await QuotaSupport.runCommand(bin.path, args + ["--harvest"], cwd: dir.path, env: env)
        #expect(result.succeeded)
        #expect(await QuotaHistory(file: target).load().sampleCount == 1)
    }

    @Test("QuotaNotifier fires once per period, tolerates reset jitter, and schedules resets")
    func notifierDecisions() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = now.addingTimeInterval(7200)
        let lowWindow = QuotaWindow(
            agent: .claude, label: "5-hour", usedPercent: 84, resetsAt: reset,
            windowSeconds: 5 * 3600, fetchedAt: now.addingTimeInterval(-60),
            plan: nil, source: "~/.claude.json", note: nil, key: "session"
        )
        let first = QuotaNotifier.decide(QuotaSnapshot(windows: [lowWindow], readAt: now), ledger: QuotaNoticeLedger(), at: now)
        #expect(first.deliver.count == 1)
        #expect(first.deliver[0].kind == .low)
        #expect(first.schedule.count == 1)
        #expect(first.schedule[0].kind == .reset)

        // Reset timestamp jitter by +12s stays in the same period -> no duplicate alert or reset.
        var jittered = lowWindow
        jittered.resetsAt = reset.addingTimeInterval(12)
        let second = QuotaNotifier.decide(QuotaSnapshot(windows: [jittered], readAt: now.addingTimeInterval(60)), ledger: first.ledger, at: now.addingTimeInterval(60))
        #expect(second.isEmpty)
    }

    @Test("Pricing resolves Claude, OpenAI, Gemini, fast mode, batch, US inference, and version boundaries")
    func pricingCatalog() {
        #expect(Pricing.price(for: "claude-opus-5-5")?.input == 4)
        #expect(Pricing.price(for: "claude-opus-5")?.input == 5)
        #expect(Pricing.price(for: "us.anthropic.claude-sonnet-4-5-20250929-v1:0")?.input == 3)
        #expect(Pricing.price(for: "gpt-6.3-astra")?.input == 8)
        #expect(Pricing.price(for: "gpt-5.3-codex-spark") == nil)
        #expect(Pricing.price(for: "gpt-5.1-codex-max") == nil)

        let stdCost = Pricing.cost(model: "claude-opus-5-5", usage: TokenCounts(input: 1_000_000, output: 0), fast: false, batch: false, usInference: false)
        let fastCost = Pricing.cost(model: "claude-opus-5-5", usage: TokenCounts(input: 1_000_000, output: 0), fast: true, batch: false, usInference: false)
        let batchUS = Pricing.cost(model: "claude-opus-5-5", usage: TokenCounts(input: 1_000_000, output: 0), fast: false, batch: true, usInference: true)
        #expect(stdCost == 4.0)
        #expect(fastCost == 8.0)
        #expect(abs((batchUS ?? 0) - 2.2) < 0.0001)
        #expect(Pricing.cost(model: "claude-opus-5-5", usage: TokenCounts(input: 1_000_000), fast: true, batch: true, usInference: false) == nil)
    }

    @Test("QuotaHistory harvests a Codex rollout once per fingerprint")
    func harvestCodexOncePerFingerprint() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-harvest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let rollout = dir.appending(path: "rollout.jsonl")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let line1 = #"{"timestamp":"2027-01-15T08:00:00Z","payload":{"rate_limits":{"plan_type":"pro","limit_id":"codex","primary":{"used_percent":25,"window_minutes":300,"resets_at":1800010000}}}}"#
        let line2 = #"{"timestamp":"2027-01-15T08:05:00Z","payload":{"rate_limits":{"plan_type":"pro","limit_id":"codex","primary":{"used_percent":35,"window_minutes":300,"resets_at":1800010000}}}}"#
        try (line1 + "\n").write(to: rollout, atomically: true, encoding: .utf8)

        let store = QuotaHistory(file: dir.appending(path: QuotaHistory.fileName))
        let first = await store.harvestCodex([.init(path: rollout.path, fingerprint: "fp1", endedAt: now)], now: now)
        #expect(first.sampleCount == 1)

        try (line1 + "\n" + line2 + "\n").write(to: rollout, atomically: true, encoding: .utf8)
        let sameFP = await store.harvestCodex([.init(path: rollout.path, fingerprint: "fp1", endedAt: now)], now: now)
        #expect(sameFP.sampleCount == 1)

        let newFP = await store.harvestCodex([.init(path: rollout.path, fingerprint: "fp2", endedAt: now)], now: now)
        #expect(newFP.sampleCount == 2)
    }

    @Test("Repeating a Codex harvest retries a failed save even when its fingerprint is unchanged")
    func harvestCodexRetriesPendingSave() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-harvest-retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: QuotaHistory.fileName)
        let history = QuotaHistory(file: file)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let url = dir.appending(path: "rollout.jsonl")
        let rollout = QuotaHistory.Rollout(path: url.path, fingerprint: "unchanged", endedAt: now)
        let line = #"{"timestamp":"2027-01-15T08:00:00Z","payload":{"rate_limits":{"primary":{"used_percent":25}}}}"#
        try Data(line.utf8).write(to: url)

        _ = await history.load()
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(await history.harvestCodex([rollout], now: now).sampleCount == 1)
        #expect(await history.lastPersistenceError() != nil)
        try FileManager.default.removeItem(at: file)
        _ = await history.harvestCodex([rollout], now: now)
        #expect(await history.lastPersistenceError() == nil)
        #expect(await QuotaHistory(file: file).load().sampleCount == 1)
    }

    @Test("A truncated compressed rollout contributes no samples until it can be read completely")
    func incompleteCodexHarvest() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-incomplete-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let url = dir.appending(path: "rollout.jsonl.zst")
        let history = QuotaHistory(file: dir.appending(path: QuotaHistory.fileName))
        let rollout = QuotaHistory.Rollout(path: url.path, fingerprint: "test", endedAt: now)
        let line = #"{"timestamp":"2027-01-15T08:00:00Z","payload":{"rate_limits":{"primary":{"used_percent":25}}}}"#
        let payload = Data((line + "\n").utf8) + Data(repeating: 0x20, count: Zstd.chunk)
        let frame = Self.makeRawZstdFrame(payload)
        try frame.dropLast().write(to: url)
        #expect(await history.harvestCodex([rollout], now: now).sampleCount == 0)
        try frame.write(to: url)
        #expect(await history.harvestCodex([rollout], now: now).sampleCount == 1)
    }

    @Test("Offline demo builds consistent multi-agent fixture report")
    func demoReport() {
        // Use a fractional-second timestamp to verify no off-by-1-minute countdown drift.
        let now = Date(timeIntervalSince1970: 1_800_000_000.789)
        let report = QuotaDemo.makeReport(now: now)
        #expect(report.snapshot.windows.count == 5)
        #expect(!report.alerts.deliver.isEmpty)
        #expect((report.sampleCostUSD ?? 0) > 0)

        let readings = report.snapshot.readings(at: now)
        #expect(readings.allSatisfy { $0.cacheLabel == "Cached 3m ago" })
        #expect(readings[0].menuResetClause == "resets in 2h 18m")
        #expect(readings[1].menuResetClause == "resets in 4d 6h")
        #expect(readings[2].menuResetClause == "resets in 3h 40m")
        #expect(readings[3].menuResetClause == "resets in 5d 2h")
        #expect(readings[4].menuResetClause == "resets in 4h")
    }

    @Test("Zstd decodes checksummed, empty, RLE, streaming Huffman, multi-frame, and skippable frames")
    func zstdDecompression() throws {
        let v1 = Data(base64Encoded: "KLUv/QRYVQQAskogHGC11QEEESvUMe1TFLeU7ySJSWktZaMeEAEw5HKBOedUVTWqajD7Tig2R4YvqoJ95D7aYghxqi3k5Qz23biA/JDieFzuE5jYgu/lAaxc8b1a6OUOvu/5JY1aMt7lPvZiy0DcCV7uVXJGkt7LAVRXddUcCoY4hiAcPd8/ljoyW30ZAQDRCzMKL6PvNg==")!
        let d1 = try Zstd.decompress(v1)
        let s1 = String(decoding: d1, as: UTF8.self)
        #expect(s1.contains("\"used_percent\":42"))
        #expect(s1.hasSuffix("\n"))

        // Empty frame with checksum
        let v2 = Data(base64Encoded: "KLUv/SQAAQAAmenYUQ==")!
        #expect(try Zstd.decompress(v2).isEmpty)

        // RLE / repeating match longer than offset
        let v3 = Data(base64Encoded: "KLUv/QRYhQAAKEFBWFlaAgCy0/ljcHqABT5sOfU=")!
        let d3 = try Zstd.decompress(v3)
        #expect(d3 == Data((String(repeating: "A", count: 5000) + String(repeating: "XYZ", count: 1000)).utf8))

        // Streaming frame (no Frame_Content_Size) with 4-stream Huffman literals
        let v4 = Data(base64Encoded: "KLUv/QRYTRQAViJcIFBp1QFDUDwrMI3pssb67+NyM8t9f5MypfFCsDNziA4DYwBdAEEARmFRiKqZ2qFKvEiKDo17DbGMwmKMsaO9g4OOJklt4GjPOUcjqA7tYIcC8Sb3qGkZhfUmA+ppJldAvWUwy1WKtxIMZkGNOihatYzCEmCMYYxhDUh6uAdi5mUwq5LaSzgpeishba1dlmVZFEVRlCRJkgRBEATJzExERPz/27bbtgCLxWLBGGNljCk1mPVak3gu4RDLKDB2g1kJ9wymSGoOKGiKDpZRYAaz3uQehKsayCUMFIgmRQgEB1HPMpgFRc0Kf/q/0f97/2f2fwPzf2f4DTnbD2TbeWw3x/bSaltZajtRahtJajuR2sas3WPb+m1bty1r2xoMbZ1rC0Ftn6d1nAbpuMxsUGYuT2YqTmYm7ZmJLM/MVJ6ZmDwzjzwznc/E4hGR/Yho6BHRsSMiZEDExyGiAyFiexBxcRBRaUZ8svg/ovh/Jv6PiP+A86ghrJhBUmN/DpCjJKkOEogQSBD8X2UJEoKfTxB+k0Ie8Or84Gr6QSv/A1efH65UH14NL1wFLrxCXLgKvHCFuPAKeOEqcOEV4sJV5AdXlA9eET+4SnzwivLBVeYHK82HVsoPVpUPrTQfrCo/WGk+tFJ+sKp8aKX5YFX4wRXlg1fED64SH7yifHCV+cFK86GV8oNV5UMrzQerymOokdWJRvkNM7I6ySi/IUZWJxjlN7zI6uSi/IYWWZ2wiL9gRVdHKuIvSNHVEYr4C050dWQi/mJQorAjiEQUXDCirgMRpQ9Rj7eKOmCFNmAl98BKaODVa8FV2YGrpYEroANXQBsUVhiYCprU0aZffADl2dyXzAK1UROqAiibTJQ=")!
        let d4 = try Zstd.decompress(v4)
        #expect(d4.count == 15_640)
        #expect(String(decoding: d4, as: UTF8.self).contains("entry-59-alpha-beta-gamma-delta"))

        // Skippable frame + two concatenated frames
        var skippable = Data([0x50, 0x2A, 0x4D, 0x18, 0x04, 0x00, 0x00, 0x00, 0xDE, 0xAD, 0xBE, 0xEF])
        skippable.append(v1)
        skippable.append(v2)
        skippable.append(v1)
        #expect(try Zstd.decompress(skippable) == d1 + d1)

        // Checksum corruption must fail
        var badChecksum = v1
        badChecksum[badChecksum.count - 1] ^= 0xFF
        #expect(throws: Zstd.Failure.corrupt("a content checksum that does not match")) {
            _ = try Zstd.decompress(badChecksum)
        }
    }

    @Test("Zstd guards against corrupt bitstreams, huge windows, dictionaries, and bad read/suffix counts")
    func zstdSecurityAndEdgeCases() throws {
        // Dictionary-required frame (FHD dictID flag = 1, dictID = 7)
        let dictFrame = Data([0x28, 0xB5, 0x2F, 0xFD, 0x01, 0x00, 0x07])
        do {
            _ = try Zstd.decompress(dictFrame)
            Issue.record("Expected unsupported error for dictionary frame")
        } catch let failure as Zstd.Failure {
            #expect(failure == .unsupported("a frame that needs dictionary 7"))
            #expect(failure.description.contains("QuotaPier"))
        }

        // Window over 128 MiB (window byte 0xA0 -> log = 10 + 20 = 30 -> 1 GiB)
        let hugeWindow = Data([0x28, 0xB5, 0x2F, 0xFD, 0x00, 0xA0])
        #expect(throws: Zstd.Failure.self) {
            _ = try Zstd.decompress(hugeWindow)
        }

        // Reserved header bit set -> contentSize returns nil and decompress throws corrupt
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-zstd-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let badHeaderURL = dir.appending(path: "bad.jsonl.zst")
        try Data([0x28, 0xB5, 0x2F, 0xFD, 0x28, 0x05]).write(to: badHeaderURL)
        #expect(Zstd.contentSize(of: badHeaderURL) == nil)
        #expect(throws: Zstd.Failure.corrupt("a reserved frame header bit is set")) {
            _ = try Zstd.decompress(Data(contentsOf: badHeaderURL))
        }

        // Truncated FSE Huffman weights stream (< 2*log bits) must be rejected as corrupt.
        // Header byte = 3 (FSE compressed weights of 3 bytes):
        // Byte 1-2: FSE table with log=5 (nibble 0) and symbol 0 count 32 (bits: 0000 then value 33 -> fits in 2 bytes),
        // Byte 3: 0x01 (0 bits remaining < 2*5=10 bits!).
        var fseBlock: [UInt8] = [
            0x28, 0xB5, 0x2F, 0xFD, // magic
            0x20, 0x20,             // single segment, contentSize = 32 (so blockLimit = 32 >= payload size)
            0x00, 0x00, 0x00,       // placeholder block header
        ]
        // Compressed literals header (type=2, format=0: 3 bytes), count=4, compressed=4
        let litHeader = 2 | (4 << 4) | (4 << 14)
        let payload: [UInt8] = [
            UInt8(litHeader & 0xFF), UInt8((litHeader >> 8) & 0xFF), UInt8((litHeader >> 16) & 0xFF),
            // Huffman tree header = 3 (FSE weights, 3 bytes)
            3,
            // FSE distribution: log=5 (0b0000), symbol 0 count=32 (6 bits = 0b111111) -> 0xF0, 0x03 (2 bytes)
            0xF0, 0x03,
            // 1-byte BackwardBits with 0x01 => remaining = 0 (< 2*5)
            0x01,
            // 0 sequences
            0x00,
        ]
        let blockHeader = 1 | (2 << 1) | (payload.count << 3)
        fseBlock[6] = UInt8(blockHeader & 0xFF)
        fseBlock[7] = UInt8((blockHeader >> 8) & 0xFF)
        fseBlock[8] = UInt8((blockHeader >> 16) & 0xFF)
        fseBlock.append(contentsOf: payload)
        #expect(throws: Zstd.Failure.corrupt("Huffman weights stream too short")) {
            _ = try Zstd.decompress(Data(fseBlock))
        }

        // Stream.read(into:count:) with <= 0 count must return 0 safely without advancing.
        let v1 = Data(base64Encoded: "KLUv/QRYVQQAskogHGC11QEEESvUMe1TFLeU7ySJSWktZaMeEAEw5HKBOedUVTWqajD7Tig2R4YvqoJ95D7aYghxqi3k5Qz23biA/JDieFzuE5jYgu/lAaxc8b1a6OUOvu/5JY1aMt7lPvZiy0DcCV7uVXJGkt7LAVRXddUcCoY4hiAcPd8/ljoyW30ZAQDRCzMKL6PvNg==")!
        let stream = Zstd.Stream(input: Zstd.Input(data: v1))
        var byte: UInt8 = 0
        #expect(stream.read(into: &byte, count: 0) == 0)
        #expect(stream.read(into: &byte, count: -5) == 0)
        #expect(stream.read(into: &byte, count: 1) == 1)
        #expect(byte == UInt8(ascii: "{"))

        // Zstd.suffix with count <= 0 returns empty data and accurate total.
        let zstURL = dir.appending(path: "sample.jsonl.zst")
        try v1.write(to: zstURL)
        let (emptySuffix, total) = try Zstd.suffix(of: zstURL, count: 0)
        #expect(emptySuffix.isEmpty)
        #expect(total > 100)
        let (negSuffix, totalNeg) = try Zstd.suffix(of: zstURL, count: -10)
        #expect(negSuffix.isEmpty)
        #expect(totalNeg == total)

        // fseTable rejects invalid all-(-1) + positive counts rather than looping forever.
        var badCounts = [Int16](repeating: -1, count: 32)
        badCounts.append(1)
        #expect(throws: Zstd.Failure.self) {
            _ = try Zstd.fseTable(badCounts, log: 5)
        }
    }

    @Test("Codex streaming .jsonl.zst without Frame_Content_Size searches deeper tail past 512 KB")
    func codexDeepStreamingZstd() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-deepzst-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let deepZst = Data(base64Encoded: "KLUv/QRYtAUAckwlHYAn1QGfWb+YcMrdsOKkIYoxWJP3MdFMBZVSLjZgP577Prif5QauMABJkiSqqkZVCyb3nVBsjgyfRTWA22iLIYNTbRme5Zzcd2MC8kOKo4HAxBY8WDniuVcLPcsdfKil4sVebBWIO8FneTfDEajxgevnnh/SP+ReJVcg6T3LC1RXdQtKMGAIxxAEjp7n/rHUkdnqHwIKABX+GSsXiDhqgbnBGnkB64GUL1wSqpmnnlZKUGdMAAAIeAEA/P85EAJMAAAIIgEA/P85EAJMAAAIeAEA/P85EAJMAAAIZAEA/P85EAJ9AQDAeDlzZWNvbmQ2MTEwMDg4NjQwMH19fX0KBQAcL7IfATTWeJGti2C8yKbH8njABm4ZBxg=")!
        let zstFile = dir.appending(path: "rollout-deep.jsonl.zst")
        try deepZst.write(to: zstFile)
        #expect(Zstd.contentSize(of: zstFile) == nil)
        #expect(QuotaSupport.fileSize(zstFile) < 1024)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let plainPath = dir.appending(path: "rollout-deep.jsonl").path
        // Pass both logical .jsonl candidate and on-disk .jsonl.zst rollout to verify dedup too.
        let result = QuotaReader.readCodex(
            candidates: [.init(id: "deep", path: plainPath, endedAt: now)],
            recentRollouts: [zstFile],
            now: now
        )
        #expect(result.windows.count == 2)
        #expect(result.windows.first(where: { $0.label == "5-hour" })?.usedPercent == 22)
        #expect(result.windows.first(where: { $0.label == "Weekly" })?.usedPercent == 61)
    }

    @Test("Tail handles exact line boundaries consistently across plain and zstd files, and guards negative counts")
    func tailParityAndBounds() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-tail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let plain = dir.appending(path: "lines.jsonl")
        let content = "line1\nline2\n"
        try Data(content.utf8).write(to: plain)

        // Exact length of "line2\n" (6 bytes): must preserve "line2\n", not drop it!
        #expect(QuotaSupport.tail(of: plain, bytes: 6) == Data("line2\n".utf8))
        #expect(QuotaSupport.tail(of: plain, bytes: 11) == Data(content.utf8))
        // Zero and negative bytes must return empty Data without crashing.
        #expect(QuotaSupport.tail(of: plain, bytes: 0) == Data())
        #expect(QuotaSupport.tail(of: plain, bytes: -42) == Data())

        // Same boundary parity on a .zst file (QP-17)
        let zst = dir.appending(path: "lines.jsonl.zst")
        try Self.makeRawZstdFrame(Data(content.utf8)).write(to: zst)
        #expect(QuotaSupport.tail(of: zst, bytes: 6) == Data("line2\n".utf8))
        #expect(QuotaSupport.tail(of: zst, bytes: 11) == Data(content.utf8))
        #expect(QuotaSupport.tail(of: zst, bytes: 0) == Data())
        #expect(QuotaSupport.tail(of: zst, bytes: -42) == Data())
    }

    @Test("Codex rollout discovery finds compressed rollouts via locks, handles timezone +1 day, and guards limit <= 0")
    func codexDiscoveryEdgeCases() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-disc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15T08:00:00Z
        let tomorrow = cal.date(byAdding: .day, value: 1, to: now)!
        let tc = cal.dateComponents([.year, .month, .day], from: tomorrow)
        let tomorrowDir = dir.appending(path: String(format: "sessions/%04d/%02d/%02d", tc.year!, tc.month!, tc.day!))
        try FileManager.default.createDirectory(at: tomorrowDir, withIntermediateDirectories: true)
        let threadID = "0194abcdef01-7000-8000-8000-000000000001"
        let zstRollout = tomorrowDir.appending(path: "rollout-2027-01-16T00-05-00-\(threadID).jsonl.zst")
        try Data([0x28, 0xB5, 0x2F, 0xFD]).write(to: zstRollout)

        // findCodexRollout finds .jsonl.zst
        let found = QuotaSupport.findCodexRollout(threadID: threadID, opened: now, home: dir, calendar: cal)
        #expect(found?.lastPathComponent == zstRollout.lastPathComponent)

        // recentRollouts discovers tomorrow (+1 day) folder and safely handles limit <= 0
        #expect(QuotaReader.recentRollouts(home: dir, now: now, limit: 0, calendar: cal).isEmpty)
        #expect(QuotaReader.recentRollouts(home: dir, now: now, limit: -3, calendar: cal).isEmpty)
        let recent = QuotaReader.recentRollouts(home: dir, now: now, limit: 5, calendar: cal)
        #expect(recent.count == 1)
        #expect(recent[0].lastPathComponent == zstRollout.lastPathComponent)
    }

    @Test("Codex replayed prefix skips parent token_count lines and resumes after boundary")
    func codexReplayedPrefix() {
        let head = Data(#"{"type":"session_meta","payload":{"parent_thread_id":"parent-1","timestamp":"2026-12-17T10:00:00Z"}}"#.utf8)
        let replayed = Data(#"{"timestamp":"2026-12-17T10:00:01Z","payload":{"type":"token_count","rate_limits":{}}}"#.utf8)
        let own = Data(#"{"timestamp":"2026-12-17T10:00:10Z","payload":{"type":"token_count","rate_limits":{}}}"#.utf8)
        let comm = Data(#"{"type":"inter_agent_communication_metadata","timestamp":"2026-12-17T10:00:01Z"}"#.utf8)

        var prefix = QuotaSupport.CodexReplayedPrefix()
        let rHead = prefix.isReplayed(head)
        let rRep1 = prefix.isReplayed(replayed)
        let rOwn = prefix.isReplayed(own)
        let rRep2 = prefix.isReplayed(replayed)
        #expect(!rHead)
        #expect(rRep1)
        #expect(!rOwn)
        #expect(!rRep2) // once over, stays over

        var prefix2 = QuotaSupport.CodexReplayedPrefix()
        let r2Head = prefix2.isReplayed(head)
        let r2Comm = prefix2.isReplayed(comm)
        let r2Rep = prefix2.isReplayed(replayed)
        #expect(!r2Head)
        #expect(!r2Comm)
        #expect(!r2Rep)
    }

    @Test("Claude sentinel resets, blank scopes, CLAUDE_CONFIG_DIR, and RFC3339 lowercase t/z")
    func claudeAndRFC3339EdgeCases() {
        let env = ["CLAUDE_CONFIG_DIR": "~/custom-claude"]
        let stateURL = QuotaReader.defaultClaudeStateFile(environment: env, home: URL(fileURLWithPath: "/tmp/home/"))
        #expect(stateURL.path == "/tmp/home/custom-claude/.claude.json")

        let d: [String: Any] = [
            "fetchedAtMs": 1_800_000_000_000.0,
            "utilization": [
                "limits": [
                    [
                        "kind": "weekly_scoped",
                        "group": "weekly",
                        "percent": 12.0,
                        "scope": ["model": ["display_name": "   "]],
                        "resets_at": "1970-01-01T00:00:00Z",
                    ],
                ]
            ],
        ]
        let windows = QuotaReader.parseClaude(d, source: "~/.claude.json")
        #expect(windows.count == 1)
        #expect(windows[0].label == "7-day (scoped)")
        #expect(windows[0].scopeLabel == nil)
        #expect(windows[0].resetsAt == nil)
        #expect(windows[0].hasInvalidResetTimestamp == true)

        // Lowercase 't' and 'z' per RFC 3339 §5.6
        #expect(QuotaReader.parseRFC3339("2026-12-17t15:00:00z") == QuotaReader.parseRFC3339("2026-12-17T15:00:00Z"))
        // Sub-minute Codex window label avoids "0-minute"
        let subMinute = QuotaReader.parseCodexRateLimits(
            ["primary": ["used_percent": 10.0, "window_minutes": 0.4]],
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
            source: "test"
        )
        #expect(subMinute.first?.label == "1-minute")
    }

    @Test("Antigravity sentinel reset_time sets hasInvalidResetTimestamp, cache enforces size cap and creates parent dirs")
    func antigravityEdgeCases() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let payload = Data("""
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
                    { "id": "b1", "window": "5h", "remaining_fraction": 0.5, "reset_time": "1970-01-01T00:00:00Z" }
                  ]
                }
              ]
            }
          }
        }
        """.utf8)
        let windows = try AntigravityQuota.windows(in: payload, checkedAt: now)
        #expect(windows.count == 1)
        #expect(windows[0].resetsAt == nil)
        #expect(windows[0].hasInvalidResetTimestamp == true)

        // save() creates missing parent directories and round-trips through lastCheck()
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-ag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let nested = dir.appending(path: "nested/sub/ag.json")
        AntigravityQuota.save(windows, to: nested)
        #expect(AntigravityQuota.lastCheck(from: nested) == windows)

        // Oversized cache file (>256 KiB) is rejected by readRegularFile before decoding.
        let oversized = dir.appending(path: "big.json")
        try Data(repeating: 0x20, count: 300 * 1024).write(to: oversized)
        #expect(AntigravityQuota.lastCheck(from: oversized).isEmpty)

        var large = windows
        large[0].label = String(repeating: "x", count: 256 * 1024)
        #expect(throws: (any Error).self) { try AntigravityQuota.saveThrowing(large, to: nested) }
        #expect(AntigravityQuota.lastCheck(from: nested) == windows)
    }

    @Test("QuotaNoticeStore creates missing parent directories and QuotaNotifier cancels stale account resets")
    func notifierStoreAndAccountSwitch() async {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-notice-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let nested = dir.appending(path: "a/b/ledger.json")
        let store = QuotaNoticeStore(file: nested)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let acctA = QuotaWindow(
            agent: .claude, label: "5-hour", usedPercent: 100, resetsAt: now.addingTimeInterval(3600),
            windowSeconds: 5 * 3600, fetchedAt: now.addingTimeInterval(-30),
            plan: nil, source: "~/.claude.json", note: nil, key: "session|account:aaaa"
        )
        let d1 = QuotaNotifier.decide(QuotaSnapshot(windows: [acctA], readAt: now), ledger: QuotaNoticeLedger(), at: now)
        #expect(d1.deliver.map(\.kind) == [.exhausted])
        #expect(d1.schedule.count == 1)
        await store.save(d1.ledger)
        #expect(await store.load() == d1.ledger)

        // Switching to account B must cancel account A's scheduled reset.
        let acctB = QuotaWindow(
            agent: .claude, label: "5-hour", usedPercent: 10, resetsAt: now.addingTimeInterval(7200),
            windowSeconds: 5 * 3600, fetchedAt: now.addingTimeInterval(-10),
            plan: nil, source: "~/.claude.json", note: nil, key: "session|account:bbbb"
        )
        let d2 = QuotaNotifier.decide(QuotaSnapshot(windows: [acctB], readAt: now.addingTimeInterval(60)), ledger: d1.ledger, at: now.addingTimeInterval(60))
        #expect(d2.cancel == [d1.schedule[0].id])
        #expect(d2.ledger.scheduled.isEmpty)
    }

    @Test("Pricing avoids overflow on huge token counts, trims whitespace, and QuotaSupport helpers handle edge cases")
    func pricingAndSupportEdgeCases() async throws {
        // Huge token counts must not trap with Int overflow in longPromptPrice
        let huge = TokenCounts(input: Int.max, output: 0, cacheRead: 1000)
        #expect(Pricing.longPromptPrice(for: "claude-haiku-5-5", usage: huge)?.input == 0.5)
        #expect(Pricing.price(for: "  claude-opus-5-5  ")?.input == 4)

        // Version parser rejects malformed non-numeric components
        #expect(!QuotaSupport.version("1.foo.12", atLeast: "1.1.11"))
        #expect(QuotaSupport.version("1.1.11", atLeast: "1.1.11"))
        #expect(QuotaSupport.version("1.5.32", atLeast: "1.1.11"))
        #expect(!QuotaSupport.version("1.1.10", atLeast: "1.1.11"))

        // Tilde helpers normalize trailing slashes
        #expect(QuotaSupport.expandTilde("~/a", home: "/tmp/u/") == "/tmp/u/a")
        #expect(QuotaSupport.abbreviate("/tmp/u/a", home: "/tmp/u/") == "~/a")
        #expect(QuotaSupport.expandTilde("~/a", home: "/") == "/a")

        // readRegularFile rejects directories and oversized files
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-io-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #expect(QuotaSupport.readRegularFile(dir, maxBytes: 1024) == nil)
        let small = dir.appending(path: "small.txt")
        try Data("hello".utf8).write(to: small)
        #expect(QuotaSupport.readRegularFile(small, maxBytes: 5) == Data("hello".utf8))
        #expect(QuotaSupport.readRegularFile(small, maxBytes: 4) == nil)

        // runCommand propagates Swift Task cancellation cleanly
        let started = Date()
        let task = Task {
            try await QuotaSupport.runCommand("/bin/sleep", ["10"], timeout: 10)
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            #expect(Date().timeIntervalSince(started) < 3.0)
        }

        // AntigravityQuota.fetch rejects non-zero --version even if output contains a version string
        let fakeAgy = dir.appending(path: "fake-agy")
        try "#!/bin/sh\necho 'error: library 9.9.9 missing' >&2\nexit 1\n".write(to: fakeAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)
        do {
            _ = try await AntigravityQuota.fetch(executable: fakeAgy.path)
            Issue.record("Expected unsupportedCLI")
        } catch let err as AntigravityQuota.Failure {
            #expect(err == .unsupportedCLI)
        }
    }

    @Test("readLocal abbreviates Codex sources using custom home and mergeCodexWindows keeps newest file on equal fetchedAt")
    func codexCustomHomeAndTieBreaking() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let c = cal.dateComponents([.year, .month, .day], from: now)
        let sessionDir = dir.appending(path: String(format: ".codex/sessions/%04d/%02d/%02d", c.year!, c.month!, c.day!))
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)

        let olderFile = sessionDir.appending(path: "rollout-older.jsonl")
        let newerFile = sessionDir.appending(path: "rollout-newer.jsonl")
        let lineOld = #"{"timestamp":"2027-01-15T07:55:00Z","payload":{"rate_limits":{"plan_type":"pro","limit_id":"codex","primary":{"used_percent":11,"window_minutes":300,"resets_at":1800010000}}}}"# + "\n"
        let lineNew = #"{"timestamp":"2027-01-15T07:55:00Z","payload":{"rate_limits":{"plan_type":"pro","limit_id":"codex","primary":{"used_percent":77,"window_minutes":300,"resets_at":1800010000}}}}"# + "\n"
        try Data(lineOld.utf8).write(to: olderFile)
        try Data(lineNew.utf8).write(to: newerFile)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: olderFile.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-10)], ofItemAtPath: newerFile.path)

        let snap = QuotaReader.readLocal(
            claudeStateFile: dir.appending(path: ".claude.json"),
            codexHome: dir.appending(path: ".codex"),
            now: now,
            environment: [:],
            home: dir
        )
        #expect(snap.windows.count == 1)
        #expect(snap.windows[0].source.hasPrefix("~/.codex/sessions/"))
        #expect(snap.windows[0].usedPercent == 77)
    }

    @Test("runCommand guards NaN/non-positive timeouts and safely drains pipes without racing close")
    func runCommandTimeoutAndPipeSafety() async throws {
        // NaN timeout falls back to default rather than hanging; normal command finishes quickly.
        let ok = try await QuotaSupport.runCommand("/bin/echo", ["hello"], timeout: .nan)
        #expect(ok.succeeded)
        #expect(ok.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == "hello")

        // Non-positive timeout clamps to 0.05s and cleanly times out a slow child.
        let timedOut = try await QuotaSupport.runCommand("/bin/sleep", ["5"], timeout: 0)
        #expect(timedOut.timedOut)
        #expect(!timedOut.succeeded)

        // Child spawning a detached grandchild holding stdout open past the drain window must not crash or hang.
        let started = Date()
        let lingering = try await QuotaSupport.runCommand("/bin/sh", ["-c", "echo hi; (sleep 3) & exit 0"], timeout: 5)
        #expect(lingering.succeeded)
        #expect(lingering.stdoutString.contains("hi"))
        #expect(Date().timeIntervalSince(started) < 4.5)

        // Cancellation with a lingering grandchild exits promptly without stalling the 2s drain window (QP-5)
        let cancelStart = Date()
        let cancelTask = Task {
            try await QuotaSupport.runCommand("/bin/sh", ["-c", "(sleep 3) & sleep 5"], timeout: 10)
        }
        try await Task.sleep(for: .milliseconds(100))
        cancelTask.cancel()
        do {
            _ = try await cancelTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            #expect(Date().timeIntervalSince(cancelStart) < 1.5)
        }
    }

    @Test("JSONSerialization 0, 0.0, 1, 1.0 are read as numbers while JSON true/false are rejected as numbers")
    func jsonZeroOneAndBoolDistinction() throws {
        let json = Data(#"{"i0":0,"f0":0.0,"i1":1,"f1":1.0,"t":true,"f":false,"s":"0"}"#.utf8)
        let dict = try #require(QuotaSupport.jsonObject(json))
        #expect(dict.qpDouble("i0") == 0.0)
        #expect(dict.qpDouble("f0") == 0.0)
        #expect(dict.qpDouble("i1") == 1.0)
        #expect(dict.qpDouble("f1") == 1.0)
        #expect(dict.qpDouble("t") == nil)
        #expect(dict.qpDouble("f") == nil)
        #expect(dict.qpDouble("s") == nil)

        #expect(dict.qpBool("t") == true)
        #expect(dict.qpBool("f") == false)
        #expect(dict.qpBool("i0") == nil)
        #expect(dict.qpBool("i1") == nil)

        // Also check native Swift dictionaries
        let swiftDict: [String: Any] = ["bT": true, "bF": false, "i0": 0, "i1": 1, "i64": Int64(1), "u64": UInt64(0), "flt": Float(1.0)]
        #expect(swiftDict.qpDouble("bT") == nil)
        #expect(swiftDict.qpDouble("bF") == nil)
        #expect(swiftDict.qpDouble("i0") == 0.0)
        #expect(swiftDict.qpDouble("i1") == 1.0)
        #expect(swiftDict.qpDouble("i64") == 1.0)
        #expect(swiftDict.qpDouble("u64") == 0.0)
        #expect(swiftDict.qpDouble("flt") == 1.0)
        #expect(swiftDict.qpBool("bT") == true)
        #expect(swiftDict.qpBool("i1") == nil)

        // End-to-end Claude & Codex JSON parsing with 0% and 1% used windows
        let claudeJSON = Data(#"{"fetchedAtMs":1800000000000,"utilization":{"limits":[{"kind":"session","group":"session","percent":0,"resets_at":"2027-01-15T12:00:00Z"},{"kind":"weekly_all","group":"weekly","percent":1.0,"resets_at":"2027-01-20T12:00:00Z"}]}}"#.utf8)
        let claudeDict = try #require(QuotaSupport.jsonObject(claudeJSON))
        let claudeWindows = QuotaReader.parseClaude(claudeDict, source: "~/.claude.json")
        #expect(claudeWindows.map(\.usedPercent) == [0.0, 1.0])

        let codexJSON = Data(#"{"plan_type":"pro","limit_id":"codex","primary":{"used_percent":0,"window_minutes":300,"resets_at":1800010000},"secondary":{"used_percent":1,"window_minutes":10080,"resets_at":1800086400}}"#.utf8)
        let codexDict = try #require(QuotaSupport.jsonObject(codexJSON))
        let codexWindows = QuotaReader.parseCodexRateLimits(codexDict, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000), source: "test")
        #expect(codexWindows.map(\.usedPercent) == [0.0, 1.0])
    }

    // MARK: - Helpers for Zstd test frames

    private static func appendLE32(_ v: UInt32, to data: inout Data) {
        data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
    }

    private static func appendBlockHeader(last: Bool, type: Int, size: Int, to data: inout Data) {
        let h = (last ? 1 : 0) | ((type & 3) << 1) | (size << 3)
        data.append(contentsOf: [UInt8(h & 0xFF), UInt8((h >> 8) & 0xFF), UInt8((h >> 16) & 0xFF)])
    }

    private static func makeRawZstdFrame(_ payload: Data, includeFrameContentSize: Bool = false) -> Data {
        var frame: Data
        if includeFrameContentSize {
            // Single_Segment=0, FCS_Field_Size=2 (4-byte FCS), Window=2 MiB
            frame = Data([0x28, 0xB5, 0x2F, 0xFD, 0x80, 0x58])
            appendLE32(UInt32(payload.count), to: &frame)
        } else {
            frame = Data([0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x58]) // 2 MiB window, no FCS, no checksum
        }
        var offset = 0
        repeat {
            let chunk = min(Zstd.maxBlock, payload.count - offset)
            let last = (offset + chunk) >= payload.count
            appendBlockHeader(last: last, type: 0, size: chunk, to: &frame)
            if chunk > 0 {
                frame.append(payload[offset..<(offset + chunk)])
            }
            offset += chunk
        } while offset < payload.count
        return frame
    }

    // MARK: - Phase 2 Regression & Coverage Tests

    @Test("QP-1: Zstd slide() preserves overlapping 2 MiB window history, back-references, and XXH64 checksum")
    func zstdSlidingWindowOverlap() throws {
        // Build a 3.5 MiB patterned payload (28 x 128 KiB raw blocks) plus a final compressed block that
        // back-references 1.5 MiB into the slid 2 MiB window, with XXH64 content checksum enabled.
        let rawBlockCount = 28 // 3,670,016 bytes (> 3.125 MiB windowCapacity -> forces overlapping slide())
        let rawBytes = rawBlockCount * Zstd.maxBlock
        var expected = Data(capacity: rawBytes + 4096)
        var frame = Data([
            0x28, 0xB5, 0x2F, 0xFD, // Zstd magic
            0x04,                   // Single_Segment=0, Content_Checksum=1, FCS=0
            0x58,                   // Window_Descriptor: log = 10 + 11 = 21 -> 2 MiB window
        ])
        for b in 0..<rawBlockCount {
            var blockBytes = [UInt8](repeating: 0, count: Zstd.maxBlock)
            let basePos = b * Zstd.maxBlock
            for i in 0..<Zstd.maxBlock {
                let p = basePos + i
                blockBytes[i] = UInt8((p ^ (p >> 8) ^ (p >> 16) ^ 0x5A) & 0xFF)
            }
            expected.append(contentsOf: blockBytes)
            Self.appendBlockHeader(last: false, type: 0, size: Zstd.maxBlock, to: &frame)
            frame.append(contentsOf: blockBytes)
        }

        // Append a final compressed block with 1 sequence:
        // literalLength = 0 (code 0, 0 extra bits),
        // offset = 1_500_000 -> offsetValue = 1_500_003 = (1 << 20) + 451_427 (code 20, 20 extra bits = 451_427),
        // matchLength = 4096 = 2051 + 2045 (code 47, 11 extra bits = 2045).
        // Using RLE sequence tables (mode=1) for all three fields (log=0 each).
        let backOffset = 1_500_000
        let matchLen = 4096
        let offsetValue = backOffset + 3 // 1_500_003
        let offsetExtra = UInt64(offsetValue - (1 << 20)) // 451_427 (20 bits)
        let matchExtra = UInt64(matchLen - 2051) // 2045 (11 bits)
        // BackwardBits order read in execute(): offsetExtra (20b), matchExtra (11b), litExtra (0b).
        // Since BackwardBits reads from MSB down to LSB, offsetExtra occupies the top 20 bits, matchExtra the low 11 bits,
        // and the sentinel bit (1) sits immediately above the 31 data bits (at bit 31).
        let bitstreamVal: UInt64 = (UInt64(1) << 31) | (offsetExtra << 11) | matchExtra
        var compressedPayload = Data()
        compressedPayload.append(0x00) // Raw literals, 1-byte header, count = 0
        compressedPayload.append(0x01) // Number_of_Sequences = 1
        compressedPayload.append(0x54) // Modes: LL=RLE(1<<6), OF=RLE(1<<4), ML=RLE(1<<2), reserved=0
        compressedPayload.append(0x00) // LL RLE code = 0 (litLen = 0)
        compressedPayload.append(20)   // OF RLE code = 20 (base = 1<<20, 20 extra bits)
        compressedPayload.append(47)   // ML RLE code = 47 (base = 2051, 11 extra bits)
        Self.appendLE32(UInt32(bitstreamVal), to: &compressedPayload)
        Self.appendBlockHeader(last: true, type: 2, size: compressedPayload.count, to: &frame)
        frame.append(compressedPayload)

        let matchStart = expected.count - backOffset
        expected.append(expected[matchStart..<(matchStart + matchLen)])

        var hasher = Zstd.XXH64()
        expected.withUnsafeBytes { hasher.update($0) }
        Self.appendLE32(UInt32(truncatingIfNeeded: hasher.digest()), to: &frame)

        let decoded = try Zstd.decompress(frame)
        #expect(decoded.count == expected.count)
        #expect(decoded == expected)
    }

    @Test("QP-6: Zstd.Stream latches terminal errors on next() and read(into:count:)")
    func zstdStreamLatchesErrors() throws {
        let v1 = Data(base64Encoded: "KLUv/QRYVQQAskogHGC11QEEESvUMe1TFLeU7ySJSWktZaMeEAEw5HKBOedUVTWqajD7Tig2R4YvqoJ95D7aYghxqi3k5Qz23biA/JDieFzuE5jYgu/lAaxc8b1a6OUOvu/5JY1aMt7lPvZiy0DcCV7uVXJGkt7LAVRXddUcCoY4hiAcPd8/ljoyW30ZAQDRCzMKL6PvNg==")!
        var badChecksum = v1
        badChecksum[badChecksum.count - 1] ^= 0xFF

        let s1 = Zstd.Stream(input: Zstd.Input(data: badChecksum))
        #expect(throws: Zstd.Failure.corrupt("a content checksum that does not match")) {
            _ = try s1.next()
        }
        // Must continue throwing on subsequent next() rather than returning nil (false EOF)
        #expect(throws: Zstd.Failure.corrupt("a content checksum that does not match")) {
            _ = try s1.next()
        }

        let s2 = Zstd.Stream(input: Zstd.Input(data: badChecksum))
        var buf = [UInt8](repeating: 0, count: 16)
        #expect(s2.read(into: &buf, count: 16) == -1)
        #expect(s2.read(into: &buf, count: 16) == -1)
    }

    @Test("QP-2 & QP-14: QuotaHistory never renames directories/permission-denied files or deletes v1 in custom store dirs")
    func historySafeSetAsideAndCustomDir() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-qp2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Existing directory passed as store path must NOT be renamed!
        let existingDir = dir.appending(path: "my-folder")
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        let keepFile = existingDir.appending(path: "important.txt")
        try Data("keep".utf8).write(to: keepFile)

        let readOutcome = QuotaHistory.defaultRead(existingDir)
        #expect(readOutcome.data == nil)
        #expect(readOutcome.outcome == .skipped)

        let dirStore = QuotaHistory(file: existingDir)
        let snap = await dirStore.load()
        #expect(snap.sampleCount == 0)
        #expect(QuotaSupport.isDirectory(existingDir))
        #expect(QuotaSupport.exists(keepFile))
        let topEntries = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!topEntries.contains { $0.hasPrefix(QuotaHistory.unreadablePrefix) })

        // Even with a custom reader returning .failed, setAside refuses directories and symlinks
        let forcedFailStore = QuotaHistory(file: existingDir, reader: { _ in (nil, .failed) })
        _ = await forcedFailStore.load()
        #expect(QuotaSupport.isDirectory(existingDir))

        let symlinkURL = dir.appending(path: "link.json")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: keepFile)
        let forcedSymlinkStore = QuotaHistory(file: symlinkURL, reader: { _ in (nil, .failed) })
        _ = await forcedSymlinkStore.load()
        #expect(QuotaSupport.exists(symlinkURL))

        // FIFO: defaultRead returns .skipped (never renames), while custom reader .failed sets FIFO aside (Herdway contract)
        let fifoURL = dir.appending(path: "pipe-history.json")
        #expect(mkfifo(fifoURL.path, 0o600) == 0)
        #expect(QuotaHistory.defaultRead(fifoURL).outcome == .skipped)
        _ = await QuotaHistory(file: fifoURL).load()
        #expect(QuotaSupport.exists(fifoURL))

        let customFIFOStore = QuotaHistory(file: fifoURL, reader: { _ in (nil, .failed) })
        _ = await customFIFOStore.load()
        #expect(!QuotaSupport.exists(fifoURL))
        let afterFIFO = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(afterFIFO.contains { $0.hasPrefix(QuotaHistory.unreadablePrefix) })

        // Permission-denied regular file is skipped, not renamed aside
        let lockedFile = dir.appending(path: "locked.json")
        try Data("{}".utf8).write(to: lockedFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedFile.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lockedFile.path) }
        if geteuid() != 0 {
            #expect(QuotaHistory.defaultRead(lockedFile).outcome == .skipped)
            _ = await QuotaHistory(file: lockedFile).load()
            #expect(QuotaSupport.exists(lockedFile))
        }

        // Custom store directory must NOT delete unrelated quota-history-v1.json (QP-14)
        let v1File = dir.appending(path: "quota-history-v1.json")
        try Data("legacy".utf8).write(to: v1File)
        let customStore = QuotaHistory(file: dir.appending(path: "custom-history.json"))
        _ = await customStore.load()
        #expect(QuotaSupport.exists(v1File))
    }

    @Test("QP-3 & QP-13: Zstd expansion cap, forEachLine maxLineBytes cap, firstLine maxBytes on .zst, and Antigravity nesting guard")
    func resourceBoundsAndFirstLine() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-qp3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Construct a tiny streaming .zst RLE bomb (~100 bytes -> 2.5 MiB decompressed, no FCS)
        var bomb = Data([0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x58])
        for i in 0..<20 {
            Self.appendBlockHeader(last: i == 19, type: 1, size: Zstd.maxBlock, to: &bomb)
            bomb.append(0x41) // 'A'
        }
        #expect(bomb.count < 200)
        let bombURL = dir.appending(path: "bomb.jsonl.zst")
        try bomb.write(to: bombURL)

        #expect(throws: Zstd.Failure.self) {
            _ = try Zstd.decompress(bomb, maxOutputBytes: 512 * 1024)
        }
        #expect(throws: Zstd.Failure.self) {
            _ = try Zstd.suffix(of: bombURL, count: 1024, maxDecompressedBytes: 512 * 1024)
        }
        var seenBombLines = 0
        let ok = QuotaSupport.forEachLine(at: bombURL, maxLineBytes: 4096, maxDecompressedBytes: 512 * 1024) { _ in
            seenBombLines += 1
            return true
        }
        #expect(!ok)
        #expect(seenBombLines == 0)

        // forEachLine skips overlong lines without exceeding maxLineBytes while delivering valid lines
        let mixedURL = dir.appending(path: "mixed.jsonl")
        let hugeLine = String(repeating: "X", count: 200)
        try Data("\(hugeLine)\nshort-1\n\(hugeLine)\nshort-2\n".utf8).write(to: mixedURL)
        var kept: [String] = []
        let finished = QuotaSupport.forEachLine(at: mixedURL, chunkSize: 17, maxLineBytes: 32) { line in
            kept.append(String(decoding: line, as: UTF8.self))
            return true
        }
        #expect(finished)
        #expect(kept == ["short-1", "short-2"])

        // maxLineBytes == Int.max must not overflow when adding remainder.count + span
        var allCount = 0
        #expect(QuotaSupport.forEachLine(at: mixedURL, chunkSize: 17, maxLineBytes: Int.max) { _ in
            allCount += 1
            return true
        })
        #expect(allCount == 4)

        // QP-13: firstLine on .zst strictly respects maxBytes even when newline is past maxBytes
        let firstZst = dir.appending(path: "first.jsonl.zst")
        try Self.makeRawZstdFrame(Data("0123456789abcdefghij\nline2\n".utf8)).write(to: firstZst)
        let head = QuotaSupport.firstLine(of: firstZst, maxBytes: 10)
        #expect(head == Data("0123456789".utf8))
        let fullHead = QuotaSupport.firstLine(of: firstZst, maxBytes: 64)
        #expect(fullHead == Data("0123456789abcdefghij".utf8))

        // firstLine + Codex replay skip on a >2 MiB .jsonl.zst WITH Frame_Content_Size header
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let metaLine = #"{"type":"session_meta","payload":{"forked_from_id":"parent-1","timestamp":"2027-01-15T07:55:00Z"}}"#
        let replayedLine = #"{"timestamp":"2027-01-15T07:55:01Z","payload":{"type":"token_count","rate_limits":{"plan_type":"pro","limit_id":"codex","primary":{"used_percent":99,"window_minutes":300,"resets_at":1800010000}}}}"#
        let ownLine = #"{"timestamp":"2027-01-15T07:55:10Z","payload":{"type":"token_count","rate_limits":{"plan_type":"pro","limit_id":"codex","primary":{"used_percent":42,"window_minutes":300,"resets_at":1800010000}}}}"#
        let fillerLine = #"{"type":"filler","payload":{"pad":""# + String(repeating: "a", count: 4000) + #""}}"# + "\n"
        var largeReplayedOnly = Data((metaLine + "\n").utf8)
        for _ in 0..<550 { largeReplayedOnly.append(Data(fillerLine.utf8)) } // > 2.2 MiB
        largeReplayedOnly.append(Data((replayedLine + "\n").utf8))
        let largeReplayedZst = dir.appending(path: "rollout-large-replayed.jsonl.zst")
        try Self.makeRawZstdFrame(largeReplayedOnly, includeFrameContentSize: true).write(to: largeReplayedZst)
        #expect((Zstd.contentSize(of: largeReplayedZst) ?? 0) > 2 * 1024 * 1024)
        #expect(QuotaSupport.firstLine(of: largeReplayedZst) == Data(metaLine.utf8))
        let replayedRead = QuotaReader.readCodex(
            candidates: [.init(id: "rep", path: largeReplayedZst.path, endedAt: now)],
            now: now
        )
        #expect(replayedRead.windows.isEmpty)

        var largeMixed = largeReplayedOnly
        largeMixed.append(Data((ownLine + "\n").utf8))
        let largeMixedZst = dir.appending(path: "rollout-large-mixed.jsonl.zst")
        try Self.makeRawZstdFrame(largeMixed, includeFrameContentSize: true).write(to: largeMixedZst)
        let mixedRead = QuotaReader.readCodex(
            candidates: [.init(id: "mix", path: largeMixedZst.path, endedAt: now)],
            now: now
        )
        #expect(mixedRead.windows.count == 1)
        #expect(mixedRead.windows[0].usedPercent == 42)

        // AntigravityQuota rejects deeply nested JSON
        let deepJSON = Data((String(repeating: "[", count: 200) + String(repeating: "]", count: 200)).utf8)
        #expect(throws: AntigravityQuota.Failure.unreadable) {
            _ = try AntigravityQuota.windows(in: deepJSON, checkedAt: Date())
        }
    }

    @Test("QP-4: Pricing.cost preserves aggregate vs single-request contract, rejects negative tokens, and RequestTier/Gemini work")
    func pricingParityAndRequestTier() {
        // 6-arg overload prices aggregate multi-request sums at standard rates (Herdway contract);
        // TokenCounts overload prices a single request and applies long-prompt tiers (>100K on haiku-5-5).
        let sixArg = Pricing.cost(model: "claude-haiku-5-5", input: 200_000, output: 0, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0)
        let structArg = Pricing.cost(
            model: "claude-haiku-5-5",
            usage: TokenCounts(input: 200_000),
            fast: false, batch: false, usInference: false
        )
        #expect(sixArg == 0.02)
        #expect(structArg == 0.10)

        // Negative tokens return nil
        #expect(Pricing.cost(model: "claude-opus-5-5", input: -1, output: 0, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0) == nil)
        #expect(Pricing.cost(model: "claude-opus-5-5", usage: TokenCounts(input: 100, output: -5), fast: false, batch: false, usInference: false) == nil)
        #expect(Pricing.longPromptPrice(for: "claude-haiku-5-5", usage: TokenCounts(input: 200_000, cacheRead: -1)) == nil)

        // Gemini & displayName
        #expect(Pricing.price(for: "gemini-3-pro")?.input == 2)
        #expect(Pricing.price(for: "gemini-2.5-flash")?.output == 2.5)
        #expect(Pricing.displayName("claude-haiku-4-5-20251001") == "haiku-4-5")

        // RequestTier parsing, merge, and cost
        var tier = RequestTier(usage: ["speed": "fast", "service_tier": "priority", "inference_geo": ""])
        #expect(tier.isFast && tier.isPriority && !tier.isBatch && !tier.isUSInference)
        tier.note(RequestTier(speed: nil, serviceTier: nil, inferenceGeo: "us"))
        #expect(tier.isFast && tier.isUSInference)
        let fastUSCost = tier.cost(model: "claude-opus-5-5", usage: TokenCounts(input: 1_000_000))
        #expect(abs((fastUSCost ?? 0) - 8.8) < 0.0001)
    }

    @Test("QP-7 & QP-14: QuotaHistory cross-process reload, save errors, thread-writer-locks discovery, and QuotaNoticeStore empty-ledger behavior")
    func storeConcurrencyAndDiscovery() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-qp7-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let historyFile = dir.appending(path: QuotaHistory.fileName)
        let storeA = QuotaHistory(file: historyFile)
        let storeB = QuotaHistory(file: historyFile)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        _ = await storeA.record([QuotaSample(window: "claude|session", at: t0, usedPercent: 20, resetsAt: t0.addingTimeInterval(3600))])
        // Another instance/process appends a second sample to the same file
        _ = await storeB.record([QuotaSample(window: "claude|session", at: t0.addingTimeInterval(120), usedPercent: 40, resetsAt: t0.addingTimeInterval(3600))])
        // storeA must reload from disk rather than serving stale cached state
        let reloaded = await storeA.load()
        #expect(reloaded.samples(for: "claude|session").count == 2)

        // Saving to a path blocked by a regular-file parent reports persistence error
        let blockerFile = dir.appending(path: "not-a-dir")
        try Data("x".utf8).write(to: blockerFile)
        let badHistory = QuotaHistory(file: blockerFile.appending(path: "child.json"))
        _ = await badHistory.record([QuotaSample(window: "claude|session", at: t0, usedPercent: 50, resetsAt: nil)])
        #expect(await badHistory.lastPersistenceError() != nil)

        // QuotaNoticeStore does not create a file on empty ledger / empty snapshot, and throws on unwritable path
        let absentLedger = dir.appending(path: "absent/ledger.json")
        let noticeStore = QuotaNoticeStore(file: absentLedger)
        let emptyDecision = try await noticeStore.apply(QuotaSnapshot(windows: [], readAt: t0), at: t0)
        #expect(emptyDecision.isEmpty)
        #expect(!QuotaSupport.exists(absentLedger))
        #expect(!QuotaSupport.exists(dir.appending(path: "absent")))

        let badNoticeStore = QuotaNoticeStore(file: blockerFile.appending(path: "ledger.json"))
        let lowWin = QuotaWindow(
            agent: .claude, label: "5-hour", usedPercent: 85, resetsAt: t0.addingTimeInterval(3600),
            windowSeconds: 5 * 3600, fetchedAt: t0.addingTimeInterval(-30),
            plan: nil, source: "~/.claude.json", note: nil, key: "session"
        )
        var threwSaveError = false
        do {
            _ = try await badNoticeStore.apply(QuotaSnapshot(windows: [lowWin], readAt: t0), at: t0)
        } catch {
            threwSaveError = true
        }
        #expect(threwSaveError)

        // QP-14: discoverCodexRollouts finds an active locked thread started >8 days ago
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let oldStart = cal.date(byAdding: .day, value: -15, to: t0)!
        let oc = cal.dateComponents([.year, .month, .day], from: oldStart)
        let oldDir = dir.appending(path: String(format: "sessions/%04d/%02d/%02d", oc.year!, oc.month!, oc.day!))
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        let threadID = "0194abcdef01-7000-8000-8000-000000000099"
        let oldRollout = oldDir.appending(path: "rollout-old-\(threadID).jsonl")
        try Data("{}\n".utf8).write(to: oldRollout)
        try FileManager.default.setAttributes([.modificationDate: t0], ofItemAtPath: oldRollout.path)

        let lockDir = dir.appending(path: "thread-writer-locks")
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        let lockFile = lockDir.appending(path: "\(threadID).lock")
        try Data().write(to: lockFile)
        try FileManager.default.setAttributes([.modificationDate: oldStart], ofItemAtPath: lockFile.path)

        let discovered = QuotaHistory.discoverCodexRollouts(home: dir, now: t0, calendar: cal)
        #expect(discovered.contains { $0.path == oldRollout.path })
    }

    @Test("QP-8, QP-9, QP-12, QP-15: Replay symmetry, v-prefixed versions, locked fileOpener, and blank/negative guards")
    func replayVersionsAndEdgeGuards() {
        // QP-8: rate_limits-only lines (without "token_count") end replayed prefix consistently in both paths
        let head = Data(#"{"type":"session_meta","payload":{"forked_from_id":"p1","timestamp":"2026-12-17T10:00:00Z"}}"#.utf8)
        let replayedRL = Data(#"{"timestamp":"2026-12-17T10:00:01Z","payload":{"rate_limits":{"primary":{"used_percent":10}}}}"#.utf8)
        let ownRL = Data(#"{"timestamp":"2026-12-17T10:00:10Z","payload":{"rate_limits":{"primary":{"used_percent":55}}}}"#.utf8)
        let limit = QuotaSupport.codexReplayLimit(firstLine: head)
        #expect(limit != nil)
        var tail = Data()
        tail.append(replayedRL); tail.append(0x0A)
        let expectedOwnStart = tail.count
        tail.append(ownRL); tail.append(0x0A)
        #expect(QuotaSupport.codexReplayedPrefixEnd(in: tail, limit: limit!) == expectedOwnStart)

        var streamPrefix = QuotaSupport.CodexReplayedPrefix()
        let sHead = streamPrefix.isReplayed(head)
        let sRep = streamPrefix.isReplayed(replayedRL)
        let sOwn = streamPrefix.isReplayed(ownRL)
        #expect(!sHead)
        #expect(sRep)
        #expect(!sOwn)

        // QP-9: extractVersion accepts v/V-prefixed semver strings and rejects embedded versions
        #expect(QuotaSupport.extractVersion(from: "v1.5.28") == "1.5.28")
        #expect(QuotaSupport.extractVersion(from: "agy v1.1.11 (build 2)") == "1.1.11")
        #expect(QuotaSupport.extractVersion(from: "V2.0.0-beta.1") == "2.0.0")
        #expect(QuotaSupport.extractVersion(from: "foo1.5.28") == nil)
        #expect(QuotaSupport.extractVersion(from: "av1.5.28") == nil)
        #expect(QuotaSupport.extractVersion(from: "1.5.28a") == nil)

        // QP-12: locked fileOpener get/set works cleanly without interfering with parallel file reads
        let sentinel = "/tmp/quotapier-opener-sentinel-\(UUID().uuidString)"
        let original = QuotaSupport.fileOpener
        defer { QuotaSupport.fileOpener = original }
        QuotaSupport.fileOpener = { url in url.path == sentinel ? nil : original(url) }
        #expect(QuotaSupport.readRegularFile(URL(fileURLWithPath: sentinel), maxBytes: 1024) == nil)

        // QP-15: blank resets_at, blank limit_name, negative wholeSpent, invalid windowStart
        let blankResetClaude = QuotaReader.parseClaude([
            "fetchedAtMs": 1_800_000_000_000.0,
            "utilization": ["limits": [["kind": "session", "group": "session", "percent": 25.0, "resets_at": "   "]]],
        ], source: "~/.claude.json")
        #expect(blankResetClaude.count == 1)
        #expect(blankResetClaude[0].hasInvalidResetTimestamp == nil)
        #expect(QuotaSample(blankResetClaude[0]) != nil)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let blankLimitCodex = QuotaReader.mergeCodex([
            .init(
                rateLimits: [
                    "limit_id": "codex",
                    "limit_name": "   ",
                    "primary": ["used_percent": 30.0, "window_minutes": 300.0, "resets_at": now.timeIntervalSince1970 - 60],
                ],
                at: now.addingTimeInterval(-120),
                source: "a.jsonl"
            )
        ], now: now)
        #expect(blankLimitCodex.expired == ["Codex 5-hour"])

        #expect(QuotaWindow.wholeSpent(-5) == 0)
        #expect(QuotaWindow.wholeSpent(.nan) == 0)
        let badWindow = QuotaWindow(
            agent: .claude, label: "5-hour", usedPercent: -5, resetsAt: now.addingTimeInterval(3600),
            windowSeconds: 0, fetchedAt: now, plan: nil, source: "t", note: nil
        )
        #expect(badWindow.windowStart == nil)
        #expect(badWindow.usedPercentWhole == 0)
    }

    @Test("QP-17: Coverage for CodexCache, QuotaNotifier exhausted/prune/cancel, AntigravityPolicy, and RFC3339 edge cases")
    func additionalCoverageGaps() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quotapier-qp17-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // CodexCache: hit on unchanged file, miss when resetsAt <= now, miss on file update
        let rollout = dir.appending(path: "rollout.jsonl")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let line1 = #"{"timestamp":"2027-01-15T07:55:00Z","payload":{"rate_limits":{"plan_type":"pro","limit_id":"codex","primary":{"used_percent":33,"window_minutes":300,"resets_at":1800003600}}}}"# + "\n"
        try Data(line1.utf8).write(to: rollout)
        let cache = QuotaReader.CodexCache()
        let cand = [QuotaReader.CodexCandidate(id: "r1", path: rollout.path, endedAt: now)]
        let r1 = QuotaReader.readCodex(candidates: cand, now: now, cache: cache)
        #expect(r1.windows.first?.usedPercent == 33)
        // Advance past resetsAt -> cache must invalidate and report expired
        let rExpired = QuotaReader.readCodex(candidates: cand, now: Date(timeIntervalSince1970: 1_800_004_000), cache: cache)
        #expect(rExpired.windows.isEmpty)
        #expect(rExpired.expired.count == 1)

        // QuotaNotifier: exhausted suppresses low, spendControlReached, reset<=now transitions to delivered, superseded cancels
        let reset1 = now.addingTimeInterval(3600)
        let exhaustedWin = QuotaWindow(
            agent: .codex, label: "5-hour", usedPercent: 50, resetsAt: reset1,
            windowSeconds: 5 * 3600, fetchedAt: now.addingTimeInterval(-30),
            plan: "pro", source: "a", note: nil, key: "codex|300|pro", spendControlReached: true
        )
        let d1 = QuotaNotifier.decide(QuotaSnapshot(windows: [exhaustedWin], readAt: now), ledger: QuotaNoticeLedger(), at: now)
        #expect(d1.deliver.map(\.kind) == [.exhausted])
        #expect(d1.deliver[0].title.contains("spend control reached"))
        #expect(d1.schedule.count == 1)
        // Dropping to 85% (.low) in same period must NOT fire a duplicate .low alert
        var lowered = exhaustedWin
        lowered.spendControlReached = false
        lowered.usedPercent = 85
        let d2 = QuotaNotifier.decide(QuotaSnapshot(windows: [lowered], readAt: now.addingTimeInterval(60)), ledger: d1.ledger, at: now.addingTimeInterval(60))
        #expect(d2.isEmpty)
        // Superseding reset time beyond tolerance cancels old scheduled reset
        var shifted = lowered
        shifted.resetsAt = reset1.addingTimeInterval(1800)
        let d3 = QuotaNotifier.decide(QuotaSnapshot(windows: [shifted], readAt: now.addingTimeInterval(120)), ledger: d2.ledger, at: now.addingTimeInterval(120))
        #expect(d3.cancel == [d1.schedule[0].id])
        // Passing reset time transitions scheduled -> delivered
        let afterReset = shifted.resetsAt!.addingTimeInterval(10)
        let d4 = QuotaNotifier.decide(QuotaSnapshot(windows: [], readAt: afterReset), ledger: d3.ledger, at: afterReset)
        #expect(d4.ledger.scheduled.isEmpty)
        #expect(d4.ledger.delivered.keys.contains { $0.hasPrefix("reset|") })

        // AntigravityQuotaPolicy.seed & deferredCooldownDelay, plus empty-bucket response
        var policy = AntigravityQuotaPolicy()
        policy.seed(lastCheckedAt: now)
        let delay = policy.deferredCooldownDelay(
            trigger: .surfaceOpened, enabled: true, firstLaunchDone: true,
            privacyMode: false, hasExecutable: true, isChecking: false,
            now: now.addingTimeInterval(60)
        )
        #expect(delay == AntigravityQuotaPolicy.cooldown - 60 + 1)
        let emptyBuckets = Data(#"{"status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[{"name":"G","buckets":[]}]}}}"#.utf8)
        #expect(try AntigravityQuota.windows(in: emptyBuckets, checkedAt: now).isEmpty)

        // RFC3339 leap-year, +HH/+HHMM, and invalid Feb 29 non-leap year
        #expect(QuotaReader.parseRFC3339("2024-02-29T12:00:00Z") != nil)
        #expect(QuotaReader.parseRFC3339("2025-02-29T12:00:00Z") == nil)
        #expect(QuotaReader.parseRFC3339("2026-12-17T17:00:00+0200") == QuotaReader.parseRFC3339("2026-12-17T15:00:00Z"))
        #expect(QuotaReader.parseRFC3339("2026-12-17T17:00:00+02") == QuotaReader.parseRFC3339("2026-12-17T15:00:00Z"))
    }
}

@Suite("QuotaPierLocalization", .serialized)
struct QuotaPierLocalizationTests {
    @Test("Language parsing and resolution respect explicit flag, env vars, POSIX C, and preferred languages")
    func languageResolution() {
        #expect(QuotaPierLanguage.parse("en") == .en)
        #expect(QuotaPierLanguage.parse("zh_CN.UTF-8") == .zhHans)
        #expect(QuotaPierLanguage.parse("zh-TW") == .zhHant)
        #expect(QuotaPierLanguage.parse("ja_JP.UTF-8") == .ja)
        #expect(QuotaPierLanguage.parse("ko_KR.UTF-8") == .ko)
        #expect(QuotaPierLanguage.parse("es") == .es)
        #expect(QuotaPierLanguage.parse("fr") == .fr)
        #expect(QuotaPierLanguage.parse("de") == .de)
        #expect(QuotaPierLanguage.parse("POSIX") == .en)
        #expect(QuotaPierLanguage.parse("xx-YY") == nil)

        #expect(QuotaPierLanguage.resolve(explicit: "ko", environment: ["QUOTAPIER_LANG": "ja"], preferredLanguages: ["fr"]) == .ko)
        #expect(QuotaPierLanguage.resolve(environment: ["QUOTAPIER_LANG": "zh-Hans", "LANG": "de_DE.UTF-8"], preferredLanguages: ["es"]) == .zhHans)
        #expect(QuotaPierLanguage.resolve(environment: ["LC_ALL": "C"], preferredLanguages: ["ja-JP"]) == .en)
    }

    @Test("Catalog covers all keys across 8 languages and localizes readings, notices, and Antigravity failures")
    func catalogAndLocalizedReadings() {
        let englishKeys = Set(QuotaPierL10nCatalog.tables[.en]?.keys.map { $0 } ?? [])
        #expect(!englishKeys.isEmpty)
        for lang in QuotaPierLanguage.allCases {
            let table = QuotaPierL10nCatalog.tables[lang] ?? [:]
            #expect(Set(table.keys) == englishKeys, "Language \(lang.rawValue) key mismatch")
            for (k, v) in table {
                #expect(!v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty translation for \(lang.rawValue): \(k)")
            }
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let report = QuotaDemo.makeReport(now: now)
        let first = report.snapshot.readings(at: now)[0]
        QuotaPierLocalization.withLanguage(.zhHans) {
            #expect(first.displayWindowName == "5 小时")
            #expect(first.cacheLabel.contains("缓存"))
            #expect(first.resetLabel.contains("重置"))
            #expect(AntigravityQuota.Failure.timedOut.message.contains("超时"))
            let notice = QuotaNotifier.notice(.low, first)
            #expect(notice.title.contains("偏低"))
        }
        QuotaPierLocalization.withLanguage(.ja) {
            #expect(first.displayWindowName == "5時間")
            #expect(first.resetLabel.contains("リセット"))
            #expect(AntigravityQuota.Failure.timedOut.message.contains("タイムアウト"))
        }
        QuotaPierLocalization.withLanguage(.ko) {
            #expect(first.displayWindowName == "5시간")
            #expect(first.resetLabel.contains("초기화"))
            #expect(AntigravityQuota.Failure.timedOut.message.contains("초과"))
        }
    }

    @Test("CJK display width and padding align columns accurately")
    func displayWidth() {
        #expect(QuotaPierLocalization.displayWidth("智能体") == 6)
        #expect(QuotaPierLocalization.displayWidth(QuotaPierLocalization.pad("智能体", 10)) == 10)
    }
}
