import Foundation

/// Per-million-token API-rate price catalog for Claude, OpenAI, and Gemini models.
/// Subscription plans do not bill per token; these rates provide consistent API-equivalent cost estimates.
public enum Pricing {
    public static let tableVersion = 9

    private static let claude: [(prefix: String, price: ModelPrice)] = [
        ("claude-fable-5-2", ModelPrice(input: 8, output: 40, cacheRead: 0.2, cacheWrite5m: 10, cacheWrite1h: 16, longContextPremium: false)),
        ("claude-mythos-5-2", ModelPrice(input: 8, output: 40, cacheRead: 0.2, cacheWrite5m: 10, cacheWrite1h: 16, longContextPremium: false)),
        ("claude-fable-5-1", ModelPrice(input: 10, output: 50, cacheRead: 0.25, cacheWrite5m: 12.5, cacheWrite1h: 20, longContextPremium: true)),
        ("claude-mythos-5-1", ModelPrice(input: 10, output: 50, cacheRead: 0.25, cacheWrite5m: 12.5, cacheWrite1h: 20, longContextPremium: true)),
        ("claude-mythos-5", ModelPrice(input: 10, output: 50, cacheRead: 1.0, cacheWrite5m: 12.5, cacheWrite1h: 20, longContextPremium: true)),
        ("claude-fable-5", ModelPrice(input: 10, output: 50, cacheRead: 1.0, cacheWrite5m: 12.5, cacheWrite1h: 20, longContextPremium: true)),
        ("claude-opus-5-5", ModelPrice(input: 4, output: 20, cacheRead: 0.2, cacheWrite5m: 5, cacheWrite1h: 8, longContextPremium: true)),
        ("claude-opus-5", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite5m: 6.25, cacheWrite1h: 10, longContextPremium: true)),
        ("claude-opus-4-8", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite5m: 6.25, cacheWrite1h: 10, longContextPremium: true)),
        ("claude-opus-4-7", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite5m: 6.25, cacheWrite1h: 10, longContextPremium: true)),
        ("claude-opus-4-6", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite5m: 6.25, cacheWrite1h: 10, longContextPremium: true)),
        ("claude-opus-4-5", ModelPrice(input: 5, output: 25, cacheRead: 0.5, cacheWrite5m: 6.25, cacheWrite1h: 10, longContextPremium: false)),
        ("claude-opus-4-1", ModelPrice(input: 15, output: 75, cacheRead: 1.5, cacheWrite5m: 18.75, cacheWrite1h: 30, longContextPremium: false)),
        ("claude-opus-4", ModelPrice(input: 15, output: 75, cacheRead: 1.5, cacheWrite5m: 18.75, cacheWrite1h: 30, longContextPremium: false)),
        ("claude-sonnet-5-5", ModelPrice(input: 2, output: 10, cacheRead: 0.1, cacheWrite5m: 2.5, cacheWrite1h: 4, longContextPremium: true)),
        ("claude-sonnet-5", ModelPrice(input: 2, output: 10, cacheRead: 0.2, cacheWrite5m: 2.5, cacheWrite1h: 4, longContextPremium: true)),
        ("claude-sonnet-4-6", ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite5m: 3.75, cacheWrite1h: 6, longContextPremium: true)),
        ("claude-sonnet-4-5", ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite5m: 3.75, cacheWrite1h: 6, longContextPremium: true)),
        ("claude-sonnet-4", ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite5m: 3.75, cacheWrite1h: 6, longContextPremium: true)),
        ("claude-haiku-5-5", ModelPrice(input: 0.1, output: 0.5, cacheRead: 0.01, cacheWrite5m: 0.125, cacheWrite1h: 0.2, longContextPremium: false)),
        ("claude-haiku-4-5", ModelPrice(input: 1, output: 5, cacheRead: 0.1, cacheWrite5m: 1.25, cacheWrite1h: 2, longContextPremium: false)),
        ("claude-3-7-sonnet", ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite5m: 3.75, cacheWrite1h: 6, longContextPremium: false)),
        ("claude-3-5-sonnet", ModelPrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite5m: 3.75, cacheWrite1h: 6, longContextPremium: false)),
        ("claude-3-5-haiku", ModelPrice(input: 0.8, output: 4, cacheRead: 0.08, cacheWrite5m: 1, cacheWrite1h: 1.6, longContextPremium: false)),
    ]

    private static let claudeFast: [String: ModelPrice] = [
        "claude-fable-5-2": ModelPrice(input: 16, output: 80, cacheRead: 0.4, cacheWrite5m: 20, cacheWrite1h: 32, longContextPremium: false),
        "claude-mythos-5-2": ModelPrice(input: 16, output: 80, cacheRead: 0.4, cacheWrite5m: 20, cacheWrite1h: 32, longContextPremium: false),
        "claude-opus-5-5": ModelPrice(input: 8, output: 40, cacheRead: 0.4, cacheWrite5m: 10, cacheWrite1h: 16, longContextPremium: false),
        "claude-opus-5": ModelPrice(input: 10, output: 50, cacheRead: 1, cacheWrite5m: 12.5, cacheWrite1h: 20, longContextPremium: false),
        "claude-opus-4-8": ModelPrice(input: 10, output: 50, cacheRead: 1, cacheWrite5m: 12.5, cacheWrite1h: 20, longContextPremium: false),
    ]

    public static let batchMultiplier = 0.5
    public static let usInferenceMultiplier = 1.1

    private static let openai: [(prefix: String, price: ModelPrice)] = [
        ("gpt-6.3-astra", ModelPrice(input: 8, output: 40, cacheRead: 0.4, cacheWrite5m: 10, cacheWrite1h: 10, longContextPremium: false)),
        ("gpt-6.2-astra", ModelPrice(input: 8, output: 40, cacheRead: 0.4, cacheWrite5m: 10, cacheWrite1h: 10, longContextPremium: false)),
        ("gpt-6.2-sol", ModelPrice(input: 2, output: 10, cacheRead: 0.1, cacheWrite5m: 2.5, cacheWrite1h: 2.5, longContextPremium: false)),
        ("gpt-6.1-terra", ModelPrice(input: 1, output: 5, cacheRead: 0.05, cacheWrite5m: 1.25, cacheWrite1h: 1.25, longContextPremium: false)),
        ("gpt-6-astra", ModelPrice(input: 10, output: 50, cacheRead: 1, cacheWrite5m: 12.5, cacheWrite1h: 12.5, longContextPremium: false)),
        ("gpt-6-sol", ModelPrice(input: 2, output: 10, cacheRead: 0.2, cacheWrite5m: 2.5, cacheWrite1h: 2.5, longContextPremium: false)),
        ("gpt-6.1-sol", ModelPrice(input: 2, output: 10, cacheRead: 0.1, cacheWrite5m: 2.5, cacheWrite1h: 2.5, longContextPremium: false)),
        ("gpt-6-luna", ModelPrice(input: 0.1, output: 0.5, cacheRead: 0.01, cacheWrite5m: 0.125, cacheWrite1h: 0.125, longContextPremium: false)),
        ("gpt-5.6-sol", ModelPrice(input: 5, output: 30, cacheRead: 0.5, cacheWrite5m: 6.25, cacheWrite1h: 6.25, longContextPremium: false)),
        ("gpt-5.6-terra", ModelPrice(input: 2, output: 12, cacheRead: 0.2, cacheWrite5m: 2, cacheWrite1h: 2, longContextPremium: false)),
        ("gpt-5.6-luna", ModelPrice(input: 0.2, output: 1.2, cacheRead: 0.02, cacheWrite5m: 0.2, cacheWrite1h: 0.2, longContextPremium: false)),
        ("gpt-5.5-pro", ModelPrice(input: 30, output: 180, cacheRead: 30, cacheWrite5m: 30, cacheWrite1h: 30, longContextPremium: false)),
        ("gpt-5.5", ModelPrice(input: 5, output: 30, cacheRead: 0.5, cacheWrite5m: 5, cacheWrite1h: 5, longContextPremium: false)),
        ("gpt-5.4-pro", ModelPrice(input: 30, output: 180, cacheRead: 30, cacheWrite5m: 30, cacheWrite1h: 30, longContextPremium: false)),
        ("gpt-5.4-mini", ModelPrice(input: 0.75, output: 4.5, cacheRead: 0.075, cacheWrite5m: 0.75, cacheWrite1h: 0.75, longContextPremium: false)),
        ("gpt-5.4-nano", ModelPrice(input: 0.2, output: 1.25, cacheRead: 0.02, cacheWrite5m: 0.2, cacheWrite1h: 0.2, longContextPremium: false)),
        ("gpt-5.4", ModelPrice(input: 2.5, output: 15, cacheRead: 0.25, cacheWrite5m: 2.5, cacheWrite1h: 2.5, longContextPremium: false)),
        ("gpt-5.3-codex", ModelPrice(input: 1.75, output: 14, cacheRead: 0.175, cacheWrite5m: 1.75, cacheWrite1h: 1.75, longContextPremium: false)),
        ("gpt-5.2-codex", ModelPrice(input: 1.75, output: 14, cacheRead: 0.175, cacheWrite5m: 1.75, cacheWrite1h: 1.75, longContextPremium: false)),
        ("gpt-5.2", ModelPrice(input: 1.75, output: 14, cacheRead: 0.175, cacheWrite5m: 1.75, cacheWrite1h: 1.75, longContextPremium: false)),
        ("gpt-5.1-codex-mini", ModelPrice(input: 0.25, output: 2, cacheRead: 0.025, cacheWrite5m: 0.25, cacheWrite1h: 0.25, longContextPremium: false)),
        ("gpt-5.1-codex", ModelPrice(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite5m: 1.25, cacheWrite1h: 1.25, longContextPremium: false)),
        ("gpt-5.1", ModelPrice(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite5m: 1.25, cacheWrite1h: 1.25, longContextPremium: false)),
        ("gpt-5-codex", ModelPrice(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite5m: 1.25, cacheWrite1h: 1.25, longContextPremium: false)),
        ("gpt-5-mini", ModelPrice(input: 0.25, output: 2, cacheRead: 0.025, cacheWrite5m: 0.25, cacheWrite1h: 0.25, longContextPremium: false)),
        ("gpt-5-nano", ModelPrice(input: 0.05, output: 0.4, cacheRead: 0.005, cacheWrite5m: 0.05, cacheWrite1h: 0.05, longContextPremium: false)),
        ("gpt-5", ModelPrice(input: 1.25, output: 10, cacheRead: 0.125, cacheWrite5m: 1.25, cacheWrite1h: 1.25, longContextPremium: false)),
        ("o3-pro", ModelPrice(input: 20, output: 80, cacheRead: 20, cacheWrite5m: 20, cacheWrite1h: 20, longContextPremium: false)),
        ("o3-mini", ModelPrice(input: 1.1, output: 4.4, cacheRead: 0.55, cacheWrite5m: 1.1, cacheWrite1h: 1.1, longContextPremium: false)),
        ("o3", ModelPrice(input: 2, output: 8, cacheRead: 0.5, cacheWrite5m: 2, cacheWrite1h: 2, longContextPremium: false)),
        ("o4-mini", ModelPrice(input: 1.1, output: 4.4, cacheRead: 0.275, cacheWrite5m: 1.1, cacheWrite1h: 1.1, longContextPremium: false)),
        ("gpt-4.1-mini", ModelPrice(input: 0.4, output: 1.6, cacheRead: 0.1, cacheWrite5m: 0.4, cacheWrite1h: 0.4, longContextPremium: false)),
        ("gpt-4.1-nano", ModelPrice(input: 0.1, output: 0.4, cacheRead: 0.025, cacheWrite5m: 0.1, cacheWrite1h: 0.1, longContextPremium: false)),
        ("gpt-4.1", ModelPrice(input: 2, output: 8, cacheRead: 0.5, cacheWrite5m: 2, cacheWrite1h: 2, longContextPremium: false)),
    ]

    private static let gemini: [(prefix: String, price: ModelPrice)] = [
        ("gemini-3-pro", ModelPrice(input: 2, output: 12, cacheRead: 0.2, cacheWrite5m: 2, cacheWrite1h: 2, longContextPremium: true)),
        ("gemini-3-flash", ModelPrice(input: 0.5, output: 3, cacheRead: 0.05, cacheWrite5m: 0.5, cacheWrite1h: 0.5, longContextPremium: false)),
        ("gemini-2.5-pro", ModelPrice(input: 1.25, output: 10, cacheRead: 0.31, cacheWrite5m: 1.25, cacheWrite1h: 1.25, longContextPremium: true)),
        ("gemini-2.5-flash", ModelPrice(input: 0.3, output: 2.5, cacheRead: 0.075, cacheWrite5m: 0.3, cacheWrite1h: 0.3, longContextPremium: false)),
    ]

    private static let allPrices: [(prefix: String, price: ModelPrice)] = claude + openai + gemini
    private static let unpriced: [String] = ["gpt-5.3-codex-spark", "codex-auto-review"]

    /// Every published model prefix and its standard price row.
    public static var catalog: [(model: String, price: ModelPrice, fastPrice: ModelPrice?)] {
        allPrices.map { ($0.prefix, $0.price, claudeFast[$0.prefix]) }
    }

    public static func price(for model: String) -> ModelPrice? { row(for: model)?.price }

    public static func fastPrice(for model: String) -> ModelPrice? {
        row(for: model).flatMap { claudeFast[$0.prefix] }
    }

    private static func row(for model: String) -> (prefix: String, price: ModelPrice)? {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "[1m]", with: "")
        var name = m.split(separator: "/").last.map(String.init) ?? m
        if let claude = name.range(of: "claude-"), name[..<claude.lowerBound].hasSuffix("anthropic.") {
            name = String(name[claude.lowerBound...])
        }
        if name.hasPrefix("claude-") {
            name = name.replacingOccurrences(of: ".", with: "-")
            if let suffix = name.range(of: #"-v\d+(:\d+)?$"#, options: .regularExpression) { name.removeSubrange(suffix) }
        }
        if unpriced.contains(where: { matches(name, prefix: $0) }) { return nil }
        var best: (prefix: String, price: ModelPrice)? = nil
        for row in allPrices where matches(name, prefix: row.prefix) {
            if best == nil || row.prefix.count > best!.prefix.count { best = row }
        }
        return best
    }

    public static func matches(_ name: String, prefix: String) -> Bool {
        guard name.hasPrefix(prefix) else { return false }
        let rest = name.dropFirst(prefix.count)
        guard let next = rest.first else { return true }
        return next == "-" ? continues(after: rest.dropFirst()) : ["_", "@", "[", ":"].contains(next)
    }

    public static func continues(after rest: Substring) -> Bool {
        guard let first = rest.first else { return true }
        let tail: Substring
        if first.isNumber {
            guard let after = afterDateStamp(rest) else { return false }
            tail = after
        } else {
            tail = rest
        }
        return !tail.split { !($0.isLetter || $0.isNumber) }.contains { tierWords.contains($0.lowercased()) }
    }

    private static let tierWords: Set<String> = ["mini", "nano", "micro", "pro", "lite", "max", "turbo", "large", "small", "ultra", "spark"]

    private static func afterDateStamp(_ text: Substring) -> Substring? {
        let chars = Array(text.prefix(11))
        func digits(_ range: Range<Int>) -> Bool { range.upperBound <= chars.count && range.allSatisfy { chars[$0].isNumber } }
        func endsAt(_ i: Int) -> Bool { i >= chars.count || !chars[i].isNumber }
        if digits(0..<8), endsAt(8) { return text.dropFirst(8) }
        if digits(0..<4) && chars.count > 4 && chars[4] == "-" && digits(5..<7)
            && chars.count > 7 && chars[7] == "-" && digits(8..<10) && endsAt(10) { return text.dropFirst(10) }
        return nil
    }

    /// Estimates API-equivalent USD cost at standard rates for aggregate token totals across multiple requests.
    /// Does not apply single-request long-prompt tiers; use `cost(model:usage:fast:batch:usInference:)` for one request.
    public static func cost(model: String, input: Int, output: Int, cacheRead: Int, cacheWrite5m: Int, cacheWrite1h: Int) -> Double? {
        guard input >= 0, output >= 0, cacheRead >= 0, cacheWrite5m >= 0, cacheWrite1h >= 0,
              let p = price(for: model) else { return nil }
        let c = Double(input) * p.input + Double(output) * p.output + Double(cacheRead) * p.cacheRead
            + Double(cacheWrite5m) * p.cacheWrite5m + Double(cacheWrite1h) * p.cacheWrite1h
        return c / 1_000_000
    }

    /// Estimates API-equivalent USD cost for one request, applying single-request long-prompt and service-tier rates.
    public static func cost(model: String, usage: TokenCounts, fast: Bool, batch: Bool, usInference: Bool) -> Double? {
        guard usage.input >= 0, usage.output >= 0, usage.cacheRead >= 0,
              usage.cacheWrite5m >= 0, usage.cacheWrite1h >= 0 else { return nil }
        if fast && batch { return nil }
        let long = fast ? nil : longPromptPrice(for: model, usage: usage)
        guard let p = long ?? (fast ? fastPrice(for: model) : price(for: model)) else { return nil }
        var c = Double(usage.input) * p.input + Double(usage.output) * p.output + Double(usage.cacheRead) * p.cacheRead
            + Double(usage.cacheWrite5m) * p.cacheWrite5m + Double(usage.cacheWrite1h) * p.cacheWrite1h
        if batch { c *= batchMultiplier }
        if usInference { c *= usInferenceMultiplier }
        return c / 1_000_000
    }

    public static let longPrompt: [String: (above: Int, price: ModelPrice)] = [
        "claude-haiku-5-5": (100_000, ModelPrice(input: 0.5, output: 2.5, cacheRead: 0.05, cacheWrite5m: 0.625, cacheWrite1h: 1, longContextPremium: false)),
    ]

    public static func longPromptPrice(for model: String, usage: TokenCounts) -> ModelPrice? {
        guard usage.input >= 0, usage.output >= 0, usage.cacheRead >= 0,
              usage.cacheWrite5m >= 0, usage.cacheWrite1h >= 0 else { return nil }
        guard let tier = row(for: model).flatMap({ longPrompt[$0.prefix] }) else { return nil }
        let promptTokens = Double(usage.input) + Double(usage.cacheRead) + Double(usage.cacheWrite5m) + Double(usage.cacheWrite1h)
        guard promptTokens > Double(tier.above) else { return nil }
        return tier.price
    }

    public static func displayName(_ model: String) -> String {
        model.replacingOccurrences(of: "claude-", with: "")
            .replacingOccurrences(of: "-20251001", with: "")
    }
}
