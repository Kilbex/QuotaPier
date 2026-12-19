import Foundation

/// One notification about one rate-limit window (low, exhausted, or scheduled reset).
public struct QuotaNotice: Equatable, Sendable, Identifiable, Codable {
    public enum Kind: String, Codable, Sendable {
        case low
        case exhausted
        case reset
    }
    public let id: String
    public let kind: Kind
    public let windowID: String
    public let title: String
    public let body: String
    public let deliverAt: Date?

    public init(id: String, kind: Kind, windowID: String, title: String, body: String, deliverAt: Date?) {
        self.id = id
        self.kind = kind
        self.windowID = windowID
        self.title = title
        self.body = body
        self.deliverAt = deliverAt
    }
}

/// Persisted notification ledger preventing duplicate alerts across rescans and relaunches.
public struct QuotaNoticeLedger: Codable, Equatable, Sendable {
    public var delivered: [String: Date] = [:]
    public var scheduled: [String: Date] = [:]

    public init(delivered: [String: Date] = [:], scheduled: [String: Date] = [:]) {
        self.delivered = delivered
        self.scheduled = scheduled
    }

    public mutating func prune(before cutoff: Date) {
        delivered = delivered.filter { $0.value >= cutoff }
        scheduled = scheduled.filter { $0.value >= cutoff }
    }
}

/// Pure decision engine turning a `QuotaSnapshot` and prior `QuotaNoticeLedger` into once-per-period alerts.
public enum QuotaNotifier {
    public static let freshness: TimeInterval = QuotaReading.freshnessInterval
    public static let memory: TimeInterval = 7 * 86_400
    public static let resetTolerance: TimeInterval = 300

    public struct Decision: Equatable, Sendable, Codable {
        public var deliver: [QuotaNotice] = []
        public var schedule: [QuotaNotice] = []
        public var cancel: [String] = []
        public var ledger: QuotaNoticeLedger
        public var isEmpty: Bool { deliver.isEmpty && schedule.isEmpty && cancel.isEmpty }

        public init(deliver: [QuotaNotice] = [], schedule: [QuotaNotice] = [], cancel: [String] = [], ledger: QuotaNoticeLedger) {
            self.deliver = deliver
            self.schedule = schedule
            self.cancel = cancel
            self.ledger = ledger
        }
    }

    public static func period(_ w: QuotaWindow) -> String {
        "\(w.id)|\(w.resetsAt.map { String(QuotaSupport.clampedInt($0.timeIntervalSince1970)) } ?? "none")"
    }

    public static func noticeID(_ kind: QuotaNotice.Kind, _ w: QuotaWindow) -> String {
        "\(kind.rawValue)|\(period(w))"
    }

    public static func names(_ id: String, kind: QuotaNotice.Kind, _ w: QuotaWindow) -> Bool {
        let parts = id.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 3, parts[0] == kind.rawValue,
              parts[1..<(parts.count - 1)].joined(separator: "|") == w.id else { return false }
        let tail = String(parts[parts.count - 1])
        guard let seconds = Double(tail) else { return tail == "none" && w.resetsAt == nil }
        guard let reset = w.resetsAt else { return false }
        return abs(reset.timeIntervalSince1970 - seconds) <= resetTolerance
    }

    public static func recordedID(_ kind: QuotaNotice.Kind, _ w: QuotaWindow, in entries: [String: Date]) -> String? {
        let exact = noticeID(kind, w)
        if entries[exact] != nil { return exact }
        return entries.keys.filter { names($0, kind: kind, w) }.sorted().first
    }

    public static func level(_ reading: QuotaReading) -> QuotaNotice.Kind? {
        guard reading.remaining != nil else { return nil }
        let w = reading.window
        if w.spendControlReached == true || w.usedPercent >= 100 || w.severity >= .high { return .exhausted }
        if w.severity == .medium { return .low }
        return nil
    }

    public static func isFresh(_ reading: QuotaReading) -> Bool { reading.isFresh }

