import Foundation

// #200 (-Echo): weather lines in the DJ house style, written on the device from one WeatherKit fact.
//
// Behind `WeatherHouseStyle.isEnabled` (off). Off, `FactInterludeComposer` keeps the plain #401
// templates byte for byte. On, the same two paths get these lines instead:
// - ordinary break: one short line through `FactExtraLineSource` -> `DJScriptWriter` (12 s break cap;
//   this line has its own `maxExtraLineSeconds` cap and is the first line the writer drops);
// - briefing interlude: `briefingLines(...)`, inside the 45 s budget.
// No new scheduler, renderer or presentation state: these are strings for the existing
// `DJBreakPreparer` / `VoiceRenderer` path, which already speaks one line at a time.
//
// Rules:
// - Every spoken value is a validated WeatherKit field (`FactInterludeComposer.values`). The only
//   words not from a field are template words: a mood bucket ("a hot one", "bundle up") is picked
//   from WeatherKit's condition code (an exact enum match) and the temperature against fixed
//   thresholds, never from a guess.
// - A fact older than `maxAge` at air time, or past its expiry, is stale: the line is skipped and
//   counted (`FactCueCounts.expired`), never held for a later show. Missing fields: skipped and
//   counted as `unavailable`. Over the cap: skipped and counted as `overCap`.
// - Every line names Apple Weather aloud ({source}); the visual Apple Weather mark and legal link
//   stay where #401 put them (`WeatherAttributionView`).
// - Lines never name the listener's place.

public enum WeatherHouseStyle {
    /// The shared flag, `WeatherInterludes.isEnabled` (off until the owner OKs the spoken copy;
    /// the PR body has the samples). A passthrough, not a second switch.
    public static var isEnabled: Bool { WeatherInterludes.isEnabled }

    /// A reading older than this at air time is not spoken, even if its expiry says it may be.
    /// Matches `WeatherKitWeatherProvider.maximumValidity`.
    public static let maxAge: TimeInterval = 30 * 60

    /// Slowest rate measured on rendered DJ clips (Phonon 31m prototype, 2026-10-27: 9 clips,
    /// 14.13-16.33 chars/s), rounded down so the estimate runs long, never short.
    /// Not measured on the AVSpeech voice the app ships; measured audio replaces it on device.
    public static let measuredCharsPerSecond = 14.0

    /// Seconds to say `text`: the longer of the 150 wpm word estimate and the chars/s estimate.
    public static func estimatedSeconds(_ text: String) -> Int {
        let byChars = Int((Double(text.count) / measuredCharsPerSecond).rounded(.up))
        return max(byChars, DefaultBriefingPlanner.estimatedSpokenSeconds(for: text))
    }

    // MARK: - Buckets

    public enum Bucket: String, CaseIterable, Sendable {
        case severe, snow, rain, windy, hot, cold, clear, general
    }

    /// Every case of WeatherKit's `WeatherCondition`, by its raw value (Apple docs, iOS 16+). The
    /// raw value is stable and not localized, unlike `condition.description`. Core builds on Linux
    /// without WeatherKit, so the codes are mirrored here and pinned by a test.
    public enum ConditionCode: String, CaseIterable, Sendable {
        case blowingDust, clear, cloudy, foggy, haze, mostlyClear, mostlyCloudy, partlyCloudy, smoky
        case breezy, windy
        case drizzle, heavyRain, isolatedThunderstorms, rain, sunShowers, scatteredThunderstorms,
             strongStorms, thunderstorms
        case frigid, hot
        case flurries, sleet, snow, sunFlurries, wintryMix
        case blizzard, blowingSnow, freezingDrizzle, freezingRain, heavySnow
        case hail, hurricane, tropicalStorm

        /// The line group a condition belongs to by itself. Nil: decided by the temperature
        /// (hot and cold) and then the general or clear groups.
        var bucket: Bucket? {
            switch self {
            case .isolatedThunderstorms, .scatteredThunderstorms, .strongStorms, .thunderstorms, .hail,
                 .hurricane, .tropicalStorm, .blizzard: return .severe
            case .flurries, .sleet, .snow, .sunFlurries, .wintryMix, .blowingSnow, .freezingDrizzle,
                 .freezingRain, .heavySnow: return .snow
            case .drizzle, .heavyRain, .rain, .sunShowers: return .rain
            case .breezy, .windy: return .windy
            case .hot: return .hot
            case .frigid: return .cold
            case .clear, .mostlyClear, .blowingDust, .cloudy, .foggy, .haze, .mostlyCloudy, .partlyCloudy, .smoky: return nil
            }
        }
        var isClear: Bool { self == .clear || self == .mostlyClear }
    }

