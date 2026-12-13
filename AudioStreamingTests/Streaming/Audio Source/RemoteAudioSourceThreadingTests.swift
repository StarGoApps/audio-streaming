import Network
import XCTest
@testable import AudioStreaming

/// radio-tech-docs#2432 (macOS) / #2412 (iOS). The path monitor's callback ran on `net.path.queue`
/// and called `seek` → `close` there, off the source's queue; the header request's task stayed in
/// the networking client's task map for ever; and `NetworkDataStream` read and wrote its state
/// from three queues with no lock. On iOS the race shows as SIGSEGV/SIGTRAP in
/// `NetworkDataStream.__deallocating_deinit` and `NetworkingClient.remove(task:)`.
///
/// Run under Thread Sanitizer: `swift test --sanitize=thread --filter RemoteAudioSourceThreadingTests`.
final class RemoteAudioSourceThreadingTests: XCTestCase {
    private var server: LoopbackStreamServer!

    override func setUpWithError() throws {
        try super.setUpWithError()
        server = try LoopbackStreamServer()
        try server.start()
        XCTAssertGreaterThan(server.port, 0, "server failed to bind a port")
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        try super.tearDownWithError()
    }

    private func makeSource(networking: NetworkingClient,
                            net: NetStatusProvider,
                            queue: DispatchQueue,
                            metadata: MetadataStreamSource? = nil) throws -> RemoteAudioSource
    {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/live.mp3"))
        return RemoteAudioSource(networking: networking,
                                 metadataStreamSource: metadata ?? MetadataStreamProcessor(parser: MetadataParser().eraseToAnyParser()),
                                 icycastHeadersProcessor: IcycastHeadersProcessor(),
                                 netStatusProvider: net,
                                 retrier: Retrier(interval: .seconds(1), maxInterval: 5, underlyingQueue: queue),
                                 url: url,
                                 httpMethod: nil,
                                 httpBody: nil,
                                 underlyingQueue: queue,
                                 httpHeaders: [:])
    }

    /// The header request that starts every open is taken out of the networking client's task
    /// map once it has answered: after `close`, the map is empty. Red before the fix: the header
    /// request stayed in it.
    func test_Close_Leaves_No_Task_In_The_Networking_Client() throws {
        let queue = DispatchQueue(label: "remote.audio.source.threading.tests.tasks")
        let networking = NetworkingClient()
        let received = expectation(description: "audio arrived")
        received.assertForOverFulfill = false
        let delegate = DataSpy { received.fulfill() }
        let source = try makeSource(networking: networking, net: ManualNetStatusProvider(), queue: queue)
        source.delegate = delegate

        queue.sync { source.seek(at: 0) }
        wait(for: [received], timeout: 10)
        queue.sync { source.close() }

        let empty = networking.tasksLock.withLock { networking.tasks.isEmpty }
        XCTAssertTrue(empty, "a task stayed in the networking client's map after close")
    }

