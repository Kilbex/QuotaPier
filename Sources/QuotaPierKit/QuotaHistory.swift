import Darwin
import Foundation

/// One observation of one rate-limit window, stamped by the vendor rather than by wall-clock poll time.
public struct QuotaSample: Codable, Hashable, Sendable {
    public var window: String
    public var at: Date
    public var usedPercent: Double
    public var resetsAt: Date?

    enum CodingKeys: String, CodingKey { case window = "w", at = "t", usedPercent = "u", resetsAt = "r" }

    public struct Key: Hashable, Sendable {
        public var window: String
        public var minute: Int
        public var usedPercent: Double
        public var resetsAt: Int
    }

    public var key: Key {
        Key(
            window: window,
            minute: QuotaSupport.clampedInt(at.timeIntervalSince1970 / 60),
            usedPercent: usedPercent,
            resetsAt: QuotaSupport.clampedInt(resetsAt?.timeIntervalSince1970 ?? 0)
        )
    }

    public var isUsable: Bool {
        usedPercent.isFinite && usedPercent >= 0 && usedPercent <= 1000
            && at.timeIntervalSince1970.isFinite && abs(at.timeIntervalSince1970) < 4e10
            && resetsAt.map { $0.timeIntervalSince1970.isFinite && abs($0.timeIntervalSince1970) < 4e10 } ?? true
    }

    public init?(_ w: QuotaWindow) {
        guard w.agent != .antigravity, w.hasInvalidResetTimestamp != true, let at = w.fetchedAt else { return nil }
        self.init(window: w.id, at: at, usedPercent: w.usedPercent, resetsAt: w.resetsAt)
        guard isUsable else { return nil }
    }

    public init(window: String, at: Date, usedPercent: Double, resetsAt: Date?) {
        self.window = window
        self.at = at
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
    }
}

/// Grouped history of kept quota samples per `QuotaWindow.id`.
public struct QuotaHistorySnapshot: Sendable, Equatable, Codable {
    public var series: [String: [QuotaSample]] = [:]
    public var firstSeen: [String: Date] = [:]
    public var since: Date?

    public init(series: [String: [QuotaSample]] = [:], firstSeen: [String: Date] = [:], since: Date? = nil) {
        self.series = series
        self.firstSeen = firstSeen
        self.since = since
    }

    public func samples(for window: String) -> [QuotaSample] { series[window] ?? [] }
    public var sampleCount: Int { series.values.reduce(0) { $0 + $1.count } }
}

/// Outcome of reading a persisted history file, distinguishing absence from stalls/timeouts and corruption.
public enum QuotaStoreReadOutcome: Sendable, Equatable {
    case ok, absent, timedOut, skipped, failed
}

