import Foundation
import XCTest
@testable import AeroDJCore

/// #526 (-Atlas): AirPlay talk-over parity, Core side. Pins today's intended behavior on
/// integration/device-duo, so a later #526 change cannot quietly move it:
/// - kill switch off: AirPlay runs exactly the non-AirPlay default session (no long-form override);
/// - talk-over is never committed on AirPlay (it airs as a gap break), while wired headphones and
///   Bluetooth keep today's talk-over, with exactly today's session calls;
/// - the route and handoff DIAG rows carry codes and milliseconds only;
/// - route changes mid-song and mid-break keep the restore, latch and call-count invariants.
/// NOT device evidence: no Linux test proves real AirPlay routing.
final class AirPlayTalkoverParityTests: XCTestCase {

    // MARK: 1. Kill switch off: parity with the default session

    /// Flag off: every route, AirPlay included, resolves to today's gap session and today's duck.
    func testKillSwitchOffResolvesAirPlayToTodaysDefaultSessions() {
        for route in LongFormRouteKind.allCases {
            let gap = DJSessionConfig.resolve(route: route, kind: .gap, airPlayFlag: false)
            let talk = DJSessionConfig.resolve(route: route, kind: .talkover, airPlayFlag: false)
            XCTAssertEqual(gap, .normal, "killed gap, route=\(route)")
            XCTAssertEqual(talk, .talkoverDuck, "killed talk-over, route=\(route)")
            XCTAssertEqual(gap.policy, .default, "no long-form override, route=\(route)")
            XCTAssertEqual(talk.policy, .default, "no long-form override, route=\(route)")
            XCTAssertTrue(talk.talkoverAllowed, "route=\(route)")
            XCTAssertFalse(talk.fellBackToGap, "route=\(route)")
        }
        for route in LongFormRouteKind.allCases {
            XCTAssertEqual(DJSessionConfig.resolve(route: route, kind: .gap, airPlayFlag: false),
                           DJSessionConfig.resolve(route: .wired, kind: .gap, airPlayFlag: true), "route=\(route)")
            XCTAssertEqual(DJSessionConfig.resolve(route: route, kind: .talkover, airPlayFlag: false),
                           DJSessionConfig.resolve(route: .wired, kind: .talkover, airPlayFlag: true), "route=\(route)")
        }
    }

    /// Flag off, AirPlay: launch, gap break, talk-over boundary and route changes make exactly the
    /// calls a killed headphones launch makes, and the talk-over stays a talk-over.
    @MainActor
    func testKillSwitchOffAirPlayLaunchMatchesKilledHeadphonesCallForCall() {
        struct Run { var calls: [RouteSession.Call]; var decisions: [TalkoverDecision]; var shapes: [DJSessionShape] }
        @MainActor func run(_ longForm: [LongFormPortType], _ local: [LongFormPortType]) -> Run {
            let s = RouteSession(longForm: longForm, local: local)
            let state = DJLongFormRouteState(flag: { false })
            let core = DJRouteSessionCore(state: state, flag: { false })
            var decisions: [TalkoverDecision] = []
            var shapes: [DJSessionShape] = []
            XCTAssertNil(core.probeBeforeSong(s), "killed: no launch probe")
            for _ in 0..<2 {
                shapes.append(Self.gapBreak(core, s).shape)
                decisions.append(Self.talkoverBoundary(core, s))
                XCTAssertFalse(core.routeChanged(.newDeviceAvailable), "killed: a route change marks nothing")
                decisions.append(core.talkoverDecision(.talkover(Self.plan), session: s))
            }
            XCTAssertTrue(state.talkoverAllowed)
            XCTAssertTrue(state.preparerTalkOverEnabled(talkoverFlag: true))
            XCTAssertFalse(core.restorePending)
            XCTAssertFalse(core.recheck.pending)
            return Run(calls: s.calls, decisions: decisions, shapes: shapes)
        }
        let airPlay = run([.airPlay], [.builtInSpeaker])
        let airPlayShown = run([.airPlay], [.airPlay])
        let headphones = run([.headphones], [.headphones])
        XCTAssertEqual(airPlay.calls, headphones.calls)
        XCTAssertEqual(airPlayShown.calls, headphones.calls)
        XCTAssertEqual(headphones.calls, Self.baselineGap + Self.baselineTalkover
                       + Self.baselineGap + Self.baselineTalkover,
                       "killed: exactly the 4a2537b2 calls")
        XCTAssertEqual(airPlay.decisions, Array(repeating: .talkover(Self.plan), count: 4), "killed on AirPlay: talk-over as today")
        XCTAssertEqual(airPlay.decisions, headphones.decisions)
        XCTAssertEqual(airPlayShown.decisions, headphones.decisions)
        XCTAssertEqual(airPlay.shapes, [.mixDefault, .mixDefault])
    }

