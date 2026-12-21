import AeroDJCore
import Foundation

/// The composition root: the one place that decides which services the app runs with.
///
/// `live` uses the real EventKit calendar, on-device voice and a live station
/// configuration that grants no integration. The test station (Debug builds only,
/// enabled by the `-AeroDJTestStation YES` launch argument) swaps in synthetic
/// fixtures, an in-memory $0 on-device voice renderer and fixture station
/// configuration. Nothing else differs between the two.
@MainActor
struct AppDependencies {
    let mode: AppRuntimeMode
    let contextSources: [any ContextSource]
    let voice: VoiceRenderer
    let cadence: DJCadence
    let station: StationConfigurationModel
    /// The one app-scoped playback session. Layouts receive it; none creates another.
    let playback: MusicKitService
    /// The one interlude player. Created with the DJ session, not inside PlayerView,
    /// so a clip can be stopped after that screen is gone.
    let interlude: InterludePlaybackAdapter
    let dj: DJPresentationStore
    /// The one Studio model (#56). Created here, never in a view.
    let studio: StudioPresentationModel
    /// The one DJ session: plans breaks, prepares narration while a song plays, hands prepared breaks out at natural boundaries.
    let djSession: DJBreakSession
    /// Live only: the store for notes the listener picked (`.fileImporter`). `nil` in the
    /// test station, so the file picker is not offered there.
    let pickedNotes: LiveConnectionSources?
    /// Station queue (-Atlas; flagged for Claude): live only. Feeds the built station into the
    /// player at natural boundaries and on an idle Play. `nil` in the test station.
    let stationQueue: StationQueuePlayer?
    /// DJ talk-over (-Fry, flagged; docs/dj-talkover.md). App-scoped like the interlude, so a
    /// fold or a view change never touches a voice in flight.
    let talkover: TalkoverCoordinator
    /// Station ratings (-Nova, PR B): the one book, loaded at launch.
    let ratings: StationRatingsModel
    /// The rating button's controller, injected at the app root as `\.songRating`.
    let songRating: SongRatingController
    /// #401 (-Fry): local weather and news, live only (consent-gated; `\.localFacts`). `nil` in
    /// the test station, so its breaks and screens are unchanged.
    let localFacts: LocalFactsHost?
    /// Sentinel's #410 n4 (-Fry): the one purge-all, for the Settings row
    /// (`PersonalDataReset`). The same purger Connections and the session use.
    let purger: NarrationPurger
    /// The 18+ answer the Settings reset clears. The same Keychain item the cloud-voice gate reads.
    let paidVoiceAge: PaidVoiceAgeStore

    /// Starts the Studio and the DJ session once per launch.
    func start() async {
        await studio.start()
        // Before the station queue's first build, so it is screened from the start.
        await ratings.load()
        // #401: the take-time fact gate and the purge listeners before any break plays.
        await localFacts?.start(isPlaying: { MusicKitService.shared.isPlaying })
        await djSession.start()
        // #332: station starts read the same briefing provider as a song tap.
        stationQueue?.start(briefing: djSession.briefingProvider(studio: studio))
    }

    static func make(defaults: UserDefaults = .standard) -> AppDependencies {
        #if DEBUG
        // Release builds do not compile this branch, so the flag is never read there.
        if AppRuntimeMode.resolve(testStationFlag: TestStation.isEnabled(defaults: defaults),
                                  allowsTestStation: true) == .testStation {
            return testStation()
        }
        #endif
        return live()
    }

