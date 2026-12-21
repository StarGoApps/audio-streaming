import Network
import XCTest
@testable import AudioStreaming

/// radio-tech-docs#3413. An mp4 source checks whether the file needs restructuring before it opens
/// the stream (`handleMp4Files`). That check answers on the networking client's queue, and its
/// answer calls `doPerfomOpen`. Since #3278 the source's other network answers are dropped once the
/// source is closed or its request replaced, but the restructure answer had no such guard: an answer
/// that lands after `close()` opened a new stream on a closed source, which no later `close` takes
/// out of the task map.
///
/// Run under Thread Sanitizer too: `swift test --sanitize=thread --filter RemoteAudioSourceMp4RestructureTests`.
final class RemoteAudioSourceMp4RestructureTests: XCTestCase {
    private var server: Mp4LoopbackServer!

    override func setUpWithError() throws {
        try super.setUpWithError()
        server = try Mp4LoopbackServer()
        try server.start()
        XCTAssertGreaterThan(server.port, 0, "server failed to bind a port")
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        try super.tearDownWithError()
    }

    /// The restructure check's request is held by the server until the source is closed; then its
    /// answer (an optimized mp4: `ftyp`, then `moov`) arrives. A closed source must not open a
    /// stream for it: the server sees no request after the check's own, and the task map gains no
    /// stream. Red before the fix: a third request reached the server and its stream stayed in the
    /// map after `close`.
    func test_A_Restructure_Answer_After_Close_Opens_Nothing() throws {
        let queue = DispatchQueue(label: "remote.audio.source.mp4.tests.stale-answer")
        let networking = NetworkingClient()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/live.m4a"))
        let source = RemoteAudioSource(networking: networking,
                                       metadataStreamSource: MetadataStreamProcessor(parser: MetadataParser().eraseToAnyParser()),
                                       icycastHeadersProcessor: IcycastHeadersProcessor(),
                                       netStatusProvider: Mp4ManualNetStatusProvider(),
                                       retrier: Retrier(interval: .seconds(1), maxInterval: 5, underlyingQueue: queue),
                                       url: url,
                                       httpMethod: nil,
                                       httpBody: nil,
                                       underlyingQueue: queue,
                                       httpHeaders: [:])
        let spy = Mp4SourceSpy()
        source.delegate = spy

        queue.sync { source.seek(at: 0) }
        // The header answer said `audio/mp4`, so the source asked whether the file needs restructuring.
        XCTAssertEqual(server.restructureRequested.wait(timeout: .now() + 10), .success,
                       "the source never asked to check the mp4")

        queue.sync { source.close() }
        // The restructure check's own stream: `close` does not reach it (a separate leak).
        let atClose = networking.tasksLock.withLock { networking.tasks.leftValues.count }

        server.releaseRestructureAnswer()
        XCTAssertEqual(server.restructureAnswerSent.wait(timeout: .now() + 10), .success,
                       "the server never sent the restructure answer")
        // Let the answer reach the networking client, hop to the source's queue and, before the
        // fix, open its stream and reach the server.
        Thread.sleep(forTimeInterval: 1.0)
        queue.sync {}
        Thread.sleep(forTimeInterval: 0.5)
        queue.sync {}

        XCTAssertEqual(server.requestCount, 2,
                       "a closed source made a request after the restructure answer (header + check = 2)")
        let left = networking.tasksLock.withLock { networking.tasks.leftValues.count }
        XCTAssertEqual(left, atClose, "the restructure answer opened a stream on a closed source")
        XCTAssertEqual(spy.errors, 0, "a closed source reported an error")
    }
}

// MARK: - Helpers

private final class Mp4ManualNetStatusProvider: NetStatusProvider {
    var isConnected: Bool { true }
    var connectionType: NetConnectionType { .wifi(connected: true) }
    func start(connectionChange _: @escaping (NetConnectionType) -> Void) {}
    func stop() {}
}

private final class Mp4SourceSpy: AudioStreamSourceDelegate {
    private let lock = UnfairLock()
    private var _errors = 0
    var errors: Int { lock.withLock { _errors } }

    func dataAvailable(source _: CoreAudioStreamSource, data _: Data) {}
    func errorOccurred(source _: CoreAudioStreamSource, error _: Error) { lock.withLock { _errors += 1 } }
    func endOfFileOccurred(source _: CoreAudioStreamSource) {}
    func metadataReceived(data _: [String: String]) {}
}

/// A loopback HTTP server for an `audio/mp4` source. The header request (`Range: bytes=0-1`) gets
/// its answer at once. The next request, the restructure check, gets its headers at once and its
/// body (an optimized mp4 start: a complete `ftyp`, then the header of a large `moov`) only once
/// the test releases it. Any later request gets the same body at once.
private final class Mp4LoopbackServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "mp4.loopback.server")
    private let lock = UnfairLock()
    private var connections: [NWConnection] = []
    private var _requestCount = 0
    private var held: NWConnection?
    private var released = false
    private(set) var port: UInt16 = 0

    let restructureRequested = DispatchSemaphore(value: 0)
    let restructureAnswerSent = DispatchSemaphore(value: 0)

    var requestCount: Int { lock.withLock { _requestCount } }

    init() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params, on: .any)
    }

    func start() throws {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                self?.port = self?.listener.port?.rawValue ?? 0
                ready.signal()
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
    }

    func stop() {
        listener.cancel()
        queue.sync { connections.forEach { $0.cancel() } }
    }

    func releaseRestructureAnswer() {
        queue.async { [weak self] in
            guard let self else { return }
            self.released = true
            if let connection = self.held {
                self.held = nil
                self.sendBody(connection) { self.restructureAnswerSent.signal() }
            }
        }
    }

    private static let body: Data = {
        var data = Data()
        // ftyp, 16 bytes: size, type, major brand, minor version.
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x10])
        data.append(contentsOf: Array("ftypM4A ".utf8))
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        // The header of a moov of 100 000 bytes, of which only the start follows.
        data.append(contentsOf: [0x00, 0x01, 0x86, 0xA0])
        data.append(contentsOf: Array("moov".utf8))
        data.append(Data(repeating: 0x00, count: 4096))
        return data
    }()

    private func serve(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, _, _ in
            guard let self else { return }
            let request = String(decoding: content ?? Data(), as: UTF8.self)
            let index: Int = self.lock.withLock {
                self._requestCount += 1
                return self._requestCount
            }
            if request.contains("bytes=0-1\r\n") {
                let header = "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mp4\r\n"
                    + "Content-Range: bytes 0-1/100000\r\nContent-Length: 2\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8) + Data([0x00, 0x00]),
                                completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            let header = "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mp4\r\n"
                + "Content-Range: bytes 0-99999/100000\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
            if index == 2, !self.released {
                self.held = connection
                self.restructureRequested.signal()
            } else {
                self.sendBody(connection) {}
            }
        }
    }

    private func sendBody(_ connection: NWConnection, sent: @escaping () -> Void) {
        connection.send(content: Self.body, completion: .contentProcessed { _ in sent() })
    }
}