    /// Flag off after a launch probe saw AirPlay with the switch on: the cached AirPlay route no
    /// longer refuses the talk-over or the preparer's talk-over, and the next gap break is today's.
    @MainActor
    func testKillSwitchOffAfterAnAirPlayProbeReturnsToTodaysTalkover() {
        var on = true
        let s = RouteSession(longForm: [.airPlay], local: [.builtInSpeaker])
        let state = DJLongFormRouteState(flag: { on })
        let core = DJRouteSessionCore(state: state, flag: { on })
        XCTAssertNotNil(core.probeBeforeSong(s))
        XCTAssertEqual(state.lastRoute, .airPlay)
        XCTAssertEqual(core.talkoverDecision(.talkover(Self.plan), session: s), .hardBreak(.airPlayRoute))
        on = false
        XCTAssertTrue(state.talkoverAllowed, "killed: the cached AirPlay route refuses nothing")
        XCTAssertTrue(state.preparerTalkOverEnabled(talkoverFlag: true))
        XCTAssertFalse(state.preparerTalkOverEnabled(talkoverFlag: false), "the Settings toggle still rules")
        s.calls = []
        XCTAssertEqual(core.talkoverDecision(.talkover(Self.plan), session: s), .talkover(Self.plan))
        XCTAssertEqual(s.calls, [])
        s.calls = []
        let gap = Self.gapBreak(core, s)
        XCTAssertEqual(gap.shape, .mixDefault)
        XCTAssertNil(gap.probe, "killed: no probe")
        XCTAssertEqual(s.calls, Self.baselineGap)
    }

    // MARK: 2. AirPlay talk-over never committed; headphone talk-over unchanged

    /// Switch on: after the launch probe, every non-AirPlay route keeps the planned talk-over and
    /// runs exactly today's talk-over calls; AirPlay turns it into a gap break (never a duck).
    @MainActor
    func testTalkoverStaysOnHeadphonesAndBluetoothAndIsNeverCommittedOnAirPlay() {
        let routes: [(name: String, ports: [LongFormPortType])] = [
            ("headphones", [.headphones]), ("USB", [.usbAudio]), ("Bluetooth", [.bluetoothA2DP]),
            ("Bluetooth LE", [.bluetoothLE]), ("CarPlay", [.carAudio]), ("speaker", [.builtInSpeaker]),
        ]
        for r in routes {
            let s = RouteSession(longForm: r.ports, local: r.ports)
            let state = DJLongFormRouteState(flag: { true })
            let core = DJRouteSessionCore(state: state, flag: { true })
            _ = core.probeBeforeSong(s)
            XCTAssertTrue(state.talkoverAllowed, r.name)
            s.calls = []
            XCTAssertEqual(Self.talkoverBoundary(core, s), .talkover(Self.plan), "\(r.name): talk-over kept")
            XCTAssertEqual(s.calls, Self.baselineTalkover, "\(r.name): today's talk-over calls, no probe")
            XCTAssertTrue(s.calls.contains(.setCategory(.default, 0x2)), "\(r.name): the duck ran")
            XCTAssertFalse(s.calls.contains(.setCategory(.longFormAudio, 0)), "\(r.name): never long-form")
        }
        let s = RouteSession(longForm: [.airPlay], local: [.builtInSpeaker])
        let state = DJLongFormRouteState(flag: { true })
        let core = DJRouteSessionCore(state: state, flag: { true })
        _ = core.probeBeforeSong(s)
        XCTAssertEqual(state.lastRoute, .airPlay)
        XCTAssertFalse(state.talkoverAllowed)
        XCTAssertFalse(state.preparerTalkOverEnabled(talkoverFlag: true), "prepared on the gap-break path")
        for _ in 0..<3 {
            s.calls = []
            let decision = Self.talkoverBoundary(core, s)
            XCTAssertEqual(decision, .hardBreak(.airPlayRoute), "AirPlay: never a talk-over")
            XCTAssertNil(decision.plan)
            XCTAssertFalse(s.calls.contains(.setCategory(.default, 0x2)), "AirPlay: no duck")
            XCTAssertEqual(s.calls, [.setCategory(.longFormAudio, 0), .setActive(false, notify: true), .setCategory(.default, 0x1)],
                           "AirPlay: the gap break's long-form clip, then today's category")
        }
    }

