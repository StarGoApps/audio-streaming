//
//  AudioPlayerBytesReceivedTests.swift
//  AudioStreamingTests
//

@testable import AudioStreaming
import XCTest

/// radio-tech-docs#2962 — the byte counter a live stream's log reads to tell a slow connection
/// from a stalled player.
final class AudioPlayerBytesReceivedTests: XCTestCase {

    func testAFreshPlayerHasReceivedNothingAndKnowsNoBitrate() {
        let player = AudioPlayer()
        XCTAssertEqual(player.bytesReceived, 0)
        XCTAssertEqual(player.streamBitrate, 0)
    }

    func testTheCounterAddsFromAnyThread() {
        let player = AudioPlayer()
        let group = DispatchGroup()
        for _ in 0 ..< 100 {
            group.enter()
            DispatchQueue.global().async {
                player.countReceivedBytes(1000)
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(player.bytesReceived, 100_000)
    }

    func testANewPlayStartsTheCountAgain() {
        let player = AudioPlayer()
        player.countReceivedBytes(4096)
        player.play(url: URL(string: "https://example.invalid/stream.mp3")!)
        XCTAssertEqual(player.bytesReceived, 0)
        player.stop()
    }
}
