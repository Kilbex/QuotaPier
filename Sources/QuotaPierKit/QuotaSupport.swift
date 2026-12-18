import CoreFoundation
import CryptoKit
import Darwin
import Foundation

/// Low-level parsing, file-reading, date, and Codex rollout helpers shared across `QuotaPierKit`.
public enum QuotaSupport {
    private static let fileOpenerLock = NSLock()
    private nonisolated(unsafe) static var _fileOpener: (@Sendable (URL) -> FileHandle?) = { QuotaSupport.openRegularFileForReading($0) }

    /// Pluggable file opener (defaults to `openRegularFileForReading`, allowing hosts to inject bounded/guarded IO).
    public static var fileOpener: (@Sendable (URL) -> FileHandle?) {
        get { fileOpenerLock.withLock { _fileOpener } }
        set { fileOpenerLock.withLock { _fileOpener = newValue } }
    }

    /// Acquires an exclusive advisory `flock` on `lockURL` for the duration of `body`.
    static func withFileLock<T>(at lockURL: URL, _ body: () throws -> T) rethrows -> T {
        try? FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return try body() }
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { break }
        }
        return try body()
    }

    /// Safely opens a regular file for reading (refusing FIFOs/devices/directories via `O_NONBLOCK` + `fstat`).
    public static func openRegularFileForReading(_ url: URL) -> FileHandle? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            return nil
        }
        let flags = fcntl(fd, F_GETFL)
        if flags != -1 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Reads a regular file via `fileOpener`, refusing non-regular files and files larger than `maxBytes`.
    public static func readRegularFile(_ url: URL, maxBytes: Int) -> Data? {
        guard maxBytes >= 0, let handle = fileOpener(url) else { return nil }
        defer { try? handle.close() }
        let cap = maxBytes == Int.max ? Int.max : maxBytes + 1
        let step = min(cap, 1 << 20)
        var out = Data()
        while out.count < cap {
            let need = min(step, cap - out.count)
            let chunk: Data?
            do {
                chunk = try autoreleasepool { try handle.read(upToCount: need) }
            } catch {
                return nil
            }
            guard let chunk, !chunk.isEmpty else { break }
            out.append(chunk)
        }
        guard out.count <= maxBytes else { return nil }
        return out
    }

    public static func clampedInt(_ v: Double) -> Int {
        if v.isNaN { return 0 }
        if v >= 9.2e18 { return Int.max }
        if v <= -9.2e18 { return Int.min }
        return Int(v)
    }

    public static func recordedDate(seconds: Double) -> Date? {
        guard seconds.isFinite, seconds > 0, seconds <= 253_402_300_799 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func expandTilde(_ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        let base = home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home
        if path == "~" { return base }
        if path.hasPrefix("~/") { return base == "/" ? String(path.dropFirst()) : base + path.dropFirst() }
        return path
    }

    public static func abbreviate(_ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        let base = home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home
        if path == base { return "~" }
        if base != "/", path.hasPrefix(base + "/") { return "~" + path.dropFirst(base.count) }
        return path
    }

    public static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    public static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    public static func fileSize(_ url: URL) -> Int64 {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) ?? 0
    }

    public static func modificationDate(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    public static func children(of dir: URL) -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.resolvingSymlinksInPath().path) else { return [] }
        return names.sorted().map { dir.appending(path: $0) }
    }

    public static func defaultCacheDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches")
        let dir = base.appending(path: "QuotaPier", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Resolves either the plain `.jsonl` or its compressed `.jsonl.zst` sibling when one exists on disk.
    public static func resolvedTranscriptPath(_ path: String) -> String? {
        let plain = path.hasSuffix(".zst") ? String(path.dropLast(4)) : path
        for candidate in [plain, plain + ".zst"] {
            guard candidate.hasSuffix(".jsonl") || candidate.hasSuffix(".jsonl.zst"),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: candidate),
                  attrs[.type] as? FileAttributeType == .typeRegular else { continue }
            return candidate
        }
        return nil
    }

    /// Decompressed byte length for a `.zst` rollout when recorded in its frame header, or on-disk size otherwise.
    public static func rolloutContentBytes(_ url: URL) -> Int64 {
        if Zstd.isCompressed(url), let size = Zstd.contentSize(of: url) { return Int64(clamping: size) }
        return fileSize(url)
    }

    /// Finds an open Codex rollout by thread ID (checking lock-open date and UUIDv7 embedded timestamp).
    public static func findCodexRollout(threadID id: String, opened: Date, home: URL, calendar: Calendar = .current) -> URL? {
        var rolloutCalendar = Calendar(identifier: .gregorian)
        rolloutCalendar.timeZone = calendar.timeZone
        let plainSuffix = "-\(id).jsonl"
        let zstSuffix = "-\(id).jsonl.zst"
        var folders: [String] = []
        for around in [opened, uuidV7Date(id)].compactMap({ $0 }) {
            for offset in [0, -1, 1] {
                guard let day = rolloutCalendar.date(byAdding: .day, value: offset, to: around) else { continue }
                let parts = rolloutCalendar.dateComponents([.year, .month, .day], from: day)
                guard let year = parts.year, let month = parts.month, let dayOfMonth = parts.day else { continue }
                let folder = String(format: "sessions/%04d/%02d/%02d", year, month, dayOfMonth)
                if !folders.contains(folder) { folders.append(folder) }
            }
        }
        var compressedMatch: URL?
        for path in folders {
            let folder = home.appending(path: path)
            for file in children(of: folder) {
                let name = file.lastPathComponent
                guard name.hasPrefix("rollout-") else { continue }
                if name.hasSuffix(plainSuffix) { return file }
                if compressedMatch == nil, name.hasSuffix(zstSuffix) { compressedMatch = file }
            }
        }
        return compressedMatch
    }

    public static func uuidV7Date(_ id: String) -> Date? {
        let hex = id.filter { $0 != "-" }
        guard hex.count == 32, hex.allSatisfy(\.isHexDigit), hex.dropFirst(12).first == "7",
              let millis = UInt64(hex.prefix(12), radix: 16) else { return nil }
        return recordedDate(seconds: Double(millis) / 1000)
    }

    // MARK: - JSON & JSONL

    public static func nestsTooDeep(_ data: Data, limit: Int = 128) -> Bool {
        data.withUnsafeBytes { raw in
            var depth = 0, inString = false, escaped = false
            for byte in raw {
                if inString {
                    if escaped { escaped = false }
                    else if byte == 0x5C { escaped = true }
                    else if byte == 0x22 { inString = false }
                } else {
                    switch byte {
                    case 0x22: inString = true
                    case 0x7B, 0x5B:
                        depth += 1
                        if depth > limit { return true }
                    case 0x7D, 0x5D:
                        if depth > 0 { depth -= 1 }
                    default: break
                    }
                }
            }
            return false
        }
    }

    public static func jsonObject(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty, !nestsTooDeep(data) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any]
    }

    public static func containsBytes(_ data: Data, _ needle: String) -> Bool {
        let n = Array(needle.utf8)
        guard !n.isEmpty, data.count >= n.count else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            let buf = raw.bindMemory(to: UInt8.self)
            let last = buf.count - n.count
            let first = n[0]
            var i = 0
            while i <= last {
                if buf[i] == first {
                    var ok = true
                    for j in 1..<n.count where buf[i + j] != n[j] { ok = false; break }
                    if ok { return true }
                }
                i += 1
            }
            return false
        }
    }

    public static func forEachLine(in data: Data, reversed: Bool = false, _ body: (Data) -> Bool) {
        guard !data.isEmpty else { return }
        if !reversed {
            var start = data.startIndex
            while start < data.endIndex {
                let nl = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
                if nl > start {
                    let keepGoing = autoreleasepool { body(data[start..<nl]) }
                    if !keepGoing { return }
                }
                start = nl < data.endIndex ? nl + 1 : data.endIndex
            }
        } else {
            var end = data.endIndex
            while end > data.startIndex {
                if data[end - 1] == 0x0A { end -= 1; continue }
                let prevNL = data[data.startIndex..<end].lastIndex(of: 0x0A)
                let start = prevNL.map { $0 + 1 } ?? data.startIndex
                if end > start {
                    let keepGoing = autoreleasepool { body(data[start..<end]) }
                    if !keepGoing { return }
                }
                end = prevNL ?? data.startIndex
            }
        }
    }

    public static let defaultMaxLineBytes = 16 << 20

    @discardableResult
    public static func forEachLine(at url: URL, chunkSize: Int = 4 << 20, _ body: (Data) -> Bool) -> Bool {
        forEachLine(
            at: url,
            chunkSize: chunkSize,
            maxLineBytes: defaultMaxLineBytes,
            maxDecompressedBytes: Zstd.defaultMaxDecompressedBytes,
            onBytesRead: nil,
            body
        )
    }

    @discardableResult
    public static func forEachLine(
        at url: URL,
        chunkSize: Int = 4 << 20,
        maxLineBytes: Int,
        maxDecompressedBytes: UInt64? = Zstd.defaultMaxDecompressedBytes,
        onBytesRead: ((UInt64) -> Void)? = nil,
        _ body: (Data) -> Bool
    ) -> Bool {
        guard maxLineBytes > 0 else { return false }
        var remainder = Data()
        var droppingLine = false
        var totalBytes: UInt64 = 0
        defer { onBytesRead?(totalBytes) }

        func processChunk(_ chunk: Data) -> Bool {
            totalBytes &+= UInt64(chunk.count)
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let nl = chunk[start...].firstIndex(of: 0x0A)
                let end = nl ?? chunk.endIndex
                let span = end - start
                if droppingLine {
                    if let nl {
                        droppingLine = false
                        start = nl + 1
                    } else {
                        start = end
                    }
                    continue
                }
                if let nl {
                    let keep: Bool
                    if remainder.isEmpty {
                        if span > maxLineBytes {
                            keep = true
                        } else {
                            keep = span == 0 || autoreleasepool { body(chunk[start..<end]) }
                        }
                    } else if span > maxLineBytes - remainder.count {
                        remainder = Data()
                        keep = true
                    } else {
                        remainder.append(chunk[start..<end])
                        keep = autoreleasepool { body(remainder) }
                        remainder = Data()
                    }
                    if !keep { return false }
                    start = nl + 1
                } else {
                    if span > maxLineBytes - remainder.count {
                        remainder = Data()
                        droppingLine = true
                    } else {
                        remainder.append(chunk[start..<end])
                    }
                    start = end
                }
            }
            return true
        }

        if Zstd.isCompressed(url) {
            guard let stream = Zstd.Stream(url: url, maxOutputBytes: maxDecompressedBytes) else { return false }
            while true {
                let piece: Data?
                do { piece = try stream.next() } catch { return false }
                guard let chunk = piece else { break }
                if !processChunk(chunk) { return false }
            }
            if !droppingLine, !remainder.isEmpty { return autoreleasepool { body(remainder) } }
            return true
        }
        guard let handle = fileOpener(url) else { return false }
        defer { try? handle.close() }
        let readChunk = max(1, chunkSize)
        while true {
            let next: Data?
            do { next = try autoreleasepool(invoking: { try handle.read(upToCount: readChunk) }) }
            catch { return false }
            guard let chunk = next, !chunk.isEmpty else { break }
            if !processChunk(chunk) { return false }
        }
        if !droppingLine, !remainder.isEmpty { return autoreleasepool { body(remainder) } }
        return true
    }

    public static func firstLine(of url: URL, maxBytes: Int = 256 * 1024) -> Data? {
        guard maxBytes > 0 else { return nil }
        if Zstd.isCompressed(url) {
            let streamCap = UInt64(maxBytes) + UInt64(Zstd.chunk) + UInt64(Zstd.maxBlock)
            guard let stream = Zstd.Stream(url: url, maxOutputBytes: streamCap, checkFrameContentSize: false) else { return nil }
            var out = Data()
            while out.count < maxBytes {
                guard let piece = (try? stream.next()) ?? nil else { break }
                let remaining = maxBytes - out.count
                if let nl = piece.firstIndex(of: 0x0A) {
                    let take = min(nl - piece.startIndex, remaining)
                    let end = piece.index(piece.startIndex, offsetBy: take)
                    out.append(piece[..<end])
                    return out
                }
                out.append(piece.prefix(remaining))
            }
            return out.isEmpty ? nil : out
        }
        guard let handle = fileOpener(url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxBytes), !data.isEmpty else { return nil }
        if let nl = data.firstIndex(of: 0x0A) { return Data(data[..<nl]) }
        return data
    }

    public static func tail(of url: URL, bytes: Int) -> Data? {
        guard bytes > 0 else { return Data() }
        if Zstd.isCompressed(url) {
            guard let (data, total) = try? Zstd.suffix(of: url, count: bytes) else { return nil }
            if total > data.count, let nl = data.firstIndex(of: 0x0A) {
                return Data(data[data.index(after: nl)...])
            }
            return data
        }
        guard let handle = fileOpener(url) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        let window = bytes < Int.max ? UInt64(bytes) + 1 : UInt64(bytes)
        let start = end > window ? end - window : 0
        let maxRead = Int(min(window, UInt64(Int.max)))
        do {
            try handle.seek(toOffset: start)
            var data = Data()
            let step = min(maxRead, 1 << 20)
            while data.count < maxRead {
                let need = min(step, maxRead - data.count)
                let chunk = try autoreleasepool { try handle.read(upToCount: need) }
                guard let chunk, !chunk.isEmpty else { break }
                data.append(chunk)
            }
            if start > 0, let nl = data.firstIndex(of: 0x0A) {
                return Data(data[data.index(after: nl)...])
            }
            return data
        } catch {
            return nil
        }
    }

    // MARK: - Codex Replayed Prefix Boundary

    public static let codexReplayWindow: TimeInterval = 2

    public struct CodexReplayedPrefix: Sendable {
        private enum State: Sendable { case head, inPrefix(until: Date), over }
        private var state = State.head

        public init() {}

        public mutating func isReplayed(_ line: Data) -> Bool {
            switch state {
            case .over:
                return false
            case .head:
                state = .over
                guard let d = QuotaSupport.jsonObject(line), let p = d["payload"] as? [String: Any],
                      (p["parent_thread_id"] as? String)?.isEmpty == false || (p["forked_from_id"] as? String)?.isEmpty == false,
                      let m = QuotaReader.parseISO8601(p["timestamp"] as? String) else { return false }
                state = .inPrefix(until: m.addingTimeInterval(QuotaSupport.codexReplayWindow))
                return false
            case .inPrefix(let limit):
                if QuotaSupport.containsBytes(line, "\"inter_agent_communication_metadata\""),
                   QuotaSupport.jsonObject(line)?["type"] as? String == "inter_agent_communication_metadata" {
                    state = .over
                    return false
                }
                guard QuotaSupport.containsBytes(line, "\"token_count\"") || QuotaSupport.containsBytes(line, "\"rate_limits\""),
                      let d = QuotaSupport.jsonObject(line),
                      let ts = QuotaReader.parseISO8601(d["timestamp"] as? String) else { return false }
                guard ts <= limit else { state = .over; return false }
                return true
            }
        }
    }

    public static func codexReplayLimit(firstLine: Data?) -> Date? {
        guard let firstLine, let d = jsonObject(firstLine), let p = d["payload"] as? [String: Any],
              (p["parent_thread_id"] as? String)?.isEmpty == false || (p["forked_from_id"] as? String)?.isEmpty == false,
              let m = QuotaReader.parseISO8601(p["timestamp"] as? String) else { return nil }
        return m.addingTimeInterval(codexReplayWindow)
    }

    public static func codexReplayedPrefixEnd(in tail: Data, limit: Date) -> Data.Index {
        var end = tail.endIndex
        forEachLine(in: tail) { line in
            if containsBytes(line, "\"inter_agent_communication_metadata\""),
               jsonObject(line)?["type"] as? String == "inter_agent_communication_metadata" {
                end = line.startIndex
                return false
            }
            guard containsBytes(line, "\"token_count\"") || containsBytes(line, "\"rate_limits\""),
                  let d = jsonObject(line),
                  let ts = QuotaReader.parseISO8601(d["timestamp"] as? String) else { return true }
            if ts > limit { end = line.startIndex; return false }
            return true
        }
        return end
    }

    // MARK: - Semver & Version Extraction

    public static func extractVersion(from text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9_.])[vV]?(\d+\.\d+(?:\.\d+)*)(?![A-Za-z0-9_.])"#),
              let match = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    public static func version(_ actual: String, atLeast minimum: String) -> Bool {
        let aParts = actual.split(separator: ".", omittingEmptySubsequences: false)
        let mParts = minimum.split(separator: ".", omittingEmptySubsequences: false)
        let a = aParts.compactMap { Int($0) }
        let m = mParts.compactMap { Int($0) }
        guard !a.isEmpty, !m.isEmpty, a.count == aParts.count, m.count == mParts.count,
              a.allSatisfy({ $0 >= 0 }), m.allSatisfy({ $0 >= 0 }) else { return false }
        let count = max(a.count, m.count)
        for i in 0..<count {
            let av = i < a.count ? a[i] : 0
            let mv = i < m.count ? m[i] : 0
            if av != mv { return av > mv }
        }
        return true
    }

    // MARK: - Subprocess Helper

    public struct CommandResult: Sendable {
        public let status: Int32
        public let stdout: Data
        public let stderr: Data
        public let timedOut: Bool
        public var succeeded: Bool { status == 0 && !timedOut }
        public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
        public var stderrString: String { String(decoding: stderr, as: UTF8.self) }
    }

    private final class PipeDrain: @unchecked Sendable {
        private let handle: FileHandle
        private let maxBytes: Int
        private let queue = DispatchQueue(label: "quotapier.pipe.drain")
        private let eofGroup = DispatchGroup()
        private let cancelGroup = DispatchGroup()
        private var source: DispatchSourceRead?
        private var finished = false
        private var buffer = Data()

        init(handle: FileHandle, maxBytes: Int = 8 << 20) {
            self.handle = handle
            self.maxBytes = maxBytes
        }

        func start() {
            let fd = handle.fileDescriptor
            let flags = fcntl(fd, F_GETFL)
            if flags != -1 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
            eofGroup.enter()
            cancelGroup.enter()
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in
                self?.drainAvailable(fd: fd)
            }
            src.setCancelHandler { [weak self] in
                guard let self else { return }
                try? self.handle.close()
                self.cancelGroup.leave()
            }
            source = src
            src.resume()
        }

        private func drainAvailable(fd: Int32) {
            guard !finished else { return }
            var chunk = [UInt8](repeating: 0, count: 16_384)
            while true {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 {
                    let rem = max(0, maxBytes - buffer.count)
                    if rem > 0 { buffer.append(contentsOf: chunk.prefix(min(n, rem))) }
                } else if n == 0 {
                    finishOnQueue()
                    return
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                } else {
                    finishOnQueue()
                    return
                }
            }
        }

        private func finishOnQueue() {
            guard !finished else { return }
            finished = true
            eofGroup.leave()
            source?.cancel()
            source = nil
        }

        func finish(waitTimeout: TimeInterval = 2) -> Data {
            _ = eofGroup.wait(timeout: .now() + waitTimeout)
            queue.sync {
                finishOnQueue()
            }
            cancelGroup.wait()
            return queue.sync { buffer }
        }
    }

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    public static func runCommand(
        _ executable: String,
        _ args: [String],
        cwd: String = "/",
        env: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = 30
    ) async throws -> CommandResult {
        try Task.checkCancellation()
        let cancelFlag = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let result = try runCommandSync(
                            executable,
                            args,
                            cwd: cwd,
                            env: env,
                            timeout: timeout,
                            cancelFlag: cancelFlag
                        )
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    private static func runCommandSync(
        _ executable: String,
        _ args: [String],
        cwd: String,
        env: [String: String],
        timeout: TimeInterval,
        cancelFlag: CancelFlag
    ) throws -> CommandResult {
        if cancelFlag.isCancelled { throw CancellationError() }
        let safeTimeout = timeout.isFinite ? max(0.05, timeout) : 30
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.environment = env
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let outPipe = Pipe(), errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.standardInput = FileHandle.nullDevice
        try proc.run()
        let outDrain = PipeDrain(handle: outPipe.fileHandleForReading)
        let errDrain = PipeDrain(handle: errPipe.fileHandleForReading)
        outDrain.start()
        errDrain.start()
        let deadline = Date().addingTimeInterval(safeTimeout)
        var timedOut = false
        var cancelled = false
        while proc.isRunning {
            if cancelFlag.isCancelled {
                cancelled = true
                proc.terminate()
                Thread.sleep(forTimeInterval: 0.25)
                if proc.isRunning {
                    let pid = proc.processIdentifier
                    if pid > 0 { kill(pid, SIGKILL) }
                }
                break
            }
            if Date() > deadline {
                timedOut = true
                proc.terminate()
                Thread.sleep(forTimeInterval: 0.25)
                if proc.isRunning {
                    let pid = proc.processIdentifier
                    if pid > 0 { kill(pid, SIGKILL) }
                }
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        proc.waitUntilExit()
        if cancelled {
            _ = outDrain.finish(waitTimeout: 0)
            _ = errDrain.finish(waitTimeout: 0)
            throw CancellationError()
        }
        let drainDeadline = Date().addingTimeInterval(2)
        let out = outDrain.finish(waitTimeout: max(0, drainDeadline.timeIntervalSinceNow))
        let err = errDrain.finish(waitTimeout: max(0, drainDeadline.timeIntervalSinceNow))
        return CommandResult(status: proc.terminationStatus, stdout: out, stderr: err, timedOut: timedOut)
    }

    public static func which(_ name: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard !name.isEmpty else { return nil }
        let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        if name.contains("/") {
            let candidate = expandTilde(name, home: home)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir),
               !isDir.boolValue, FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
            return nil
        }
        let searchPath = environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        for rawDir in searchPath.split(separator: ":") {
            let dir = expandTilde(String(rawDir), home: home)
            let candidate = URL(fileURLWithPath: dir).appending(path: name).path
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir),
               !isDir.boolValue, FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}

// MARK: - Type-safe JSON dictionary accessors (internal to QuotaPierKit)

extension Dictionary where Key == String, Value == Any {
    func qpString(_ k: String) -> String? { self[k] as? String }
    private func qpIsBoolean(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }
    func qpBool(_ k: String) -> Bool? {
        guard let value = self[k], qpIsBoolean(value) else { return nil }
        return value as? Bool
    }
    func qpDouble(_ k: String) -> Double? {
        guard let value = self[k], type(of: value) != Bool.self, !qpIsBoolean(value) else { return nil }
        if let number = value as? Double { return number }
        if let number = value as? Int { return Double(number) }
        if let number = value as? Int64 { return Double(number) }
        if let number = value as? UInt64 { return Double(number) }
        if let number = value as? Float { return Double(number) }
        return nil
    }
    func qpDict(_ k: String) -> [String: Any]? { self[k] as? [String: Any] }
}