    /// The Core gate the coordinator's tick reads (`DJRouteSession.talkoverAllowed`) follows the
    /// last probe: closed on AirPlay with the switch on, open again once a probe sees headphones.
    @MainActor
    func testTheTickGateClosesOnAirPlayAndReopensOnHeadphones() {
        let s = RouteSession(longForm: [.headphones], local: [.headphones])
        let state = DJLongFormRouteState(flag: { true })
        let core = DJRouteSessionCore(state: state, flag: { true })
        XCTAssertTrue(state.talkoverAllowed, "no probe yet")
        _ = core.probeBeforeSong(s)
        XCTAssertTrue(state.talkoverAllowed)
        s.longForm = [.airPlay]
        XCTAssertEqual(Self.gapBreak(core, s).shape, .longFormAirPlay)
        XCTAssertFalse(state.talkoverAllowed, "the tick guard refuses the next talk-over")
        s.longForm = [.headphones]
        XCTAssertEqual(Self.gapBreak(core, s).shape, .mixDefault)
        XCTAssertTrue(state.talkoverAllowed, "headphones again: talk-over again")
    }

    /// The coordinator's two gates, pinned from source (the app target does not build on Linux):
    /// the tick refuses before taking the boundary, and the pre-duck re-check runs before the run
    /// exists and before the duck.
    func testTheCoordinatorGatesRefuseAirPlayBeforeTheTalkoverIsCommitted() throws {
        let coordinator = try appSource("TalkoverCoordinator.swift")
        let tick = try body(coordinator, "private func tick()")
        let tickGate = try XCTUnwrap(tick.range(of: "guard DJRouteSession.talkoverAllowed else {"))
        let taking = try XCTUnwrap(tick.range(of: "taking = Task"))
        XCTAssertLessThan(tickGate.lowerBound, taking.lowerBound)
        XCTAssertTrue(tick.contains("decide(.hardBreak(.airPlayRoute), afterTrack: k)"))
        let take = try body(coordinator, "private func take(")
        let check = try XCTUnwrap(take.range(of: "DJRouteSession.talkoverDecision(planned, afterTrack: k)"))
        let run = try XCTUnwrap(take.range(of: "run = TalkoverRun(afterTrack: k, plan: plan)"))
        let duck = try XCTUnwrap(take.range(of: "interlude.duckForTalkover(afterTrack: k)"))
        XCTAssertLessThan(check.lowerBound, run.lowerBound)
        XCTAssertLessThan(run.lowerBound, duck.lowerBound)
    }

    // MARK: 3. DIAG hygiene: codes and milliseconds only

