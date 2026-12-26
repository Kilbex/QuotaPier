import Foundation

/// Reads rate-limit windows cached locally by Claude Code (`~/.claude.json`) and Codex (`~/.codex/sessions/**/*.jsonl[.zst]`).
public enum QuotaReader {
    private static let isoLock = NSLock()
    nonisolated(unsafe) private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let isoNoFrac = ISO8601DateFormatter()

    /// One-call standalone local reader for Claude Code and Codex (zero network, zero API keys).
    public static func readLocal(
        claudeStateFile: URL? = nil,
        codexHome: URL? = nil,
        extraCodexCandidates: [CodexCandidate] = [],
        codexCache: CodexCache? = nil,
        now: Date = Date(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> QuotaSnapshot {
        var snap = QuotaSnapshot()
        let claudeFile = claudeStateFile ?? defaultClaudeStateFile(environment: environment, home: home)
        if let data = QuotaSupport.readRegularFile(claudeFile, maxBytes: 32 << 20),
           let state = QuotaSupport.jsonObject(data) {
            snap.windows += parseClaude(claudeSnapshot(in: state), source: QuotaSupport.abbreviate(claudeFile.path, home: home.path))
        }
        let codexDir = codexHome ?? QuotaAgent.codex.defaultHomeDirectory(environment: environment, home: home)
        let recent = recentRollouts(home: codexDir, now: now)
        let codex = readCodexInternal(candidates: extraCodexCandidates, recentRollouts: recent, now: now, cache: codexCache, homePath: home.path)
        snap.windows += codex.windows
        snap.expiredWindows = codex.expired
        snap.readAt = now
        return snap
    }

    public static func defaultClaudeStateFile(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let dir = environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: QuotaSupport.expandTilde(dir, home: home.path)).appending(path: ".claude.json")
        }
        return home.appending(path: ".claude.json")
    }

    private static func percentage(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }

    // MARK: - Claude

    /// Returns `cachedUsageUtilization` from `~/.claude.json` unless it belongs to a different signed-in account.
    public static func claudeSnapshot(in state: [String: Any]) -> [String: Any] {
        guard let snapshot = state["cachedUsageUtilization"] as? [String: Any] else { return [:] }
        if let fetchedFor = snapshot.qpString("accountUuid"),
           let signedIn = state.qpDict("oauthAccount")?.qpString("accountUuid"),
           fetchedFor != signedIn { return [:] }
        return snapshot
    }

    public static func parseClaude(_ d: [String: Any], source: String) -> [QuotaWindow] {
        guard let u = d["utilization"] as? [String: Any] else { return [] }
        let fetched = d.qpDouble("fetchedAtMs").flatMap { QuotaSupport.recordedDate(seconds: $0 / 1000) }
        let accountSuffix: String = {
            guard let uuid = d.qpString("accountUuid"), !uuid.isEmpty else { return "" }
            return "|account:" + String(QuotaSupport.sha256Hex(Data(uuid.utf8)).prefix(16))
        }()
        var legacyFetched = fetched
        if let rawLimits = u["limits"], !(rawLimits is NSNull) {
            if let limits = rawLimits as? [Any] {
                if !limits.isEmpty {
                    var seen = Set<String>()
                    let parsed = limits.compactMap { ($0 as? [String: Any]).flatMap { limitWindow($0, fetched: fetched, source: source, accountSuffix: accountSuffix) } }
                        .filter { seen.insert($0.id).inserted }
                    if !parsed.isEmpty { return parsed }
                    legacyFetched = nil
                }
            } else {
                legacyFetched = nil
            }
        }
        var out: [QuotaWindow] = []
        let known: [(String, String, TimeInterval)] = [("five_hour", "5-hour", 5 * 3600), ("seven_day", "7-day", 7 * 86400)]
        for (key, label, seconds) in known {
            guard let w = u[key] as? [String: Any], let pct = percentage(w.qpDouble("utilization")) else { continue }
            let reset = date(w.qpString("resets_at")).flatMap { QuotaSupport.recordedDate(seconds: $0.timeIntervalSince1970) }
            out.append(QuotaWindow(
                agent: .claude, label: label, usedPercent: pct, resetsAt: reset, windowSeconds: seconds,
                fetchedAt: legacyFetched, plan: nil, source: source, note: w["locked_reason"] as? String,
                key: key + accountSuffix, hasInvalidResetTimestamp: invalidReset(in: w, parsed: reset)
            ))
        }
        for (key, label) in [("seven_day_opus", "7-day Opus"), ("seven_day_sonnet", "7-day Sonnet")] {
            if let w = u[key] as? [String: Any], let pct = percentage(w.qpDouble("utilization")), pct > 0 {
                let reset = date(w.qpString("resets_at")).flatMap { QuotaSupport.recordedDate(seconds: $0.timeIntervalSince1970) }
                out.append(QuotaWindow(
                    agent: .claude, label: label, usedPercent: pct, resetsAt: reset, windowSeconds: 7 * 86400,
                    fetchedAt: legacyFetched, plan: nil, source: source, note: nil, key: key + accountSuffix,
                    scopeLabel: label.hasSuffix("Opus") ? "Opus" : "Sonnet",
                    hasInvalidResetTimestamp: invalidReset(in: w, parsed: reset)
                ))
            }
        }
        return out
    }