    public static func decide(
        _ snapshot: QuotaSnapshot,
        ledger previous: QuotaNoticeLedger,
        at now: Date,
        productName: String = QuotaPierBuildInfo.name
    ) -> Decision {
        var ledger = previous
        ledger.prune(before: now.addingTimeInterval(-memory))
        var d = Decision(ledger: ledger)
        for reading in snapshot.readings(at: now) {
            let w = reading.window
            guard !reading.hasReset else { continue }
            let lvl = level(reading)
            if let lvl, isFresh(reading) {
                if recordedID(lvl, w, in: d.ledger.delivered) == nil {
                    d.deliver.append(notice(lvl, reading))
                    d.ledger.delivered[noticeID(lvl, w)] = w.resetsAt ?? now
                    if lvl == .exhausted, recordedID(.low, w, in: d.ledger.delivered) == nil {
                        d.ledger.delivered[noticeID(.low, w)] = w.resetsAt ?? now
                    }
                }
            }
            let ranLow = recordedID(.low, w, in: d.ledger.delivered) != nil
                || recordedID(.exhausted, w, in: d.ledger.delivered) != nil
            if ranLow, let reset = w.resetsAt, reset > now,
               recordedID(.reset, w, in: d.ledger.scheduled) == nil,
               recordedID(.reset, w, in: d.ledger.delivered) == nil {
                d.schedule.append(resetNotice(reading, at: reset, productName: productName))
                d.ledger.scheduled[noticeID(.reset, w)] = reset
            }
        }
        var published: [String: QuotaWindow] = [:]
        for w in snapshot.windows { published[w.id] = w }
        let claudeAccounts = Set(snapshot.windows.filter { $0.agent == .claude }.compactMap { accountScope(of: $0.id) })
        for (id, reset) in d.ledger.scheduled {
            if reset <= now { d.ledger.scheduled[id] = nil; d.ledger.delivered[id] = reset; continue }
            let windowID = windowID(of: id)
            let changedAccount = windowID.hasPrefix("claude|") && claudeAccounts.count == 1
                && !claudeAccounts.contains(accountScope(of: windowID) ?? "")
            let superseded = published[windowID].map { window in
                window.hasInvalidResetTimestamp != true && !names(id, kind: .reset, window)
            } ?? false
            guard changedAccount || superseded else { continue }
            d.cancel.append(id)
            d.ledger.scheduled[id] = nil
        }
        d.cancel.sort()
        return d
    }

    private static func accountScope(of windowID: String) -> String? {
        guard windowID.hasPrefix("claude|"), let suffix = windowID.split(separator: "|").last,
              suffix.hasPrefix("account:") else { return nil }
        return String(suffix)
    }

    public static func windowID(of noticeID: String) -> String {
        let parts = noticeID.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return noticeID }
        return parts[1..<(parts.count - 1)].joined(separator: "|")
    }

    public static func windowName(_ reading: QuotaReading) -> String {
        QuotaPierLocalization.format("%@ %@ window", reading.window.agent.shortName, reading.displayWindowName)
    }

    private static func formatClock(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = QuotaPierLocalization.current.locale
        f.dateStyle = .none
        f.timeStyle = .short
        return f.string(from: d)
    }

    public static func notice(_ kind: QuotaNotice.Kind, _ reading: QuotaReading) -> QuotaNotice {
        let w = reading.window
        let name = windowName(reading)
        let asOf: String = if let fetched = w.fetchedAt {
            QuotaPierLocalization.format("As %@ reported at %@.", w.agent.displayName, formatClock(fetched))
        } else {
            QuotaPierLocalization.format("As %@ reported.", w.agent.displayName)
        }
        let reset = reading.resetDurationLabel.map { QuotaPierLocalization.format("Resets in %@", $0) }
        let title: String
        var parts: [String] = []
        switch kind {
        case .low:
            title = QuotaPierLocalization.format("%@ is running low", name)
            parts.append(QuotaPierLocalization.format("%@ left", reading.percentLabel))
        case .exhausted:
            if w.spendControlReached == true {
                title = QuotaPierLocalization.format("%@: spend control reached", name)
            } else if w.usedPercent >= 100 {
                title = QuotaPierLocalization.format("%@ limit reached", name)
            } else {
                title = QuotaPierLocalization.format("%@ is nearly used up", name)
                parts.append(QuotaPierLocalization.format("%@ left", reading.percentLabel))
            }
        case .reset:
            title = QuotaPierLocalization.format("%@: reset time reached", name)
        }
        if let reset { parts.append(reset) }
        let body = (parts.isEmpty ? "" : parts.joined(separator: " · ") + ". ") + asOf
        return QuotaNotice(id: noticeID(kind, w), kind: kind, windowID: w.id, title: title, body: body, deliverAt: nil)
    }

    public static func resetNotice(_ reading: QuotaReading, at reset: Date, productName: String = QuotaPierBuildInfo.name) -> QuotaNotice {
        let w = reading.window
        let body: String
        if let fetched = w.fetchedAt {
            body = QuotaPierLocalization.format(
                "The reset time %@ published has come. A reading at %@ had this window %lld%% spent; check current usage in %@. %@ updates when the agent writes a new local reading.",
                w.agent.displayName, formatClock(fetched), w.usedPercentWhole, w.agent.displayName, productName
            )
        } else {
            body = QuotaPierLocalization.format(
                "The reset time %@ published has come. A reading had this window %lld%% spent; check current usage in %@. %@ updates when the agent writes a new local reading.",
                w.agent.displayName, w.usedPercentWhole, w.agent.displayName, productName
            )
        }
        return QuotaNotice(
            id: noticeID(.reset, w), kind: .reset, windowID: w.id,
            title: QuotaPierLocalization.format("%@: reset time reached", windowName(reading)), body: body, deliverAt: reset
        )
    }
}