    #if DEBUG || AERODJ_P0_DIAG
    /// Every route/handoff DIAG row produced from a real AirPlay launch (probe, break shape, route
    /// change, re-check, restore, handoff) is `k=v` pairs of known keys with code, integer or `-`
    /// values. A song title, cue text, station, port name, UID or device name cannot appear.
    @MainActor
    func testAirPlayRouteAndHandoffDiagRowsCarryCodesAndMillisecondsOnly() async throws {
        var rows: [String] = []
        var trace = P0EventTrace()
        var events: [DJRouteSessionCore.RestoreEvent] = []
        let s = RouteSession(longForm: [.airPlay, .builtInSpeaker], local: [.builtInSpeaker])
        let state = DJLongFormRouteState(flag: { true })
        let core = DJRouteSessionCore(state: state, flag: { true })
        core.onRestore = { events.append($0) }

        let launch = try XCTUnwrap(core.probeBeforeSong(s))
        rows.append(trace.sessionRouteProbe(site: launch.site, route: launch.route, ports: launch.ports,
                                            sessionPorts: launch.sessionPorts, flag: true,
                                            talkoverAllowed: state.talkoverAllowed, changed: launch.changed, at: 1).detail)
        let recheck = core.talkoverRecheck(.talkover(Self.plan), session: s)
        XCTAssertEqual(recheck.decision, .hardBreak(.airPlayRoute))
        rows.append(trace.sessionTalkoverRecheck(recheck.decision, lastProbedRoute: recheck.lastProbedRoute,
                                                 sessionPorts: recheck.sessionPorts, marked: recheck.marked,
                                                 flag: recheck.flag, afterTrack: 2, at: 2).detail)
        let gap = core.beginGapBreak(s)
        let p = try XCTUnwrap(gap.probe)
        rows.append(trace.sessionRouteProbe(site: p.site, route: p.route, ports: p.ports, sessionPorts: p.sessionPorts,
                                            flag: true, talkoverAllowed: state.talkoverAllowed, changed: p.changed, at: 3).detail)
        rows.append(trace.sessionBreakShape(gap.shape, route: gap.route, afterTrack: 2, sessionPorts: gap.sessionPorts,
                                            probePorts: p.ports, at: 3).detail)
        // The handoff row for that AirPlay gap break.
        XCTAssertNil(trace.airPlayGapHandoffBegin(afterTrack: 2, outputLatency: 0.18, at: 10))
        XCTAssertNil(trace.airPlayGapHandoffMark(.firstPlay, outputLatency: 0.184, at: 10.042))
        XCTAssertNil(trace.airPlayGapHandoffMark(.lastFinish, at: 11.85))
        s.appActivated = true
        s.setActive(false, notifyOthers: true)
        s.appActivated = false
        core.endGapBreak(s, shape: gap.shape)
        XCTAssertNil(trace.airPlayGapHandoffMark(.sessionOff, at: 11.855))
        XCTAssertNil(trace.airPlayGapHandoffMark(.nextPlay, at: 11.902))
        let handoff = try XCTUnwrap(trace.airPlayGapHandoffMark(.musicPlaying, at: 12.01))
        XCTAssertEqual(handoff.detail,
                       "kind=handoff after=2 result=complete songEnd=0 firstPlay=42 lastFinish=1850 sessionOff=1855 nextPlay=1902 musicPlaying=2010 latency=184 missing=-")
        rows.append(handoff.detail)
        // A break that ends short still reports codes only.
        _ = trace.airPlayGapHandoffBegin(afterTrack: 3, at: 20)
        trace.airPlayGapHandoffNote(.timedOut)
        rows.append(try XCTUnwrap(trace.airPlayGapHandoffFinalize(at: 25)).detail)

        // Route changes, a skipped probe and a latched restore.
        let marked = core.routeChanged(.oldDeviceUnavailable)
        rows.append(trace.sessionRouteChange(.oldDeviceUnavailable, marked: marked, flag: true, at: 26).detail)
        s.appActivated = true
        let skipped = core.beginGapBreak(s)
        XCTAssertTrue(skipped.skipped)
        rows.append(trace.sessionRouteProbeSkipped(flag: true, at: 27).detail)
        s.appActivated = false
        s.longForm = [.headphones]
        s.local = [.headphones]
        s.failNormal = 2
        _ = core.beginGapBreak(s)
        _ = core.probeBeforeSong(s)
        XCTAssertEqual(events, [.failed(.probe, attempt: 1), .failed(.probe, attempt: 2), .latched(.probe), .cleared(.beforePlay)])
        for (i, e) in events.enumerated() { rows.append(trace.sessionRestore(e, at: TimeInterval(28 + i)).detail) }

        XCTAssertGreaterThanOrEqual(rows.count, 12)
        for row in rows {
            Self.assertCodesAndNumbersOnly(row)
        }
    }

    /// The handoff trace type has no free-form input: every stored field is a code, an index or a
    /// number, so private content has no way in.
    func testTheHandoffTraceTakesNoFreeFormText() throws {
        let source = try coreSource("Playback/AirPlayGapHandoffTrace.swift")
        XCTAssertFalse(source.contains(": String)"), "no String parameter")
        XCTAssertFalse(source.contains(": String?"), "no String parameter")
        XCTAssertFalse(source.contains("[String"), "no String collection")
    }
    #endif

    // MARK: 4. Mid-break and mid-song route changes