    private static func limitWindow(_ e: [String: Any], fetched: Date?, source: String, accountSuffix: String) -> QuotaWindow? {
        guard let pct = percentage(e.qpDouble("percent")) else { return nil }
        let kind = e.qpString("kind") ?? "limit"
        let group = e.qpString("group") ?? kind
        let seconds: TimeInterval? = group == "session" ? 5 * 3600 : group == "weekly" ? 7 * 86400 : nil
        let scope = e["scope"] as? [String: Any]
        let rawScopeName = scope?.qpDict("model")?.qpString("display_name") ?? scope?.qpDict("surface")?.qpString("display_name")
        let scopeName = rawScopeName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let label: String = {
            switch kind {
            case "session": return "5-hour"
            case "weekly_all": return "7-day"
            case "weekly_scoped": return scopeName.map { "7-day · \($0)" } ?? "7-day (scoped)"
            default: return kind.replacingOccurrences(of: "_", with: " ").capitalized
            }
        }()
        let reset = date(e.qpString("resets_at")).flatMap { QuotaSupport.recordedDate(seconds: $0.timeIntervalSince1970) }
        return QuotaWindow(
            agent: .claude, label: label, usedPercent: pct, resetsAt: reset,
            windowSeconds: seconds, fetchedAt: fetched, plan: nil, source: source, note: nil,
            key: kind + (scopeName.map { ":\($0)" } ?? "") + accountSuffix,
            isActive: e.qpBool("is_active") ?? false,
            vendorSeverity: e.qpString("severity"), scopeLabel: scopeName,
            hasInvalidResetTimestamp: invalidReset(in: e, parsed: reset)
        )
    }

    // MARK: - Codex

    public struct CodexCandidate: Equatable, Sendable {
        public var id: String
        public var path: String
        public var endedAt: Date?

        public init(id: String, path: String, endedAt: Date?) {
            self.id = id
            self.path = path
            self.endedAt = endedAt
        }
    }

    public final class CodexCache: @unchecked Sendable {
        private struct Fingerprint: Equatable {
            var candidate: CodexCandidate
            var resolvedPath: String
            var modified: Date
            var created: Date?
            var bytes: Int
        }
        private let lock = NSLock()
        private var fingerprints: [Fingerprint]?
        private var result: (windows: [QuotaWindow], expired: [String])?
        private var readAt = Date.distantPast

        public init() {}

