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
        let source = try makeSource(networking: networking, queue: queue)
        let spy = Mp4SourceSpy()
        source.delegate = spy

        queue.sync { source.seek(at: 0) }
        // The header answer said `audio/mp4`, so the source asked whether the file needs restructuring.
        XCTAssertEqual(server.restructureRequested.wait(timeout: .now() + 10), .success,
                       "the source never asked to check the mp4")

        queue.sync { source.close() }
        XCTAssertEqual(taskCount(networking), 0, "close left the restructure check in the task map")

        server.releaseRestructureAnswer()
        XCTAssertEqual(server.restructureAnswerSent.wait(timeout: .now() + 10), .success,
                       "the server never tried to send the restructure answer")
        // Let the answer reach the networking client, hop to the source's queue and, before the
        // fix, open its stream and reach the server.
        Thread.sleep(forTimeInterval: 1.0)
        queue.sync {}
        Thread.sleep(forTimeInterval: 0.5)
        queue.sync {}

        XCTAssertEqual(server.requestCount, 2,
                       "a closed source made a request after the restructure answer (header + check = 2)")
        XCTAssertEqual(taskCount(networking), 0, "the restructure answer opened a stream on a closed source")
        XCTAssertEqual(spy.errors, 0, "a closed source reported an error")
    }

    /// The positive control of the test above: the same server and the same answer, with no `close`
    /// before it. The guard must let a current answer through: the source opens its stream (the
    /// third request reaches the server and its stream joins the task map), and `close` then takes
    /// that stream out of the map.
    func test_A_Restructure_Answer_Before_Close_Opens_The_Stream() throws {
        let queue = DispatchQueue(label: "remote.audio.source.mp4.tests.current-answer")
        let networking = NetworkingClient()
        let source = try makeSource(networking: networking, queue: queue)
        let spy = Mp4SourceSpy()
        source.delegate = spy

        queue.sync { source.seek(at: 0) }
        XCTAssertEqual(server.restructureRequested.wait(timeout: .now() + 10), .success,
                       "the source never asked to check the mp4")

        server.releaseRestructureAnswer()
        XCTAssertEqual(server.streamRequested.wait(timeout: .now() + 10), .success,
                       "the restructure answer did not open the stream")
        queue.sync {}

        XCTAssertEqual(server.requestCount, 3, "header + check + stream = 3")
        XCTAssertEqual(taskCount(networking), 1, "only the opened stream belongs in the task map")

        queue.sync { source.close() }
        XCTAssertEqual(taskCount(networking), 0, "close left the opened stream in the task map")
        XCTAssertEqual(spy.errors, 0, "the source reported an error")
    }

    /// The answer that `close` can no longer cancel: it has left the networking client and waits on
    /// the source's queue behind the `close`. The source is kept busy until then.
    func test_An_Answer_Waiting_Behind_Close_Is_Dropped() throws {
        let queue = DispatchQueue(label: "remote.audio.source.mp4.tests.waiting-answer")
        let networking = NetworkingClient()
        let source = try makeSource(networking: networking, queue: queue)
        let spy = Mp4SourceSpy()
        source.delegate = spy

        queue.sync { source.seek(at: 0) }
        XCTAssertEqual(server.restructureRequested.wait(timeout: .now() + 10), .success,
                       "the source never asked to check the mp4")
        queue.sync {
            server.releaseRestructureAnswer()
            XCTAssertEqual(server.restructureAnswerSent.wait(timeout: .now() + 10), .success,
                           "the server never sent the restructure answer")
            Thread.sleep(forTimeInterval: 0.5)
            source.close()
        }
        Thread.sleep(forTimeInterval: 0.5)
        queue.sync {}

        XCTAssertEqual(server.requestCount, 2, "a closed source made a request (header + check = 2)")
        XCTAssertEqual(taskCount(networking), 0, "a task of the check stayed in the task map")
        XCTAssertEqual(spy.errors, 0, "a closed source reported an error")
    }

    // MARK: radio-tech-docs#3822 — the check's own requests

    /// Open/close cycles of an mp4 station, closed at each stage in turn: during the check, after the
    /// check has opened the stream, and during the header request. Red before the fix: every check
    /// left its stream in the task map (14 of the 20 cycles start one).
    func test_Mp4_Open_Close_Cycles_Leave_The_Task_Map_Empty() throws {
        let queue = DispatchQueue(label: "remote.audio.source.mp4.tests.cycles")
        let networking = NetworkingClient()
        let source = try makeSource(networking: networking, queue: queue)
        let spy = Mp4SourceSpy()
        source.delegate = spy

        let cycles = 20
        for cycle in 0 ..< cycles {
            if cycle % 3 == 2 {
                queue.sync {
                    source.seek(at: 0)
                    source.close()
                }
                continue
            }
            queue.sync { source.seek(at: 0) }
            guard server.restructureRequested.wait(timeout: .now() + 10) == .success else {
                return XCTFail("cycle \(cycle): the source never asked to check the mp4")
            }
            if cycle % 3 == 1 {
                server.releaseRestructureAnswer()
                guard server.streamRequested.wait(timeout: .now() + 10) == .success else {
                    return XCTFail("cycle \(cycle): the restructure answer did not open the stream")
                }
            }
            queue.sync { source.close() }
        }

        let left = taskCount(networking)
        XCTAssertEqual(left, 0, "\(left) task(s) stayed in the task map after \(cycles) mp4 open/close cycles")
        XCTAssertEqual(spy.errors, 0, "the source reported an error")
    }

    /// `close` while the check is downloading stops the download: the server sees its connection
    /// closed. Red before the fix: the check read on until the next `seek`.
    func test_Close_During_The_Check_Stops_Its_Download() throws {
        server.check = .endless
        let queue = DispatchQueue(label: "remote.audio.source.mp4.tests.close-during-check")
        let networking = NetworkingClient()
        let source = try makeSource(networking: networking, queue: queue)
        let spy = Mp4SourceSpy()
        source.delegate = spy

        queue.sync { source.seek(at: 0) }
        XCTAssertEqual(server.restructureRequested.wait(timeout: .now() + 10), .success,
                       "the source never asked to check the mp4")
        Thread.sleep(forTimeInterval: 0.2)
        queue.sync { source.close() }

        XCTAssertEqual(server.checkConnectionClosed.wait(timeout: .now() + 3), .success,
                       "the check kept downloading after close")
        queue.sync {}
        XCTAssertEqual(taskCount(networking), 0, "close left the restructure check in the task map")
        XCTAssertEqual(server.requestCount, 2, "a closed source made a request (header + check = 2)")
        XCTAssertEqual(spy.errors, 0, "a closed source reported an error")
    }

    /// The same for the check's second request, the one for the `moov` that follows the `mdat`. Red
    /// before the fix: nothing kept that task, so nothing could cancel it.
    func test_Close_During_The_Moov_Fetch_Stops_Its_Download() throws {
        server.check = .notOptimized
        server.holdsMoov = true
        let queue = DispatchQueue(label: "remote.audio.source.mp4.tests.close-during-moov")
        let networking = NetworkingClient()
        let source = try makeSource(networking: networking, queue: queue)
        let spy = Mp4SourceSpy()
        source.delegate = spy

        queue.sync { source.seek(at: 0) }
        XCTAssertEqual(server.moovRequested.wait(timeout: .now() + 10), .success,
                       "the source never asked for the moov")
        queue.sync { source.close() }

        XCTAssertEqual(server.moovConnectionClosed.wait(timeout: .now() + 3), .success,
                       "the moov fetch went on after close")
        // The cancelled fetch still answers, with «cancelled»: let that land.
        Thread.sleep(forTimeInterval: 0.3)
        queue.sync {}
        XCTAssertEqual(taskCount(networking), 0, "close left a task of the check in the task map")
        XCTAssertEqual(server.requestCount, 3, "a closed source made a request (header + check + moov = 3)")
        XCTAssertEqual(spy.errors, 0, "a closed source reported an error")
    }

    /// The positive control of the test above: with no `close`, the fetched `moov` is restructured
    /// and the source opens the stream at the `mdat`, right after the `ftyp`.
    func test_A_Fetched_Moov_Opens_The_Stream_At_The_Mdat() throws {
        server.check = .notOptimized
        let queue = DispatchQueue(label: "remote.audio.source.mp4.tests.moov")
        let networking = NetworkingClient()
        let source = try makeSource(networking: networking, queue: queue)
        let spy = Mp4SourceSpy()
        source.delegate = spy

        queue.sync { source.seek(at: 0) }
        XCTAssertEqual(server.streamRequested.wait(timeout: .now() + 10), .success,
                       "the restructured mp4 did not open the stream")
        queue.sync {}

        XCTAssertEqual(server.requestCount, 4, "header + check + moov + stream = 4")
        XCTAssertEqual(server.lastRange, "bytes=\(Mp4LoopbackServer.ftyp.count)-", "the stream must start at the mdat")
        XCTAssertEqual(taskCount(networking), 1, "only the opened stream belongs in the task map")

        queue.sync { source.close() }
        XCTAssertEqual(taskCount(networking), 0, "close left a stream in the task map")
        XCTAssertEqual(spy.errors, 0, "the source reported an error")
    }

    /// A check that ends in an error is over: it reports once, its download stops and its stream
    /// leaves the task map, with no `close` needed. Here the `moov` follows the `mdat` and the server
    /// ignores ranges. Red before the fix: it read on, reporting the error again with every chunk.
    func test_A_Check_That_Fails_Stops_Its_Download() throws {
        server.check = .notOptimizedNoRanges
        let queue = DispatchQueue(label: "remote.audio.source.mp4.tests.failed-check")
        let networking = NetworkingClient()
        let source = try makeSource(networking: networking, queue: queue)
        let spy = Mp4SourceSpy()
        source.delegate = spy

        queue.sync { source.seek(at: 0) }
        XCTAssertEqual(server.checkConnectionClosed.wait(timeout: .now() + 3), .success,
                       "the check kept downloading after it had failed")
        queue.sync {}

        XCTAssertEqual(spy.errors, 1, "a failed check reports one error")
        XCTAssertEqual(taskCount(networking), 0, "the failed check stayed in the task map")
        queue.sync { source.close() }
    }

    /// Seeks while the check is receiving data. The check's state (the bytes gathered, the atoms
    /// found) belongs to the source's queue, as `seek` clears it there. Red before the fix: under
    /// Thread Sanitizer a data race on `RemoteMp4Restructure.audioData`, written by the networking
    /// client's queue and by `seek`; and without it, a stream left in the task map by every seek.
    func test_Seeks_During_The_Check_Stay_On_The_Source_Queue() throws {
        server.check = .endless
        let queue = DispatchQueue(label: "remote.audio.source.mp4.tests.seek-during-check")
        let networking = NetworkingClient()
        let source = try makeSource(networking: networking, queue: queue)
        let spy = Mp4SourceSpy()
        source.delegate = spy

        let seeks = 20
        for seek in 0 ..< seeks {
            queue.async { source.seek(at: 0) }
            guard server.restructureRequested.wait(timeout: .now() + 10) == .success else {
                return XCTFail("seek \(seek): the source never asked to check the mp4")
            }
            // 5–24 ms of the check's data before the next seek. A sleep, not a semaphore: a
            // semaphore would order the queues for Thread Sanitizer and hide the race.
            usleep(useconds_t(5 + (seek * 7) % 20) * 1000)
        }
        queue.sync { source.close() }
        Thread.sleep(forTimeInterval: 0.3)
        queue.sync {}

        let left = taskCount(networking)
        XCTAssertEqual(left, 0, "\(left) task(s) stayed in the task map after \(seeks) seeks during the check")
        XCTAssertEqual(spy.errors, 0, "the source reported an error")
    }

    /// The check of a source's second open loses its connection. The first open's check was stopped on
    /// purpose, once it had decided, and that must not hide this failure. Red before the fix: the
    /// failure was taken for the one of the stopped check, so the source reported nothing and hung.
    func test_A_Check_That_Fails_On_The_Second_Open_Is_Reported() throws {
        let queue = DispatchQueue(label: "remote.audio.source.mp4.tests.second-open")
        let networking = NetworkingClient()
        let source = try makeSource(networking: networking, queue: queue)
        let spy = Mp4SourceSpy()
        source.delegate = spy

        queue.sync { source.seek(at: 0) }
        XCTAssertEqual(server.restructureRequested.wait(timeout: .now() + 10), .success,
                       "the source never asked to check the mp4")
        server.releaseRestructureAnswer()
        XCTAssertEqual(server.streamRequested.wait(timeout: .now() + 10), .success,
                       "the restructure answer did not open the stream")
        XCTAssertEqual(spy.errors, 0, "the first open reported an error")

        server.check = .lost
        queue.sync { source.seek(at: 0) }
        XCTAssertEqual(server.restructureRequested.wait(timeout: .now() + 10), .success,
                       "the second open never asked to check the mp4")
        assertTheCheckReportsOneFailure(source: source, spy: spy, networking: networking, queue: queue)
    }

    /// A check whose answer ends before it can decide: a body of nothing but the `ftyp`. Red before
    /// the fix: no answer at all, so the source hung with no request and no error.
    func test_A_Check_That_Ends_Undecided_Is_Reported() throws {
        try assertUndecidedCheckIsReported(.short)
    }

    /// The same for an error page in place of the file.
    func test_A_Check_Answered_With_An_Error_Page_Is_Reported() throws {
        try assertUndecidedCheckIsReported(.errorPage)
    }

    private func assertUndecidedCheckIsReported(_ check: Mp4LoopbackServer.Check) throws {
        server.check = check
        let queue = DispatchQueue(label: "remote.audio.source.mp4.tests.undecided")
        let networking = NetworkingClient()
        let source = try makeSource(networking: networking, queue: queue)
        let spy = Mp4SourceSpy()
        source.delegate = spy

        queue.sync { source.seek(at: 0) }
        XCTAssertEqual(server.restructureRequested.wait(timeout: .now() + 10), .success,
                       "the source never asked to check the mp4")
        assertTheCheckReportsOneFailure(source: source, spy: spy, networking: networking, queue: queue)
        XCTAssertEqual(server.requestCount, 2, "a failed check opened a stream (header + check = 2)")
    }

    private func assertTheCheckReportsOneFailure(source: RemoteAudioSource, spy: Mp4SourceSpy,
                                                 networking: NetworkingClient, queue: DispatchQueue)
    {
        XCTAssertEqual(spy.errorReported.wait(timeout: .now() + 3), .success,
                       "the check failed and the source reported nothing")
        queue.sync {}
        XCTAssertEqual(spy.errors, 1, "a failed check reports one error")
        XCTAssertEqual(taskCount(networking), 0, "the failed check stayed in the task map")
        queue.sync { source.close() }
    }

    private func taskCount(_ networking: NetworkingClient) -> Int {
        networking.tasksLock.withLock { networking.tasks.leftValues.count }
    }

    private func makeSource(networking: NetworkingClient, queue: DispatchQueue) throws -> RemoteAudioSource {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/live.m4a"))
        return RemoteAudioSource(networking: networking,
                                 metadataStreamSource: MetadataStreamProcessor(parser: MetadataParser().eraseToAnyParser()),
                                 icycastHeadersProcessor: IcycastHeadersProcessor(),
                                 netStatusProvider: Mp4ConnectedNetStatusProvider(),
                                 retrier: Retrier(interval: .seconds(1), maxInterval: 5, underlyingQueue: queue),
                                 url: url,
                                 httpMethod: nil,
                                 httpBody: nil,
                                 underlyingQueue: queue,
                                 httpHeaders: [:])
    }
}

