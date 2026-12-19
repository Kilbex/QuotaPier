import Foundation

/// Coding agents supported by QuotaPier. Raw values match Herdway's stable identifiers.
public enum QuotaAgent: String, CaseIterable, Codable, Sendable, Identifiable, Hashable {
    case claude, codex, cursor, antigravity, opencode, copilot

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .antigravity: "Antigravity"
        case .opencode: "OpenCode"
        case .copilot: "Copilot CLI"
        }
    }

    public var shortName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .antigravity: "Antigravity"
        case .opencode: "OpenCode"
        case .copilot: "Copilot"
        }
    }

    public var compactLabel: String {
        switch self {
        case .claude: "Cl"
        case .codex: "Cx"
        case .cursor: "Cu"
        case .antigravity: "Ag"
        case .opencode: "Oc"
        case .copilot: "Cp"
        }
    }

    public var cachesQuotaLocally: Bool { self == .claude || self == .codex }

    public var quotaUsageURL: URL? {
        switch self {
        case .claude: URL(string: "https://claude.ai/settings/usage")
        case .codex: URL(string: "https://chatgpt.com/codex/settings/usage")
        case .antigravity, .cursor, .opencode, .copilot: nil
        }
    }

    public func defaultHomeDirectory(environment: [String: String] = ProcessInfo.processInfo.environment,
                                     home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        switch self {
        case .claude:
            if let v = environment["CLAUDE_CONFIG_DIR"], !v.isEmpty { return URL(fileURLWithPath: QuotaSupport.expandTilde(v, home: home.path)) }
            return home.appending(path: ".claude")
        case .codex:
            if let v = environment["CODEX_HOME"], !v.isEmpty { return URL(fileURLWithPath: QuotaSupport.expandTilde(v, home: home.path)) }
            return home.appending(path: ".codex")
        case .cursor: return home.appending(path: ".cursor")
        case .antigravity: return home.appending(path: ".gemini/config")
        case .opencode: return home.appending(path: ".config/opencode")
        case .copilot:
            if let v = environment["COPILOT_HOME"], !v.isEmpty { return URL(fileURLWithPath: QuotaSupport.expandTilde(v, home: home.path)) }
            return home.appending(path: ".copilot")
        }
    }
}

/// Severity of a rate-limit window, ranked from info to critical.
public enum QuotaSeverity: Int, Comparable, Codable, Hashable, Sendable {
    case info = 0
    case low = 1
    case medium = 2
    case high = 3
    case critical = 4