        private func fingerprint(_ candidates: [CodexCandidate]) -> [Fingerprint]? {
            var out: [Fingerprint] = []
            for candidate in candidates {
                let resolved = QuotaSupport.resolvedTranscriptPath(candidate.path) ?? candidate.path
                var url = URL(fileURLWithPath: resolved)
                url.removeAllCachedResourceValues()
                guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey, .fileSizeKey]),
                      let modified = values.contentModificationDate, let bytes = values.fileSize else { return nil }
                out.append(Fingerprint(candidate: candidate, resolvedPath: resolved, modified: modified, created: values.creationDate, bytes: bytes))
            }
            return out
        }

        public func read(
            candidates: [CodexCandidate],
            now: Date,
            isComplete: () -> Bool = { true },
            work: () -> (windows: [QuotaWindow], expired: [String])
        ) -> (windows: [QuotaWindow], expired: [String]) {
            lock.lock()
            defer { lock.unlock() }
            let before = fingerprint(candidates)
            if let before, before == fingerprints, let result, now >= readAt,
               result.windows.allSatisfy({ $0.resetsAt.map { $0 > now } ?? true }) { return result }
            let fresh = autoreleasepool(invoking: work)
            if isComplete(), let before, before == fingerprint(candidates) {
                fingerprints = before
                result = fresh
                readAt = now
            } else {
                fingerprints = nil
                result = nil
            }
            return fresh
        }
    }

    public static var gregorianCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    /// Discovers recent Codex rollouts from today/yesterday Gregorian session folders and active thread writer locks.
    public static func recentRollouts(
        home: URL = QuotaAgent.codex.defaultHomeDirectory(),
        now: Date = Date(),
        limit: Int = 6,
        calendar: Calendar = QuotaReader.gregorianCalendar
    ) -> [URL] {
        guard limit > 0 else { return [] }
        var files: [(URL, Date)] = []
        for daysAgo in (-1)...1 {
            guard let day = calendar.date(byAdding: .day, value: -daysAgo, to: now) else { continue }
            let c = calendar.dateComponents([.year, .month, .day], from: day)
            guard let y = c.year, let m = c.month, let d = c.day else { continue }
            let folder = home.appending(path: String(format: "sessions/%04d/%02d/%02d", y, m, d))
            guard QuotaSupport.isDirectory(folder) else { continue }
            for file in QuotaSupport.children(of: folder) where file.lastPathComponent.hasSuffix(".jsonl") || file.lastPathComponent.hasSuffix(".jsonl.zst") {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                files.append((file, modified))
            }
        }
        var listed = Set(files.map(\.0.path))
        for lock in QuotaSupport.children(of: home.appending(path: "thread-writer-locks")) where lock.pathExtension == "lock" {
            guard let opened = QuotaSupport.modificationDate(lock),
                  let found = QuotaSupport.findCodexRollout(threadID: lock.deletingPathExtension().lastPathComponent, opened: opened, home: home, calendar: calendar),
                  listed.insert(found.path).inserted else { continue }
            files.append((found, QuotaSupport.modificationDate(found) ?? .distantPast))
        }
        return files.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.path < $1.0.path }.prefix(limit).map(\.0)
    }

    public static func readCodex(
        candidates initial: [CodexCandidate],
        recentRollouts: [URL] = [],
        now: Date = Date(),
        cache: CodexCache? = nil
    ) -> (windows: [QuotaWindow], expired: [String]) {
        readCodexInternal(
            candidates: initial,
            recentRollouts: recentRollouts,
            now: now,
            cache: cache,
            homePath: FileManager.default.homeDirectoryForCurrentUser.path
        )
    }

    private static func readCodexInternal(
        candidates initial: [CodexCandidate],
        recentRollouts: [URL],
        now: Date,
        cache: CodexCache?,
        homePath: String
    ) -> (windows: [QuotaWindow], expired: [String]) {
        var candidates = initial
        var known = Set(candidates.map {
            URL(fileURLWithPath: QuotaSupport.resolvedTranscriptPath($0.path) ?? $0.path).standardizedFileURL.path
        })
        for url in recentRollouts {
            let resolved = URL(fileURLWithPath: QuotaSupport.resolvedTranscriptPath(url.path) ?? url.path).standardizedFileURL.path
            guard known.insert(resolved).inserted else { continue }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            candidates.append(CodexCandidate(id: url.lastPathComponent, path: url.path, endedAt: modified))
        }
        var complete = true
        if let cache {
            return cache.read(candidates: candidates, now: now, isComplete: { complete }) {
                readCodexFiles(candidates: candidates, now: now, homePath: homePath, complete: &complete)
            }
        }
        return readCodexFiles(candidates: candidates, now: now, homePath: homePath, complete: &complete)
    }

    private static func readCodexFiles(
        candidates: [CodexCandidate],
        now: Date,
        homePath: String,
        complete: inout Bool
    ) -> (windows: [QuotaWindow], expired: [String]) {
        func newestPerWindow(in tail: Data, session s: CodexCandidate, replayedUntil: Date?) -> [String: QuotaWindow] {
            var found: [String: QuotaWindow] = [:]
            let source = QuotaSupport.abbreviate(s.path, home: homePath)
            let ownFrom = replayedUntil.map { QuotaSupport.codexReplayedPrefixEnd(in: tail, limit: $0) } ?? tail.startIndex
            QuotaSupport.forEachLine(in: tail, reversed: true) { line in
                guard line.startIndex >= ownFrom else { return false }
                guard QuotaSupport.containsBytes(line, "\"rate_limits\""),
                      let o = QuotaSupport.jsonObject(line),
                      let p = o["payload"] as? [String: Any],
                      let rl = p["rate_limits"] as? [String: Any] else { return true }
                let at = date(o.qpString("timestamp"))
                for window in parseCodexRateLimits(rl, fetchedAt: at, source: source) {
                    // Scanning backwards, the later line wins ties and undated readings.
                    // Only override it when the timestamps prove this event is newer.
                    if let existing = found[window.id] {
                        guard let previous = existing.fetchedAt, let at, at > previous else { continue }
                    }
                    found[window.id] = window
                }
                return true
            }
            return found
        }
        let initialTailBytes = 512 * 1024
        var perFile: [(CodexCandidate, URL, Date?, [String: QuotaWindow], Bool)] = []
        for s in candidates {
            let url = URL(fileURLWithPath: QuotaSupport.resolvedTranscriptPath(s.path) ?? s.path)
            guard QuotaSupport.exists(url) else {
                complete = false
                continue
            }
            let tail: Data
            let hasMore: Bool
            if Zstd.isCompressed(url) {
                guard let (raw, total) = try? Zstd.suffix(of: url, count: initialTailBytes) else {
                    complete = false
                    continue
                }
                if total > raw.count, let nl = raw.firstIndex(of: 0x0A) {
                    tail = Data(raw[raw.index(after: nl)...])
                } else {
                    tail = raw
                }
                hasMore = total > initialTailBytes
            } else {
                guard let raw = QuotaSupport.tail(of: url, bytes: initialTailBytes) else {
                    complete = false
                    continue
                }
                tail = raw
                hasMore = QuotaSupport.fileSize(url) > Int64(initialTailBytes)
            }
            let replayedUntil = QuotaSupport.codexReplayLimit(firstLine: QuotaSupport.firstLine(of: url))
            perFile.append((s, url, replayedUntil, newestPerWindow(in: tail, session: s, replayedUntil: replayedUntil), hasMore))
        }
        let windowIDs = Set(perFile.flatMap { $0.3.keys })
        let searchForUnknownWindows = windowIDs.count <= 1
        var windows: [QuotaWindow] = []
        for (s, url, replayedUntil, found, hasMore) in perFile.sorted(by: {
            ($0.0.endedAt ?? .distantPast, $0.0.path) > ($1.0.endedAt ?? .distantPast, $1.0.path)
        }) {
            var found = found
            if hasMore, searchForUnknownWindows || !windowIDs.isSubset(of: found.keys) {
                if let deeper = QuotaSupport.tail(of: url, bytes: 8 * 1024 * 1024) {
                    found = newestPerWindow(in: deeper, session: s, replayedUntil: replayedUntil)
                } else {
                    complete = false
                }
            }
            windows += found.values
        }
        return mergeCodexWindows(windows, now: now)
    }

    public struct CodexBlock {
        public var rateLimits: [String: Any]
        public var at: Date
        public var source: String

        public init(rateLimits: [String: Any], at: Date, source: String) {
            self.rateLimits = rateLimits
            self.at = at
            self.source = source
        }
    }

    public static func mergeCodex(_ blocks: [CodexBlock], now: Date = Date()) -> (windows: [QuotaWindow], expired: [String]) {
        mergeCodexWindows(blocks.flatMap { parseCodexRateLimits($0.rateLimits, fetchedAt: $0.at, source: $0.source) }, now: now)
    }

    public static func mergeCodexWindows(_ windows: [QuotaWindow], now: Date = Date()) -> (windows: [QuotaWindow], expired: [String]) {
        var newest: [String: QuotaWindow] = [:]
        var undated: [String: QuotaWindow] = [:]
        for w in windows {
            guard w.fetchedAt != nil else {
                if undated[w.id] == nil { undated[w.id] = w }
                continue
            }
            if let existing = newest[w.id], (existing.fetchedAt ?? .distantPast) >= (w.fetchedAt ?? .distantPast) { continue }
            newest[w.id] = w
        }
        for (id, fallback) in undated {
            if newest[id] == nil || ((newest[id]?.resetsAt ?? .distantFuture) <= now && (fallback.resetsAt ?? .distantPast) > now) {
                newest[id] = fallback
            }
        }
        var expired: [String] = []
        var live: [QuotaWindow] = []
        for w in newest.values.sorted(by: { ($0.windowSeconds ?? 0, $0.label, $0.key) < ($1.windowSeconds ?? 0, $1.label, $1.key) }) {
            if let r = w.resetsAt, r <= now {
                let suffix = w.limitName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { " · \($0)" } ?? ""
                expired.append("Codex \(w.label)\(suffix)")
            } else {
                live.append(w)
            }
        }
        return (live, expired)
    }

    public static func parseCodexRateLimits(_ rl: [String: Any], fetchedAt: Date?, source: String) -> [QuotaWindow] {
        var out: [QuotaWindow] = []
        let plan = rl.qpString("plan_type")?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let limitId = rl.qpString("limit_id")?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "codex"
        let limitName = rl.qpString("limit_name")?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let credits = rl.qpDict("credits")
        for key in ["primary", "secondary"] {
            guard let w = rl[key] as? [String: Any], let pct = percentage(w.qpDouble("used_percent")) else { continue }
            let minutes = w.qpDouble("window_minutes").flatMap { value in
                value > 0 && value.isFinite && value < 10 * 525_600 ? value : nil
            }
            let label: String = {
                guard let m = minutes else { return key == "primary" ? "Primary" : "Secondary" }
                func near(_ length: Double) -> Bool { abs(m - length) <= length * 0.05 }
                if near(10_080) { return "Weekly" }
                if near(43_200) { return "Monthly" }
                if near(525_600) { return "Annual" }
                if m >= 1_440, m.truncatingRemainder(dividingBy: 1_440) == 0 { return "\(Int(m / 1_440))-day" }
                if m >= 60, m.truncatingRemainder(dividingBy: 60) == 0 { return "\(Int(m / 60))-hour" }
                return "\(max(1, Int(m.rounded())))-minute"
            }()
            let resetSeconds = w.qpDouble("resets_at")
            let resets = resetSeconds.flatMap(QuotaSupport.recordedDate(seconds:))
            out.append(QuotaWindow(
                agent: .codex, label: label, usedPercent: pct, resetsAt: resets,
                windowSeconds: minutes.map { $0 * 60 }, fetchedAt: fetchedAt, plan: plan, source: source,
                note: rl.qpString("rate_limit_reached_type")?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                key: "\(limitId)|\(minutes.map { String(QuotaSupport.clampedInt($0)) } ?? key)" + (plan.map { "|\($0)" } ?? ""),
                limitName: limitName,
                creditsBalance: credits?.qpString("balance")?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                creditsUnlimited: credits?.qpBool("unlimited"),
                spendControlReached: rl.qpBool("spend_control_reached"),
                hasInvalidResetTimestamp: invalidReset(in: w, parsed: resets)
            ))
        }
        return out
    }

    private static func invalidReset(in fields: [String: Any], parsed: Date?) -> Bool? {
        guard parsed == nil, let raw = fields["resets_at"], !(raw is NSNull) else { return nil }
        if let s = raw as? String, s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        return true
    }

    // MARK: - Zero-allocation RFC3339 / ISO8601 parser

    public static func parseISO8601(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        if let parsed = parseRFC3339(s) { return parsed }
        return isoLock.withLock { iso.date(from: s) ?? isoNoFrac.date(from: s) }
    }

    private static func date(_ s: String?) -> Date? { parseISO8601(s) }

    public static func parseRFC3339(_ s: String) -> Date? {
        let utf8 = Array(s.utf8)
        let n = utf8.count
        guard n >= 20 else { return nil }
        @inline(__always) func digit(_ i: Int) -> Int? {
            let b = utf8[i]
            guard b >= 48 && b <= 57 else { return nil }
            return Int(b - 48)
        }
        @inline(__always) func two(_ i: Int) -> Int? {
            guard let a = digit(i), let b = digit(i + 1) else { return nil }
            return a * 10 + b
        }
        guard utf8[4] == 45, utf8[7] == 45,
              utf8[10] == 84 || utf8[10] == 116,
              utf8[13] == 58, utf8[16] == 58,
              let y0 = two(0), let y1 = two(2),
              let month = two(5), (1...12).contains(month),
              let day = two(8),
              let hour = two(11), (0...23).contains(hour),
              let minute = two(14), (0...59).contains(minute),
              let second = two(17), (0...59).contains(second) else { return nil }
        let year = y0 * 100 + y1
        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
        case 4, 6, 9, 11: maxDay = 30
        case 2: maxDay = isLeap ? 29 : 28
        default: return nil
        }
        guard day >= 1 && day <= maxDay else { return nil }

        var idx = 19
        var millis = 0
        if idx < n && utf8[idx] == 46 {
            idx += 1
            var digits = 0
            while idx < n, let d = digit(idx) {
                if digits == 0 { millis += d * 100 }
                else if digits == 1 { millis += d * 10 }
                else if digits == 2 { millis += d }
                digits += 1
                idx += 1
            }
            guard digits > 0 else { return nil }
        }

        let tzOffsetSeconds: Int
        guard idx < n else { return nil }
        let tz = utf8[idx]
        if tz == 90 || tz == 122 {
            guard idx + 1 == n else { return nil }
            tzOffsetSeconds = 0
        } else if tz == 43 || tz == 45 {
            let sign = tz == 43 ? 1 : -1
            idx += 1
            guard idx + 2 <= n, let tzH = two(idx), (0...23).contains(tzH) else { return nil }
            idx += 2
            let tzM: Int
            if idx == n {
                tzM = 0
            } else if utf8[idx] == 58 {
                guard idx + 3 == n, let m = two(idx + 1), (0...59).contains(m) else { return nil }
                tzM = m
            } else {
                guard idx + 2 == n, let m = two(idx), (0...59).contains(m) else { return nil }
                tzM = m
            }
            tzOffsetSeconds = sign * (tzH * 3600 + tzM * 60)
        } else {
            return nil
        }

        let y = Int64(year) - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = Int64(month)
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        let wholeSeconds = days * 86_400 + Int64(hour * 3600 + minute * 60 + second - tzOffsetSeconds)
        return Date(timeIntervalSince1970: Double(wholeSeconds) + Double(millis) / 1000.0)
    }

    public static func timestamp(_ s: String?) -> Date? { date(s) }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
