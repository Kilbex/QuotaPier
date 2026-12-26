import Darwin
import Foundation
import QuotaPierKit

@main
struct QuotaPierMain {
    private static func tr(_ key: String) -> String { QuotaPierLocalization.string(key) }

    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        let args = extractLeadingLanguage(rawArgs)
        guard let first = args.first else {
            await runStatus([])
            exit(0)
        }
        switch first {
        case "-h", "--help", "help":
            _ = extractLanguageFlag(Array(args.dropFirst()))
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
                failUsage(QuotaPierLocalization.format("Unknown command: %@", first))
            }
        }
    }

    private static func extractLeadingLanguage(_ args: [String]) -> [String] {
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--lang" {
                guard i + 1 < args.count else { failUsage(QuotaPierLocalization.format("Missing value for %@", "--lang")) }
                applyLanguage(args[i + 1])
                i += 2
            } else if a.hasPrefix("--lang=") {
                applyLanguage(String(a.dropFirst("--lang=".count)))
                i += 1
            } else {
                break
            }
        }
        return Array(args[i...])
    }

    private static func extractLanguageFlag(_ args: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--" {
                out.append(contentsOf: args[i...])
                break
            } else if a == "--lang" {
                guard i + 1 < args.count else { failUsage(QuotaPierLocalization.format("Missing value for %@", "--lang")) }
                applyLanguage(args[i + 1])
                i += 2
            } else if a.hasPrefix("--lang=") {
                applyLanguage(String(a.dropFirst("--lang=".count)))
                i += 1
            } else {
                out.append(a)
                i += 1
            }
        }
        return out
    }

    private static func applyLanguage(_ raw: String) {
        guard let parsed = QuotaPierLanguage.parse(raw) else {
            let supported = QuotaPierLanguage.allCases.map(\.rawValue).joined(separator: ", ")
            failUsage(QuotaPierLocalization.format("Unknown language '%@'. Supported languages: %@", raw, supported))
        }
        QuotaPierLocalization.overrideLanguage = parsed
    }

    // MARK: - Commands

    private static func runDemo(_ args: [String]) {
        let opts = parseOptions(args, allowed: [.compact, .json])
        if opts.help { printUsage(); return }
        if !opts.positional.isEmpty {
            failUsage(QuotaPierLocalization.format("Unexpected argument for demo: %@", opts.positional[0]))
        }
        if opts.compact && opts.json {
            failUsage(tr("Options --compact and --json cannot be used together."))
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
        print(QuotaPierLocalization.format("QuotaPier %@ — offline demo (reads no user files)", QuotaPierBuildInfo.version))
        print("")
        printSnapshotTable(report.snapshot, now: now)
        if !report.alerts.deliver.isEmpty {
            print("\n" + tr("Triggered alerts:"))
            for notice in report.alerts.deliver {
                print("  [\(notice.kind.rawValue.uppercased())] \(notice.title) — \(notice.body)")
            }
        }
        if let cost = report.sampleCostUSD {
            print("\n" + QuotaPierLocalization.format("Sample API-rate estimate (claude-opus-5-5, 50K in / 8K out / 250K cache read / 20K cache write): %@", formatUSD(cost)))
        }
    }

    private static func runStatus(_ args: [String]) async {
        let opts = parseOptions(args, allowed: [.agent, .antigravity, .cachedAntigravity, .compact, .json])
        if opts.help { printUsage(); return }
        if !opts.positional.isEmpty {
            failUsage(QuotaPierLocalization.format("Unexpected argument for status: %@", opts.positional[0]))
        }
        if opts.compact && opts.json {
            failUsage(tr("Options --compact and --json cannot be used together."))
        }
        if opts.liveAntigravity && opts.cachedAntigravity {
            failUsage(tr("Options --antigravity and --cached-antigravity cannot be used together."))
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
            print(tr("No local quota windows found."))
            if !snap.expiredWindows.isEmpty {
                let expired = snap.expiredWindows.map(sanitizeTerminal).joined(separator: ", ")
                print(QuotaPierLocalization.format("Expired cached windows: %@", expired))
            }
            print(tr("Tip: run `quotapier demo` for an offline preview, or pass `--antigravity` to query `agy /usage`."))
            return
        }
        printSnapshotTable(snap, now: now)
        if !snap.expiredWindows.isEmpty {
            let expired = snap.expiredWindows.map(sanitizeTerminal).joined(separator: ", ")
            print("\n" + QuotaPierLocalization.format("Expired (dropped): %@", expired))
        }
    }

    private static func runHistory(_ args: [String]) async {
        let opts = parseOptions(args, allowed: [.agent, .harvest, .store, .json])
        if opts.help { printUsage(); return }
        if !opts.positional.isEmpty {
            failUsage(QuotaPierLocalization.format("Unexpected argument for history: %@", opts.positional[0]))
        }
        let store: QuotaHistory
        if let storePath = opts.storePath {
            let url = URL(fileURLWithPath: QuotaSupport.expandTilde(storePath))
            if QuotaSupport.isDirectory(url) {
                failUsage(QuotaPierLocalization.format("Path for --store is a directory, expected a file path: %@", storePath))
            }
            store = QuotaHistory(file: url, recoverUnreadable: false)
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
                fputs(QuotaPierLocalization.format("Error: failed to save quota history: %@", saveError) + "\n", stderr)
                exit(1)
            }
        }
        var history = await store.load()
        if let readError = await store.lastPersistenceError() {
            fputs(QuotaPierLocalization.format("Error: %@", readError) + "\n", stderr)
            exit(1)
        }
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
            print(tr("No quota history samples recorded yet. Pass `--harvest` to backfill from local Codex rollouts and current Claude cache."))
            return
        }
        let sorted = history.series.sorted(by: { $0.key < $1.key }).map { (sanitizeTerminal($0.key), $0.value) }
        let windowWidth = min(54, max(34, (sorted.map { QuotaPierLocalization.displayWidth($0.0) }.max() ?? 34) + 2))
        let samplesWidth = max(9, QuotaPierLocalization.displayWidth(tr("SAMPLES")) + 2)
        let latestWidth = max(9, QuotaPierLocalization.displayWidth(tr("LATEST")) + 2)
        print(pad(tr("WINDOW"), windowWidth) + pad(tr("SAMPLES"), samplesWidth) + pad(tr("LATEST"), latestWidth) + tr("TREND"))
        print(String(repeating: "-", count: windowWidth + samplesWidth + latestWidth + 24))
        for (windowID, samples) in sorted {
            let latest = samples.last.map { "\(QuotaWindow.wholeSpent($0.usedPercent))%" } ?? "—"
            print(pad(windowID, windowWidth) + pad("\(samples.count)", samplesWidth) + pad(latest, latestWidth) + sparkline(samples.suffix(24).map(\.usedPercent)))
        }
    }

    private static func runAlerts(_ args: [String]) async {
        let opts = parseOptions(args, allowed: [.agent, .antigravity, .cachedAntigravity, .ledger, .dryRun, .json])
        if opts.help { printUsage(); return }
        if !opts.positional.isEmpty {
            failUsage(QuotaPierLocalization.format("Unexpected argument for check-alerts: %@", opts.positional[0]))
        }
        if opts.liveAntigravity && opts.cachedAntigravity {
            failUsage(tr("Options --antigravity and --cached-antigravity cannot be used together."))
        }
        let store: QuotaNoticeStore
        if let ledgerPath = opts.ledgerPath {
            let url = URL(fileURLWithPath: QuotaSupport.expandTilde(ledgerPath))
            if QuotaSupport.isDirectory(url) {
                failUsage(QuotaPierLocalization.format("Path for --ledger is a directory, expected a file path: %@", ledgerPath))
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
            fputs(QuotaPierLocalization.format("Error: failed to save alert ledger: %@", error.localizedDescription) + "\n", stderr)
            exit(1)
        }
        if opts.json {
            emitJSON(decision)
            return
        }
        if decision.isEmpty {
            print(tr("No new quota alerts."))
            return
        }
        let iso = ISO8601DateFormatter()
        for notice in decision.deliver {
            print("[\(notice.kind.rawValue.uppercased())] \(sanitizeTerminal(notice.title)) — \(sanitizeTerminal(notice.body))")
        }
        for notice in decision.schedule {
            print(QuotaPierLocalization.format("[RESET SCHEDULED] %@ at %@", sanitizeTerminal(notice.title), notice.deliverAt.map { iso.string(from: $0) } ?? "—"))
        }
        for cancelled in decision.cancel {
            print(QuotaPierLocalization.format("[CANCELLED] %@", sanitizeTerminal(cancelled)))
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
            failUsage(QuotaPierLocalization.format("Unexpected extra argument for price: %@", opts.positional[1]))
        }
        if opts.fastMode && opts.batchMode {
            failUsage(tr("Options --fast and --batch cannot be used together."))
        }
        let hasUsage = opts.hasUsageFlag
        if let model = opts.positional.first {
            if !hasUsage && (opts.fastMode || opts.batchMode || opts.usInference) {
                failUsage(tr("Specify at least one token count (--input, --output, --cache-read, --cache-write, --cache-write-1h) when using --fast, --batch, or --us."))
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
                fputs(QuotaPierLocalization.format("%@: n/a (not in published price table v%lld)", model, Pricing.tableVersion) + "\n", stderr)
                exit(1)
            }
            print(QuotaPierLocalization.format("%@ (table v%lld, USD per 1M tokens):", sanitizeTerminal(model), Pricing.tableVersion))
            print(QuotaPierLocalization.format(
                "  Standard : input %@ · output %@ · cache read %@ · cache write 5m %@ / 1h %@",
                formatUSD(std.input), formatUSD(std.output), formatUSD(std.cacheRead), formatUSD(std.cacheWrite5m), formatUSD(std.cacheWrite1h)
            ))
            if let fast {
                print(QuotaPierLocalization.format(
                    "  Fast mode: input %@ · output %@ · cache read %@ · cache write 5m %@ / 1h %@",
                    formatUSD(fast.input), formatUSD(fast.output), formatUSD(fast.cacheRead), formatUSD(fast.cacheWrite5m), formatUSD(fast.cacheWrite1h)
                ))
            }
            if hasUsage {
                print(QuotaPierLocalization.format("  Estimate : %@", est.map(formatUSD) ?? "n/a"))
            }
            return
        }

        if hasUsage || opts.fastMode || opts.batchMode || opts.usInference {
            failUsage(tr("Specify a MODEL when using token or service-tier options."))
        }

        if opts.json {
            struct Row: Codable { var model: String; var standard: ModelPrice; var fast: ModelPrice? }
            emitJSON(Pricing.catalog.map { Row(model: $0.model, standard: $0.price, fast: $0.fastPrice) })
            return
        }
        print(QuotaPierLocalization.format("API-rate catalog (table v%lld, USD / 1M tokens)", Pricing.tableVersion))
        let modelWidth = max(24, QuotaPierLocalization.displayWidth(tr("MODEL")) + 2)
        let inputWidth = max(10, QuotaPierLocalization.displayWidth(tr("INPUT")) + 2)
        let outputWidth = max(10, QuotaPierLocalization.displayWidth(tr("OUTPUT")) + 2)
        let cacheWidth = max(10, QuotaPierLocalization.displayWidth(tr("CACHE R")) + 2)
        let fastLabel = tr("FAST IN/OUT")
        print(pad(tr("MODEL"), modelWidth) + pad(tr("INPUT"), inputWidth) + pad(tr("OUTPUT"), outputWidth) + pad(tr("CACHE R"), cacheWidth) + fastLabel)
        print(String(repeating: "-", count: max(70, modelWidth + inputWidth + outputWidth + cacheWidth + QuotaPierLocalization.displayWidth(fastLabel) + 4)))
        for row in Pricing.catalog {
            let fastText = row.fastPrice.map { "\(formatUSD($0.input))/\(formatUSD($0.output))" } ?? "—"
            print(pad(row.model, modelWidth) + pad(formatUSD(row.price.input), inputWidth) + pad(formatUSD(row.price.output), outputWidth) + pad(formatUSD(row.price.cacheRead), cacheWidth) + fastText)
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
                            fputs(QuotaPierLocalization.format("Warning: could not save Antigravity quota cache: %@", error.localizedDescription) + "\n", stderr)
                        }
                        snap.windows += live
                    } catch let failure as AntigravityQuota.Failure {
                        fputs(QuotaPierLocalization.format("Warning: %@", failure.message) + "\n", stderr)
                        snap.windows += AntigravityQuota.lastCheck()
                    } catch {
                        fputs(QuotaPierLocalization.format("Warning: Antigravity quota check failed: %@", error.localizedDescription) + "\n", stderr)
                        snap.windows += AntigravityQuota.lastCheck()
                    }
                } else {
                    fputs(tr("Warning: 'agy' CLI not found in PATH; using cached Antigravity quota if available.") + "\n", stderr)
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
        let agentHeader = tr("AGENT")
        let windowHeader = tr("WINDOW")
        let barHeader = tr("BAR")
        let leftHeader = tr("LEFT")
        let resetHeader = tr("RESET")
        let freshHeader = tr("FRESHNESS")
        let w = QuotaPierLocalization.displayWidth
        let agentWidth = max(13, max(w(agentHeader), rows.map { w($0.agent) }.max() ?? 11) + 2)
        let windowWidth = min(38, max(24, max(w(windowHeader), rows.map { w($0.window) }.max() ?? 22) + 2))
        let barWidth = max(14, w(barHeader) + 2)
        let leftWidth = max(7, w(leftHeader) + 2)
        let resetWidth = max(18, max(w(resetHeader), rows.map { w($0.reset) }.max() ?? 16) + 2)
        let freshWidth = max(w(freshHeader), rows.map { w($0.fresh) }.max() ?? 9)
        print(pad(agentHeader, agentWidth) + pad(windowHeader, windowWidth) + pad(barHeader, barWidth) + pad(leftHeader, leftWidth) + pad(resetHeader, resetWidth) + freshHeader)
        print(String(repeating: "-", count: agentWidth + windowWidth + barWidth + leftWidth + resetWidth + freshWidth))
        for row in rows {
            print(pad(row.agent, agentWidth) + pad(row.window, windowWidth) + pad(row.bar, barWidth) + pad(row.left, leftWidth) + pad(row.reset, resetWidth) + row.fresh)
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
            let resetSuffix = tightest.resetDurationLabel.map { " (\(sanitizeTerminal($0)))" } ?? ""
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
        QuotaPierLocalization.pad(s, width)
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
                failUsage(QuotaPierLocalization.format("Unsupported option: %@", flag))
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
                    failUsage(QuotaPierLocalization.format("Option %@ does not take a value", flag))
                }
            }

            func requireValue(_ flag: String) -> String {
                if let inlineValue {
                    i += 1
                    return inlineValue
                }
                guard i + 1 < args.count else {
                    failUsage(QuotaPierLocalization.format("Missing value for %@", flag))
                }
                let v = args[i + 1]
                i += 2
                return v
            }

            func requireNonNegativeInt(_ flag: String) -> Int {
                let raw = requireValue(flag)
                guard let v = Int(raw), v >= 0 else {
                    failUsage(QuotaPierLocalization.format("Invalid non-negative integer for %@: %@", flag, raw))
                }
                return v
            }

            switch a {
            case "-h", "--help":
                requireNoValue(a)
                o.help = true
                i += 1
            case "--lang":
                let raw = requireValue(a)
                applyLanguage(raw)
            case "--agent":
                requireAllowed(a, .agent)
                let raw = requireValue(a)
                let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty }) else {
                    failUsage(QuotaPierLocalization.format("Invalid --agent list: %@", raw))
                }
                let valid = supportedCLIAgents.map(\.rawValue).joined(separator: ", ")
                for part in parts {
                    guard let agent = QuotaAgent(rawValue: part) else {
                        failUsage(QuotaPierLocalization.format("Unknown agent '%@'. Supported agents: %@", part, valid))
                    }
                    guard supportedCLIAgents.contains(agent) else {
                        failUsage(QuotaPierLocalization.format("Agent '%@' has no local quota reader in quotapier. Supported agents: %@", part, valid))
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
                guard !path.isEmpty else { failUsage(tr("Empty path for --store")) }
                o.storePath = path
            case "--ledger":
                requireAllowed(a, .ledger)
                let path = requireValue(a)
                guard !path.isEmpty else { failUsage(tr("Empty path for --ledger")) }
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
                    failUsage(QuotaPierLocalization.format("Unknown option: %@", rawArg))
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
            fputs(QuotaPierLocalization.format("Error: failed to encode JSON: %@", error.localizedDescription) + "\n", stderr)
            exit(1)
        }
    }

    private static func failUsage(_ message: String) -> Never {
        fputs(QuotaPierLocalization.format("Error: %@", message) + "\n\n", stderr)
        fputs(usageText() + "\n", stderr)
        exit(2)
    }

    private static func usageText() -> String {
        QuotaPierLocalization.format("cli.usage", QuotaPierBuildInfo.version)
    }

    private static func printUsage() {
        print(usageText())
    }
}