    /// The path monitor reports «connected» from its own queue while the player seeks on the
    /// source's queue. The callback must land on the source's queue, so the two never touch
    /// `streamRequest` and the task map at once. Under Thread Sanitizer, red before the fix
    /// (a data race on `RemoteAudioSource.streamRequest` / `waitingForNetwork`).
    func test_A_Path_Change_While_Seeking_Stays_On_The_Source_Queue() throws {
        let queue = DispatchQueue(label: "remote.audio.source.threading.tests.path")
        let net = ManualNetStatusProvider()
        let source = try makeSource(networking: NetworkingClient(), net: net, queue: queue)
        source.delegate = DataSpy {}
        let pathQueue = DispatchQueue(label: "test.net.path.queue")
        let rounds = 50
        let done = expectation(description: "path changes delivered")
        done.expectedFulfillmentCount = rounds

        for _ in 0 ..< rounds {
            queue.async {
                source.waitingForNetwork = true
                source.seek(at: 0)
            }
            pathQueue.async {
                net.fire(.wifi(connected: true))
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 10)
        // Let the hops land, then close on the source's queue.
        queue.sync {}
        queue.sync { source.close() }
        XCTAssertTrue(net.observed, "the source listens to the path monitor")
    }

    // MARK: radio-tech-docs#3278 (iOS line), #3154 (macOS line) — the header request's answer and the task map

    /// The header request answers on the networking client's queue while the player seeks again on
    /// the source's queue. The answer of a header request that a `close` or `seek` has already
    /// cancelled must not open a stream: that stream is no longer the source's, so no later `close`
    /// takes it out of the task map, and it keeps feeding audio. The gate holds the answer half-way
    /// (inside `parseResponseHeader`) while the second seek runs. Red before the fix: one stream
    /// stayed in the map after the final `close`; and under Thread Sanitizer
    /// (`swift test --sanitize=thread --filter RemoteAudioSourceThreadingTests`) a data race on
    /// `RemoteAudioSource.initialStreamRequest`, written by the seek on the source's queue and read
    /// by the answer on the networking client's queue.
    func test_A_Header_Answer_Racing_A_Seek_Leaves_No_Stream_Behind() throws {
        let queue = DispatchQueue(label: "remote.audio.source.threading.tests.header-race")
        let networking = NetworkingClient()
        let gate = HeaderGate()
        // A third header field, so `HTTPHeaderParser` parses the answer and calls the gate.
        server.addHeaders("icy-metaint: 16000\r\n")
        let received = expectation(description: "audio arrived after the second open")
        received.assertForOverFulfill = false
        let spy = DataSpy {}
        let source = try makeSource(networking: networking, net: ManualNetStatusProvider(), queue: queue, metadata: gate)
        source.delegate = spy

        queue.sync { source.seek(at: 0) }
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 10), .success, "the header request never answered")

        // A second open while the first header answer is being handled. Before the fix the answer
        // ran on the networking client's queue, so this seek ran at once; with the fix the answer
        // holds the source's queue and the seek waits behind it. A sleep, not a semaphore: a
        // semaphore would order the two queues for Thread Sanitizer and hide the race.
        queue.async { source.seek(at: 0) }
        Thread.sleep(forTimeInterval: 0.3)
        spy.onData = { received.fulfill() }
        gate.release.signal()

        wait(for: [received], timeout: 10)
        // Let the second header answer open its stream, then close.
        Thread.sleep(forTimeInterval: 0.3)
        queue.sync { source.close() }
        // Anything still in flight would land now.
        Thread.sleep(forTimeInterval: 0.5)
        queue.sync {}

        let left = networking.tasksLock.withLock { networking.tasks.leftValues.count }
        XCTAssertEqual(left, 0, "a stream stayed in the networking client's map after close")
    }

    /// `doPerfomOpen` replaces `streamRequest`. The stream it replaces must leave the task map, or it
    /// stays there (and streaming) for ever. Open → reopen → close leaves the map empty. Red before
    /// the fix: the first stream stayed.
    func test_Reopening_Takes_The_Replaced_Stream_Out_Of_The_Task_Map() throws {
        let queue = DispatchQueue(label: "remote.audio.source.threading.tests.reopen")
        let networking = NetworkingClient()
        let received = expectation(description: "audio arrived")
        received.assertForOverFulfill = false
        let source = try makeSource(networking: networking, net: ManualNetStatusProvider(), queue: queue)
        // The source holds its delegate weakly.
        let spy = DataSpy { received.fulfill() }
        source.delegate = spy

        queue.sync { source.seek(at: 0) }
        wait(for: [received], timeout: 10)
        queue.sync { source.doPerfomOpen(seek: 0) }
        let duringReopen = networking.tasksLock.withLock { networking.tasks.leftValues.count }
        XCTAssertEqual(duringReopen, 1, "the replaced stream stayed in the map next to the new one")
        queue.sync { source.close() }

        let left = networking.tasksLock.withLock { networking.tasks.leftValues.count }
        XCTAssertEqual(left, 0, "a stream stayed in the networking client's map after close")
    }

    /// Open/close cycles at the pace of a listener switching stations, with the header answers
    /// landing in between. After the last `close` the task map is empty. Under Thread Sanitizer
    /// (`swift test --sanitize=thread --filter RemoteAudioSourceThreadingTests`), red before the
    /// fix: a data race on `RemoteAudioSource.initialStreamRequest` and `streamRequest`, written on
    /// the source's queue and on the networking client's queue.
    func test_Open_Close_Cycles_Leave_The_Task_Map_Empty() throws {
        let queue = DispatchQueue(label: "remote.audio.source.threading.tests.cycles")
        let networking = NetworkingClient()
        let source = try makeSource(networking: networking, net: ManualNetStatusProvider(), queue: queue)
        let spy = DataSpy {}
        source.delegate = spy

        let cycles = 40
        for cycle in 0 ..< cycles {
            queue.async { source.seek(at: 0) }
            // 0–19 ms: some header answers land before the next seek, some after it.
            usleep(useconds_t((cycle * 7) % 20) * 1000)
            if cycle.isMultiple(of: 3) {
                queue.async { source.close() }
            }
        }
        queue.sync { source.close() }
        Thread.sleep(forTimeInterval: 0.5)
        queue.sync {}

        let left = networking.tasksLock.withLock { networking.tasks.leftValues.count }
        XCTAssertEqual(left, 0, "\(left) task(s) stayed in the networking client's map after \(cycles) cycles")
    }
}