/// Persisted quota sample store (`quota-history-v2.json`) with minute deduplication, bounded retention,
/// Codex rollout backfill, and non-destructive recovery on unreadable files.
public actor QuotaHistory {
    public static let shared = QuotaHistory()

    public typealias FileReader = @Sendable (URL) -> (data: Data?, outcome: QuotaStoreReadOutcome)

    private let reader: FileReader
    private let fileProvider: @Sendable () -> URL
    private let isDefaultStore: Bool
    private let recoverUnreadable: Bool
    private static let maxBytes = 32 << 20

    /// Disable recovery for arbitrary user-supplied paths to avoid moving unrelated files.
    public init(
        file: URL? = nil,
        fileProvider: (@Sendable () -> URL)? = nil,
        recoverUnreadable: Bool = true,
        reader: @escaping FileReader = QuotaHistory.defaultRead
    ) {
        if let file {
            self.fileProvider = { file }
            self.isDefaultStore = false
        } else if let fileProvider {
            self.fileProvider = fileProvider
            self.isDefaultStore = false
        } else {
            self.fileProvider = { QuotaSupport.defaultCacheDirectory().appending(path: Self.fileName) }
            self.isDefaultStore = true
        }
        self.recoverUnreadable = recoverUnreadable
        self.reader = reader
    }

    public static func defaultRead(_ url: URL) -> (data: Data?, outcome: QuotaStoreReadOutcome) {
        var lst = stat()
        if lstat(url.path, &lst) != 0 {
            return errno == ENOENT ? (nil, .absent) : (nil, .skipped)
        }
        var st = stat()
        if stat(url.path, &st) != 0 {
            return (nil, .skipped)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return (nil, .skipped)
        }
        if access(url.path, R_OK) != 0, errno == EACCES || errno == EPERM {
            return (nil, .skipped)
        }
        guard let data = QuotaSupport.readRegularFile(url, maxBytes: maxBytes) else { return (nil, .failed) }
        return (data, .ok)
    }

    public static let capacityPerWindow = 2_400
    public static let capacityWindows = 12
    public static let harvestCapacity = 1_500
    public static let liveWindowSpan: TimeInterval = 8 * 86_400
    public static let backfillBudget: Int64 = 512 << 20
    public static let fullReadLimit: Int64 = 60_000_000
    public static let tailBytes = 32 << 20

    public struct Rollout: Sendable, Hashable {
        public var path: String
        public var fingerprint: String
        public var endedAt: Date

        public init(path: String, fingerprint: String, endedAt: Date) {
            self.path = path
            self.fingerprint = fingerprint
            self.endedAt = endedAt
        }
    }

    private struct Harvest: Codable, Hashable, Sendable {
        var path: String
        var fingerprint: String
    }

    private struct Stored: Codable {
        var samples: [QuotaSample] = []
        var firstSeen: [String: Date] = [:]
        var since = Date()
        var harvested: [Harvest] = []
    }

    public static let fileName = "quota-history-v2.json"
    public static let unreadablePrefix = "quota-history-v2.unreadable-"
    private static let staleNames = ["quota-history-v1.json"]

    private struct DiskStamp: Equatable {
        var mtimeSec: Int
        var mtimeNsec: Int
        var size: Int64
        var inode: UInt64
    }

    private var url: URL { fileProvider() }
    private var lockURL: URL {
        url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).lock")
    }
    private var stored: Stored?
    private var loadedStamp: DiskStamp?
    private var keys: Set<QuotaSample.Key> = []
    private var cached: QuotaHistorySnapshot?
    private var pending: (samples: [QuotaSample], harvested: [Harvest])?
    private var lastSaveError: String?
    private var lastReadError: String?

    public func lastPersistenceError() -> String? { lastSaveError ?? lastReadError }

    private static func diskStamp(of url: URL) -> DiskStamp? {
        var st = stat()
        guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return DiskStamp(
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: Int64(st.st_size),
            inode: UInt64(st.st_ino)
        )
    }

    public func load() -> QuotaHistorySnapshot {
        guard let file = loadStored() else {
            lastReadError = CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path]).localizedDescription
            return QuotaHistorySnapshot()
        }
        lastReadError = nil
        if let cached { return cached }
        let built = snapshot(of: file)
        cached = built
        return built
    }

    private func loadStored() -> Stored? {
        let currentStamp = Self.diskStamp(of: url)
        if let stored, currentStamp == loadedStamp { return stored }
        if isDefaultStore {
            for name in Self.staleNames {
                let old = url.deletingLastPathComponent().appending(path: name)
                var lst = stat()
                if lstat(old.path, &lst) == 0, (lst.st_mode & S_IFMT) == S_IFREG {
                    try? FileManager.default.removeItem(at: old)
                }
            }
        }
        let read = reader(url)
        guard let data = read.data else {
            if read.outcome == .absent { return adoptRead(Stored(), stamp: nil) }
            switch read.outcome {
            case .timedOut, .skipped: return nil
            case .ok, .failed, .absent: break
            }
            guard recoverUnreadable, setAside() else { return nil }
            return adoptRead(Stored(), stamp: nil)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if var file = try? decoder.decode(Stored.self, from: data) {
            if file.samples.contains(where: { !$0.isUsable }) {
                file.samples = file.samples.filter(\.isUsable)
            }
            return adoptRead(file, stamp: currentStamp)
        }
        if !recoverUnreadable, data.isEmpty {
            return adoptRead(Stored(), stamp: currentStamp)
        }
        guard recoverUnreadable, setAside() else { return nil }
        return adoptRead(Stored(), stamp: nil)
    }

    private func setAside() -> Bool {
        var lst = stat()
        guard lstat(url.path, &lst) == 0 else { return false }
        let kind = lst.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFIFO else { return false }
        let aside = url.deletingLastPathComponent()
            .appending(path: "\(Self.unreadablePrefix)\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).json")
        do {
            try FileManager.default.moveItem(at: url, to: aside)
            return true
        } catch {
            return false
        }
    }

    // A different writer can commit between a failed save and its retry. Reapply
    // only our pending changes, without reviving old entries removed on disk.
    private func adoptRead(_ disk: Stored, stamp: DiskStamp?) -> Stored {
        var file = disk
        if let pending {
            let paths = Set(disk.harvested.map(\.path))
            let marks = pending.harvested.filter { !paths.contains($0.path) }
            _ = Self.merge(pending.samples, harvested: marks, into: &file, keys: Set(disk.samples.map(\.key)))
        }
        adopt(file, stamp: stamp)
        return file
    }

    private func adopt(_ file: Stored, stamp: DiskStamp?) {
        stored = file
        loadedStamp = stamp
        keys = Set(file.samples.map(\.key))
        cached = nil
    }

    private func snapshot(of file: Stored) -> QuotaHistorySnapshot {
        QuotaHistorySnapshot(
            series: Dictionary(grouping: file.samples, by: \.window),
            firstSeen: file.firstSeen,
            since: file.since
        )
    }

    @discardableResult
    public func record(_ incoming: [QuotaSample], harvested: [Rollout] = []) -> QuotaHistorySnapshot {
        guard !incoming.isEmpty || !harvested.isEmpty || pending != nil else {
            return load()
        }
        return QuotaSupport.withFileLock(at: lockURL) {
            guard var file = loadStored() else {
                lastSaveError = "Unable to open quota history store at \(url.path)"
                return QuotaHistorySnapshot()
            }
            let marks = harvested.map { Harvest(path: $0.path, fingerprint: $0.fingerprint) }
            if Self.merge(incoming, harvested: marks, into: &file, keys: keys) || pending != nil {
                save(file)
            } else {
                lastSaveError = nil
            }
            return load()
        }
    }

    private static func merge(
        _ incoming: [QuotaSample], harvested: [Harvest], into file: inout Stored, keys: Set<QuotaSample.Key>
    ) -> Bool {
        let arrivals = incoming.filter { $0.isUsable && !keys.contains($0.key) }
        var changed = !arrivals.isEmpty
        if !harvested.isEmpty {
            var marks: [Harvest] = []
            var paths = Set<String>()
            for item in harvested where paths.insert(item.path).inserted {
                marks.append(item)
            }
            marks += file.harvested.filter { !paths.contains($0.path) }
            let capped = Array(marks.prefix(Self.harvestCapacity))
            if capped != file.harvested { file.harvested = capped; changed = true }
        }
        guard changed else { return false }

        var byWindow = Dictionary(grouping: file.samples, by: \.window)
        var seen = keys
        for sample in arrivals {
            guard seen.insert(sample.key).inserted else { continue }
            byWindow[sample.window, default: []].append(sample)
            if file.firstSeen[sample.window].map({ sample.at < $0 }) ?? true { file.firstSeen[sample.window] = sample.at }
        }

        for (window, list) in byWindow {
            var sorted = list.sorted { $0.at < $1.at }
            if sorted.count > Self.capacityPerWindow { sorted.removeFirst(sorted.count - Self.capacityPerWindow) }
            byWindow[window] = sorted
        }
        if byWindow.count > Self.capacityWindows {
            let newest: ([QuotaSample]) -> Date = { $0.last?.at ?? .distantPast }
            let keep = Set(byWindow.sorted { (newest($0.value), $0.key) > (newest($1.value), $1.key) }
                .prefix(Self.capacityWindows).map(\.key))
            byWindow = byWindow.filter { keep.contains($0.key) }
            file.firstSeen = file.firstSeen.filter { byWindow[$0.key] != nil }
        }
        file.samples = byWindow.values.flatMap { $0 }.sorted { ($0.at, $0.window) < ($1.at, $1.window) }
        return true
    }

    private func save(_ file: Stored) {
        let target = url
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        do {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(file)
            guard data.count <= Self.maxBytes else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path])
            }
            var info = stat()
            guard loadedStamp == Self.diskStamp(of: target),
                  loadedStamp != nil || (lstat(target.path, &info) != 0 && errno == ENOENT) else {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: target.path])
            }
            try data.write(to: target, options: [.atomic])
            loadedStamp = Self.diskStamp(of: target)
            pending = nil
            lastSaveError = nil
        } catch {
            let savedKeys = keys.subtracting((pending?.samples ?? []).map(\.key))
            let savedMarks = Set(stored?.harvested ?? []).subtracting(pending?.harvested ?? [])
            pending = (
                file.samples.filter { !savedKeys.contains($0.key) },
                file.harvested.filter { !savedMarks.contains($0) }
            )
            lastSaveError = error.localizedDescription
        }
        adopt(file, stamp: loadedStamp)
    }

    public nonisolated static func codexSamples(in line: Data) -> [QuotaSample] {
        guard QuotaSupport.containsBytes(line, "\"rate_limits\""),
              let o = QuotaSupport.jsonObject(line),
              let p = o["payload"] as? [String: Any],
              let rl = p["rate_limits"] as? [String: Any],
              let at = QuotaReader.timestamp(o.qpString("timestamp")) else { return [] }
        return QuotaReader.parseCodexRateLimits(rl, fetchedAt: at, source: "").compactMap { QuotaSample($0) }
    }

    public struct SampleCollector: Sendable {
        private var keys: Set<QuotaSample.Key> = []
        public private(set) var samples: [QuotaSample] = []

        public init() {}

        public mutating func add(_ sample: QuotaSample) {
            guard sample.isUsable, keys.insert(sample.key).inserted else { return }
            samples.append(sample)
        }

        public mutating func add(line: Data) {
            for sample in QuotaHistory.codexSamples(in: line) { add(sample) }
        }

        fileprivate mutating func rollback(to count: Int) {
            for sample in samples.dropFirst(count) { keys.remove(sample.key) }
            samples.removeLast(samples.count - count)
        }
    }

    @discardableResult
    public func harvestCodex(_ rollouts: [Rollout], now: Date = Date()) -> QuotaHistorySnapshot {
        guard let file = loadStored() else {
            lastSaveError = "Unable to open quota history store at \(url.path)"
            return QuotaHistorySnapshot()
        }
        let done = Dictionary(file.harvested.map { ($0.path, $0.fingerprint) }, uniquingKeysWith: { a, _ in a })
        let cutoff = now.addingTimeInterval(-Self.liveWindowSpan)
        var seenPaths = Set<String>()
        let candidates = rollouts
            .sorted { ($0.endedAt, $0.path) > ($1.endedAt, $1.path) }
            .filter { $0.endedAt >= cutoff && seenPaths.insert($0.path).inserted && done[$0.path] != $0.fingerprint }

        var budget = Self.backfillBudget
        var collector = SampleCollector()
        var marks: [Rollout] = []
        for rollout in candidates {
            guard budget > 0 else { break }
            let url = URL(fileURLWithPath: rollout.path)
            guard QuotaSupport.exists(url) else { continue }
            let size = QuotaSupport.rolloutContentBytes(url)
            if size <= Self.fullReadLimit {
                let startCount = collector.samples.count
                var replay = QuotaSupport.CodexReplayedPrefix()
                var bytesRead: UInt64 = 0
                let cap = UInt64(min(Int64(Zstd.defaultMaxDecompressedBytes), max(Self.fullReadLimit, budget)))
                let complete = QuotaSupport.forEachLine(
                    at: url,
                    maxLineBytes: QuotaSupport.defaultMaxLineBytes,
                    maxDecompressedBytes: cap,
                    onBytesRead: { bytesRead = $0 }
                ) { line in
                    if !replay.isReplayed(line) { collector.add(line: line) }
                    return true
                }
                budget -= Int64(clamping: bytesRead > 0 ? bytesRead : UInt64(max(0, size)))
                guard complete else {
                    // A truncated stream or a failed checksum can surface after several chunks.
                    collector.rollback(to: startCount)
                    continue
                }
            } else if let tail = QuotaSupport.tail(of: url, bytes: Self.tailBytes) {
                budget -= Int64(tail.count)
                let limit = QuotaSupport.codexReplayLimit(firstLine: QuotaSupport.firstLine(of: url))
                let ownFrom = limit.map { QuotaSupport.codexReplayedPrefixEnd(in: tail, limit: $0) } ?? tail.startIndex
                QuotaSupport.forEachLine(in: tail) { line in
                    if line.startIndex >= ownFrom { collector.add(line: line) }
                    return true
                }
            } else {
                continue
            }
            marks.append(rollout)
        }
        // Even if all fingerprints match, record may need to retry a pending save.
        return record(collector.samples, harvested: marks)
    }

    /// Discovers recent Codex rollouts on disk within `liveWindowSpan` and harvests their quota samples.
    public static func discoverCodexRollouts(
        home: URL = QuotaAgent.codex.defaultHomeDirectory(),
        now: Date = Date(),
        calendar: Calendar = QuotaReader.gregorianCalendar
    ) -> [Rollout] {
        var out: [Rollout] = []
        var seenPaths = Set<String>()
        func appendFile(_ file: URL) {
            guard seenPaths.insert(file.path).inserted else { return }
            let vals = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mod = vals?.contentModificationDate ?? .distantPast
            let size = vals?.fileSize ?? 0
            out.append(Rollout(path: file.path, fingerprint: "\(QuotaSupport.clampedInt(mod.timeIntervalSince1970)):\(size)", endedAt: mod))
        }
        for daysAgo in (-1)...8 {
            guard let day = calendar.date(byAdding: .day, value: -daysAgo, to: now) else { continue }
            let c = calendar.dateComponents([.year, .month, .day], from: day)
            guard let y = c.year, let m = c.month, let d = c.day else { continue }
            let folder = home.appending(path: String(format: "sessions/%04d/%02d/%02d", y, m, d))
            guard QuotaSupport.isDirectory(folder) else { continue }
            for file in QuotaSupport.children(of: folder) where file.lastPathComponent.hasSuffix(".jsonl") || file.lastPathComponent.hasSuffix(".jsonl.zst") {
                appendFile(file)
            }
        }
        for lock in QuotaSupport.children(of: home.appending(path: "thread-writer-locks")) where lock.pathExtension == "lock" {
            guard let opened = QuotaSupport.modificationDate(lock),
                  let found = QuotaSupport.findCodexRollout(threadID: lock.deletingPathExtension().lastPathComponent, opened: opened, home: home, calendar: calendar) else { continue }
            appendFile(found)
        }
        return out
    }
}