    /// AirPlay gap break in progress; the listener leaves AirPlay while the clip plays. The clip
    /// keeps its long-form session until release, `endGapBreak` restores today's category once,
    /// and the next boundaries re-read the route: headphones get today's talk-over back.
    @MainActor
    func testLeavingAirPlayMidBreakRestoresNormalOnceAndReopensTalkover() {
        let s = RouteSession(longForm: [.airPlay], local: [.builtInSpeaker])
        let state = DJLongFormRouteState(flag: { true })
        let core = DJRouteSessionCore(state: state, flag: { true })
        let gap = core.beginGapBreak(s)
        XCTAssertEqual(gap.shape, .longFormAirPlay)
        s.appActivated = true
        // Mid-break: AirPlay dropped, back to headphones.
        s.longForm = [.headphones]
        s.local = [.headphones]
        XCTAssertTrue(core.routeChanged(.oldDeviceUnavailable))
        XCTAssertEqual(s.calls, [Self.longFormCall], "a route change mid-break makes no session call")
        s.setActive(false, notifyOthers: true)
        s.appActivated = false
        core.endGapBreak(s, shape: gap.shape)
        XCTAssertEqual(s.calls, [Self.longFormCall, .setActive(false, notify: true), Self.normalCall],
                       "today's category back exactly once, after the release")
        XCTAssertFalse(core.restorePending)
        XCTAssertEqual(state.lastRoute, .airPlay, "the route is re-read at the next probe, not at the change")
        // The cached AirPlay route still refuses the next talk-over (reported as `airPlayRoute`,
        // ahead of the mark); its gap break probes and reads headphones.
        s.calls = []
        let next = Self.talkoverBoundary(core, s)
        XCTAssertEqual(next, .hardBreak(.airPlayRoute), "still refused until the route is re-read")
        XCTAssertFalse(core.recheck.pending, "the boundary consumed the mark")
        XCTAssertEqual(s.calls, Self.probePair + Self.baselineGap, "headphones: the probe pair, then today's gap")
        XCTAssertEqual(state.lastRoute, .wired)
        s.calls = []
        XCTAssertEqual(Self.talkoverBoundary(core, s), .talkover(Self.plan), "headphones: talk-over back")
        XCTAssertEqual(s.calls, Self.baselineTalkover)
        XCTAssertFalse(core.recheck.pending)
    }

    /// Headphones gap break in progress; the listener picks AirPlay while the clip plays. The break
    /// finishes on today's session, and the next planned talk-over is never committed.
    @MainActor
    func testSwitchingToAirPlayMidBreakDowngradesTheNextTalkover() {
        for sessionShowsAirPlay in [false, true] {
            let label = "session shows AirPlay=\(sessionShowsAirPlay)"
            let s = RouteSession(longForm: [.headphones], local: [.headphones])
            let state = DJLongFormRouteState(flag: { true })
            let core = DJRouteSessionCore(state: state, flag: { true })
            _ = core.probeBeforeSong(s)
            s.calls = []
            let gap = core.beginGapBreak(s)
            XCTAssertEqual(gap.shape, .mixDefault)
            s.appActivated = true
            s.longForm = [.airPlay]
            s.local = sessionShowsAirPlay ? [.airPlay] : [.builtInSpeaker]
            XCTAssertTrue(core.routeChanged(.newDeviceAvailable), label)
            s.setActive(false, notifyOthers: true)
            s.appActivated = false
            core.endGapBreak(s, shape: gap.shape)
            XCTAssertEqual(s.calls, Self.probePair + Self.baselineGap, "\(label): the headphones break is unchanged")
            XCTAssertEqual(state.lastRoute, .wired, "\(label): nothing re-probed mid-break")
            s.calls = []
            let decision = Self.talkoverBoundary(core, s)
            XCTAssertEqual(decision, .hardBreak(sessionShowsAirPlay ? .airPlayRoute : .routeChanged), label)
            XCTAssertFalse(s.calls.contains(.setCategory(.default, 0x2)), "\(label): no duck")
            XCTAssertEqual(state.lastRoute, .airPlay, "\(label): the gap break's probe read AirPlay")
            XCTAssertFalse(state.talkoverAllowed, label)
            s.calls = []
            XCTAssertEqual(Self.talkoverBoundary(core, s), .hardBreak(.airPlayRoute), "\(label): still refused")
        }
    }

