import Foundation

/// Event triggers for bounded Antigravity `/usage` refreshes.
public enum AntigravityQuotaTrigger: Sendable, Equatable {
    case antigravityTurnEnded
    case otherAgentHitLimit
    case surfaceOpened
}

/// Bounded event-driven cadence for Antigravity quota: 15-minute cooldown after a fresh reading,
/// 60-minute backoff after any failure, zero idle polling when Antigravity is unused.
public struct AntigravityQuotaPolicy: Sendable, Equatable {
    public static let cooldown: TimeInterval = 15 * 60
    public static let failureBackoff: TimeInterval = 60 * 60

    public private(set) var lastSuccessAt: Date?
    public private(set) var lastFailureAt: Date?

    public init(lastSuccessAt: Date? = nil, lastFailureAt: Date? = nil) {
        self.lastSuccessAt = lastSuccessAt
        self.lastFailureAt = lastFailureAt
    }

    public mutating func seed(lastCheckedAt: Date?) {
        guard let lastCheckedAt else { return }
        if lastSuccessAt == nil || lastCheckedAt > lastSuccessAt! { lastSuccessAt = lastCheckedAt }
    }

    public mutating func recordSuccess(at date: Date) {
        lastSuccessAt = date
        lastFailureAt = nil
    }

    public mutating func recordFailure(at date: Date) {
        lastFailureAt = date
    }

    public func shouldRefresh(
        trigger _: AntigravityQuotaTrigger,
        enabled: Bool,
        firstLaunchDone: Bool,
        privacyMode: Bool,
        hasExecutable: Bool,
        isChecking: Bool,
        now: Date
    ) -> Bool {
        guard enabled, firstLaunchDone, !privacyMode, hasExecutable, !isChecking else { return false }
        if let failed = lastFailureAt, now >= failed, now.timeIntervalSince(failed) < Self.failureBackoff {
            return false
        }
        if let succeeded = lastSuccessAt, now >= succeeded, now.timeIntervalSince(succeeded) < Self.cooldown {
            return false
        }
        return true
    }

    public func deferredCooldownDelay(
        trigger _: AntigravityQuotaTrigger,
        enabled: Bool,
        firstLaunchDone: Bool,
        privacyMode: Bool,
        hasExecutable: Bool,
        isChecking: Bool,
        now: Date
    ) -> TimeInterval? {
        guard enabled, firstLaunchDone, !privacyMode, hasExecutable, !isChecking else { return nil }
        if let failed = lastFailureAt, now >= failed, now.timeIntervalSince(failed) < Self.failureBackoff {
            return nil
        }
        guard let succeeded = lastSuccessAt, now >= succeeded else { return nil }
        let elapsed = now.timeIntervalSince(succeeded)
        guard elapsed < Self.cooldown else { return nil }
        return max(1, Self.cooldown - elapsed + 1)
    }
}

/// Reads Antigravity account quota via `agy --print /usage --output-format json` (zero model turns).
public enum AntigravityQuota {
    public static let minimumVersion = "1.1.11"
    private static let maxCacheBytes = 256 * 1024

    public static var defaultCacheFile: URL {
        QuotaSupport.defaultCacheDirectory().appending(path: "antigravity-quota-v1.json")
    }

    public enum Failure: Error, Equatable, Sendable {
        case unsupportedCLI, timedOut, unavailable, unreadable

        public var message: String {
            switch self {
            case .unsupportedCLI: QuotaPierLocalization.format("Checking quota here requires agy %@ or later. You can also open Antigravity Settings → Usage.", AntigravityQuota.minimumVersion)
            case .timedOut: QuotaPierLocalization.string("Antigravity took too long to reply. Try checking again.")
            case .unavailable: QuotaPierLocalization.string("agy couldn’t get account quota. Open /usage in agy to check your sign-in and plan.")
            case .unreadable: QuotaPierLocalization.string("agy returned no readable quota windows. Check /usage in agy for details.")
            }
        }
    }

    public static func save(_ windows: [QuotaWindow], to file: URL? = nil) {
        try? saveThrowing(windows, to: file)
    }