    /// Hot at or above 90 F / 32 C, cold at or below 32 F / 0 C.
    public static func isHot(_ t: Int, _ unit: TemperatureUnit) -> Bool { unit == .celsius ? t >= 32 : t >= 90 }
    public static func isCold(_ t: Int, _ unit: TemperatureUnit) -> Bool { unit == .celsius ? t <= 0 : t <= 32 }

    /// The group comes from WeatherKit's condition code (an exact enum match, never a word in the
    /// spoken text). A code with no group of its own falls to the temperature (hot, cold), then
    /// clear, then general. A nil or unknown code is general (or hot or cold by temperature).
    public static func bucket(conditionCode: String?, temperature: Int, unit: TemperatureUnit) -> Bucket {
        let code = conditionCode.flatMap(ConditionCode.init(rawValue:))
        if let own = code?.bucket { return own }
        if isHot(temperature, unit) { return .hot }
        if isCold(temperature, unit) { return .cold }
        return code?.isClear == true ? .clear : .general
    }

    // MARK: - Templates (fact fields only; every line names {source})

    /// Ordinary-break lines, short enough for `maxExtraLineSeconds` with ordinary values.
    public static let short: [Bucket: [String]] = [
        .severe: [
            "{source} reports {condition} right now, {temperature} degrees.",
            "It's {condition} out there, {temperature} degrees, per {source}.",
        ],
        .snow: [
            "{Condition} and {temperature} degrees out there, per {source}.",
            "{source} has {condition} right now, at {temperature} degrees.",
            "Bundle up: {condition}, {temperature} degrees, says {source}.",
        ],
        .rain: [
            "{Condition} and {temperature} degrees out there, says {source}.",
            "{source} has {condition} right now, {temperature} degrees.",
            "Heads up, it's {condition}. {temperature} degrees, per {source}.",
        ],
        .windy: [
            "It's {condition} out there, {temperature} degrees, per {source}.",
            "{Condition} and {temperature} degrees. Hold onto your hat. That's {source}.",
            "{source} has it {condition} at {temperature} degrees.",
        ],
        .hot: [
            "A hot one: {temperature} degrees and {condition}, per {source}.",
            "{source} has it at {temperature} degrees and {condition}. Stay cool.",
            "{temperature} degrees and {condition} out there, says {source}.",
        ],
        .cold: [
            "Bundle up: {temperature} degrees and {condition}, per {source}.",
            "A cold one, {temperature} degrees and {condition}, says {source}.",
            "{source} has it at just {temperature} degrees, {condition}.",
        ],
        .clear: [
            "{Condition} skies and {temperature} degrees out there, per {source}.",
            "{source} has it {condition} at {temperature} degrees right now.",
            "Quick look outside: {condition}, {temperature} degrees, says {source}.",
        ],
        .general: [
            "It's {temperature} degrees and {condition} out there, per {source}.",
            "{Condition} and {temperature} degrees right now, says {source}.",
            "Quick weather check: {condition}, {temperature} degrees, per {source}.",
        ],
    ]

    /// Briefing openers, fullest first within each variant: high and low, high only, low only, neither.
    public static let briefingMain: [[String]] = [
        [
            "Here's the weather from {source}: {temperature} degrees and {condition} right now, with a high of {high} and a low of {low} today.",
            "Here's the weather from {source}: {temperature} degrees and {condition} right now, with a high of {high} today.",
            "Here's the weather from {source}: {temperature} degrees and {condition} right now, with a low of {low} today.",
            "Here's the weather from {source}: {temperature} degrees and {condition} right now.",
        ],
        [
            "Your weather, from {source}: it's {condition} and {temperature} degrees, with today's high at {high} and the low at {low}.",
            "Your weather, from {source}: it's {condition} and {temperature} degrees, with today's high at {high}.",
            "Your weather, from {source}: it's {condition} and {temperature} degrees, with today's low at {low}.",
            "Your weather, from {source}: it's {condition} and {temperature} degrees.",
        ],
        [
            "A look outside, courtesy of {source}: {condition}, {temperature} degrees. Today runs from a low of {low} to a high of {high}.",
            "A look outside, courtesy of {source}: {condition}, {temperature} degrees, and a high of {high} today.",
            "A look outside, courtesy of {source}: {condition}, {temperature} degrees, and a low of {low} today.",
            "A look outside, courtesy of {source}: {condition}, {temperature} degrees.",
        ],
    ]
    /// WeatherKit's daily chance covers any precipitation, so the line does not say rain or snow.
    public static let precipitation = "The chance of precipitation today is {precipitationChance} percent."
    /// One closing touch per bucket (template words only; no fact). Severe gets none.
    public static let closing: [Bucket: String] = [
        .snow: "Take it easy on the roads.",
        .rain: "Might be an umbrella day.",
        .windy: "Hold onto your hat.",
        .hot: "Stay cool out there.",
        .cold: "Bundle up if you're heading out.",
    ]