    /// Switching onto AirPlay before the next talk-over with no route-change notification, but the
    /// app session's own route showing AirPlay: the pre-duck re-check still refuses.
    @MainActor
    func testSwitchingToAirPlayBeforeTheNextTalkoverIsCaughtByTheSessionsOwnRoute() {
        let s = RouteSession(longForm: [.bluetoothA2DP], local: [.bluetoothA2DP])
        let core = DJRouteSessionCore(state: DJLongFormRouteState(flag: { true }), flag: { true })
        _ = core.probeBeforeSong(s)
        s.longForm = [.airPlay]
        s.local = [.airPlay]
        s.calls = []
        XCTAssertEqual(core.talkoverDecision(.talkover(Self.plan), session: s), .hardBreak(.airPlayRoute))
        XCTAssertEqual(s.calls, [], "the re-check reads only")
    }

    /// A restore that fails twice during an AirPlay break that the listener leaves mid-break: the
    /// latch forces the next talk-over to a gap break even on headphones, is re-applied before the
    /// next clip, and clears; then headphones get the talk-over back.
    @MainActor
    func testAFailedRestoreAfterLeavingAirPlayMidBreakLatchesUntilNormalSucceeds() {
        var events: [DJRouteSessionCore.RestoreEvent] = []
        let s = RouteSession(longForm: [.airPlay], local: [.builtInSpeaker])
        let core = DJRouteSessionCore(state: DJLongFormRouteState(flag: { true }), flag: { true })
        core.onRestore = { events.append($0) }
        let gap = core.beginGapBreak(s)
        XCTAssertEqual(gap.shape, .longFormAirPlay)
        s.appActivated = true
        s.longForm = [.headphones]
        s.local = [.headphones]
        core.routeChanged(.oldDeviceUnavailable)
        s.setActive(false, notifyOthers: true)
        s.appActivated = false
        s.failNormal = 2
        core.endGapBreak(s, shape: gap.shape)
        XCTAssertEqual(events, [.failed(.endGapBreak, attempt: 1), .failed(.endGapBreak, attempt: 2), .latched(.endGapBreak)])
        XCTAssertTrue(core.restorePending)
        s.calls = []
        XCTAssertEqual(core.talkoverDecision(.talkover(Self.plan), session: s), .hardBreak(.restoreFailed))
        XCTAssertEqual(s.calls, [])
        events = []
        s.calls = []
        let next = core.beginGapBreak(s)
        XCTAssertEqual(s.calls.first, Self.normalCall, "re-applied before the next clip")
        XCTAssertEqual(events, [.cleared(.beforeClip)])
        XCTAssertFalse(core.restorePending)
        XCTAssertEqual(next.shape, .mixDefault)
        core.endGapBreak(s, shape: next.shape)
        s.calls = []
        XCTAssertEqual(Self.talkoverBoundary(core, s), .talkover(Self.plan), "cleared, on headphones: talk-over")
        XCTAssertEqual(s.calls, Self.baselineTalkover)
    }

    // MARK: Helpers

    static let plan = TalkoverPlan(mode: .outroOnly, introSkip: .noClosingLine, outroOverlap: 4, voiceStartAt: 196,
                                   nextPlayAfterVoice: nil, nextAudibleAfterVoice: nil, unduckAfterVoice: 12,
                                   startLatency: 0.8, voiceSeconds: 12)

    static let baselineGap: [RouteSession.Call] = [.setActive(false, notify: true)]
    static let baselineTalkover: [RouteSession.Call] = [
        .setActive(false, notify: false), .setCategory(.default, 0x2), .setActive(true, notify: false),
        .setActive(false, notify: true), .setCategory(.default, 0x1),
        .setActive(false, notify: true),
    ]
    static let probePair: [RouteSession.Call] = [.setCategory(.longFormAudio, 0), .setCategory(.default, 0x1)]
    static let normalCall: RouteSession.Call = .setCategory(.default, 0x1)
    static let longFormCall: RouteSession.Call = .setCategory(.longFormAudio, 0)

    /// A gap break as 4a2537b2 runs it, with the #525 hooks around the clip.
    @MainActor @discardableResult
    static func gapBreak(_ core: DJRouteSessionCore, _ s: RouteSession) -> DJRouteSessionCore.GapBreak {
        let gap = core.beginGapBreak(s)
        s.appActivated = true
        s.setActive(false, notifyOthers: true)
        s.appActivated = false
        core.endGapBreak(s, shape: gap.shape)
        return gap
    }

