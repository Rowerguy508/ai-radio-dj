import Foundation

// #200 (-Echo): writes DJ lines from provider facts. Every word is a template word or a fact field;
// nothing is looked up, guessed or rounded into a new claim. Lines never name the listener's place
// ("here"), so a line read aloud does not say where they are.
//
// Two outputs, both into existing paths (no new scheduler, renderer or presentation state):
// - `extraLine(...)`: one optional line for an ordinary break, through `DJBreakExtraLineSource`
//   (`FactExtraLineSource`). `DJScriptWriter` still fits the break to the 12 s cap and drops this line first.
// - `briefingLines(...)`: weather for a briefing interlude, within 45 s. News stays in ordinary breaks
//   this round (owner, Nov 3): briefings skip it. Wiring into `NarrationHandoff` is a follow-up.
// Headlines are never read verbatim: only a validated paraphrase (`HeadlineSummary`) is spoken.

/// One line written from one fact.
public struct FactLine: Equatable, Sendable {
    public let text: String
    public let factID: UUID
    public let kind: BroadcastFactKind
    public let provenance: String
    public let expiresAt: Date
    /// Estimate at `DefaultBriefingPlanner.wordsPerMinute` (150 wpm). Measured audio replaces it.
    public let estimatedSeconds: Int
    /// Which fields of the fact the line speaks, in order (#199-style source tagging; never spoken).
    public let fields: [BroadcastFactField]

    /// The ordinary-break seam's line. Attribution `.presenter` is the closest existing case that
    /// does not need a `DJBreakSession` change; the provenance keeps it on the device.
    public var extraLine: DJExtraLine {
        DJExtraLine(text: text, attribution: .presenter, provenance: provenance, expiresAt: expiresAt)
    }
}

public struct FactInterludeComposer: Sendable {
    /// One fact line inside an ordinary break leaves room for the opener and closing (12 s cap).
    public var maxExtraLineSeconds: Int
    /// Whole briefing interlude (`DJCadence.maxBriefingBreakSeconds`).
    public var maxBriefingSeconds: Int
    /// A news summary line ("From <outlet>: <summary>.") in an ordinary break.
    public var maxNewsLineSeconds: Int
    public static let rainChanceToMention = 40
    /// #200 (-Echo): weather lines in the DJ house style (`WeatherHouseStyle`) instead of the plain
    /// templates. Defaults to `WeatherHouseStyle.isEnabled` (off) until the owner OKs the copy.
    public var weatherHouseStyle: Bool

    public init(cadence: DJCadence = DJCadence(), maxExtraLineSeconds: Int = 5, maxNewsLineSeconds: Int = 7,
                weatherHouseStyle: Bool = WeatherHouseStyle.isEnabled) {
        self.maxExtraLineSeconds = maxExtraLineSeconds
        self.maxBriefingSeconds = cadence.maxBriefingBreakSeconds
        self.maxNewsLineSeconds = maxNewsLineSeconds
        self.weatherHouseStyle = weatherHouseStyle
    }