    public static func saveThrowing(_ windows: [QuotaWindow], to file: URL? = nil) throws {
        let target = file ?? defaultCacheFile
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(windows)
        guard data.count <= maxCacheBytes else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path])
        }
        try data.write(to: target, options: .atomic)
    }

    public static func lastCheck(from file: URL? = nil) -> [QuotaWindow] {
        let target = file ?? defaultCacheFile
        guard let data = QuotaSupport.readRegularFile(target, maxBytes: maxCacheBytes),
              let windows = try? JSONDecoder().decode([QuotaWindow].self, from: data),
              let checkedAt = windows.first?.fetchedAt,
              windows.allSatisfy({ $0.agent == .antigravity && $0.fetchedAt == checkedAt && (0...100).contains($0.usedPercent) }),
              Set(windows.map(\.id)).count == windows.count else { return [] }
        return windows
    }

    public static func fetch(
        executable: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws -> [QuotaWindow] {
        var env = environment
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "1"
        let version: QuotaSupport.CommandResult
        do {
            version = try await QuotaSupport.runCommand(executable, ["--version"], cwd: "/", env: env, timeout: 8)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.unavailable
        }
        if version.timedOut { throw Failure.timedOut }
        let versionText = version.stdoutString + "\n" + version.stderrString
        guard version.succeeded,
              let number = QuotaSupport.extractVersion(from: versionText),
              QuotaSupport.version(number, atLeast: minimumVersion) else {
            throw Failure.unsupportedCLI
        }
        let result: QuotaSupport.CommandResult
        do {
            result = try await QuotaSupport.runCommand(
                executable,
                ["--settings", #"{"disableSlashCommands":false}"#, "--print", "/usage", "--output-format", "json"],
                cwd: "/", env: env, timeout: 30
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Failure.unavailable
        }
        if result.timedOut { throw Failure.timedOut }
        guard result.succeeded else { throw Failure.unavailable }
        return try windows(in: result.stdout, checkedAt: Date())
    }

    private struct Report: Decodable {
        let status: String
        let numTurns: Int
        let command: Command

        struct Command: Decodable {
            let name: String
            let data: Groups
        }
        struct Groups: Decodable { let groups: [Group] }
        struct Group: Decodable {
            let name: String
            let buckets: [Bucket]
        }
        struct Bucket: Decodable {
            let id: String
            let name: String?
            let window: String?
            let remainingFraction: Decimal?
            let resetTime: String?
        }
    }

    public static func windows(in data: Data, checkedAt: Date) throws -> [QuotaWindow] {
        guard !data.isEmpty, !QuotaSupport.nestsTooDeep(data) else { throw Failure.unreadable }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let report = try? decoder.decode(Report.self, from: data),
              report.status == "SUCCESS", report.numTurns == 0, report.command.name == "usage" else {
            throw Failure.unreadable
        }
        if report.command.data.groups.allSatisfy({ $0.buckets.isEmpty }) { return [] }
        var windows: [QuotaWindow] = []
        var seen = Set<String>()
        for group in report.command.data.groups {
            let scope = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !scope.isEmpty else { continue }
            for bucket in group.buckets {
                guard let fraction = bucket.remainingFraction, !fraction.isNaN, (0...1).contains(fraction),
                      !bucket.id.isEmpty else { continue }
                let period: String
                let duration: TimeInterval?
                switch bucket.window {
                case "5h": (period, duration) = ("5-hour", 5 * 3600)
                case "weekly": (period, duration) = ("Weekly", 7 * 86400)
                default:
                    let fallback = [bucket.name, bucket.window]
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first(where: { !$0.isEmpty })
                    guard let name = fallback else { continue }
                    (period, duration) = (name, nil)
                }
                let key = "\(scope.utf8.count):\(scope)|\(bucket.id)"
                guard seen.insert(key).inserted else { continue }
                let parsed = QuotaReader.timestamp(bucket.resetTime)
                let reset = parsed.flatMap { QuotaSupport.recordedDate(seconds: $0.timeIntervalSince1970) }
                let hasRawReset = bucket.resetTime.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
                windows.append(QuotaWindow(
                    agent: .antigravity, label: "\(period) · \(scope)",
                    usedPercent: NSDecimalNumber(decimal: 100 - fraction * 100).doubleValue,
                    resetsAt: reset, windowSeconds: duration, fetchedAt: checkedAt, plan: nil,
                    source: "agy /usage", note: nil, key: key, scopeLabel: scope,
                    hasInvalidResetTimestamp: hasRawReset && reset == nil ? true : nil
                ))
            }
        }
        guard !windows.isEmpty else { throw Failure.unreadable }
        return windows
    }
}