    public static var allTemplates: [String] {
        Bucket.allCases.flatMap { short[$0] ?? [] } + briefingMain.flatMap { $0 } + [precipitation]
    }

    // MARK: - Lines

    public enum Outcome: Equatable, Sendable {
        case line(FactLine)
        case stale, missingData, overCap
    }

    /// Fresh at `airBy`: live, and observed no more than `maxAge` before it (nor from the future).
    public static func isFresh(_ fact: BroadcastFact, airBy: Date) -> Bool {
        guard fact.isLive(at: airBy) else { return false }
        let age = airBy.timeIntervalSince(fact.observedAt)
        return age <= maxAge && age >= -5 * 60
    }

    /// "1 degrees" reads badly; a template's "degrees" after a value of 1 or -1 becomes "degree".
    static func singular(_ template: String, _ v: [BroadcastFactField: String]) -> String {
        var t = template
        for f in [BroadcastFactField.temperature, .high, .low] where v[f] == "1" || v[f] == "-1" {
            t = t.replacingOccurrences(of: "{\(f.rawValue)} degrees", with: "{\(f.rawValue)} degree")
        }
        return t
    }

    static func make(_ text: String, _ fact: BroadcastFact, _ fields: [BroadcastFactField]) -> FactLine {
        FactLine(text: text, factID: fact.id, kind: fact.kind, provenance: fact.provenance, expiresAt: fact.expiresAt,
                 estimatedSeconds: estimatedSeconds(text), fields: fields)
    }

    /// An ordinary-break line: starting at `variant` in the bucket's pool, the first that fills and fits.
    public static func shortLine(_ w: WeatherFact, fact: BroadcastFact, airBy: Date, variant: Int,
                                 capSeconds: Int) -> Outcome {
        guard isFresh(fact, airBy: airBy) else { return .stale }
        let v = FactInterludeComposer.values(w, credit: fact.attribution)
        guard let t = v[.temperature].flatMap(Int.init), v[.condition] != nil, v[.source] != nil else { return .missingData }
        let pool = short[bucket(conditionCode: w.conditionCode, temperature: t, unit: w.unit)] ?? short[.general]!
        var filledAny = false
        for i in 0..<pool.count {
            guard let (text, fields) = FactLineTemplates.fill(singular(pool[(abs(variant) + i) % pool.count], v), v) else { continue }
            filledAny = true
            let line = make(text, fact, fields)
            if line.estimatedSeconds <= capSeconds { return .line(line) }
        }
        return filledAny ? .overCap : .missingData
    }

    /// A briefing line: the fullest opener of variant `variant` whose fields are present, then the
    /// precipitation sentence and the bucket's closing while they fit `capSeconds`.
    public static func briefingLine(_ w: WeatherFact, fact: BroadcastFact, airBy: Date, variant: Int,
                                    capSeconds: Int) -> Outcome {
        guard isFresh(fact, airBy: airBy) else { return .stale }
        let v = FactInterludeComposer.values(w, credit: fact.attribution)
        guard let t = v[.temperature].flatMap(Int.init), v[.condition] != nil, v[.source] != nil else { return .missingData }
        let options = briefingMain[abs(variant) % briefingMain.count]
        guard let (main, fields) = options.lazy.compactMap({ FactLineTemplates.fill(singular($0, v), v) }).first else {
            return .missingData
        }
        var text = main, used = fields
        if let (rain, rainFields) = FactLineTemplates.fill(precipitation, v),
           estimatedSeconds(text + " " + rain) <= capSeconds {
            text += " " + rain
            used += rainFields
        }
        if let close = closing[bucket(conditionCode: w.conditionCode, temperature: t, unit: w.unit)],
           estimatedSeconds(text + " " + close) <= capSeconds {
            text += " " + close
        }
        let line = make(text, fact, used)
        return line.estimatedSeconds <= capSeconds ? .line(line) : .overCap
    }
}
