import XCTest
@testable import AeroDJCore

/// J-rail Shuffle, Repeat and Previous call `QueueTransport`, and the snapshot
/// follows that queue. The column gate from #784 stays: those three controls are
/// drawn disabled, with the glyphs they already use. -Atlas
final class JRailTransportWiringTests: XCTestCase {
    private func entry(_ id: String, song: Bool = true) -> QueueTransport.Entry {
        QueueTransport.Entry(trackID: id, hasSong: song)
    }

    private func track(_ id: String) -> TrackInfo {
        TrackInfo(id: id, title: id, artistName: "A")
    }

    func testEachButtonCallsItsQueueAction() {
        XCTAssertEqual(QueueTransport.Button.shuffle.action, .toggleShuffle)
        XCTAssertEqual(QueueTransport.Button.repeatMode.action, .cycleRepeat)
        XCTAssertEqual(QueueTransport.Button.previous.action, .previous)
    }

    func testTheShuffleButtonStateFollowsTheQueue() {
        var transport = QueueTransport()
        var engine = PlaybackEngine()
        let upcoming = ["a", "b", "c"].map { entry($0) }
        engine.apply(.queueStarted(tracks: [track("now")] + upcoming.map { track($0.trackID) },
                                   startIndex: 0, station: nil))
        XCTAssertEqual(transport.shuffleButtonValue, "Off")
        XCTAssertFalse(engine.snapshot.shuffleEnabled)

        let tail = transport.toggleShuffle(upcoming: upcoming, seed: 7)
        engine.apply(.shuffleSet(transport.shuffleEnabled))
        engine.apply(.upcomingReordered(tail.map { track($0.trackID) }))
        XCTAssertEqual(QueueTransport.Button.shuffle.action, .toggleShuffle)
        XCTAssertEqual(transport.shuffleButtonValue, "On")
        XCTAssertTrue(engine.snapshot.shuffleEnabled)
        XCTAssertEqual(engine.snapshot.upNext.map(\.id), tail.map(\.trackID))
        XCTAssertEqual(engine.snapshot.upNext.map(\.id).sorted(), ["a", "b", "c"])

        let restored = transport.toggleShuffle(upcoming: tail, seed: 0)
        engine.apply(.shuffleSet(transport.shuffleEnabled))
        engine.apply(.upcomingReordered(restored.map { track($0.trackID) }))
        XCTAssertEqual(transport.shuffleButtonValue, "Off")
        XCTAssertFalse(engine.snapshot.shuffleEnabled)
        XCTAssertEqual(engine.snapshot.upNext.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(engine.snapshot.repeatMode, .off, "shuffle does not change repeat")
    }

    func testTheRepeatButtonStateFollowsTheQueue() {
        var transport = QueueTransport()
        var engine = PlaybackEngine()
        XCTAssertEqual(transport.repeatButtonValue, "Off")
        XCTAssertEqual(engine.snapshot.repeatMode, .off)
        let cycle: [QueueTransport.RepeatMode] = [.all, .one, .off]
        let values = ["All", "One", "Off"]
        for (mode, value) in zip(cycle, values) {
            let next = transport.cycleRepeat()
            engine.apply(.repeatModeSet(next))
            XCTAssertEqual(QueueTransport.Button.repeatMode.action, .cycleRepeat)
            XCTAssertEqual(next, mode)
            XCTAssertEqual(engine.snapshot.repeatMode, mode)
            XCTAssertEqual(transport.repeatButtonValue, value)
        }
        XCTAssertFalse(transport.shuffleEnabled, "repeat does not change shuffle")
        XCTAssertFalse(engine.snapshot.shuffleEnabled)
    }

    func testThePreviousButtonFollowsTheQueuePosition() {
        let transport = QueueTransport()
        let queue = ["a", "b", "c"].map { entry($0) }
        XCTAssertEqual(QueueTransport.Button.previous.action, .previous)
        XCTAssertEqual(transport.previous(queue: queue, index: 1, position: 4, canSeek: true), .restartCurrent)
        XCTAssertEqual(transport.previous(queue: queue, index: 1, position: 3, canSeek: true), .play(index: 0))
        XCTAssertEqual(transport.previous(queue: queue, index: 1, position: nil, canSeek: true), .play(index: 0))
        XCTAssertEqual(transport.previous(queue: queue, index: 0, position: 1, canSeek: true), .restartCurrent)
        XCTAssertEqual(transport.previous(queue: queue, index: 1, position: 4, canSeek: false), .blocked)
        XCTAssertEqual(transport.previous(queue: queue, index: 2, position: 0, canSeek: false), .play(index: 1))
    }

    /// #789: the first entry restarts. Previous is disabled only when that restart
    /// is a seek the song cannot take. The index being 0 is not a disable.
    func testPreviousAtTheStartOfTheQueueRestartsAndIsDisabledOnlyWhenTheSongCannotSeek() {
        let transport = QueueTransport()
        let queue = [entry("a"), entry("b")]
        let positions: [TimeInterval?] = [0, 3, 10, nil]
        for position in positions {
            let restart = transport.previous(queue: queue, index: 0, position: position, canSeek: true)
            XCTAssertEqual(restart, .restartCurrent, "position \(String(describing: position))")
            XCTAssertTrue(restart.isEnabled, "a seekable song at the start stays enabled")
            let blocked = transport.previous(queue: queue, index: 0, position: position, canSeek: false)
            XCTAssertEqual(blocked, .blocked, "position \(String(describing: position))")
            XCTAssertFalse(blocked.isEnabled)
            XCTAssertNotEqual(restart, .unavailable)
            XCTAssertNotEqual(blocked, .unavailable)
        }
        // Later in the queue, a song that cannot be seeked still steps back when
        // Previous is not a seek. Can't-seek is not a blanket disable.
        let earlier = transport.previous(queue: queue, index: 1, position: 1, canSeek: false)
        XCTAssertEqual(earlier, .play(index: 0))
        XCTAssertTrue(earlier.isEnabled)
    }

    /// #784 still marks Shuffle, Repeat and Previous unavailable in the layout model.
    /// Shuffle and Repeat stay on that gate. Previous's button follows the seek rule.
    func testShuffleRepeatAndPreviousStayGatedOff() {
        XCTAssertFalse(JRailLayout.isEnabled(JRailLayout.Control.shuffle))
        XCTAssertFalse(JRailLayout.isEnabled(JRailLayout.Control.repeatMode))
        XCTAssertTrue(JRailLayout.isEnabled(.previous, previous: .restartCurrent))
        XCTAssertFalse(JRailLayout.isEnabled(.previous, previous: .blocked))
        XCTAssertEqual(JRailLayout.Control.unavailableValue, "Unavailable")
        XCTAssertTrue(JRailLayout.isEnabled(JRailLayout.Control.next))
        XCTAssertTrue(JRailLayout.isEnabled(JRailLayout.Control.play))
    }

    func testTheColumnButtonsCallTheServiceAndTheServiceCallsTheQueue() throws {
        let view = try source("AeroDJ/JRailView.swift")
        XCTAssertTrue(view.contains("await toggleShuffle()"))
        XCTAssertTrue(view.contains("cycleRepeat()"))
        XCTAssertTrue(view.contains("await previous()"))
        XCTAssertTrue(view.contains("JRailLayout.isEnabled(.previous, previous: previousDecision)"),
                      "the view reads Previous from the layout")
        XCTAssertTrue(view.contains(".disabled(true)"), "Shuffle and Repeat keep the #784 gate")
        XCTAssertTrue(view.contains("unavailableValue"))
        XCTAssertTrue(view.contains("systemImage: \"shuffle\""))
        XCTAssertTrue(view.contains("systemImage: \"repeat\""))
        XCTAssertTrue(view.contains("systemName: \"backward.fill\""))
        XCTAssertFalse(view.contains("shuffleOn"))
        XCTAssertFalse(view.contains("repeatMode ="))

        let folded = try source("AeroDJ/FoldedPlayer.swift")
        XCTAssertEqual(folded.components(separatedBy: "await actions.toggleShuffle()").count - 1, 2)
        XCTAssertEqual(folded.components(separatedBy: "actions.cycleRepeat()").count - 1, 2)
        XCTAssertEqual(folded.components(separatedBy: "await actions.previous()").count - 1, 2)
        XCTAssertEqual(folded.components(separatedBy: "previousDecision: actions.previousDecision()").count - 1, 2)

        let actions = try source("AeroDJ/PlaybackActions.swift")
        XCTAssertTrue(actions.contains("toggleShuffle: { await music.toggleShuffle() }"))
        XCTAssertTrue(actions.contains("cycleRepeat: { music.cycleRepeat() }"))
        XCTAssertTrue(actions.contains("previous: { await music.previous() }"))
        XCTAssertTrue(actions.contains("previousDecision: { music.previousDecision() }"))
        XCTAssertTrue(actions.contains("let djTracks = music.djTracksInPlayOrder()"))
        XCTAssertTrue(actions.contains("return djSession.beginQueueInBackground("),
                      "scheduleBreakPrep must return the break-prep task")

        let service = try source("AeroDJ/MusicKitService.swift")
        XCTAssertTrue(service.contains("queueTransport.toggleShuffle("))
        XCTAssertTrue(service.contains("send(.shuffleSet(queueTransport.shuffleEnabled))"))
        XCTAssertTrue(service.contains("send(.upcomingReordered("))
        XCTAssertTrue(service.contains("queueTransport.cycleRepeat()"))
        XCTAssertTrue(service.contains("send(.repeatModeSet(mode))"))
        XCTAssertTrue(service.contains("queueTransport.previous("))
        XCTAssertTrue(service.contains("func previousDecision()"))
        XCTAssertTrue(service.contains("func djTracksInPlayOrder()"))
        XCTAssertTrue(service.contains("await onQueueReordered?(djTracksInPlayOrder())"))
        XCTAssertTrue(service.contains("seek(to: 0, trackID: currentTrack?.id)"))
        XCTAssertTrue(service.contains("queueTransport.userNext("))
        XCTAssertTrue(service.contains("queueTransport.naturalEnd("))
        XCTAssertTrue(service.contains("queueTransport.noteQueueReplaced("))
        XCTAssertTrue(service.contains("previousTrackCommand.isEnabled = false"),
                      "lock-screen Previous stays off")

        let player = try source("AeroDJ/PlayerView.swift")
        XCTAssertTrue(player.contains("await djSession.queueReordered(tracks)"))
        let station = try source("AeroDJ/StationQueuePlayer.swift")
        XCTAssertTrue(station.contains("let djTracks = self.music.djTracksInPlayOrder()"))
        XCTAssertTrue(service.contains("noteTransportQueueReplaced(startIndex: next)"))
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
}
