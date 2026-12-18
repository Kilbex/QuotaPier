import Darwin
import Foundation

/// Zstandard decompression (RFC 8878), enabling QuotaPier to read compressed Codex `.jsonl.zst` rollouts natively.
///
/// Modern Codex releases compress inactive rollouts into `rollout-….jsonl.zst` alongside or in place of the plain
/// `.jsonl`. macOS does not ship a public Zstandard decoder in Compression, AppleArchive, or system `libarchive`, so
/// QuotaPier includes a pure-Swift RFC 8878 decoder with zero external dependencies.
///
/// Every conforming frame decodes, with two refusals: frames requiring an external dictionary and windows over 128 MiB
/// (matching `zstd`'s default memory limit). Content checksums (`XXH64`, low 32 bits) are verified when present.
///
/// Memory is bounded by the window: content streams out in pieces of about `chunk` bytes, and only the window's
/// worth of history is kept for matches reaching back into it.
public enum Zstd {
    private static let fileOpenerLock = NSLock()
    private nonisolated(unsafe) static var customFileOpener: (@Sendable (URL) -> FileHandle?)?

    public static var fileOpener: (@Sendable (URL) -> FileHandle?) {
        get {
            if let opener = fileOpenerLock.withLock({ customFileOpener }) {
                return opener
            }
            return { @Sendable (url: URL) -> FileHandle? in QuotaSupport.fileOpener(url) }
        }
        set { fileOpenerLock.withLock { customFileOpener = newValue } }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible, Sendable {
        /// The input ended inside a frame.
        case truncated
        /// The bytes are not zstd, or break the format.
        case corrupt(String)
        /// A conforming frame this decoder does not read.
        case unsupported(String)
        /// The file refused a read.
        case readFailed

        public var description: String {
            switch self {
            case .truncated: "the compressed data ends partway through a frame"
            case .corrupt(let why): "the compressed data is damaged (\(why))"
            case .unsupported(let why): "the data is compressed in a way QuotaPier does not read (\(why))"
            case .readFailed: "the compressed file could not be read"
            }
        }
    }

    public static let frameMagic: UInt32 = 0xFD2F_B528
    /// The largest window decoded, `zstd`'s own default limit (`ZSTD_WINDOWLOG_LIMIT_DEFAULT`, 2^27).
    public static let maxWindow = 128 << 20
    /// The largest block, compressed or not (`ZSTD_BLOCKSIZE_MAX`).
    public static let maxBlock = 128 << 10
    /// About how much content `Stream.next()` returns at a time.
    public static let chunk = 1 << 20
    /// Default upper bound on decompressed output bytes for bounded convenience helpers (512 MiB).
    public static let defaultMaxDecompressedBytes: UInt64 = 512 << 20

    /// Whether QuotaPier reads `url` through this decoder: by its `.zst` extension.
    public static func isCompressed(_ url: URL) -> Bool { url.pathExtension == "zst" }

    /// The whole content of every frame in `data` (bounded by `defaultMaxDecompressedBytes`).
    public static func decompress(_ data: Data) throws -> Data {
        try decompress(data, maxOutputBytes: defaultMaxDecompressedBytes)
    }

    /// The whole content of every frame in `data`, optionally bounded to `maxOutputBytes`.
    public static func decompress(_ data: Data, maxOutputBytes: UInt64?) throws -> Data {
        let stream = Stream(input: Input(data: data), maxOutputBytes: maxOutputBytes)
        var out = Data()
        while let piece = try stream.next() { out.append(piece) }
        return out
    }

    /// The end of the content of the file at `url`: its last `count` bytes, and the byte before them when there are more
    /// (which says whether the first of them starts a line), and how many bytes the content holds in all. There is no
    /// seeking to the end of a compressed file: all of it is decoded, and only this much of it is held.
    public static func suffix(of url: URL, count: Int, isCancelled: () -> Bool = { false }) throws -> (data: Data, total: Int) {
        try suffix(of: url, count: count, maxDecompressedBytes: defaultMaxDecompressedBytes, isCancelled: isCancelled)
    }

    /// The end of the content of the file at `url`, bounding total decompressed bytes to `maxDecompressedBytes`.
    public static func suffix(
        of url: URL,
        count: Int,
        maxDecompressedBytes: UInt64?,
        isCancelled: () -> Bool = { false }
    ) throws -> (data: Data, total: Int) {
        guard let stream = Stream(url: url, maxOutputBytes: maxDecompressedBytes) else { throw Failure.readFailed }
        // Nothing to trim against a budget too large to add to; such a read holds everything, as a forward read would.
        let keep = count <= 0 ? 0 : (count < Int.max / 4 ? count + 1 : Int.max)
        var kept = Data(), total = 0
        while let piece = try stream.next() {
            if isCancelled() { throw CancellationError() }
            total += piece.count
            if keep > 0 {
                kept.append(piece)
                // Copied, not sliced, so the bytes let go are freed: a slice of `Data` keeps all of its storage alive.
                if keep < Int.max, kept.count > 2 * keep + chunk { kept = Data(kept.suffix(keep)) }
            }
        }
        if keep == 0 { return (Data(), total) }
        return (total > count && keep < Int.max ? Data(kept.suffix(keep)) : kept, total)
    }

    /// The content size the first frame of the file at `url` declares, or nil when it declares none or the file does
    /// not start with a frame.
    public static func contentSize(of url: URL) -> UInt64? {
        guard let handle = Zstd.fileOpener(url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 18), head.count >= 6 else { return nil }
        let b = [UInt8](head)
        guard UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24 == frameMagic else { return nil }
        let descriptor = b[4]
        guard descriptor & 0x08 == 0 else { return nil }
        let single = descriptor & 0x20 != 0
        let fcsBytes = [single ? 1 : 0, 2, 4, 8][Int(descriptor >> 6)]
        guard fcsBytes > 0 else { return nil }
        let at = 5 + (single ? 0 : 1) + [0, 1, 2, 4][Int(descriptor & 3)]
        guard b.count >= at + fcsBytes else { return nil }
        var value: UInt64 = 0
        for i in 0..<fcsBytes { value |= UInt64(b[at + i]) << (8 * UInt64(i)) }
        return fcsBytes == 2 ? value + 256 : value
    }

    // MARK: - Input

    /// Compressed bytes, refilled from a file in large reads or held in memory.
    public final class Input {
        private var buffer: [UInt8]
        private var position = 0
        private var ended: Bool
        private let refill: () throws -> Data?
        /// Bytes taken so far, for progress.
        private(set) var consumed: UInt64 = 0

        public init(data: Data) {
            buffer = [UInt8](data)
            ended = true
            refill = { nil }
        }

        /// `refill` returns the next piece of the file, nil or empty at its end, and throws when the file refuses a read.
        public init(refill: @escaping () throws -> Data?) {
            buffer = []
            ended = false
            self.refill = refill
        }

        /// Whether `n` more bytes are there, reading the file as far as it takes to know.
        func has(_ n: Int) throws -> Bool {
            while buffer.count - position < n {
                if ended { return false }
                let more: Data?
                do { more = try autoreleasepool { try refill() } } catch { throw Failure.readFailed }
                guard let more, !more.isEmpty else { ended = true; return false }
                if position > 0 { buffer.removeSubrange(0..<position); position = 0 }
                buffer.append(contentsOf: more)
            }
            return true
        }

        var isAtEnd: Bool { get throws { try !has(1) } }

        func byte() throws -> UInt8 {
            guard try has(1) else { throw Failure.truncated }
            defer { position += 1; consumed += 1 }
            return buffer[position]
        }

        func littleEndian(_ count: Int) throws -> UInt64 {
            guard try has(count) else { throw Failure.truncated }
            var v: UInt64 = 0
            for i in 0..<count { v |= UInt64(buffer[position + i]) << (8 * UInt64(i)) }
            position += count; consumed += UInt64(count)
            return v
        }

        /// Copies the next `count` bytes to `destination`.
        func copy(_ count: Int, to destination: UnsafeMutablePointer<UInt8>) throws {
            guard count > 0 else { return }
            guard try has(count) else { throw Failure.truncated }
            buffer.withUnsafeBufferPointer { b in destination.update(from: b.baseAddress! + position, count: count) }
            position += count; consumed += UInt64(count)
        }

        /// Passes over the next `count` bytes without holding them all: a skippable frame may be gigabytes long.
        func skip(_ count: UInt64) throws {
            var left = count
            while left > 0 {
                guard try has(1) else { throw Failure.truncated }
                let step = Int(min(left, UInt64(buffer.count - position)))
                position += step; consumed += UInt64(step); left -= UInt64(step)
            }
        }
    }

    // MARK: - Bitstreams

    /// A bitstream read from its end towards its start, as every FSE and Huffman stream is (RFC 8878 §4.1). The
    /// memory past the stream's last byte must hold at least seven more readable bytes; the block buffers keep that slack.
    struct BackwardBits {
        let base: UnsafePointer<UInt8>
        /// Bits not yet read. Negative once a read has gone past the start, which only the end of the Huffman
        /// weights' stream is allowed to do, and which reads as zeros.
        var remaining: Int

        init(_ base: UnsafePointer<UInt8>, count: Int) throws {
            guard count > 0 else { throw Failure.corrupt("an empty bitstream") }
            let last = base[count - 1]
            guard last != 0 else { throw Failure.corrupt("a bitstream without its end mark") }
            self.base = base
            // The highest set bit of the last byte marks the end; it and the zeros above it are padding.
            remaining = count * 8 - 1 - last.leadingZeroBitCount
        }

        /// The next `n` bits (at most 56), most recent first, without taking them.
        @inline(__always) func peek(_ n: Int) -> UInt64 {
            if remaining >= n {
                let start = remaining - n
                let word = UnsafeRawPointer(base + (start >> 3)).loadUnaligned(as: UInt64.self).littleEndian
                return (word >> UInt64(start & 7)) & ((1 << UInt64(n)) &- 1)
            }
            guard remaining > 0 else { return 0 }
            let word = UnsafeRawPointer(base).loadUnaligned(as: UInt64.self).littleEndian
            return (word & ((1 << UInt64(remaining)) &- 1)) << UInt64(n - remaining)
        }

        @inline(__always) mutating func read(_ n: Int) -> UInt64 {
            let v = peek(n)
            remaining -= n
            return v
        }
    }

    /// A bitstream read from its start, little-endian, as an FSE table description is (§4.1.1). Like
    /// `BackwardBits`, it relies on readable slack past `count`.
    struct ForwardBits {
        let base: UnsafePointer<UInt8>
        let count: Int
        var position = 0

        @inline(__always) func peek(_ n: Int) -> UInt64 {
            let word = UnsafeRawPointer(base + (position >> 3)).loadUnaligned(as: UInt64.self).littleEndian
            return (word >> UInt64(position & 7)) & ((1 << UInt64(n)) &- 1)
        }

        @inline(__always) mutating func skip(_ n: Int) throws {
            position += n
            guard position <= count * 8 else { throw Failure.corrupt("an FSE table description runs past its block") }
        }

        mutating func read(_ n: Int) throws -> UInt64 {
            let v = peek(n)
            try skip(n)
            return v
        }

        var bytesUsed: Int { (position + 7) >> 3 }
    }

    // MARK: - FSE

    /// One state of an FSE decoding table.
    struct FSEState {
        var symbol: UInt8
        var bits: UInt8
        var base: UInt16
    }

    /// An FSE table description: the normalized count of each symbol from 0 to the last present one, and the
    /// accuracy log they are scaled to (§4.1.1).
    static func readDistribution(_ bits: inout ForwardBits, maxLog: Int, maxSymbols: Int) throws -> (counts: [Int16], log: Int) {
        let log = Int(try bits.read(4)) + 5
        guard log <= maxLog else { throw Failure.corrupt("an FSE accuracy log of \(log), over \(maxLog)") }
        var counts: [Int16] = []
        var remaining = (1 << log) + 1
        var threshold = 1 << log
        var width = log + 1
        var previousZero = false
        while remaining > 1 {
            if previousZero {
                // A zero count is followed by 2-bit repeat flags, each adding that many more zeros; 3 means another follows.
                var repeatCount = Int(try bits.read(2))
                while true {
                    guard counts.count + repeatCount <= maxSymbols else { throw Failure.corrupt("an FSE table with too many symbols") }
                    counts.append(contentsOf: repeatElement(0, count: repeatCount))
                    guard repeatCount == 3 else { break }
                    repeatCount = Int(try bits.read(2))
                }
            }
            guard counts.count < maxSymbols else { throw Failure.corrupt("an FSE table with too many symbols") }
            // Small values take one bit less (§4.1.1).
            let max = (2 * threshold - 1) - remaining
            var count: Int
            let low = Int(bits.peek(width - 1))
            if low < max {
                count = low
                try bits.skip(width - 1)
            } else {
                count = Int(bits.peek(width))
                if count >= threshold { count -= max }
                try bits.skip(width)
            }
            count -= 1
            remaining -= abs(count)
            counts.append(Int16(count))
            previousZero = count == 0
            while remaining < threshold { width -= 1; threshold >>= 1 }
        }
        guard remaining == 1 else { throw Failure.corrupt("an FSE distribution that does not add up") }
        return (counts, log)
    }

    /// The decoding table for a distribution (§4.1.1, "FSE Table Decoding").
    static func fseTable(_ counts: [Int16], log: Int) throws -> [FSEState] {
        let size = 1 << log
        var table = [FSEState](repeating: FSEState(symbol: 0, bits: 0, base: 0), count: size)
        var next = [Int](repeating: 0, count: counts.count)
        var high = size - 1
        // A "less than one" probability takes one cell, from the top down.
        for (s, c) in counts.enumerated() {
            if c == -1 {
                guard high >= 0 else { throw Failure.corrupt("an FSE distribution that does not fit its table") }
                table[high].symbol = UInt8(s)
                high -= 1
                next[s] = 1
            } else {
                next[s] = Int(c)
            }
        }
        let step = (size >> 1) + (size >> 3) + 3, mask = size - 1
        var position = 0
        for (s, c) in counts.enumerated() where c > 0 {
            guard high >= 0 else { throw Failure.corrupt("an FSE distribution that does not fit its table") }
            for _ in 0..<Int(c) {
                table[position].symbol = UInt8(s)
                repeat { position = (position + step) & mask } while position > high
            }
        }
        guard position == 0 else { throw Failure.corrupt("an FSE distribution that does not fill its table") }
        for u in 0..<size {
            let s = Int(table[u].symbol)
            let state = next[s]
            next[s] += 1
            let bits = log - (Int.bitWidth - 1 - state.leadingZeroBitCount)
            table[u].bits = UInt8(bits)
            table[u].base = UInt16((state << bits) - size)
        }
        return table
    }

    // MARK: - Huffman

    /// A Huffman decoding table: indexed by the next `maxBits` bits, each entry the symbol and the length of its code.
    struct Huffman {
        var entries: [UInt16]
        var maxBits: Int
    }

    /// The Huffman tree description at the start of a compressed literals section (§4.2.1), and its size.
    static func readHuffman(_ p: UnsafePointer<UInt8>, available: Int) throws -> (Huffman, size: Int) {
        guard available >= 1 else { throw Failure.corrupt("a Huffman tree description past its block") }
        let header = Int(p[0])
        var weights: [UInt8] = []
        let size: Int
        if header < 128 {
            // Weights compressed with FSE: two states, interleaved, until the stream runs out.
            size = 1 + header
            guard header > 0, size <= available else { throw Failure.corrupt("a Huffman tree description past its block") }
            var description = ForwardBits(base: p + 1, count: header)
            let (counts, log) = try readDistribution(&description, maxLog: 6, maxSymbols: 13)
            let table = try fseTable(counts, log: log)
            let used = description.bytesUsed
            guard used < header else { throw Failure.corrupt("Huffman weights with no stream") }
            var bits = try BackwardBits(p + 1 + used, count: header - used)
            var first = Int(bits.read(log)), second = Int(bits.read(log))
            guard bits.remaining >= 0 else { throw Failure.corrupt("Huffman weights stream too short") }
            while true {
                guard weights.count < 255 else { throw Failure.corrupt("too many Huffman weights") }
                weights.append(table[first].symbol)
                first = Int(table[first].base) + Int(bits.read(Int(table[first].bits)))
                if bits.remaining < 0 { weights.append(table[second].symbol); break }
                guard weights.count < 255 else { throw Failure.corrupt("too many Huffman weights") }
                weights.append(table[second].symbol)
                second = Int(table[second].base) + Int(bits.read(Int(table[second].bits)))
                if bits.remaining < 0 { weights.append(table[first].symbol); break }
            }
        } else {
            // Weights written directly, four bits each.
            let count = header - 127
            size = 1 + (count + 1) / 2
            guard size <= available else { throw Failure.corrupt("a Huffman tree description past its block") }
            for i in 0..<count {
                let b = p[1 + i / 2]
                weights.append(i % 2 == 0 ? b >> 4 : b & 0x0F)
            }
        }
        // The last symbol's weight is implied: the one that brings the total to the next power of two.
        var total = 0
        for w in weights {
            guard w <= 11 else { throw Failure.corrupt("a Huffman weight over 11") }
            if w > 0 { total += 1 << (Int(w) - 1) }
        }
        guard total > 0 else { throw Failure.corrupt("a Huffman tree with no symbols") }
        let maxBits = Int.bitWidth - total.leadingZeroBitCount
        guard maxBits <= 11 else { throw Failure.corrupt("a Huffman code over 11 bits") }
        let leftover = (1 << maxBits) - total
        guard leftover & (leftover - 1) == 0 else { throw Failure.corrupt("Huffman weights that do not complete a tree") }
        weights.append(UInt8(leftover.trailingZeroBitCount + 1))
        guard weights.count <= 256 else { throw Failure.corrupt("too many Huffman weights") }
        // Codes go out longest first; within one length, in symbol order (§4.2.1.3).
        var countByLength = [Int](repeating: 0, count: maxBits + 1)
        for w in weights where w > 0 { countByLength[maxBits + 1 - Int(w)] += 1 }
        var next = [Int](repeating: 0, count: maxBits + 1)
        var length = maxBits
        while length >= 1 {
            next[length - 1] = next[length] + countByLength[length] << (maxBits - length)
            length -= 1
        }
        guard next[0] == 1 << maxBits else { throw Failure.corrupt("Huffman weights that do not complete a tree") }
        var entries = [UInt16](repeating: 0, count: 1 << maxBits)
        for (s, w) in weights.enumerated() where w > 0 {
            let bits = maxBits + 1 - Int(w)
            let span = 1 << (maxBits - bits)
            let start = next[bits]
            for k in start..<(start + span) { entries[k] = UInt16(s) | UInt16(bits) << 8 }
            next[bits] += span
        }
        return (Huffman(entries: entries, maxBits: maxBits), size)
    }

    // MARK: - Sequences

    /// One state of a sequence decoding table: the FSE transition, and the baseline and extra bits of the code the
    /// state stands for, looked up once when the table is built rather than once per sequence.
    struct SequenceState {
        var value: UInt32
        var extraBits: UInt8
        var bits: UInt8
        var base: UInt16
    }

    struct SequenceTable {
        var states: [SequenceState]
        var log: Int
    }

    enum SequenceField {
        case literalLength, offset, matchLength

        var maxCode: Int {
            switch self { case .literalLength: 35; case .offset: 31; case .matchLength: 52 }
        }
        var maxLog: Int { self == .offset ? 8 : 9 }

        static let literalLengthBase: [UInt32] = [
            0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
            16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096,
            8192, 16384, 32768, 65536,
        ]
        static let literalLengthBits: [UInt8] = [
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12,
            13, 14, 15, 16,
        ]
        static let matchLengthBase: [UInt32] = [
            3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
            19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34,
            35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051,
            4099, 8195, 16387, 32771, 65539,
        ]
        static let matchLengthBits: [UInt8] = [
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11,
            12, 13, 14, 15, 16,
        ]

        func value(_ code: Int) -> (value: UInt32, extraBits: UInt8) {
            switch self {
            case .literalLength: (Self.literalLengthBase[code], Self.literalLengthBits[code])
            case .matchLength: (Self.matchLengthBase[code], Self.matchLengthBits[code])
            case .offset: (UInt32(1) << UInt32(code), UInt8(code))
            }
        }

        /// The predefined distributions (§3.1.1.3.2.2).
        var predefined: SequenceTable {
            switch self {
            case .literalLength: Zstd.predefinedLiteralLengths
            case .matchLength: Zstd.predefinedMatchLengths
            case .offset: Zstd.predefinedOffsets
            }
        }

        func table(_ fse: [FSEState], log: Int) -> SequenceTable {
            SequenceTable(states: fse.map { s in
                let (value, extra) = self.value(Int(s.symbol))
                return SequenceState(value: value, extraBits: extra, bits: s.bits, base: s.base)
            }, log: log)
        }
    }

    // Built from tables that are known to be valid, so `try!` cannot fire.
    static let predefinedLiteralLengths = SequenceField.literalLength.table(try! fseTable([
        4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1,
        2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1,
        -1, -1, -1, -1,
    ], log: 6), log: 6)
    static let predefinedMatchLengths = SequenceField.matchLength.table(try! fseTable([
        1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
        1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
        1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1,
        -1, -1, -1, -1, -1,
    ], log: 6), log: 6)
    static let predefinedOffsets = SequenceField.offset.table(try! fseTable([
        1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1,
        1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1,
    ], log: 5), log: 5)

    // MARK: - XXH64

    /// XXH64, for the checksum a frame may end with: its low 32 bits, of the frame's content, seed 0.
    struct XXH64 {
        static let p1: UInt64 = 0x9E37_79B1_85EB_CA87
        static let p2: UInt64 = 0xC2B2_AE3D_27D4_EB4F
        static let p3: UInt64 = 0x1656_67B1_9E37_79F9
        static let p4: UInt64 = 0x85EB_CA77_C2B2_AE63
        static let p5: UInt64 = 0x27D4_EB2F_1656_67C5

        private var v1: UInt64 = 0x9E37_79B1_85EB_CA87 &+ 0xC2B2_AE3D_27D4_EB4F
        private var v2: UInt64 = 0xC2B2_AE3D_27D4_EB4F
        private var v3: UInt64 = 0
        private var v4: UInt64 = 0 &- 0x9E37_79B1_85EB_CA87
        private var total: UInt64 = 0
        private var pending: [UInt8] = []

        @inline(__always) private static func rotl(_ x: UInt64, _ r: UInt64) -> UInt64 { (x << r) | (x >> (64 - r)) }
        @inline(__always) private static func round(_ acc: UInt64, _ input: UInt64) -> UInt64 { rotl(acc &+ input &* p2, 31) &* p1 }
        @inline(__always) private static func merge(_ acc: UInt64, _ value: UInt64) -> UInt64 { (acc ^ round(0, value)) &* p1 &+ p4 }
        @inline(__always) private static func load64(_ p: UnsafeRawPointer, _ i: Int) -> UInt64 { p.loadUnaligned(fromByteOffset: i, as: UInt64.self).littleEndian }

        mutating func update(_ bytes: UnsafeRawBufferPointer) {
            guard let base = bytes.baseAddress, bytes.count > 0 else { return }
            total &+= UInt64(bytes.count)
            var i = 0
            if !pending.isEmpty {
                let take = min(32 - pending.count, bytes.count)
                pending.append(contentsOf: UnsafeRawBufferPointer(start: base, count: take))
                i = take
                guard pending.count == 32 else { return }
                pending.withUnsafeBytes { p in stripe(p.baseAddress!, 0) }
                pending.removeAll(keepingCapacity: true)
            }
            while i + 32 <= bytes.count { stripe(base, i); i += 32 }
            if i < bytes.count { pending.append(contentsOf: UnsafeRawBufferPointer(start: base + i, count: bytes.count - i)) }
        }

        @inline(__always) private mutating func stripe(_ p: UnsafeRawPointer, _ i: Int) {
            v1 = Self.round(v1, Self.load64(p, i))
            v2 = Self.round(v2, Self.load64(p, i + 8))
            v3 = Self.round(v3, Self.load64(p, i + 16))
            v4 = Self.round(v4, Self.load64(p, i + 24))
        }

        func digest() -> UInt64 {
            var h: UInt64
            if total >= 32 {
                h = Self.rotl(v1, 1) &+ Self.rotl(v2, 7) &+ Self.rotl(v3, 12) &+ Self.rotl(v4, 18)
                h = Self.merge(h, v1); h = Self.merge(h, v2); h = Self.merge(h, v3); h = Self.merge(h, v4)
            } else {
                h = Self.p5
            }
            h &+= total
            pending.withUnsafeBytes { raw in
                let p = raw.baseAddress
                var i = 0
                while i + 8 <= raw.count { h = Self.rotl(h ^ Self.round(0, Self.load64(p!, i)), 27) &* Self.p1 &+ Self.p4; i += 8 }
                if i + 4 <= raw.count {
                    h = Self.rotl(h ^ (UInt64(p!.loadUnaligned(fromByteOffset: i, as: UInt32.self).littleEndian) &* Self.p1), 23) &* Self.p2 &+ Self.p3
                    i += 4
                }
                while i < raw.count { h = Self.rotl(h ^ (UInt64(raw[i]) &* Self.p5), 11) &* Self.p1; i += 1 }
            }
            h ^= h >> 33; h = h &* Self.p2
            h ^= h >> 29; h = h &* Self.p3
            h ^= h >> 32
            return h
        }
    }

    // MARK: - The decoder

    /// Decodes frame after frame from an `Input`, handing out the content in pieces.
    public final class Stream {
        private let input: Input
        /// The window's history followed by the content not yet handed out.
        private var window: UnsafeMutablePointer<UInt8>
        private var windowCapacity = 0
        private var end = 0
        private var emitted = 0
        /// One compressed block, with slack past its end for the bit readers' 8-byte loads.
        private let block = UnsafeMutablePointer<UInt8>.allocate(capacity: Zstd.maxBlock + 16)
        private let literals = UnsafeMutablePointer<UInt8>.allocate(capacity: Zstd.maxBlock + 16)

        // The frame being decoded; `inFrame` is false between frames.
        private var inFrame = false
        private var windowSize = 0
        private var blockLimit = 0
        private var contentSize: UInt64?
        private var produced: UInt64 = 0
        private var totalProduced: UInt64 = 0
        private let maxOutputBytes: UInt64?
        private let checkFrameContentSize: Bool
        private var terminalError: Error?
        private var checksum: XXH64?
        private var repeats = (1, 4, 8)
        private var huffman: Huffman?
        private var literalLengths: SequenceTable?
        private var offsets: SequenceTable?
        private var matchLengths: SequenceTable?

        public init(input: Input, maxOutputBytes: UInt64? = nil, checkFrameContentSize: Bool = true) {
            self.input = input
            self.maxOutputBytes = maxOutputBytes
            self.checkFrameContentSize = checkFrameContentSize
            window = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
            block.initialize(repeating: 0, count: Zstd.maxBlock + 16)
            literals.initialize(repeating: 0, count: Zstd.maxBlock + 16)
        }

        /// The file at `url`, read 1 MiB at a time. Nil when it cannot be opened.
        public convenience init?(url: URL, maxOutputBytes: UInt64? = nil, checkFrameContentSize: Bool = true) {
            guard let handle = Zstd.fileOpener(url) else { return nil }
            self.init(
                input: Input(refill: { [handle] in try handle.read(upToCount: 1 << 20) }),
                maxOutputBytes: maxOutputBytes,
                checkFrameContentSize: checkFrameContentSize
            )
            closeInput = { try? handle.close() }
        }

        private var closeInput: (() -> Void)?

        deinit {
            closeInput?()
            window.deallocate()
            block.deallocate()
            literals.deallocate()
        }

        /// Compressed bytes taken so far.
        public var consumed: UInt64 { input.consumed }

        private var pending = Data()
        private var pendingOffset = 0

        /// Up to `count` bytes of content into `buffer`, as `read(2)` fills one: how many, 0 at the end, -1 when the file
        /// refused a read or the data is damaged. For a reader written against a file descriptor.
        public func read(into buffer: UnsafeMutableRawPointer, count: Int) -> Int {
            guard count > 0 else { return 0 }
            while pendingOffset == pending.count {
                do {
                    guard let piece = try next() else { return 0 }
                    pending = piece
                    pendingOffset = 0
                } catch {
                    return -1
                }
            }
            let n = min(count, pending.count - pendingOffset)
            pending.withUnsafeBytes { buffer.copyMemory(from: $0.baseAddress! + pendingOffset, byteCount: n) }
            pendingOffset += n
            return n
        }

        /// The next piece of content, about `Zstd.chunk` bytes or the rest of a frame; nil after the last frame.
        public func next() throws -> Data? {
            if let terminalError { throw terminalError }
            do {
                while true {
                    if !inFrame {
                        guard try !input.isAtEnd else { return nil }
                        try beginFrame()
                        continue
                    }
                    if end + Zstd.chunk + Zstd.maxBlock > windowCapacity { slide() }
                    var frameEnded = false
                    while end - emitted < Zstd.chunk {
                        if try decodeBlock() { frameEnded = true; break }
                    }
                    if frameEnded { try endFrame() }
                    guard end > emitted else { continue }
                    let piece = Data(bytes: window + emitted, count: end - emitted)
                    emitted = end
                    return piece
                }
            } catch {
                terminalError = error
                inFrame = false
                closeInput?()
                closeInput = nil
                throw error
            }
        }

        private func beginFrame() throws {
            let magic = UInt32(try input.littleEndian(4))
            if magic & 0xFFFF_FFF0 == 0x184D_2A50 {
                // A skippable frame: its length, then that much to pass over.
                try input.skip(try input.littleEndian(4))
                return
            }
            guard magic == Zstd.frameMagic else { throw Failure.corrupt("no zstd frame where one should start") }
            let descriptor = try input.byte()
            guard descriptor & 0x08 == 0 else { throw Failure.corrupt("a reserved frame header bit is set") }
            let single = descriptor & 0x20 != 0
            var size = 0
            if !single {
                let w = try input.byte()
                let log = 10 + Int(w >> 3)
                guard log <= 31 else { throw Failure.unsupported("a window of 2^\(log) bytes") }
                size = (1 << log) + ((1 << log) >> 3) * Int(w & 7)
            }
            let dictionary = try input.littleEndian([0, 1, 2, 4][Int(descriptor & 3)])
            guard dictionary == 0 else { throw Failure.unsupported("a frame that needs dictionary \(dictionary)") }
            let fcsBytes = [single ? 1 : 0, 2, 4, 8][Int(descriptor >> 6)]
            if fcsBytes > 0 {
                let raw = try input.littleEndian(fcsBytes)
                contentSize = fcsBytes == 2 ? raw + 256 : raw
            } else {
                contentSize = nil
            }
            if checkFrameContentSize, let limit = maxOutputBytes, let contentSize,
               contentSize > limit || totalProduced > limit - contentSize {
                throw Failure.unsupported("decompressed output exceeds \(limit) bytes")
            }
            if single {
                guard let contentSize, contentSize <= UInt64(Zstd.maxWindow) else { throw Failure.unsupported("a single segment over \(Zstd.maxWindow >> 20) MiB") }
                size = Int(contentSize)
            }
            guard size <= Zstd.maxWindow else { throw Failure.unsupported("a window of \(size) bytes") }
            windowSize = size
            blockLimit = min(size, Zstd.maxBlock)
            let needed = size + Zstd.chunk + Zstd.maxBlock
            if needed > windowCapacity {
                window.deallocate()
                window = UnsafeMutablePointer<UInt8>.allocate(capacity: needed)
                windowCapacity = needed
            }
            // A new frame shares no history, tables or repeat offsets with the one before it.
            end = 0; emitted = 0; hashed = 0; produced = 0
            checksum = descriptor & 0x04 != 0 ? XXH64() : nil
            repeats = (1, 4, 8)
            huffman = nil; literalLengths = nil; offsets = nil; matchLengths = nil
            inFrame = true
        }

        private func endFrame() throws {
            inFrame = false
            if var hash = checksum {
                hash.update(UnsafeRawBufferPointer(start: window + hashed, count: end - hashed))
                hashed = end
                let expected = UInt32(try input.littleEndian(4))
                guard UInt32(truncatingIfNeeded: hash.digest()) == expected else { throw Failure.corrupt("a content checksum that does not match") }
            }
            if let contentSize, produced != contentSize { throw Failure.corrupt("a frame whose content is not the size its header gives") }
        }

        /// Where the checksum has reached in `window`.
        private var hashed = 0

        /// Keeps the window's worth of history at the front of the buffer. Called only once everything decoded has been
        /// handed out, so nothing after the history is pending.
        private func slide() {
            hashChecked()
            let keep = min(end, windowSize)
            if end > keep, keep > 0 { Darwin.memmove(window, window + (end - keep), keep) }
            end = keep; emitted = keep; hashed = keep
        }

        private func hashChecked() {
            guard checksum != nil, end > hashed else { return }
            checksum!.update(UnsafeRawBufferPointer(start: window + hashed, count: end - hashed))
            hashed = end
        }

        /// Decodes one block onto the end of the window. True when it was the frame's last.
        private func decodeBlock() throws -> Bool {
            let header = Int(try input.littleEndian(3))
            let last = header & 1 != 0
            let size = header >> 3
            guard size <= blockLimit else { throw Failure.corrupt("a block of \(size) bytes, over the \(blockLimit) the frame allows") }
            let start = end
            switch (header >> 1) & 3 {
            case 0:
                try input.copy(size, to: window + end)
                end += size
            case 1:
                let b = try input.byte()
                (window + end).update(repeating: b, count: size)
                end += size
            case 2:
                try input.copy(size, to: block)
                (block + size).update(repeating: 0, count: 16)
                try decodeCompressed(size)
            default:
                throw Failure.corrupt("a block of the reserved type")
            }
            let delta = UInt64(end - start)
            produced += delta
            if let limit = maxOutputBytes, delta > limit || totalProduced > limit - delta {
                throw Failure.unsupported("decompressed output exceeds \(limit) bytes")
            }
            totalProduced += delta
            if let contentSize, produced > contentSize { throw Failure.corrupt("more content than the frame header gives") }
            if checksum != nil, end - hashed >= Zstd.chunk { hashChecked() }
            return last
        }

        // MARK: Compressed blocks

        private func decodeCompressed(_ size: Int) throws {
            let (literalCount, literalsSize) = try decodeLiterals(size)
            var at = literalsSize
            guard at < size else { throw Failure.corrupt("a compressed block with no sequences section") }
            // Number_of_Sequences, then the three compression modes (§3.1.1.3.2.1).
            var count = Int(block[at])
            at += 1
            if count == 0 {
                guard at == size else { throw Failure.corrupt("data after a block's last section") }
                try appendLiterals(0, literalCount)
                return
            }
            if count == 255 {
                guard at + 2 <= size else { throw Failure.corrupt("a sequences header past its block") }
                count = Int(block[at]) + Int(block[at + 1]) << 8 + 0x7F00
                at += 2
            } else if count >= 128 {
                guard at + 1 <= size else { throw Failure.corrupt("a sequences header past its block") }
                count = (count - 128) << 8 + Int(block[at])
                at += 1
            }
            guard at < size else { throw Failure.corrupt("a sequences header past its block") }
            let modes = block[at]
            at += 1
            guard modes & 3 == 0 else { throw Failure.corrupt("reserved sequence mode bits are set") }
            literalLengths = try sequenceTable(.literalLength, mode: Int(modes >> 6), previous: literalLengths, at: &at, size: size)
            offsets = try sequenceTable(.offset, mode: Int(modes >> 4) & 3, previous: offsets, at: &at, size: size)
            matchLengths = try sequenceTable(.matchLength, mode: Int(modes >> 2) & 3, previous: matchLengths, at: &at, size: size)
            guard at < size else { throw Failure.corrupt("a block with sequences but no bitstream") }
            try execute(count, literalCount: literalCount, stream: at, size: size)
        }

        /// The literals section (§3.1.1.3.1), decoded into `literals`: how many there are and how many bytes it took.
        private func decodeLiterals(_ size: Int) throws -> (count: Int, size: Int) {
            guard size >= 1 else { throw Failure.corrupt("an empty compressed block") }
            let b0 = Int(block[0])
            let type = b0 & 3, format = (b0 >> 2) & 3
            if type < 2 {
                // Raw or RLE.
                let headerSize: Int, count: Int
                switch format {
                case 1:
                    guard size >= 2 else { throw Failure.corrupt("a literals header past its block") }
                    headerSize = 2; count = b0 >> 4 + Int(block[1]) << 4
                case 3:
                    guard size >= 3 else { throw Failure.corrupt("a literals header past its block") }
                    headerSize = 3; count = b0 >> 4 + Int(block[1]) << 4 + Int(block[2]) << 12
                default:
                    headerSize = 1; count = b0 >> 3
                }
                guard count <= blockLimit else { throw Failure.corrupt("more literals than a block holds") }
                if type == 0 {
                    guard headerSize + count <= size else { throw Failure.corrupt("raw literals past their block") }
                    literals.update(from: block + headerSize, count: count)
                    return (count, headerSize + count)
                }
                guard headerSize + 1 <= size else { throw Failure.corrupt("RLE literals past their block") }
                literals.update(repeating: block[headerSize], count: count)
                return (count, headerSize + 1)
            }
            // Huffman-coded, with a new tree (2) or the previous one (3).
            let headerSize: Int, streams: Int, count: Int, compressed: Int
            switch format {
            case 0, 1:
                guard size >= 3 else { throw Failure.corrupt("a literals header past its block") }
                let h = b0 | Int(block[1]) << 8 | Int(block[2]) << 16
                headerSize = 3; streams = format == 0 ? 1 : 4
                count = (h >> 4) & 0x3FF; compressed = (h >> 14) & 0x3FF
            case 2:
                guard size >= 4 else { throw Failure.corrupt("a literals header past its block") }
                let h = b0 | Int(block[1]) << 8 | Int(block[2]) << 16 | Int(block[3]) << 24
                headerSize = 4; streams = 4
                count = (h >> 4) & 0x3FFF; compressed = (h >> 18) & 0x3FFF
            default:
                guard size >= 5 else { throw Failure.corrupt("a literals header past its block") }
                let h = b0 | Int(block[1]) << 8 | Int(block[2]) << 16 | Int(block[3]) << 24 | Int(block[4]) << 32
                headerSize = 5; streams = 4
                count = (h >> 4) & 0x3FFFF; compressed = (h >> 22) & 0x3FFFF
            }
            guard count <= blockLimit else { throw Failure.corrupt("more literals than a block holds") }
            guard headerSize + compressed <= size else { throw Failure.corrupt("compressed literals past their block") }
            var at = headerSize, left = compressed
            if type == 2 {
                let (tree, used) = try readHuffman(block + at, available: left)
                huffman = tree
                at += used; left -= used
            }
            guard let huffman else { throw Failure.corrupt("literals that reuse a Huffman tree no block has given") }
            try huffman.entries.withUnsafeBufferPointer { table in
                let entries = table.baseAddress!
                if streams == 1 {
                    try Self.huffmanStream(entries, maxBits: huffman.maxBits, block + at, count: left, into: literals, symbols: count)
                    return
                }
                guard left >= 10, count >= 6 else { throw Failure.corrupt("four Huffman streams too short to split") }
                let s1 = Int(block[at]) | Int(block[at + 1]) << 8
                let s2 = Int(block[at + 2]) | Int(block[at + 3]) << 8
                let s3 = Int(block[at + 4]) | Int(block[at + 5]) << 8
                let s4 = left - 6 - s1 - s2 - s3
                guard s4 > 0 else { throw Failure.corrupt("a Huffman jump table past its literals") }
                let segment = (count + 3) / 4
                guard 3 * segment <= count else { throw Failure.corrupt("four Huffman streams too short to split") }
                var p = block + at + 6
                var b1 = try BackwardBits(p, count: s1)
                p += s1
                var b2 = try BackwardBits(p, count: s2)
                p += s2
                var b3 = try BackwardBits(p, count: s3)
                p += s3
                var b4 = try BackwardBits(p, count: s4)
                let o1 = literals, o2 = literals + segment, o3 = literals + 2 * segment, o4 = literals + 3 * segment
                let maxBits = huffman.maxBits, last = count - 3 * segment
                // The four streams are independent, so they are decoded side by side, a symbol of each per step: one
                // stream at a time left every lookup waiting on the one before it, and decoded a third as fast.
                for i in 0..<last {
                    let e1 = entries[Int(b1.peek(maxBits))], e2 = entries[Int(b2.peek(maxBits))]
                    let e3 = entries[Int(b3.peek(maxBits))], e4 = entries[Int(b4.peek(maxBits))]
                    o1[i] = UInt8(truncatingIfNeeded: e1); b1.remaining -= Int(e1 >> 8)
                    o2[i] = UInt8(truncatingIfNeeded: e2); b2.remaining -= Int(e2 >> 8)
                    o3[i] = UInt8(truncatingIfNeeded: e3); b3.remaining -= Int(e3 >> 8)
                    o4[i] = UInt8(truncatingIfNeeded: e4); b4.remaining -= Int(e4 >> 8)
                }
                // The first three streams hold up to three symbols more than the fourth.
                for i in last..<segment {
                    let e1 = entries[Int(b1.peek(maxBits))], e2 = entries[Int(b2.peek(maxBits))], e3 = entries[Int(b3.peek(maxBits))]
                    o1[i] = UInt8(truncatingIfNeeded: e1); b1.remaining -= Int(e1 >> 8)
                    o2[i] = UInt8(truncatingIfNeeded: e2); b2.remaining -= Int(e2 >> 8)
                    o3[i] = UInt8(truncatingIfNeeded: e3); b3.remaining -= Int(e3 >> 8)
                }
                guard b1.remaining == 0, b2.remaining == 0, b3.remaining == 0, b4.remaining == 0 else {
                    throw Failure.corrupt("a Huffman stream that does not end where its symbols do")
                }
            }
            return (count, headerSize + compressed)
        }

        /// One Huffman stream, which must yield exactly `symbols` symbols and be read to its first bit doing it.
        private static func huffmanStream(_ entries: UnsafePointer<UInt16>, maxBits: Int, _ p: UnsafePointer<UInt8>, count: Int,
                                          into out: UnsafeMutablePointer<UInt8>, symbols: Int) throws {
            var bits = try BackwardBits(p, count: count)
            for i in 0..<symbols {
                let entry = entries[Int(bits.peek(maxBits))]
                out[i] = UInt8(truncatingIfNeeded: entry)
                bits.remaining -= Int(entry >> 8)
            }
            guard bits.remaining == 0 else { throw Failure.corrupt("a Huffman stream that does not end where its symbols do") }
        }

        /// The table one of the three sequence fields is decoded with in this block (§3.1.1.3.2.1).
        private func sequenceTable(_ field: SequenceField, mode: Int, previous: SequenceTable?, at: inout Int, size: Int) throws -> SequenceTable {
            switch mode {
            case 0:
                return field.predefined
            case 1:
                guard at < size else { throw Failure.corrupt("an RLE sequence code past its block") }
                let code = Int(block[at])
                at += 1
                guard code <= field.maxCode else { throw Failure.corrupt("a sequence code of \(code), over \(field.maxCode)") }
                let (value, extra) = field.value(code)
                return SequenceTable(states: [SequenceState(value: value, extraBits: extra, bits: 0, base: 0)], log: 0)
            case 2:
                var bits = ForwardBits(base: block + at, count: size - at)
                let (counts, log) = try readDistribution(&bits, maxLog: field.maxLog, maxSymbols: field.maxCode + 1)
                at += bits.bytesUsed
                return field.table(try fseTable(counts, log: log), log: log)
            default:
                guard let previous else { throw Failure.corrupt("a sequence table that repeats one no block has given") }
                return previous
            }
        }

        /// Decodes the sequences and carries each out at once: its literals, then its match (§3.1.1.4, §3.1.2).
        private func execute(_ count: Int, literalCount: Int, stream: Int, size: Int) throws {
            guard let ll = literalLengths, let of = offsets, let ml = matchLengths else { throw Failure.corrupt("a sequence table is missing") }
            var bits = try BackwardBits(block + stream, count: size - stream)
            let blockStart = end, blockEnd = end + blockLimit
            var literal = 0
            var (rep1, rep2, rep3) = repeats
            try ll.states.withUnsafeBufferPointer { llp in
                try of.states.withUnsafeBufferPointer { ofp in
                    try ml.states.withUnsafeBufferPointer { mlp in
                        var llState = Int(bits.read(ll.log)), ofState = Int(bits.read(of.log)), mlState = Int(bits.read(ml.log))
                        for i in 0..<count {
                            let o = ofp[ofState], m = mlp[mlState], l = llp[llState]
                            // Offset first, then the match length, then the literals length (§3.1.1.3.2.1.1).
                            let offsetValue = Int(o.value) + Int(bits.read(Int(o.extraBits)))
                            let matchLength = Int(m.value) + Int(bits.read(Int(m.extraBits)))
                            let literalLength = Int(l.value) + Int(bits.read(Int(l.extraBits)))
                            if i + 1 < count {
                                llState = Int(l.base) + Int(bits.read(Int(l.bits)))
                                mlState = Int(m.base) + Int(bits.read(Int(m.bits)))
                                ofState = Int(o.base) + Int(bits.read(Int(o.bits)))
                            }
                            // Repeat offsets (§3.1.2.5): 1–3 name one of the last three, shifted by one when there
                            // are no literals.
                            let offset: Int
                            if offsetValue > 3 {
                                offset = offsetValue - 3
                                rep3 = rep2; rep2 = rep1; rep1 = offset
                            } else {
                                let index = offsetValue - 1 + (literalLength == 0 ? 1 : 0)
                                switch index {
                                case 0: offset = rep1
                                case 1: offset = rep2; rep2 = rep1; rep1 = offset
                                case 2: offset = rep3; rep3 = rep2; rep2 = rep1; rep1 = offset
                                default: offset = rep1 - 1; rep3 = rep2; rep2 = rep1; rep1 = offset
                                }
                            }
                            guard literal + literalLength <= literalCount else { throw Failure.corrupt("a sequence with more literals than the block has") }
                            guard end + literalLength + matchLength <= blockEnd else { throw Failure.corrupt("a block that decodes to more than its limit") }
                            (window + end).update(from: literals + literal, count: literalLength)
                            end += literalLength
                            literal += literalLength
                            guard offset > 0, offset <= end, offset <= windowSize else { throw Failure.corrupt("a match that reaches back past the window") }
                            let source = window + (end - offset), target = window + end
                            if offset >= matchLength {
                                target.update(from: source, count: matchLength)
                            } else {
                                // A match longer than its distance repeats the last `offset` bytes. Each copy from
                                // `source` doubles the run already written, so every copy is of bytes already there.
                                var copied = 0
                                while copied < matchLength {
                                    let n = min(offset + copied, matchLength - copied)
                                    (target + copied).update(from: source, count: n)
                                    copied += n
                                }
                            }
                            end += matchLength
                        }
                    }
                }
            }
            guard bits.remaining == 0 else { throw Failure.corrupt("a sequences bitstream that does not end where its sequences do") }
            repeats = (rep1, rep2, rep3)
            guard end - blockStart + (literalCount - literal) <= blockLimit else { throw Failure.corrupt("a block that decodes to more than its limit") }
            try appendLiterals(literal, literalCount)
        }

        private func appendLiterals(_ from: Int, _ to: Int) throws {
            (window + end).update(from: literals + from, count: to - from)
            end += to - from
        }
    }
}
