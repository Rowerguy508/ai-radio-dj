import Foundation

// #442 option A+ (-Nova): what the resolver may do when a built-in song seed's catalog id does not
// resolve in the listener's storefront. Two steps, both bounded:
//   1. One catalog search per seed per build by the seed's artist plus title. A hit counts only
//      when its artist equals the seed's artist (case- and diacritic-insensitive) and its title
//      equals the seed's title, optionally followed by a version suffix ("(Remastered)",
//      "- Single Version").
//   2. When fewer than `minimumResolved` seeds resolve, the station's genre seeds (existing
//      catalog `.genre` seeds, Apple Music genre ids) join the build.
// Only `.catalog` `.song` seeds with a known artist are ever searched; library seeds never are.
// Nothing here logs: names stay in memory and the pool still reports counts only.

public struct StationSeedFallbacks: Sendable {
    /// A station's genre seeds, used when its build matches `seedIDs` exactly.
    public struct GenreFloor: Sendable, Equatable {
        public let seedIDs: Set<String>
        public let genres: [StationSeed]
        public init(seedIDs: Set<String>, genres: [StationSeed]) {
            self.seedIDs = seedIDs
            self.genres = genres
        }
    }

    /// Artist name per catalog song id.
    public let artists: [String: String]
    public let genreFloors: [GenreFloor]
    /// Fewer resolved seeds than this add the genre floor.
    public let minimumResolved: Int

    public init(artists: [String: String] = [:], genreFloors: [GenreFloor] = [], minimumResolved: Int = 3) {
        self.artists = artists
        self.genreFloors = genreFloors
        self.minimumResolved = minimumResolved
    }

    /// No search, no genre floor: the resolver's pre-#442 behaviour.
    public static let none = StationSeedFallbacks()

    /// The shipped built-in stations' artists and genre floors (`BuiltInStations`).
    public static let builtIn = StationSeedFallbacks(
        artists: BuiltInStations.all.reduce(into: [:]) { result, station in
            for entry in station.seedArtists { if let artist = entry.artist { result[entry.catalogID] = artist } }
        },
        genreFloors: BuiltInStations.all.map {
            GenreFloor(seedIDs: Set($0.configuration.seeds.map(\.catalogID)), genres: $0.genreFloor)
        })

    /// The artist to search with, or nil when this seed may not be searched.
    public func artist(for seed: StationSeed) -> String? {
        guard seed.source == .catalog, seed.kind == .song,
              let artist = artists[seed.catalogID], !Self.folded(artist).isEmpty else { return nil }
        return artist
    }

    /// The genre seeds for a build whose catalog seed ids are exactly a known station's.
    public func genreFloor(for seeds: [StationSeed]) -> [StationSeed] {
        let catalogIDs = Set(seeds.filter { $0.source == .catalog }.map(\.catalogID))
        guard !catalogIDs.isEmpty, seeds.allSatisfy({ $0.source == .catalog }) else { return [] }
        return genreFloors.first { $0.seedIDs == catalogIDs }?.genres ?? []
    }

    /// The first search result that is this seed's song.
    public func match(in results: [StationCandidate], title: String, artist: String) -> StationCandidate? {
        results.first { Self.isMatch($0, title, artist) }
    }

    /// Exact artist (case- and diacritic-insensitive) and a matching title.
    public static func isMatch(_ candidate: StationCandidate, _ title: String, _ artist: String) -> Bool {
        let want = folded(title)
        guard !want.isEmpty, folded(candidate.track.artistName) == folded(artist) else { return false }
        let got = folded(candidate.track.title)
        if got == want { return true }
        // "Title (Single Version)", "Title [Live]", "Title - Remastered 2011".
        for separator in [" (", " [", " - "] where got.hasPrefix(want + separator) { return true }
        return false
    }

    static func folded(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