/// A metadata processor that holds the first header answer inside `parseResponseHeader` (which
/// calls `metadataAvailable(step:)`) until the test lets it go.
private final class HeaderGate: MetadataStreamSource {
    weak var delegate: MetadataStreamSourceDelegate?
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    private let lock = UnfairLock()
    private var held = false

    var canProcessMetadata: Bool { false }

    func metadataAvailable(step _: Int) {
        let first: Bool = lock.withLock {
            defer { held = true }
            return !held
        }
        guard first else { return }
        entered.signal()
        _ = release.wait(timeout: .now() + 10)
    }

    func processMetadata(data: Data) -> Data { data }
    func reset() {}
}

// MARK: - Helpers

private final class ManualNetStatusProvider: NetStatusProvider {
    private var callback: ((NetConnectionType) -> Void)?
    private(set) var observed = false
    var isConnected: Bool { true }
    var connectionType: NetConnectionType { .wifi(connected: true) }
    func start(connectionChange: @escaping (NetConnectionType) -> Void) {
        callback = connectionChange
        observed = true
    }

    func stop() {}
    func fire(_ type: NetConnectionType) { callback?(type) }
}

private final class DataSpy: AudioStreamSourceDelegate {
    private let lock = UnfairLock()
    private var _onData: () -> Void
    /// Set from the test while the source delivers audio on its queue, so under the lock.
    var onData: () -> Void {
        get { lock.withLock { _onData } }
        set { lock.withLock { _onData = newValue } }
    }

    init(onData: @escaping () -> Void) { _onData = onData }
    func dataAvailable(source _: CoreAudioStreamSource, data _: Data) { onData() }
    func errorOccurred(source _: CoreAudioStreamSource, error _: Error) {}
    func endOfFileOccurred(source _: CoreAudioStreamSource) {}
    func metadataReceived(data _: [String: String]) {}
}

/// A loopback HTTP server that answers every request with a 200 `audio/mpeg` body of no known
/// length, a few kilobytes at a time, until the client goes away.
private final class LoopbackStreamServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "loopback.stream.server")
    private var connections: [NWConnection] = []
    private var extraHeaders = ""
    private(set) var port: UInt16 = 0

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

    /// Header lines (each ending in `\r\n`) added to every later response.
    func addHeaders(_ lines: String) {
        queue.sync { extraHeaders += lines }
    }

    func stop() {
        listener.cancel()
        queue.sync { connections.forEach { $0.cancel() } }
    }

    private func serve(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] _, _, _, _ in
            let header = "HTTP/1.1 200 OK\r\nContent-Type: audio/mpeg\r\nConnection: close\r\n\(self?.extraHeaders ?? "")\r\n"
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
            self?.pump(connection, remaining: 200)
        }
    }

    private func pump(_ connection: NWConnection, remaining: Int) {
        guard remaining > 0 else { connection.cancel(); return }
        connection.send(content: Data(repeating: 0xFF, count: 4096), completion: .contentProcessed { [weak self] error in
            guard error == nil else { return }
            self?.queue.asyncAfter(deadline: .now() + 0.02) { self?.pump(connection, remaining: remaining - 1) }
        })
    }
}