    /// A talk-over boundary as 4a2537b2 runs it, after the #525 pre-duck re-check. A downgraded
    /// boundary airs as a gap break.
    @MainActor @discardableResult
    static func talkoverBoundary(_ core: DJRouteSessionCore, _ s: RouteSession) -> TalkoverDecision {
        let decision = core.talkoverDecision(.talkover(plan), session: s)
        guard decision.plan != nil else {
            gapBreak(core, s)
            return decision
        }
        for step in TalkoverSessionSequence.duck { s.apply(step) }
        s.appActivated = true
        for step in TalkoverSessionSequence.release { s.apply(step) }
        s.appActivated = false
        s.setActive(false, notifyOthers: true)
        return decision
    }

    static let allowedKeys: Set<String> = [
        "kind", "after", "result", "route", "shape", "site", "reason", "attempt", "flag", "allowed", "changed",
        "port1", "port2", "ports", "cur1", "cur2", "curN", "songEnd", "firstPlay", "lastFinish", "sessionOff",
        "nextPlay", "musicPlaying", "latency", "missing",
    ]

    static func assertCodesAndNumbersOnly(_ row: String, file: StaticString = #filePath, line: UInt = #line) {
        let codeChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        for pair in row.split(separator: " ") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            XCTAssertEqual(parts.count, 2, "\(row): \(pair)", file: file, line: line)
            guard parts.count == 2 else { continue }
            XCTAssertTrue(allowedKeys.contains(String(parts[0])), "\(row): unexpected key \(parts[0])", file: file, line: line)
            for token in parts[1].split(separator: "+", omittingEmptySubsequences: false) {
                let value = String(token)
                let numeric = Int(value) != nil
                let code = !value.isEmpty && value.unicodeScalars.allSatisfy { codeChars.contains($0) }
                XCTAssertTrue(numeric || code || value == "-", "\(row): value \(value)", file: file, line: line)
            }
        }
        for forbidden in ["Morning Light", "Here's", "uid", "Apple TV", "Living Room", "station", "title", "@"] {
            XCTAssertFalse(row.localizedCaseInsensitiveContains(forbidden), "\(row): \(forbidden)", file: file, line: line)
        }
    }

    /// Counts every `setCategory` and `setActive`. Under the long-form category the route is the
    /// long-form one; under any other it is the app session's own (docs: may stay local).
    @MainActor final class RouteSession: DJAudioSessionPort {
        enum Call: Equatable { case setCategory(DJSessionConfig.Policy, UInt), setActive(Bool, notify: Bool) }
        var calls: [Call] = []
        var longForm: [LongFormPortType]
        var local: [LongFormPortType]
        var appActivated = false
        var failNormal = 0
        private var policy: DJSessionConfig.Policy = .default

        init(longForm: [LongFormPortType], local: [LongFormPortType]) {
            self.longForm = longForm
            self.local = local
        }

        var currentOutputs: [LongFormPortType] { policy == .longFormAudio ? longForm : local }

        @discardableResult
        func setCategory(_ config: DJSessionConfig) -> Bool {
            calls.append(.setCategory(config.policy, config.options.rawValue))
            if config.policy == .default, config.options.contains(.mixWithOthers), failNormal > 0 {
                failNormal -= 1
                return false
            }
            policy = config.policy
            return true
        }

        func setActive(_ active: Bool, notifyOthers: Bool) { calls.append(.setActive(active, notify: notifyOthers)) }

        func apply(_ step: TalkoverSessionStep) {
            switch step {
            case .deactivate(let notify): setActive(false, notifyOthers: notify)
            case .setDuckCategory: setCategory(.talkoverDuck)
            case .activate: setActive(true, notifyOthers: false)
            case .restoreCategory: setCategory(.normal)
            }
        }
    }

    private func coreSource(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AeroDJCore/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func appSource(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("AeroDJ/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The text between `signature`'s opening brace and its matching closing brace.
    private func body(_ source: String, _ signature: String) throws -> String {
        let start = try XCTUnwrap(source.range(of: signature), "missing \(signature)")
        let open = try XCTUnwrap(source.range(of: "{", range: start.upperBound..<source.endIndex))
        var depth = 1
        var i = open.upperBound
        while i < source.endIndex {
            let c = source[i]
            if c == "{" { depth += 1 } else if c == "}" { depth -= 1; if depth == 0 { break } }
            i = source.index(after: i)
        }
        return String(source[open.upperBound..<i])
    }
}