    public static func < (lhs: QuotaSeverity, rhs: QuotaSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// One rate-limit window as the coding agent cached or reported it.
public struct QuotaWindow: Identifiable, Codable, Hashable, Sendable {
    public var id: String { "\(agent.rawValue)|\(key.isEmpty ? label : key)" }
    public var agent: QuotaAgent
    public var label: String
    public var usedPercent: Double
    public var resetsAt: Date?
    public var windowSeconds: TimeInterval?
    public var fetchedAt: Date?
    public var plan: String?
    public var source: String
    public var note: String?
    public var key: String = ""
    public var isActive: Bool = false
    public var vendorSeverity: String? = nil
    public var scopeLabel: String? = nil
    public var limitName: String? = nil
    public var creditsBalance: String? = nil
    public var creditsUnlimited: Bool? = nil
    public var spendControlReached: Bool? = nil
    public var hasInvalidResetTimestamp: Bool? = nil

    public init(
        agent: QuotaAgent,
        label: String,
        usedPercent: Double,
        resetsAt: Date?,
        windowSeconds: TimeInterval?,
        fetchedAt: Date?,
        plan: String?,
        source: String,
        note: String?,
        key: String = "",
        isActive: Bool = false,
        vendorSeverity: String? = nil,
        scopeLabel: String? = nil,
        limitName: String? = nil,
        creditsBalance: String? = nil,
        creditsUnlimited: Bool? = nil,
        spendControlReached: Bool? = nil,
        hasInvalidResetTimestamp: Bool? = nil
    ) {
        self.agent = agent
        self.label = label
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.windowSeconds = windowSeconds
        self.fetchedAt = fetchedAt
        self.plan = plan
        self.source = source
        self.note = note
        self.key = key
        self.isActive = isActive
        self.vendorSeverity = vendorSeverity
        self.scopeLabel = scopeLabel
        self.limitName = limitName
        self.creditsBalance = creditsBalance
        self.creditsUnlimited = creditsUnlimited
        self.spendControlReached = spendControlReached
        self.hasInvalidResetTimestamp = hasInvalidResetTimestamp
    }

    public var windowStart: Date? {
        guard let r = resetsAt, let w = windowSeconds, w.isFinite, w > 0 else { return nil }
        return r.addingTimeInterval(-w)
    }

    /// Spent percentage in whole percentage points, exact complement of `QuotaReading.percentLabel` up to 100%.
    public var usedPercentWhole: Int { Self.wholeSpent(usedPercent) }

    public static func wholeSpent(_ usedPercent: Double) -> Int {
        guard usedPercent.isFinite, usedPercent > 0 else { return 0 }
        return QuotaSupport.clampedInt(usedPercent > 100 ? usedPercent.rounded() : usedPercent.rounded(.up))
    }

    public var hasReset: Bool { resetsAt.map { $0 <= Date() } ?? false }
    public var isScoped: Bool { scopeLabel != nil }

    public var severity: QuotaSeverity {
        let byPercent: QuotaSeverity = usedPercent >= 95 ? .high : usedPercent >= 80 ? .medium : .info
        let byVendor: QuotaSeverity
        switch vendorSeverity?.lowercased() {
        case "critical", "exceeded", "blocked": byVendor = .critical
        case "high", "severe": byVendor = .high
        case "warning", "warn", "elevated": byVendor = .medium
        default: byVendor = .info
        }
        return max(byVendor, byPercent)
    }

    public var qualifier: String? { scopeLabel ?? limitName }
}

/// Collection of rate-limit windows read at one point in time.
public struct QuotaSnapshot: Codable, Sendable, Equatable {
    public var windows: [QuotaWindow] = []
    public var readAt: Date?
    public var expiredWindows: [String] = []

    public init(windows: [QuotaWindow] = [], readAt: Date? = nil, expiredWindows: [String] = []) {
        self.windows = windows
        self.readAt = readAt
        self.expiredWindows = expiredWindows
    }

    public func windows(for agent: QuotaAgent) -> [QuotaWindow] {
        windows.filter { $0.agent == agent }
    }

    public func readings(at now: Date = Date()) -> [QuotaReading] {
        windows.map { QuotaReading(window: $0, now: now) }
    }
}

/// Evaluation of one `QuotaWindow` at a specific instant `now`.
public struct QuotaReading: Identifiable, Sendable, Equatable {
    public let window: QuotaWindow
    public let now: Date

    public init(window: QuotaWindow, now: Date = Date()) {
        self.window = window
        self.now = now
    }

    public var id: String { window.id }
    public var hasReset: Bool { window.resetsAt.map { $0 <= now } ?? false }
    public static let freshnessInterval: TimeInterval = 30 * 60

    public var isFresh: Bool {
        guard let fetched = window.fetchedAt else { return false }
        let age = now.timeIntervalSince(fetched)
        return age.isFinite && age >= -60 && age <= Self.freshnessInterval
    }

    public var remaining: Double? {
        guard !hasReset, window.usedPercent.isFinite, window.usedPercent >= 0 else { return nil }
        return max(0, 100 - window.usedPercent)
    }

    public var percentLabel: String {
        guard let remaining else { return "—" }
        if remaining > 0, remaining < 1 { return "<1%" }
        return "\(Int(remaining.rounded(.down)))%"
    }

    public var remainingLabel: String {
        guard remaining != nil else { return QuotaPierLocalization.string("Awaiting update") }
        return isFresh
            ? QuotaPierLocalization.format("%@ left", percentLabel)
            : QuotaPierLocalization.format("%@ left at last reading", percentLabel)
    }

    /// Formatted remaining duration until reset when the reset is still in the future.
    public var resetDurationLabel: String? {
        guard window.hasInvalidResetTimestamp != true, let reset = window.resetsAt else { return nil }
        let seconds = reset.timeIntervalSince(now)
        guard seconds > 0 else { return nil }
        return Self.formatDuration(seconds)
    }

    public var resetLabel: String {
        if window.hasInvalidResetTimestamp == true { return QuotaPierLocalization.string("Reset time unavailable") }
        guard let reset = window.resetsAt else { return QuotaPierLocalization.string("Reset time not recorded") }
        let seconds = reset.timeIntervalSince(now)
        guard let duration = Self.formatDuration(abs(seconds)) else { return QuotaPierLocalization.string("Reset time unavailable") }
        guard seconds > 0 else { return QuotaPierLocalization.string("Reset passed · awaiting update") }
        return QuotaPierLocalization.format("Resets in %@", duration)
    }

    public var menuResetClause: String? {
        guard !hasReset, let duration = resetDurationLabel else { return nil }
        return QuotaPierLocalization.format("resets in %@", duration)
    }

    public var cacheLabel: String {
        guard let fetched = window.fetchedAt else { return QuotaPierLocalization.string("Cache time not recorded") }
        let age = now.timeIntervalSince(fetched)
        guard let duration = Self.formatDuration(abs(age)) else { return QuotaPierLocalization.string("Cache time unavailable") }
        if age < -60 { return QuotaPierLocalization.string("Cache time is in the future") }
        return age < 60
            ? QuotaPierLocalization.string("Cached just now")
            : QuotaPierLocalization.format("Cached %@ ago", duration)
    }

    public var displayWindowName: String {
        let base = QuotaPierLocalization.localizeWindowLabel(window.label.replacingOccurrences(of: " · ", with: " "))
        let family = window.scopeLabel == nil ? window.limitName?.trimmingCharacters(in: .whitespaces) : nil
        return [base, family].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds >= 0, seconds / 86400 < 9.2e18 else { return nil }
        if seconds < 60 { return QuotaPierLocalization.string("duration.under1m") }
        if seconds < 3600 { return QuotaPierLocalization.format("duration.m", Int(seconds / 60)) }
        if seconds < 86400 {
            let hours = Int(seconds / 3600), minutes = Int(seconds.truncatingRemainder(dividingBy: 3600) / 60)
            return minutes == 0
                ? QuotaPierLocalization.format("duration.h", hours)
                : QuotaPierLocalization.format("duration.hm", hours, minutes)
        }
        let days = Int(seconds / 86400), hours = Int(seconds.truncatingRemainder(dividingBy: 86400) / 3600)
        return hours == 0
            ? QuotaPierLocalization.format("duration.d", days)
            : QuotaPierLocalization.format("duration.dh", days, hours)
    }
}

/// Token counts for one API request (used by `Pricing`).
public struct TokenCounts: Codable, Hashable, Sendable {
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite5m: Int
    public var cacheWrite1h: Int

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite5m: Int = 0, cacheWrite1h: Int = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite5m = cacheWrite5m
        self.cacheWrite1h = cacheWrite1h
    }
}

/// Per-million-token prices (USD).
public struct ModelPrice: Sendable, Hashable, Codable {
    public let input: Double
    public let output: Double
    public let cacheRead: Double
    public let cacheWrite5m: Double
    public let cacheWrite1h: Double
    public let longContextPremium: Bool