// MARK: - Helpers

private final class Mp4ConnectedNetStatusProvider: NetStatusProvider {
    var isConnected: Bool { true }
    var connectionType: NetConnectionType { .wifi(connected: true) }
    func start(connectionChange _: @escaping (NetConnectionType) -> Void) {}
    func stop() {}
}

private final class Mp4SourceSpy: AudioStreamSourceDelegate {
    private let lock = UnfairLock()
    private var _errors = 0
    var errors: Int { lock.withLock { _errors } }
    let errorReported = DispatchSemaphore(value: 0)

    func dataAvailable(source _: CoreAudioStreamSource, data _: Data) {}
    func errorOccurred(source _: CoreAudioStreamSource, error _: Error) {
        lock.withLock { _errors += 1 }
        errorReported.signal()
    }
    func endOfFileOccurred(source _: CoreAudioStreamSource) {}
    func metadataReceived(data _: [String: String]) {}
}

/// A loopback HTTP server for an `audio/mp4` source. The header request (`Range: bytes=0-1`) gets
/// its answer at once. The restructure check (`Range: bytes=0-`) gets what `check` says. In a file
/// whose `mdat` comes first, the request that starts right after the `mdat` gets the `moov`, or
/// nothing while `holdsMoov` is set. Any other request is the audio stream and gets the start of an
/// optimized mp4 at once.
private final class Mp4LoopbackServer {
    enum Check {
        /// An optimized mp4's start (a complete `ftyp`, then the header of a large `moov`), its body
        /// sent only once the test releases it.
        case held
        /// `ftyp`, then a `free` atom that never ends: the check cannot decide and reads on.
        case endless
        /// `ftyp`, then a complete `mdat`: the `moov` has to be fetched from behind it.
        case notOptimized
        /// The same file from a server that ignores ranges (200), which keeps sending.
        case notOptimizedNoRanges
        /// `ftyp`, then the connection is gone, with most of the promised body missing.
        case lost
        /// `ftyp` and a proper end: nothing to decide on.
        case short
        /// A 503 with an HTML body.
        case errorPage
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "mp4.loopback.server")
    private let lock = UnfairLock()
    private var connections: [NWConnection] = []
    private var _requestCount = 0
    private var _lastRange: String?
    private var _check = Check.held
    private var _holdsMoov = false
    private var held: NWConnection?
    private(set) var port: UInt16 = 0