/// On-disk store for `QuotaNoticeLedger` (`quota-notices-v1.json`).
public actor QuotaNoticeStore {
    public static let shared = QuotaNoticeStore()
    private let fileProvider: @Sendable () -> URL

    public init(file: URL? = nil, fileProvider: (@Sendable () -> URL)? = nil) {
        if let file {
            self.fileProvider = { file }
        } else if let fileProvider {
            self.fileProvider = fileProvider
        } else {
            self.fileProvider = { QuotaSupport.defaultCacheDirectory().appending(path: "quota-notices-v1.json") }
        }
    }

    public var file: URL { fileProvider() }

    private var lockURL: URL {
        file.deletingLastPathComponent().appending(path: ".\(file.lastPathComponent).lock")
    }

    private func readLedger(from target: URL) -> QuotaNoticeLedger? {
        guard let data = QuotaSupport.readRegularFile(target, maxBytes: 4 << 20) else { return nil }
        return try? JSONDecoder().decode(QuotaNoticeLedger.self, from: data)
    }

    private func saveLocked(_ ledger: QuotaNoticeLedger, to target: URL) throws {
        let existing = readLedger(from: target)
        if existing == ledger { return }
        if existing == nil && ledger.delivered.isEmpty && ledger.scheduled.isEmpty { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try encoder.encode(ledger)
        try data.write(to: target, options: [.atomic])
    }

    public func load() -> QuotaNoticeLedger { readLedger(from: file) ?? QuotaNoticeLedger() }

    public func save(_ ledger: QuotaNoticeLedger) {
        try? saveThrowing(ledger)
    }

    public func saveThrowing(_ ledger: QuotaNoticeLedger) throws {
        let target = file
        if ledger.delivered.isEmpty && ledger.scheduled.isEmpty && !QuotaSupport.exists(target) {
            return
        }
        try QuotaSupport.withFileLock(at: lockURL) {
            try saveLocked(ledger, to: target)
        }
    }

    /// Atomically loads the ledger, evaluates `QuotaNotifier.decide`, and persists updates under an advisory file lock.
    public func apply(
        _ snapshot: QuotaSnapshot,
        at now: Date,
        dryRun: Bool = false,
        productName: String = QuotaPierBuildInfo.name
    ) throws -> QuotaNotifier.Decision {
        let target = file
        if dryRun {
            return QuotaNotifier.decide(snapshot, ledger: readLedger(from: target) ?? QuotaNoticeLedger(), at: now, productName: productName)
        }
        if !QuotaSupport.exists(target) {
            let preview = QuotaNotifier.decide(snapshot, ledger: QuotaNoticeLedger(), at: now, productName: productName)
            if preview.ledger.delivered.isEmpty && preview.ledger.scheduled.isEmpty {
                return preview
            }
        }
        return try QuotaSupport.withFileLock(at: lockURL) {
            let previous = readLedger(from: target) ?? QuotaNoticeLedger()
            let decision = QuotaNotifier.decide(snapshot, ledger: previous, at: now, productName: productName)
            try saveLocked(decision.ledger, to: target)
            return decision
        }
    }
}