    public init(input: Double, output: Double, cacheRead: Double, cacheWrite5m: Double, cacheWrite1h: Double, longContextPremium: Bool) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite5m = cacheWrite5m
        self.cacheWrite1h = cacheWrite1h
        self.longContextPremium = longContextPremium
    }
}

/// Per-request service tier metadata recorded in Claude Code transcripts (`usage.speed`, `service_tier`, `inference_geo`).
public struct RequestTier: Sendable, Equatable, Hashable, Codable {
    public var speed: String?
    public var serviceTier: String?
    public var inferenceGeo: String?

    public init(speed: String? = nil, serviceTier: String? = nil, inferenceGeo: String? = nil) {
        self.speed = speed
        self.serviceTier = serviceTier
        self.inferenceGeo = inferenceGeo
    }

    public init(usage: [String: Any]) {
        speed = (usage["speed"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        serviceTier = (usage["service_tier"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        inferenceGeo = (usage["inference_geo"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    public mutating func note(_ later: RequestTier) {
        if let s = later.speed { speed = s }
        if let t = later.serviceTier { serviceTier = t }
        if let g = later.inferenceGeo { inferenceGeo = g }
    }

    public var isFast: Bool { speed == "fast" }
    public var isPriority: Bool { serviceTier == "priority" }
    public var isBatch: Bool { serviceTier == "batch" }
    public var isUSInference: Bool { inferenceGeo == "us" }

    public func cost(model: String, usage: TokenCounts) -> Double? {
        Pricing.cost(model: model, usage: usage, fast: isFast, batch: isBatch, usInference: isUSInference)
    }
}