    let restructureRequested = DispatchSemaphore(value: 0)
    let restructureAnswerSent = DispatchSemaphore(value: 0)
    let checkConnectionClosed = DispatchSemaphore(value: 0)
    let moovRequested = DispatchSemaphore(value: 0)
    let moovConnectionClosed = DispatchSemaphore(value: 0)
    /// Signalled when the audio stream is requested: the stream the restructure answer opens.
    let streamRequested = DispatchSemaphore(value: 0)

    var requestCount: Int { lock.withLock { _requestCount } }
    /// The `Range` of the latest request; `nil` when it had none.
    var lastRange: String? { lock.withLock { _lastRange } }
    var check: Check {
        get { lock.withLock { _check } }
        set { lock.withLock { _check = newValue } }
    }
    var holdsMoov: Bool {
        get { lock.withLock { _holdsMoov } }
        set { lock.withLock { _holdsMoov = newValue } }
    }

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
            if let connection = self.held {
                self.held = nil
                connection.send(content: Self.optimizedStart,
                                completion: .contentProcessed { _ in self.restructureAnswerSent.signal() })
            }
        }
    }

    // MARK: The file

    /// A complete `ftyp`, 16 bytes.
    static let ftyp = atom("ftyp", size: 16, body: 8)
    /// The header of a `moov` of 100 000 bytes, of which only the start follows.
    private static let optimizedStart = ftyp + atom("moov", size: 100_000, body: 4096)
    /// The header of a `free` atom of 2 GB, of which only the start follows.
    private static let endlessStart = ftyp + atom("free", size: 0x7FFF_FFFF, body: 2048)
    /// A complete `mdat` of 4096 bytes.
    private static let mdatFirst = ftyp + atom("mdat", size: 4096, body: 4088)
    /// A complete `moov` of 32 bytes, with no chunk offsets to patch.
    private static let moov = atom("moov", size: 32, body: 24)
    private static let filler = Data(count: 2048)

    /// An atom's header, which says `size`, and the first `body` bytes of its content.
    private static func atom(_ type: String, size: UInt32, body: Int) -> Data {
        var data = withUnsafeBytes(of: size.bigEndian) { Data($0) }
        data.append(contentsOf: type.utf8)
        data.append(Data(count: body))
        return data
    }

    // MARK: Requests

    private func serve(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        receiveRequest(on: connection, received: Data())
    }

    /// Reads until the end of the request's headers (`\r\n\r\n`), however many reads that takes.
    private func receiveRequest(on connection: NWConnection, received: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            let data = received + (content ?? Data())
            if data.range(of: Data("\r\n\r\n".utf8)) == nil {
                if error == nil, !isComplete { self.receiveRequest(on: connection, received: data) }
                return
            }
            self.answer(String(decoding: data, as: UTF8.self), on: connection)
        }
    }

    private func answer(_ request: String, on connection: NWConnection) {
        let range = request.components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("range:") }
            .map { $0.dropFirst("range:".count).trimmingCharacters(in: .whitespaces) }
        lock.withLock {
            _requestCount += 1
            _lastRange = range
        }
        switch range {
        case "bytes=0-1":
            let header = "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mp4\r\n"
                + "Content-Range: bytes 0-1/100000\r\nContent-Length: 2\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(header.utf8) + Data([0x00, 0x00]),
                            completion: .contentProcessed { _ in connection.cancel() })
        case "bytes=0-":
            answerCheck(on: connection)
        case "bytes=\(Self.mdatFirst.count)-":
            signal(moovConnectionClosed, whenClosed: connection)
            sendHeader(on: connection, contentLength: Self.moov.count)
            if !holdsMoov { send(Self.moov, on: connection) }
            moovRequested.signal()
        default:
            sendHeader(on: connection)
            send(Self.optimizedStart, on: connection)
            streamRequested.signal()
        }
    }

    private func answerCheck(on connection: NWConnection) {
        signal(checkConnectionClosed, whenClosed: connection)
        switch check {
        case .held:
            sendHeader(on: connection)
            held = connection
        case .endless:
            sendHeader(on: connection)
            send(Self.endlessStart, on: connection)
            keepSending(on: connection)
        case .notOptimized:
            sendHeader(on: connection)
            send(Self.mdatFirst, on: connection)
        case .notOptimizedNoRanges:
            let header = "HTTP/1.1 200 OK\r\nContent-Type: audio/mp4\r\nConnection: close\r\n\r\n"
            send(Data(header.utf8) + Self.mdatFirst, on: connection)
            keepSending(on: connection)
        case .lost:
            sendHeader(on: connection, contentLength: 100_000)
            sendLast(Self.ftyp, on: connection)
        case .short:
            sendHeader(on: connection, contentLength: Self.ftyp.count)
            sendLast(Self.ftyp, on: connection)
        case .errorPage:
            let page = "<html><body>503 Service Unavailable</body></html>"
            sendLast(Data(("HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/html\r\n"
                    + "Content-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n" + page).utf8), on: connection)
        }
        restructureRequested.signal()
    }

    private func sendHeader(on connection: NWConnection, contentLength: Int? = nil) {
        var header = "HTTP/1.1 206 Partial Content\r\nContent-Type: audio/mp4\r\n"
            + "Content-Range: bytes 0-99999/100000\r\nConnection: close\r\n"
        if let contentLength { header += "Content-Length: \(contentLength)\r\n" }
        send(Data((header + "\r\n").utf8), on: connection)
    }

    private func send(_ data: Data, on connection: NWConnection) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    private func sendLast(_ data: Data, on connection: NWConnection) {
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }

    /// 2 KB every 2 ms until the client goes away.
    private func keepSending(on connection: NWConnection) {
        queue.asyncAfter(deadline: .now() + .milliseconds(2)) { [weak self] in
            connection.send(content: Self.filler, completion: .contentProcessed { error in
                if error == nil { self?.keepSending(on: connection) }
            })
        }
    }

    /// The client sends nothing after its request, so the next thing to read is the end of the
    /// connection.
    private func signal(_ closed: DispatchSemaphore, whenClosed connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in closed.signal() }
    }
}