    /// One fact line for an ordinary break, if a fact is still true at `airBy`: weather or a local
    /// (then national) news summary. `variant` picks the phrasing and alternates weather and news
    /// first; the writer's anti-repeat window handles repeats.
    public func extraLine(from facts: [BroadcastFact], airBy: Date, variant: Int = 0,
                          counts: inout FactCueCounts) -> FactLine? {
        let order: [BroadcastFactKind] = abs(variant) % 2 == 0 ? [.weather, .localNews, .news] : [.localNews, .news, .weather]
        for kind in order {
            for fact in facts where fact.kind == kind {
                guard fact.isLive(at: airBy) else { counts.expired += 1; continue }
                if weatherHouseStyle, case .weather(let w) = fact.payload {
                    // House style: fresh-only, and the first template in rotation that fits the cap.
                    // `variant / 2` is the template rotation and is coupled to the order above: even
                    // variants put weather first, so weather only ever sees even `variant`, and the
                    // halving keeps successive weather breaks on successive templates.
                    switch WeatherHouseStyle.shortLine(w, fact: fact, airBy: airBy, variant: variant / 2,
                                                       capSeconds: maxExtraLineSeconds) {
                    case .line(let line): counts.kept += 1; return line
                    case .stale: counts.expired += 1
                    case .missingData: counts.unavailable += 1
                    case .overCap: counts.overCap += 1
                    }
                    continue
                }
                let written: (String, [BroadcastFactField])?
                let cap: Int
                switch fact.payload {
                case .weather(let w):
                    written = Self.shortWeather(w, credit: fact.attribution, variant: variant / 2)
                    cap = maxExtraLineSeconds
                case .headlineSummary(let h):
                    written = Self.newsSummary(h)
                    cap = maxNewsLineSeconds
                case .headline:
                    counts.notParaphrased += 1   // never read verbatim
                    continue
                case .approvedSentence:
                    continue
                }
                guard let (text, fields) = written else { continue }
                let line = Self.line(text, fact, fields: fields)
                guard line.estimatedSeconds <= cap else { counts.overCap += 1; continue }
                counts.kept += 1
                return line
            }
        }
        return nil
    }

    /// Weather (then approved sentences) for a briefing interlude, fitted to `maxBriefingSeconds`
    /// (estimate). News is ordinary-break only this round and is skipped here. Facts not true at
    /// `airBy` are dropped and counted, never moved to a later show.
    public func briefingLines(from facts: [BroadcastFact], airBy: Date, variant: Int = 0,
                              counts: inout FactCueCounts) -> [FactLine] {
        var lines: [FactLine] = []
        var budget = maxBriefingSeconds
        let ordered = facts.filter { $0.kind == .weather } + facts.filter { [.personal, .artistInfo].contains($0.kind) }
        for fact in ordered {
            guard fact.isLive(at: airBy) else { counts.expired += 1; continue }
            if weatherHouseStyle, case .weather(let w) = fact.payload {
                switch WeatherHouseStyle.briefingLine(w, fact: fact, airBy: airBy, variant: variant, capSeconds: budget) {
                case .line(let line):
                    budget -= line.estimatedSeconds
                    counts.kept += 1
                    lines.append(line)
                case .stale: counts.expired += 1
                case .missingData: counts.unavailable += 1
                case .overCap: counts.overCap += 1
                }
                continue
            }
            let written: (String, [BroadcastFactField])?
            switch fact.payload {
            case .weather(let w): written = Self.longWeather(w, credit: fact.attribution)
            case .approvedSentence(let s):
                // Already written and approved by its owner (Nova's personal / Fry's catalog code).
                let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                written = clean.isEmpty || clean.contains(where: { "{}\n\r".contains($0) }) ? nil : (clean, [.sentence])
            case .headline, .headlineSummary: written = nil
            }
            guard let (text, fields) = written else { continue }
            let line = Self.line(text, fact, fields: fields)
            guard line.estimatedSeconds <= budget else { counts.overCap += 1; continue }
            budget -= line.estimatedSeconds
            counts.kept += 1
            lines.append(line)
        }
        return lines
    }

    // MARK: - Phrasing: fixed templates, fact fields only

    static func line(_ text: String, _ fact: BroadcastFact, fields: [BroadcastFactField]) -> FactLine {
        FactLine(text: text, factID: fact.id, kind: fact.kind, provenance: fact.provenance, expiresAt: fact.expiresAt,
                 estimatedSeconds: DefaultBriefingPlanner.estimatedSpokenSeconds(for: text), fields: fields)
    }