    private static func live() -> AppDependencies {
        // Live connection sources (Fry, #61): EventKit for calendars the listener chooses, a
        // security-scoped reader for .md files they pick, the App Group inbox when it exists.
        // Consent is derived from those sources, never assumed.
        let composition = ConnectionsComposition.make(
            mode: .live,
            live: .init(calendar: { EventKitCalendarReader() },
                        files: { SecurityScopedNoteReader() },
                        store: { FileConnectionChoicesStore(fileURL: supportURL("Connections/choices.json")) },
                        shareInbox: { SharedInboxReview.appGroupInbox().map { [SharedInboxConnectionProvider(review: $0)] } ?? [] })
        )
        let station = StationConfigurationModel(store: FileStationConfigurationStore(fileURL: stationFileURL()),
                                                consent: composition.consent)
        let voice = VoiceRenderer.liveDefault()
        if voice.routes.contains(where: { $0.providerID == PhononModelPin.providerID }) {
            Task { await PhononModelCoordinator.shared.start() }
        }
        let dj = DJPresentationStore()
        // One preparer per launch: revoking a source purges prepared breaks as well as cached audio.
        // Bundled presenter clips (Fry): build 27 ships an empty manifest, so nothing resolves and
        // every cue takes today's path. A missing or malformed resource is also empty.
        let bundledClips = BundledClipResolver(
            manifest: .load(contentsOf: Bundle.main.url(forResource: BundledClipManifest.resourceName,
                                                        withExtension: BundledClipManifest.resourceExtension)),
            directory: Bundle.main.resourceURL ?? Bundle.main.bundleURL,
            access: .buildDefault)
        // The 4 s closing cap applies only while talk-over is on: the same flag the coordinator
        // reads (the Settings toggle, else ON on a live station). P0 build 26, -Fry.
        // #719: tester and owner builds pass the live 18+ store. Other builds pass nil.
        // The flag wraps a statement, not an argument: Swift rejects #if inside a call.
        #if AERODJ_TESTER_VOICE || AERODJ_OWNER_AB
        let cloudVoiceAge: (any PaidVoiceAgeProviding)? = PaidVoiceAgeStore.live
        #else
        let cloudVoiceAge: (any PaidVoiceAgeProviding)? = nil
        #endif
        let preparer = DJBreakPreparer(renderer: voice, userID: "listener", stationID: "default", cadence: DJCadence(),
                                       talkOverEnabled: {
                                           // #525: on AirPlay (remote flag on) breaks are prepared on the gap-break path.
                                           DJLongFormRouteState.shared.preparerTalkOverEnabled(talkoverFlag: DJTalkoverFlag.isEnabled())
                                       },
                                       cloudVoiceConsent: TesterCloudVoiceConsentHooks.preparerConsent,
                                       age: cloudVoiceAge,
                                       bundledClips: bundledClips)
        // Tester and owner A/B builds (Echo's N2 on #395, #433): a decline drops prepared cloud breaks and cached cloud clips.
        TesterCloudVoiceConsentHooks.attach(preparer: preparer, renderer: voice)
        // #397 (-Sentinel): cloud clips left from a decline or a superseded acceptance (copy v2
        // or earlier) are deleted at launch, before any sheet can grant again. Tester and owner
        // A/B builds only; nil in every other build.
        if let consent = TesterCloudVoiceConsentHooks.preparerConsent {
            Task { await voice.purgeCloudClipsAtLaunch(isGranted: consent) }
        }
        // #401 (-Fry): local weather (WeatherKit) and, in the tester build only, local news
        // (GDELT), each fact one on-device line. Nothing is gathered and no location is read
        // before the listener opts in (Tune → DJ → Local weather & news).
        let localFacts = makeLocalFacts(preparer: preparer)
        // #332: one once-a-day ledger for song taps and station starts, kept across relaunches.
        let djSession = DJBreakSession(preparer: preparer, station: station, dj: dj,
                                       personalUpdates: PersonalUpdateLedger(store: UserDefaultsPersonalUpdatePlayStore()),
                                       extraLineSource: localFacts.wiring.source,
                                       lineMemory: FileSpokenLineMemoryStore(fileURL: supportURL("DJLineMemory/recent-templates.json")))
        // #145 edge (-Fry): a failed tap right after a held tap follows the queue MusicKit has loaded.
        djSession.loadedQueueTrackIDs = { MusicKitService.shared.queue.map(\.id) }
        let interlude = makeInterlude(session: djSession, playback: MusicKitService.shared, dj: dj)
        interlude.acknowledgementClip = interruptionAcknowledgement(voice: voice, userID: "listener", stationID: "default")
        let talkover = TalkoverCoordinator(music: MusicKitService.shared, interlude: interlude, djSession: djSession)
        wireSongSeek(session: djSession, playback: MusicKitService.shared, talkover: talkover)
        let purger = NarrationPurger(cache: voice.cache, preparer: preparer, session: djSession)
        // The same purger handles sources that expire mid-show (checked at each song boundary).
        djSession.purger = purger
        predecodeGapBreaks(preparer: preparer, purger: purger, interlude: interlude) // #526 G3
        // #199: artist and song facts from the Apple Music catalog (MusicKit) only.
        djSession.catalogFactsSource = MusicKitCatalogFactsSource()
        #if DEBUG
        precondition(djSession.isWiredForPurge, "purger and stop hook are set before playback")
        #else
        // Release: never crash at launch over the wiring check. Re-apply the same wiring instead.
        if djSession.purger == nil { djSession.purger = purger }
        if djSession.onBreakMustStop == nil {
            djSession.onBreakMustStop = { [interlude] reason, afterTrack in
                interlude.stopCurrentInterlude(reason: reason, afterTrack: afterTrack)
            }
        }
        #endif
        let connections = ConnectionsModel(
            station: station,
            sourceReader: composition.sourceReader,
            providers: composition.providers,
            purger: purger)
        let recipes = StationRecipeLibrary(store: FileStationRecipeStore(fileURL: supportURL("StationRecipes/recipes.json")))
        let catalogSource = MusicCatalogSeedSource()   // one actor: seed search and genres (-Atlas)
        let studio = StudioPresentationModel(station: station, recipes: recipes, connections: connections, dj: dj,
                                             // Add-station search (Atlas): catalog + on-device library playlists.
                                             seedSearch: catalogSource,
                                             // Genres from Apple Music: the same actor and cache as seedSearch (-Atlas).
                                             // Feeds Tune > Genres chips and the add-station genre step.
                                             genreProvider: catalogSource,
                                             seedSearchFailureKind: StudioSearchModel.searchFailureKind)
        // Station ratings (-Nova, PR B): on this device only, not backed up; "purge all" deletes them.
        let ratings = StationRatingsModel(store: FileStationRatingStore(fileURL: FileStationRatingStore.defaultURL(
            applicationSupport: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])))
        ratings.listen(to: .shared)
        let stationQueue = StationQueuePlayer(
            music: MusicKitService.shared, station: station, djSession: djSession, talkover: talkover,
            ratings: { [weak studio, weak station] in
                guard let station else { return .none }
                return ratings.bias(recipeID: SongRatingController.liveRecipeID(studio: studio, station: station),
                                    configuration: station.committedDisplayed)
            })
        // Sentinel's #396 N1: a purge-all (consent withdrawal) also drops the DJ session's excluded
        // songs and rebuilds the staged queue without the old ratings. Set before `load()` (start).
        ratings.resetOnPurge(session: djSession, rebuildQueue: { [weak stationQueue] in stationQueue?.ratingsPurged() })
        #if AERODJ_P0_DIAG
        // Echo's #396 room N1: a break narrowed for an excluded song leaves a counts-only row.
        djSession.onExcludedCuesDropped = { k, counts in
            P0EventTraceHost.shared.talkover { trace, t in _ = trace.breakNarrowed(counts, afterTrack: k, at: t) }
        }
        // Echo's N2 on #398: a break dropped for cloud-voice consent (tester build only; the
        // preparer reports nothing without a consent check) leaves a counts-only row.
        Task {
            await preparer.observeCloudVoiceDrops { k, counts in
                Task { @MainActor in
                    P0EventTraceHost.shared.talkover { trace, t in _ = trace.cloudVoiceDropped(counts, afterTrack: k, at: t) }
                }
            }
        }
        #endif
        return AppDependencies(
            mode: .live,
            // Calendar: only calendars the listener chose. Notes: only approved picked notes.
            contextSources: composition.contextSources,
            voice: voice,
            cadence: DJCadence(),
            station: station,
            playback: MusicKitService.shared,
            interlude: interlude,
            dj: dj,
            studio: studio,
            djSession: djSession,
            pickedNotes: composition.notes,
            stationQueue: stationQueue,
            talkover: talkover,
            ratings: ratings,
            songRating: .live(ratings: ratings, station: station, studio: studio, music: MusicKitService.shared,
                              queue: stationQueue),
            localFacts: localFacts,
            purger: purger,
            paidVoiceAge: PaidVoiceAgeStore.live)
    }

    /// #401: Echo's #200 plumbing (`FactRefresh`, `LocalAreaStore`) behind `LocalFactsWiring`.
    private static func makeLocalFacts(preparer: DJBreakPreparer) -> LocalFactsHost {
        let location = LazyCoarseDeviceLocation()
        // Each refresh runs `FactRefresh` over the switched-on providers (Sentinel's N3).
        let wiring = LocalFactsWiring(
            store: LocalAreaStore(), toggles: LocalFactsToggles(),
            providers: [WeatherKitWeatherProvider(), TesterLocalNews.makeProvider()],
            summarizer: HeadlineSummarizer(paraphraser: HeadlineParaphrasers.best()),
            device: LazyDeviceCoarseLocationSource(location: location), manual: GeocodedManualPlace(),
            unit: { Locale.current.measurementSystem == .us ? .fahrenheit : .celsius })
        return LocalFactsHost(wiring: wiring, location: location, preparer: preparer)
    }

    #if DEBUG
    /// Synthetic only: fixture context, fixture station, $0 in-memory voice, no shared
    /// inbox and no calendar reader. Playback is Apple Music, the same session as live.
    private static func testStation() -> AppDependencies {
        // `make(.testStation)` never calls a live factory (LiveConnectionsTests).
        let composition = ConnectionsComposition.make(mode: .testStation, live: .unavailable,
                                                      testStation: .testStationFixtures(TestStationFixtures()))
        let station = StationConfigurationModel(
            store: InMemoryStationConfigurationStore(
                snapshot: StationConfigurationSnapshot(state: StationConfigurationState(active: TestStation.configuration))),
            consent: composition.consent)
        let voice = TestStation.makeRenderer(routes: VoiceRoute.onDeviceRoutes(),
                                             cache: InMemoryAudioCache(maxAge: TestStation.cacheRetention))
        let dj = DJPresentationStore()
        // Fixture mode: the same flag and unset default as the coordinator below (OFF unless the
        // Settings toggle was explicitly set ON). #225 removed `buildDefault:`; this call
        // from fe63f91 was missed in that merge and broke the app build on integration. -Fry
        let preparer = DJBreakPreparer(renderer: voice, userID: TestStation.userID, stationID: TestStation.stationID,
                                       cadence: TestStation.cadence,
                                       talkOverEnabled: {
                                           DJLongFormRouteState.shared.preparerTalkOverEnabled(
                                               talkoverFlag: DJTalkoverFlag.isEnabled(unsetDefault: DJTalkoverFlag.unsetDefault(isTestStation: true)))
                                       })
        let djSession = DJBreakSession(preparer: preparer, station: station, dj: dj, base: TestStation.cadence)
        let interlude = makeInterlude(session: djSession, playback: MusicKitService.shared, dj: dj)
        interlude.acknowledgementClip = interruptionAcknowledgement(voice: voice, userID: TestStation.userID,
                                                                    stationID: TestStation.stationID)
        // Fixture mode: talk-over is OFF unless the Settings toggle was explicitly set ON. The
        // saved value is honoured in every build (DJTalkoverFlag).
        let talkover = TalkoverCoordinator(music: MusicKitService.shared, interlude: interlude, djSession: djSession,
                                           unsetDefault: DJTalkoverFlag.unsetDefault(isTestStation: true))
        wireSongSeek(session: djSession, playback: MusicKitService.shared, talkover: talkover)
        let purger = NarrationPurger(cache: voice.cache, preparer: preparer, session: djSession)
        // The same purger handles sources that expire mid-show (checked at each song boundary).
        djSession.purger = purger
        predecodeGapBreaks(preparer: preparer, purger: purger, interlude: interlude) // #526 G3
        precondition(djSession.isWiredForPurge, "purger and stop hook are set before playback")
        let connections = ConnectionsModel(
            station: station,
            sourceReader: composition.sourceReader,
            providers: composition.providers,
            purger: purger)
        let recipes = StationRecipeLibrary(store: InMemoryStationRecipeStore())
        // Test Station: fixed genre fixture (no network, stable screenshots).
        let studio = StudioPresentationModel(station: station, recipes: recipes, connections: connections, dj: dj,
                                             genreProvider: StaticGenreProvider.fixture)
        // In memory: a test-station session never touches the live ratings file (-Nova, PR B).
        // Its own defaults suite too (Fry's #387 Debug nit, #388): a delete here can neither set
        // nor clear the live AeroDJRatingsPurgePending flag. Each launch starts unlocked.
        // Sentinel's #396 N3: never .standard (the live flag). Debug only, so a hard stop is safe.
        guard let ratingsDefaults = UserDefaults(suiteName: "AeroDJRatingsTestStation") else {
            fatalError("Test Station ratings suite unavailable")
        }
        ratingsDefaults.removeObject(forKey: StationRatingsModel.purgePendingKey)
        let ratings = StationRatingsModel(store: InMemoryStationRatingStore(), defaults: ratingsDefaults)
        return AppDependencies(
            mode: .testStation,
            contextSources: composition.contextSources,
            voice: voice,
            cadence: TestStation.cadence,
            station: station,
            playback: MusicKitService.shared,
            interlude: interlude,
            dj: dj,
            studio: studio,
            djSession: djSession,
            pickedNotes: nil,
            stationQueue: nil,
            talkover: talkover,
            ratings: ratings,
            songRating: .live(ratings: ratings, station: station, studio: studio, music: MusicKitService.shared,
                              queue: nil),
            localFacts: nil,   // #401: no weather or news in the test station
            purger: purger,
            paidVoiceAge: PaidVoiceAgeStore.live)
    }
    #endif

    /// The one production assignment of `djSession.onBreakMustStop`.
    ///
    /// Armed here, while the session and the interlude player are created, so the
    /// hook is already non-nil when a clip can play. PlayerView must not assign it again.
    /// Fry #73 owns the stored property and the `purge` call.
    /// #526 G3 (-Nova): when the preparer reports boundary `k` rendered, decode its clips ahead of
    /// the boundary (`readyClips` reads without taking, so the hand-out is unchanged). No session
    /// call. `play` reuses them only for the same boundary and bytes, and abandon clears them.
    private static func predecodeGapBreaks(preparer: DJBreakPreparer, purger: NarrationPurger,
                                          interlude: InterludePlaybackAdapter) {
        Task {
            await preparer.observe { event in
                // Echo's pre-review (-Nova): a revoke or purge drops that boundary's prepared break
                // and reports it skipped; its pre-decoded players go with it.
                if case .skipped(let k, let reason) = event {
                    Task { @MainActor in
                        // A revoke or a purge drops every pre-decoded clip (and any read in flight).
                        // Atlas's pre-review (-Nova): so does a cancel (station change, queue
                        // replaced, stop) and a cut song (`.notNaturalBoundary`), each even when
                        // nothing is stored yet, because the read for `k` may still be in flight.
                        // Any other skip drops them only when it is for their own boundary.
                        if reason == .cancelled || reason == .notNaturalBoundary
                            || reason == .sourceRevoked || reason == .paidVoiceRevoked
                            || interlude.gapPredecodedAfterTrack == k {
                            interlude.clearPredecodedGapBreak()
                        }
                    }
                    return
                }
                guard case .prepared(let k, _, _) = event else { return }
                Task { @MainActor in
                    let revocation = interlude.gapPredecodeRevocation
                    guard let clips = await preparer.readyClips(afterTrack: k) else { return }
                    interlude.predecodeGapBreak(clips: clips, afterTrack: k, ifNotRevokedSince: revocation)
                }
            }
        }
        // Echo's pre-review (-Nova): every completed purge (consent withdrawal, item deletion,
        // purge-all / `PersonalDataReset`) is published on the purger's feed; drop the
        // pre-decoded clips then, even when no break was on air.
        Task { @MainActor in
            for await _ in purger.feed.updates() { interlude.clearPredecodedGapBreak() }
        }
    }

    private static func makeInterlude(session: DJBreakSession, playback: MusicKitService,
                                      dj: DJPresentationStore) -> InterludePlaybackAdapter {
        let interlude = InterludePlaybackAdapter(music: playback)
        // The on-air orb's voice level (-Fry). The store gates it to `.speaking`.
        interlude.speechLevel = dj
        let speechStop = SpeechStopGate()
        speechStop.arm { [interlude] reason, afterTrack in
            interlude.stopCurrentInterlude(reason: reason, afterTrack: afterTrack)
        }
        guard speechStop.canPlay, let hook = speechStop.onBreakMustStop else {
            #if DEBUG
            preconditionFailure("speech stop hook is installed before a clip can play")
            #else
            // Release: never crash. Install the same stop hook that arm would have stored.
            session.onBreakMustStop = { [interlude] reason, afterTrack in
                interlude.stopCurrentInterlude(reason: reason, afterTrack: afterTrack)
            }
            return interlude
            #endif
        }
        session.onBreakMustStop = hook
        return interlude
    }

    /// The "sorry, little interruption" line after a system interruption (-Fry). The existing
    /// voice path and its fallback, with NO attribution: `VoiceRenderer` then uses on-device,
    /// free routes only (`mayLeaveDevice` is false), so no paid or cloud voice is asked for it.
    /// Nil when nothing renders; the break then resumes without it.
    private static func interruptionAcknowledgement(voice: VoiceRenderer, userID: String,
                                                    stationID: String) -> @MainActor () async -> Data? {
        // On-device only, pinned in Core (Sentinel's #404 note): see `renderClip(with:)`.
        { await BreakInterruptionAcknowledgement.renderClip(with: voice, userID: userID, stationID: stationID) }
    }

    /// Song scrubbing (-Atlas): the one production assignment of `onSongSeeked`. A committed
    /// seek tells the DJ session the playing song's new time left, so its break is kept,
    /// re-armed or started (`DJBreakSession.songSeeked`). The boundary still comes only from
    /// the player.
    private static func wireSongSeek(session: DJBreakSession, playback: MusicKitService, talkover: TalkoverCoordinator) {
        playback.onSongSeeked = { [session, talkover] index, remaining in
            talkover.songSeeked(index: index)  // DJ talk-over (-Fry): a seek cancels or re-plans it
            Task { await session.songSeeked(index: index, remaining: .seconds(remaining)) }
        }
    }

    private static func supportURL(_ path: String) -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent(path)
    }

    private static func stationFileURL() -> URL {
        supportURL("StationConfiguration/station.json")
    }
}
