import Darwin
import Foundation
import QuotaPierKit

@main
struct QuotaPierMain {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        let args = Array(CommandLine.arguments.dropFirst())
        guard let first = args.first else {
            await runStatus([])
            exit(0)
        }
        switch first {
        case "-h", "--help", "help":
            printUsage()
            exit(0)
        case "-V", "--version", "version":
            print("\(QuotaPierBuildInfo.cliName) \(QuotaPierBuildInfo.version)")
            exit(0)
        case "status":
            await runStatus(Array(args.dropFirst()))
        case "demo":
            runDemo(Array(args.dropFirst()))
        case "history":
            await runHistory(Array(args.dropFirst()))
        case "check-alerts":
            await runAlerts(Array(args.dropFirst()))
        case "price":
            runPrice(Array(args.dropFirst()))
        default:
            if first.hasPrefix("-") {
                await runStatus(args)
            } else {
                failUsage("Unknown command: \(first)")
            }
        }
    }

    // MARK: - Commands

    private static func runDemo(_ args: [String]) {
        let opts = parseOptions(args, allowed: [.compact, .json])
        if opts.help { printUsage(); return }
        if !opts.positional.isEmpty {
            failUsage("Unexpected argument for demo: \(opts.positional[0])")
        }
        if opts.compact && opts.json {
            failUsage("Options --compact and --json cannot be used together.")
        }
        let now = Date()
        let report = QuotaDemo.makeReport(now: now)
        if opts.json {
            emitJSON(report)
            return
        }
        if opts.compact {
            print(compactLine(report.snapshot, now: now))
            return
        }
        print("QuotaPier \(QuotaPierBuildInfo.version) — offline demo (reads no user files)")
        print("")
        printSnapshotTable(report.snapshot, now: now)
        if !report.alerts.deliver.isEmpty {
            print("\nTriggered alerts:")
            for notice in report.alerts.deliver {
                print("  [\(notice.kind.rawValue.uppercased())] \(notice.title) — \(notice.body)")
            }
        }
        if let cost = report.sampleCostUSD {
            print("\nSample API-rate estimate (claude-opus-5-5, 50K in / 8K out / 250K cache read / 20K cache write): \(formatUSD(cost))")
        }
    }

    private static func runStatus(_ args: [String]) async {
        let opts = parseOptions(args, allowed: [.agent, .antigravity, .cachedAntigravity, .compact, .json])
        if opts.help { printUsage(); return }
        if !opts.positional.isEmpty {
            failUsage("Unexpected argument for status: \(opts.positional[0])")
        }
        if opts.compact && opts.json {
            failUsage("Options --compact and --json cannot be used together.")
        }
        if opts.liveAntigravity && opts.cachedAntigravity {
            failUsage("Options --antigravity and --cached-antigravity cannot be used together.")
        }
        let now = Date()
        let snap = await readSnapshot(opts: opts, now: now)

        if opts.json {
            emitJSON(snap)
            return
        }
        if opts.compact {
            print(compactLine(snap, now: now))
            return
        }
        if snap.windows.isEmpty {
            print("No local quota windows found.")
            if !snap.expiredWindows.isEmpty {
                let expired = snap.expiredWindows.map(sanitizeTerminal).joined(separator: ", ")
                print("Expired cached windows: \(expired)")
            }
            print("Tip: run `quotapier demo` for an offline preview, or pass `--antigravity` to query `agy /usage`.")
            return
        }
        printSnapshotTable(snap, now: now)
        if !snap.expiredWindows.isEmpty {
            let expired = snap.expiredWindows.map(sanitizeTerminal).joined(separator: ", ")
            print("\nExpired (dropped): \(expired)")
        }
    }

    private static func runHistory(_ args: [String]) async {
        let opts = parseOptions(args, allowed: [.agent, .harvest, .store, .json])
        if opts.help { printUsage(); return }
        if !opts.positional.isEmpty {
            failUsage("Unexpected argument for history: \(opts.positional[0])")
        }
        let store: QuotaHistory
        if let storePath = opts.storePath {
            let url = URL(fileURLWithPath: QuotaSupport.expandTilde(storePath))
            if QuotaSupport.isDirectory(url) {
                failUsage("Path for --store is a directory, expected a file path: \(storePath)")
            }
            store = QuotaHistory(file: url)
        } else {
            store = QuotaHistory.shared
        }
        let now = Date()
        if opts.harvest {
            let filter = Set(opts.agents)
            if filter.isEmpty || filter.contains(.codex) {
                let rollouts = QuotaHistory.discoverCodexRollouts(now: now)
                _ = await store.harvestCodex(rollouts, now: now)
            }
            let live = await readSnapshot(opts: opts, now: now)
            let samples = live.windows.compactMap(QuotaSample.init)
            _ = await store.record(samples)
            if let saveError = await store.lastPersistenceError() {
                fputs("Error: failed to save quota history: \(saveError)\n", stderr)
                exit(1)
            }
        }
        var history = await store.load()
        if !opts.agents.isEmpty {
            let prefixes = opts.agents.map { "\($0.rawValue)|" }
            let matches: (String) -> Bool = { id in prefixes.contains(where: { id.hasPrefix($0) }) }
            history.series = history.series.filter { matches($0.key) }
            history.firstSeen = history.firstSeen.filter { matches($0.key) }
        }
        if opts.json {
            emitJSON(history)
            return
        }
        if history.series.isEmpty {
            print("No quota history samples recorded yet. Pass `--harvest` to backfill from local Codex rollouts and current Claude cache.")
            return
        }
        let sorted = history.series.sorted(by: { $0.key < $1.key }).map { (sanitizeTerminal($0.key), $0.value) }
        let windowWidth = min(54, max(34, (sorted.map(\.0.count).max() ?? 34) + 2))
        print(pad("WINDOW", windowWidth) + pad("SAMPLES", 9) + pad("LATEST", 9) + "TREND")
        print(String(repeating: "-", count: windowWidth + 9 + 9 + 24))
        for (windowID, samples) in sorted {
            let latest = samples.last.map { "\(QuotaWindow.wholeSpent($0.usedPercent))%" } ?? "—"
            print(pad(windowID, windowWidth) + pad("\(samples.count)", 9) + pad(latest, 9) + sparkline(samples.suffix(24).map(\.usedPercent)))
        }
    }

    private static func runAlerts(_ args: [String]) async {
        let opts = parseOptions(args, allowed: [.agent, .antigravity, .cachedAntigravity, .ledger, .dryRun, .json])
        if opts.help { printUsage(); return }
        if !opts.positional.isEmpty {
            failUsage("Unexpected argument for check-alerts: \(opts.positional[0])")
        }
        if opts.liveAntigravity && opts.cachedAntigravity {
            failUsage("Options --antigravity and --cached-antigravity cannot be used together.")
        }
        let store: QuotaNoticeStore
        if let ledgerPath = opts.ledgerPath {
            let url = URL(fileURLWithPath: QuotaSupport.expandTilde(ledgerPath))
            if QuotaSupport.isDirectory(url) {
                failUsage("Path for --ledger is a directory, expected a file path: \(ledgerPath)")
            }
            store = QuotaNoticeStore(file: url)
        } else {
            store = QuotaNoticeStore.shared
        }
        let now = Date()
        let snap = await readSnapshot(opts: opts, now: now)
        let decision: QuotaNotifier.Decision
        do {
            decision = try await store.apply(snap, at: now, dryRun: opts.dryRun)
        } catch {
            fputs("Error: failed to save alert ledger: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
        if opts.json {
            emitJSON(decision)
            return
        }
        if decision.isEmpty {
            print("No new quota alerts.")
            return
        }
        let iso = ISO8601DateFormatter()
        for notice in decision.deliver {
            print("[\(notice.kind.rawValue.uppercased())] \(sanitizeTerminal(notice.title)) — \(sanitizeTerminal(notice.body))")
        }
        for notice in decision.schedule {
            print("[RESET SCHEDULED] \(sanitizeTerminal(notice.title)) at \(notice.deliverAt.map { iso.string(from: $0) } ?? "—")")
        }
        for cancelled in decision.cancel {
            print("[CANCELLED] \(sanitizeTerminal(cancelled))")
        }
    }

    private struct PriceLookupJSON: Codable {
        var tableVersion: Int
        var model: String
        var standard: ModelPrice?
        var fast: ModelPrice?
        var estimateUSD: Double?
    }

    private static func runPrice(_ args: [String]) {
        let opts = parseOptions(args, allowed: [.input, .output, .cacheRead, .cacheWrite, .cacheWrite1h, .fast, .batch, .us, .json])
        if opts.help { printUsage(); return }
        if opts.positional.count > 1 {
            failUsage("Unexpected extra argument for price: \(opts.positional[1])")
        }
        if opts.fastMode && opts.batchMode {
            failUsage("Options --fast and --batch cannot be used together.")
        }
        let hasUsage = opts.hasUsageFlag
        if let model = opts.positional.first {
            if !hasUsage && (opts.fastMode || opts.batchMode || opts.usInference) {
                failUsage("Specify at least one token count (--input, --output, --cache-read, --cache-write, --cache-write-1h) when using --fast, --batch, or --us.")
            }
            let std = Pricing.price(for: model)
            let fast = Pricing.fastPrice(for: model)
            let est: Double? = hasUsage
                ? Pricing.cost(
                    model: model,
                    usage: TokenCounts(
                        input: opts.inputTokens,
                        output: opts.outputTokens,
                        cacheRead: opts.cacheReadTokens,
                        cacheWrite5m: opts.cacheWriteTokens,
                        cacheWrite1h: opts.cacheWrite1hTokens
                    ),
                    fast: opts.fastMode, batch: opts.batchMode, usInference: opts.usInference
                )
                : nil
            if opts.json {
                emitJSON(PriceLookupJSON(tableVersion: Pricing.tableVersion, model: model, standard: std, fast: fast, estimateUSD: est))
                if std == nil { exit(1) }
                return
            }
            guard let std else {
                fputs("\(model): n/a (not in published price table v\(Pricing.tableVersion))\n", stderr)
                exit(1)
            }
            print("\(sanitizeTerminal(model)) (table v\(Pricing.tableVersion), USD per 1M tokens):")
            print("  Standard : input \(formatUSD(std.input)) · output \(formatUSD(std.output)) · cache read \(formatUSD(std.cacheRead)) · cache write 5m \(formatUSD(std.cacheWrite5m)) / 1h \(formatUSD(std.cacheWrite1h))")
            if let fast {
                print("  Fast mode: input \(formatUSD(fast.input)) · output \(formatUSD(fast.output)) · cache read \(formatUSD(fast.cacheRead)) · cache write 5m \(formatUSD(fast.cacheWrite5m)) / 1h \(formatUSD(fast.cacheWrite1h))")
            }
            if hasUsage {
                print("  Estimate : \(est.map(formatUSD) ?? "n/a")")
            }
            return
        }

        if hasUsage || opts.fastMode || opts.batchMode || opts.usInference {
            failUsage("Specify a MODEL when using token or service-tier options.")
        }

        if opts.json {
            struct Row: Codable { var model: String; var standard: ModelPrice; var fast: ModelPrice? }
            emitJSON(Pricing.catalog.map { Row(model: $0.model, standard: $0.price, fast: $0.fastPrice) })
            return
        }
        print("API-rate catalog (table v\(Pricing.tableVersion), USD / 1M tokens)")
        print(pad("MODEL", 24) + pad("INPUT", 10) + pad("OUTPUT", 10) + pad("CACHE R", 10) + "FAST IN/OUT")
        print(String(repeating: "-", count: 70))
        for row in Pricing.catalog {
            let fastText = row.fastPrice.map { "\(formatUSD($0.input))/\(formatUSD($0.output))" } ?? "—"
            print(pad(row.model, 24) + pad(formatUSD(row.price.input), 10) + pad(formatUSD(row.price.output), 10) + pad(formatUSD(row.price.cacheRead), 10) + fastText)
        }
    }

    // MARK: - Snapshot Reading

    private static func readSnapshot(opts: CLIOptions, now: Date) async -> QuotaSnapshot {
        var filter = Set(opts.agents)
        if !filter.isEmpty, opts.includeAntigravity {
            filter.insert(.antigravity)
        }
        let wantClaude = filter.isEmpty || filter.contains(.claude)
        let wantCodex = filter.isEmpty || filter.contains(.codex)
        let wantAntigravity = opts.includeAntigravity || filter.contains(.antigravity)

        var snap = QuotaSnapshot(readAt: now)
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser

        if wantClaude {
            let claudeFile = QuotaReader.defaultClaudeStateFile(environment: env, home: home)
            if let data = QuotaSupport.readRegularFile(claudeFile, maxBytes: 32 << 20),
               let state = QuotaSupport.jsonObject(data) {
                snap.windows += QuotaReader.parseClaude(
                    QuotaReader.claudeSnapshot(in: state),
                    source: QuotaSupport.abbreviate(claudeFile.path, home: home.path)
                )
            }
        }

        if wantCodex {
            let codexDir = QuotaAgent.codex.defaultHomeDirectory(environment: env, home: home)
            let recent = QuotaReader.recentRollouts(home: codexDir, now: now)
            let codex = QuotaReader.readCodex(candidates: [], recentRollouts: recent, now: now)
            snap.windows += codex.windows
            snap.expiredWindows = codex.expired
        }

        if wantAntigravity {
            if opts.liveAntigravity {
                if let agy = QuotaSupport.which("agy", environment: env) {
                    do {
                        let live = try await AntigravityQuota.fetch(executable: agy, environment: env)
                        do {
                            try AntigravityQuota.saveThrowing(live)
                        } catch {
                            fputs("Warning: could not save Antigravity quota cache: \(error.localizedDescription)\n", stderr)
                        }
                        snap.windows += live
                    } catch let failure as AntigravityQuota.Failure {
                        fputs("Warning: \(failure.message)\n", stderr)
                        snap.windows += AntigravityQuota.lastCheck()
                    } catch {
                        fputs("Warning: Antigravity quota check failed: \(error.localizedDescription)\n", stderr)
                        snap.windows += AntigravityQuota.lastCheck()
                    }
                } else {
                    fputs("Warning: 'agy' CLI not found in PATH; using cached Antigravity quota if available.\n", stderr)
                    snap.windows += AntigravityQuota.lastCheck()
                }
            } else {
                snap.windows += AntigravityQuota.lastCheck()
            }
        }

        if !filter.isEmpty {
            snap.windows = snap.windows.filter { filter.contains($0.agent) }
        }
        return snap
    }

    // MARK: - Formatting & Options

    private static func printSnapshotTable(_ snapshot: QuotaSnapshot, now: Date) {
        let rows = snapshot.readings(at: now).map { reading -> (agent: String, window: String, bar: String, left: String, reset: String, fresh: String) in
            let w = reading.window
            let bar = reading.remaining == nil ? "[----------]" : progressBar(usedPercent: w.usedPercent, width: 10)
            let reset = sanitizeTerminal(reading.menuResetClause ?? reading.resetLabel)
            return (
                sanitizeTerminal(w.agent.displayName),
                sanitizeTerminal(reading.displayWindowName),
                bar,
                sanitizeTerminal(reading.percentLabel),
                reset,
                sanitizeTerminal(reading.cacheLabel)
            )
        }
        let agentWidth = max(13, (rows.map(\.agent.count).max() ?? 11) + 2)
        let windowWidth = min(36, max(24, (rows.map(\.window.count).max() ?? 22) + 2))
        let resetWidth = max(18, (rows.map(\.reset.count).max() ?? 16) + 2)
        let freshWidth = max(9, rows.map(\.fresh.count).max() ?? 9)
        print(pad("AGENT", agentWidth) + pad("WINDOW", windowWidth) + pad("BAR", 14) + pad("LEFT", 7) + pad("RESET", resetWidth) + "FRESHNESS")
        print(String(repeating: "-", count: agentWidth + windowWidth + 14 + 7 + resetWidth + freshWidth))
        for row in rows {
            print(pad(row.agent, agentWidth) + pad(row.window, windowWidth) + pad(row.bar, 14) + pad(row.left, 7) + pad(row.reset, resetWidth) + row.fresh)
        }
    }

    private static func compactLine(_ snapshot: QuotaSnapshot, now: Date) -> String {
        let readings = snapshot.readings(at: now)
        guard !readings.isEmpty else { return "no-quota" }
        var byAgent: [QuotaAgent: [QuotaReading]] = [:]
        for r in readings { byAgent[r.window.agent, default: []].append(r) }
        var parts: [String] = []
        for agent in QuotaAgent.allCases {
            guard let list = byAgent[agent], !list.isEmpty else { continue }
            let tightest = list.min { ($0.remaining ?? 101) < ($1.remaining ?? 101) }!
            let resetSuffix = tightest.menuResetClause.map { " (\(sanitizeTerminal($0.replacingOccurrences(of: "resets in ", with: ""))))" } ?? ""
            parts.append("\(agent.compactLabel):\(sanitizeTerminal(tightest.percentLabel))\(resetSuffix)")
        }
        return parts.joined(separator: " | ")
    }

    private static func sanitizeTerminal(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(s.unicodeScalars.count)
        var it = s.unicodeScalars.makeIterator()
        while let sc = it.next() {
            let v = sc.value
            if v == 0x1B {
                guard let next = it.next() else { break }
                if next.value == 0x5B {
                    while let c = it.next() {
                        if c.value >= 0x40 && c.value <= 0x7E { break }
                    }
                } else if next.value == 0x5D {
                    var prevEsc = false
                    while let c = it.next() {
                        if c.value == 0x07 { break }
                        if prevEsc && c.value == 0x5C { break }
                        prevEsc = (c.value == 0x1B)
                    }
                }
                continue
            }
            if v == 0x0A || v == 0x0D || v == 0x09 {
                out.append(" ")
            } else if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) {
                continue
            } else {
                out.append(sc)
            }
        }
        return String(out)
    }

    private static func progressBar(usedPercent: Double, width: Int) -> String {
        let safeWidth = max(0, width)
        let clamped = usedPercent.isFinite ? max(0, min(100, usedPercent)) : 0
        let filled = Int((clamped / 100.0 * Double(safeWidth)).rounded())
        return "[" + String(repeating: "#", count: filled) + String(repeating: ".", count: max(0, safeWidth - filled)) + "]"
    }

    private static func sparkline(_ values: [Double]) -> String {
        let blocks = Array("▁▂▃▄▅▆▇█")
        return String(values.map { v in
            let clamped = v.isFinite ? max(0, min(100, v)) : 0
            let idx = max(0, min(blocks.count - 1, Int(((clamped / 100.0) * Double(blocks.count - 1)).rounded())))
            return blocks[idx]
        })
    }

    private static func formatUSD(_ v: Double) -> String {
        guard v.isFinite else { return "—" }
        if v == 0 { return "$0" }
        let sign = v < 0 ? "-" : ""
        let a = abs(v)
        if a < 0.01 { return "\(sign)$" + String(format: "%.4f", a) }
        if a < 1.0 {
            let rounded2 = (a * 100).rounded() / 100
            if abs(a - rounded2) > 1e-6 {
                return "\(sign)$" + String(format: "%.3f", a)
            }
            return "\(sign)$" + String(format: "%.2f", a)
        }
        return "\(sign)$" + String(format: "%.2f", a)
    }

    private static func pad(_ s: String, _ width: Int) -> String {
        guard width > 0 else { return "" }
        if s.count >= width {
            guard width >= 2 else { return String(s.prefix(width)) }
            return String(s.prefix(width - 2)) + "… "
        }
        return s + String(repeating: " ", count: width - s.count)
    }

    private enum AllowedFlag: Hashable {
        case agent, antigravity, cachedAntigravity, compact, json, harvest, dryRun, store, ledger
        case input, output, cacheRead, cacheWrite, cacheWrite1h, fast, batch, us
    }

    private static let supportedCLIAgents: [QuotaAgent] = [.claude, .codex, .antigravity]

    private struct CLIOptions {
        var help = false
        var agents: [QuotaAgent] = []
        var includeAntigravity = false
        var liveAntigravity = false
        var cachedAntigravity = false
        var compact = false
        var json = false
        var harvest = false
        var dryRun = false
        var storePath: String?
        var ledgerPath: String?
        var inputTokens = 0
        var outputTokens = 0
        var cacheReadTokens = 0
        var cacheWriteTokens = 0
        var cacheWrite1hTokens = 0
        var hasUsageFlag = false
        var fastMode = false
        var batchMode = false
        var usInference = false
        var positional: [String] = []
    }

    private static func parseOptions(_ args: [String], allowed: Set<AllowedFlag>) -> CLIOptions {
        var o = CLIOptions()
        var i = 0
        var literalOnly = false

        func requireAllowed(_ flag: String, _ kind: AllowedFlag) {
            guard allowed.contains(kind) else {
                failUsage("Unsupported option: \(flag)")
            }
        }

        while i < args.count {
            let rawArg = args[i]
            if literalOnly {
                o.positional.append(rawArg)
                i += 1
                continue
            }
            if rawArg == "--" {
                literalOnly = true
                i += 1
                continue
            }
            let a: String
            let inlineValue: String?
            if rawArg.hasPrefix("--"), let eq = rawArg.firstIndex(of: "=") {
                a = String(rawArg[..<eq])
                inlineValue = String(rawArg[rawArg.index(after: eq)...])
            } else {
                a = rawArg
                inlineValue = nil
            }

            func requireNoValue(_ flag: String) {
                if inlineValue != nil {
                    failUsage("Option \(flag) does not take a value")
                }
            }

            func requireValue(_ flag: String) -> String {
                if let inlineValue {
                    i += 1
                    return inlineValue
                }
                guard i + 1 < args.count else {
                    failUsage("Missing value for \(flag)")
                }
                let v = args[i + 1]
                i += 2
                return v
            }

            func requireNonNegativeInt(_ flag: String) -> Int {
                let raw = requireValue(flag)
                guard let v = Int(raw), v >= 0 else {
                    failUsage("Invalid non-negative integer for \(flag): \(raw)")
                }
                return v
            }

            switch a {
            case "-h", "--help":
                requireNoValue(a)
                o.help = true
                i += 1
            case "--agent":
                requireAllowed(a, .agent)
                let raw = requireValue(a)
                let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else {
                    failUsage("Invalid --agent list: \(raw)")
                }
                let valid = supportedCLIAgents.map(\.rawValue).joined(separator: ", ")
                for part in parts {
                    guard let agent = QuotaAgent(rawValue: part) else {
                        failUsage("Unknown agent '\(part)'. Supported agents: \(valid)")
                    }
                    guard supportedCLIAgents.contains(agent) else {
                        failUsage("Agent '\(part)' has no local quota reader in quotapier. Supported agents: \(valid)")
                    }
                    if !o.agents.contains(agent) { o.agents.append(agent) }
                }
            case "--antigravity", "--include-antigravity":
                requireAllowed(a, .antigravity)
                requireNoValue(a)
                o.includeAntigravity = true
                o.liveAntigravity = true
                i += 1
            case "--cached-antigravity":
                requireAllowed(a, .cachedAntigravity)
                requireNoValue(a)
                o.includeAntigravity = true
                o.cachedAntigravity = true
                i += 1
            case "--compact":
                requireAllowed(a, .compact)
                requireNoValue(a)
                o.compact = true
                i += 1
            case "--json":
                requireAllowed(a, .json)
                requireNoValue(a)
                o.json = true
                i += 1
            case "--harvest":
                requireAllowed(a, .harvest)
                requireNoValue(a)
                o.harvest = true
                i += 1
            case "--dry-run":
                requireAllowed(a, .dryRun)
                requireNoValue(a)
                o.dryRun = true
                i += 1
            case "--store":
                requireAllowed(a, .store)
                let path = requireValue(a)
                guard !path.isEmpty else { failUsage("Empty path for --store") }
                o.storePath = path
            case "--ledger":
                requireAllowed(a, .ledger)
                let path = requireValue(a)
                guard !path.isEmpty else { failUsage("Empty path for --ledger") }
                o.ledgerPath = path
            case "--input":
                requireAllowed(a, .input)
                o.inputTokens = requireNonNegativeInt(a)
                o.hasUsageFlag = true
            case "--output":
                requireAllowed(a, .output)
                o.outputTokens = requireNonNegativeInt(a)
                o.hasUsageFlag = true
            case "--cache-read":
                requireAllowed(a, .cacheRead)
                o.cacheReadTokens = requireNonNegativeInt(a)
                o.hasUsageFlag = true
            case "--cache-write", "--cache-write-5m":
                requireAllowed(a, .cacheWrite)
                o.cacheWriteTokens = requireNonNegativeInt(a)
                o.hasUsageFlag = true
            case "--cache-write-1h":
                requireAllowed(a, .cacheWrite1h)
                o.cacheWrite1hTokens = requireNonNegativeInt(a)
                o.hasUsageFlag = true
            case "--fast":
                requireAllowed(a, .fast)
                requireNoValue(a)
                o.fastMode = true
                i += 1
            case "--batch":
                requireAllowed(a, .batch)
                requireNoValue(a)
                o.batchMode = true
                i += 1
            case "--us":
                requireAllowed(a, .us)
                requireNoValue(a)
                o.usInference = true
                i += 1
            default:
                if rawArg.hasPrefix("-") {
                    failUsage("Unknown option: \(rawArg)")
                }
                o.positional.append(rawArg)
                i += 1
            }
        }
        return o
    }

    private static func writeStdout(_ data: Data) {
        data.withUnsafeBytes { raw in
            guard var ptr = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = Darwin.write(STDOUT_FILENO, ptr, remaining)
                if written > 0 {
                    ptr += written
                    remaining -= written
                } else if written == -1 && errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
    }

    private static func emitJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        do {
            var data = try encoder.encode(value)
            data.append(0x0A)
            writeStdout(data)
        } catch {
            fputs("Error: failed to encode JSON: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func failUsage(_ message: String) -> Never {
        fputs("Error: \(message)\n\n", stderr)
        fputs(usageText + "\n", stderr)
        exit(2)
    }

    private static let usageText = """
    quotapier \(QuotaPierBuildInfo.version) — local multi-agent quota windows, resets, history, and API-rate pricing

    USAGE:
      quotapier [status] [--agent claude,codex,antigravity] [--antigravity | --cached-antigravity] [--compact | --json]
          Read locally cached rate-limit windows across Claude Code, Codex, and Antigravity.
          Zero API keys; zero cloud requests. Use --compact for tmux/zsh/statusline output.

      quotapier demo [--compact | --json]
          Preview realistic Claude Code, Codex, and Antigravity quota output offline.

      quotapier history [--harvest] [--agent LIST] [--store PATH] [--json]
          Show stored quota history sparklines (pass --harvest to backfill Codex rollouts).

      quotapier check-alerts [--agent LIST] [--antigravity | --cached-antigravity] [--ledger PATH] [--dry-run] [--json]
          Evaluate once-per-period low, exhausted, and reset notifications.

      quotapier price [MODEL] [--input N] [--output N] [--cache-read N] [--cache-write N] [--cache-write-1h N]
                      [--fast] [--batch] [--us] [--json]
          Show API-rate pricing catalog or estimate one request's API-rate cost.

      quotapier --version | --help
    """

    private static func printUsage() {
        print(usageText)
    }
}