    /// The validated, speakable value of each field of a weather fact. A field that fails is absent
    /// (dropped, never repaired), and every template that needs it becomes unusable.
    static func values(_ w: WeatherFact, credit: FactAttribution) -> [BroadcastFactField: String] {
        var v: [BroadcastFactField: String] = [:]
        let c = w.condition.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !c.isEmpty, c.count <= 32, c.allSatisfy({ $0.isLetter || $0 == " " || $0 == "-" }) { v[.condition] = c }
        if (-80...140).contains(w.temperature) { v[.temperature] = String(w.temperature) }
        if let h = w.high, (-80...140).contains(h) { v[.high] = String(h) }
        if let l = w.low, (-80...140).contains(l) { v[.low] = String(l) }
        if let r = w.precipitationChancePercent, (rainChanceToMention...100).contains(r) { v[.precipitationChance] = String(r) }
        if let source = source(credit.spokenName) { v[.source] = source }
        return v
    }

    static func source(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 40, !name.contains(where: { "{}<>\n\r|:".contains($0) }) else { return nil }
        return name
    }

    static func shortWeather(_ w: WeatherFact, credit: FactAttribution, variant: Int) -> (String, [BroadcastFactField])? {
        let pool = FactLineTemplates.weatherShort
        return FactLineTemplates.fill(pool[abs(variant) % pool.count], values(w, credit: credit))
    }

    /// Main sentence (the fullest template whose fields are all present), plus the rain sentence
    /// when its chance is worth saying.
    static func longWeather(_ w: WeatherFact, credit: FactAttribution) -> (String, [BroadcastFactField])? {
        let v = values(w, credit: credit)
        guard let main = FactLineTemplates.weatherLong.lazy.compactMap({ FactLineTemplates.fill($0, v) }).first else { return nil }
        guard let rain = FactLineTemplates.fill(FactLineTemplates.rain, v) else { return main }
        return (main.0 + " " + rain.0, main.1 + rain.1)
    }

    /// "From <outlet>: <summary>." The outlet is always named. The summary was validated against its
    /// headline (`HeadlineParaphraseValidator`); here it is only re-checked for markup and length.
    static func newsSummary(_ h: HeadlineSummary) -> (String, [BroadcastFactField])? {
        guard let outlet = source(h.outlet) else { return nil }
        var text = h.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if let last = text.last, ".!?".contains(last) { text.removeLast() }
        guard !text.isEmpty, !text.contains(where: { "{}<>|:\n\r\"".contains($0) }),
              !PromptInjectionSanitizer().isSuspicious(text) else { return nil }
        return FactLineTemplates.fill(FactLineTemplates.news, [.outlet: outlet, .summary: text])
    }
}

/// #200: the allow-list of fact phrasings (same pattern as #199's `CatalogFactLine.templates`).
/// The only placeholders are `BroadcastFactField`s; a template with any field missing is unusable.
/// Every line credits its source aloud.
public enum FactLineTemplates {
    public static let weatherShort = [
        "It's {temperature} degrees and {condition} here, says {source}.",
        "{Condition} and {temperature} degrees right now, says {source}.",
    ]
    /// Fullest first.
    public static let weatherLong = [
        "From {source}: it's {temperature} degrees and {condition} here, with a high of {high} and a low of {low} today.",
        "From {source}: it's {temperature} degrees and {condition} here, with a high of {high} today.",
        "From {source}: it's {temperature} degrees and {condition} here.",
    ]
    public static let rain = "{precipitationChance} percent chance of rain."
    /// A paraphrase, never the headline (no template has a `{headline}` placeholder).
    public static let news = "From {outlet}: {summary}."
    public static var all: [String] { weatherShort + weatherLong + [rain, news] }

    /// Fills every placeholder from `values`, or nil when one is missing. `{Field}` capitalizes the
    /// value's first letter. Returns the fields used, in order (the line's provenance).
    public static func fill(_ template: String, _ values: [BroadcastFactField: String]) -> (String, [BroadcastFactField])? {
        var out = "", used: [BroadcastFactField] = [], rest = Substring(template)
        while let open = rest.firstIndex(of: "{") {
            guard let close = rest[open...].firstIndex(of: "}") else { return nil }
            out += rest[..<open]
            let name = String(rest[rest.index(after: open)..<close])
            let capital = name.first?.isUppercase == true
            let key = capital ? name.prefix(1).lowercased() + name.dropFirst() : name
            guard let field = BroadcastFactField(rawValue: key), let value = values[field], !value.isEmpty else { return nil }
            out += capital ? value.prefix(1).uppercased() + value.dropFirst() : value
            used.append(field)
            rest = rest[rest.index(after: close)...]
        }
        out += rest
        return (out, used)
    }
}

