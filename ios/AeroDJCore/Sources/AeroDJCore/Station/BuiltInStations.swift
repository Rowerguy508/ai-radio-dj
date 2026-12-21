import Foundation

// Built-in stations (#442). Morning Calm and Late Night are real stations: each has
// catalog song seeds, so the existing seed engine (`CatalogStationSeedResolver`,
// `StationPoolBuilder`) can build a queue. No second catalog. The ids match the
// rows the phone and CarPlay already list.
//
// #442 option A+ (-Nova): each song seed also carries its artist (from Apple's catalog lookup of
// the same US id), so a storefront where the id is missing can find the song by one exact artist
// plus title search, and each station names its genre floor (existing catalog genre seeds) for a
// build where fewer than 3 seeds resolve (`StationSeedFallbacks`). The seeds themselves are
// unchanged; the option choice and the seed list still await the owner.

/// One station that ships with the app.
public struct BuiltInStation: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let name: String
    /// Shown on the station row. Fixed copy, not a listener's words.
    public let summary: String
    public let configuration: StationConfiguration
    /// #442: each song seed's artist, for the missing-id search. Nil when not sourced.
    public let seedArtists: [SeedArtist]
    /// #442: catalog genre seeds added when fewer than 3 song seeds resolve.
    public let genreFloor: [StationSeed]

    public struct SeedArtist: Equatable, Sendable {
        public let catalogID: String
        public let artist: String?
        public init(catalogID: String, artist: String?) {
            self.catalogID = catalogID
            self.artist = artist
        }
    }

    public init(id: UUID, name: String, summary: String, configuration: StationConfiguration,
                seedArtists: [SeedArtist] = [], genreFloor: [StationSeed] = []) {
        self.id = id
        self.name = name
        self.summary = summary
        self.configuration = configuration
        self.seedArtists = seedArtists
        self.genreFloor = genreFloor
    }
}

public enum BuiltInStations {
    public static let morningCalm = BuiltInStation(
        id: UUID(uuidString: "7C2A1B10-4E5F-4A6B-8C9D-0E1F2A3B4C5D")!,
        name: "Morning Calm",
        summary: "Warm, unhurried host",
        configuration: StationConfiguration(
            genres: ["indie folk", "soul"],
            moods: ["calm", "warm"],
            energy: 0.35,
            discovery: 0.25,
            personality: .warm,
            commentary: .occasional,
            briefing: .init(enabled: false),
            seeds: morningCalmSeeds.map(\.seed),
            reach: .related),
        seedArtists: morningCalmSeeds.map(\.artist),
        genreFloor: [genre("10", "Singer/Songwriter"), genre("15", "R&B/Soul")])

    public static let lateNight = BuiltInStation(
        id: UUID(uuidString: "8D3B2C21-5F60-4B7C-9D0E-1F2A3B4C5D6E")!,
        name: "Late Night",
        summary: "Smooth vinyl-bar vibes",
        configuration: StationConfiguration(
            genres: ["jazz", "downtempo"],
            moods: ["calm"],
            energy: 0.2,
            discovery: 0.15,
            personality: .minimal,
            commentary: .rare,
            briefing: .init(enabled: false),
            seeds: lateNightSeeds.map(\.seed),
            reach: .related),
        seedArtists: lateNightSeeds.map(\.artist),
        genreFloor: [genre("11", "Jazz"), genre("1057", "Downtempo")])

    public static let all: [BuiltInStation] = [morningCalm, lateNight]

    public static func station(id: UUID) -> BuiltInStation? {
        all.first { $0.id == id }
    }

    /// Mellow morning songs. Catalog ids from the Apple Music catalog (US storefront).
    private static let morningCalmSeeds: [Entry] = [
        song("1625058461", "Don't Know Why", "Norah Jones"),
        song("1440857786", "Better Together", "Jack Johnson"),
        song("724884380", "Put Your Records On", "Corinne Bailey Rae"),
        song("828118037", "Heartbeats", "José González"),
        song("391725492", "Lovely Day", "Bill Withers"),
        song("1440857795", "Banana Pancakes", "Jack Johnson"),
        song("5644874", "Naked As We Came", "Iron & Wine"),
        song("281086428", "White Winter Hymnal", "Fleet Foxes"),
    ]

    /// Late-night songs. Catalog ids from the Apple Music catalog (US storefront).
    private static let lateNightSeeds: [Entry] = [
        song("604770244", "Smooth Operator", "Sade"),
        song("268443097", "So What", "Miles Davis"),
        song("1440865800", "My Funny Valentine", "Chet Baker"),
        song("1625058484", "Come Away With Me", "Norah Jones"),
        song("1794866252", "Tadow", "Masego"),
        song("1266067536", "Nothing's Gonna Hurt You Baby", "Cigarettes After Sex"),
        song("1440653206", "Glory Box", "Portishead"),
        song("693063876", "La Femme d'argent", "Air"),
    ]

    /// A seed plus its artist. Artists are from Apple's catalog lookup of the same US ids.
    private struct Entry {
        let seed: StationSeed
        let artist: BuiltInStation.SeedArtist
    }

    private static func song(_ id: String, _ name: String, _ artist: String?) -> Entry {
        Entry(seed: StationSeed(kind: .song, catalogID: id, name: name, source: .catalog),
              artist: .init(catalogID: id, artist: artist))
    }

    /// An existing catalog genre seed (Apple Music genre id, digits only).
    private static func genre(_ id: String, _ name: String) -> StationSeed {
        StationSeed(kind: .genre, catalogID: id, name: name, source: .catalog)
    }
}
