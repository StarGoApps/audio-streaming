//
//  Created by Dimitrios Chatzieleftheriou on 26/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import XCTest
@testable import AudioStreaming

final class NetworkingClientTests: XCTestCase {
    private var server: MockHTTPServer!

    override func setUpWithError() throws {
        try super.setUpWithError()
        server = try MockHTTPServer()
        try server.start()
        XCTAssertGreaterThan(server.port, 0, "server failed to bind a port")
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        try super.tearDownWithError()
    }

    func testInitialiseCorrectly() throws {
        let networking = NetworkingClient()

        XCTAssertNotNil(networking.session.delegate)
        XCTAssert(networking.delegate === networking.session.delegate)
    }

    func testInitialiseCorrectlyWithCustomArguments() {
        let configuration = URLSessionConfiguration.default
        let delegate = NetworkSessionDelegate()
        let queue = DispatchQueue(label: "temp.queue")

        let networking = NetworkingClient(configuration: configuration,
                                          delegate: delegate,
                                          networkQueue: queue)

        XCTAssertNotNil(networking.session)
        XCTAssertTrue(networking.delegate === networking.session.delegate)
        XCTAssertTrue(networking.networkQueue == queue)
    }

    func testShouldStartRequestImmediatelly() throws {
        let networking = NetworkingClient()
        let url = URL(string: "http://127.0.0.1:\(server.port)/get")!
        let request = URLRequest(url: url)

        let expectation = self.expectation(description: "\(url)")

        var responseCompletion: NetworkDataStream.Completion?
        var receivedData: Data?

        networking.stream(request: request)
            .responseStream { event in
                switch event {
                case let .stream(result):
                    switch result {
                    case let .success(value):
                        receivedData = value.data
                    case .failure: break
                    }
                case let .complete(completion):
                    responseCompletion = completion
                    expectation.fulfill()
                case .response:
                    break
                }
            }
            .resume()

        waitForExpectations(timeout: 10, handler: nil)

        XCTAssertNotNil(responseCompletion)
        XCTAssertEqual(responseCompletion?.response?.statusCode, 200)
        XCTAssertNotNil(receivedData)
    }

    /// radio-tech-docs#3114: `RemoteAudioSource.close()` and the header request's own response handler
    /// both take the header request out of the task map, and they run on different queues, so one of
    /// them can find the stream already gone. That second removal has to be a no-op: it used to reach
    /// BiMap's `assertionFailure` and trap every Debug build whenever another stream was still in the map
    /// (seen as a crash on tapping a geo-blocked station, whose 503 ends playback).
    func testRemovingAStreamTwiceLeavesTheOtherStreamsInPlace() {
        let networking = NetworkingClient()
        let url = URL(string: "http://127.0.0.1:\(server.port)/get")!
        let removed = networking.stream(request: URLRequest(url: url))
        let kept = networking.stream(request: URLRequest(url: url))

        networking.remove(task: removed)
        networking.remove(task: removed)

        XCTAssertNil(networking.sessionTask(for: removed))
        XCTAssertNotNil(networking.sessionTask(for: kept))
        networking.remove(task: kept)
        XCTAssertNil(networking.sessionTask(for: kept))
    }
}