/// `DJBreakExtraLineSource` over the latest gathered facts. Not wired by default: the app sets
/// `DJScriptWriter.extraLineSource` once a provider is enabled. Thread-safe snapshot.
public final class FactExtraLineSource: DJBreakExtraLineSource, @unchecked Sendable {
    private let lock = NSLock()
    private var facts: [BroadcastFact] = []
    private var variant = 0
    /// #200 (-Echo): one step per briefing offered, so successive briefings rotate the phrasing
    /// (the composer's `variant`). Separate from `variant`, which pairs with the ordinary-break order.
    private var briefingVariant = 0
    private var counts = FactCueCounts()
    private let composer: FactInterludeComposer
    private let now: @Sendable () -> Date
    /// How far ahead a planned line may air. A fact that ends sooner is not offered.
    private let airLead: TimeInterval
    /// #200 (-Echo): offer a weather line to briefing breaks. `WeatherInterludes.isEnabled` (off).
    private let briefingWeather: Bool

    public init(composer: FactInterludeComposer = FactInterludeComposer(), airLead: TimeInterval = 5 * 60,
                now: @escaping @Sendable () -> Date = DJBreakPreparer.systemNow,
                briefingWeather: Bool = WeatherInterludes.isEnabled) {
        self.composer = composer
        self.airLead = airLead
        self.now = now
        self.briefingWeather = briefingWeather
    }

    public func update(_ facts: [BroadcastFact]) { lock.withLock { self.facts = facts } }
    /// Withdrawal or purge: offer nothing until the next update.
    public func clear() { lock.withLock { facts = [] } }
    /// Count-only diagnostics since the last read.
    public func takeCounts() -> FactCueCounts { lock.withLock { defer { counts = FactCueCounts() }; return counts } }

    public func extraLine(after previous: DJTrack, before next: DJTrack, shape: DJBreakShape) -> DJExtraLine? {
        lock.withLock {
            let airBy = now().addingTimeInterval(airLead)
            facts.removeAll { !$0.isLive(at: now()) }
            defer { variant += 1 }
            return composer.extraLine(from: facts, airBy: airBy, variant: variant, counts: &counts)?.extraLine
        }
    }

    /// #200 (-Echo): the weather line for a briefing break, from `composer.briefingLines` (weather
    /// facts only), fitted to `budgetSeconds`. Flag off: nothing, and nothing counted. A fact that
    /// is not true at air time is counted `expired` and stays out: never kept for a later show.
    public func briefingLines(budgetSeconds: Int) -> DJBriefingExtraLines {
        guard briefingWeather, budgetSeconds > 0 else { return DJBriefingExtraLines() }
        return lock.withLock {
            let airBy = now().addingTimeInterval(airLead)
            var fitted = composer
            fitted.maxBriefingSeconds = budgetSeconds
            var skipped = FactCueCounts()
            defer { briefingVariant += 1 }
            let lines = fitted.briefingLines(from: facts.filter { $0.kind == .weather }, airBy: airBy,
                                             variant: briefingVariant, counts: &skipped)
            counts.expired += skipped.expired
            counts.overCap += skipped.overCap
            counts.unavailable += skipped.unavailable
            // Not `kept`: an offer is not a line in a break. `DJScriptWriter.plan` counts kept
            // when it takes the line (`DJSessionPlan.briefingFactSkips`).
            return DJBriefingExtraLines(lines: lines.map(\.extraLine), skipped: skipped)
        }
    }
}
