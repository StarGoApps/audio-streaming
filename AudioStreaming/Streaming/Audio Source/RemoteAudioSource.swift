//
//  Created by Dimitrios Chatzieleftheriou on 27/05/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import AudioToolbox
import AVFoundation
import Foundation
import Network
import OSLog

enum RemoteAudioSourceError: Error {
    case mp4NotSeekable
}

public class RemoteAudioSource: AudioStreamSource {
    public weak var delegate: AudioStreamSourceDelegate?

    public var position: Int {
        return seekOffset + relativePosition
    }

    public var length: Int {
        guard let parsedHeader = parsedHeaderOutput else { return 0 }
        return parsedHeader.fileLength
    }

    private let url: URL
    private let httpMethod: String?
    private let httpBody: Data?
    private let networkingClient: NetworkingClient
    private var streamRequest: NetworkDataStream?
    /// The header request that starts every open (`initialRequest`). Kept so `close` can cancel it
    /// and take it out of the networking client's task map, as it does `streamRequest`; it used to
    /// be cancelled once it answered and never removed (radio-tech-docs#2432).
    private var initialStreamRequest: NetworkDataStream?
    /// Bumped by every `close`. The mp4 restructure check (`handleMp4Files`) answers through its own
    /// requests, so it cannot be matched to `streamRequest` or `initialStreamRequest` the way the
    /// other answers are: it remembers the generation it started in, and an answer from an older
    /// generation is dropped (radio-tech-docs#3413). Read and written on the source's queue only.
    private var openGeneration = 0

    private var additionalRequestHeaders: [String: String]

    private var parsedHeaderOutput: HTTPHeaderParserOutput?
    private var relativePosition: Int
    private var seekOffset: Int
    private var supportsSeek: Bool

    var metadataStreamProcessor: MetadataStreamSource

    private var shouldTryParsingIcycastHeaders: Bool = false
    private let icycastHeadersProcessor: IcycastHeadersProcessor

    public var audioFileHint: AudioFileTypeID {
        guard let output = parsedHeaderOutput, output.typeId != 0 else {
            return audioFileType(fileExtension: url.pathExtension)
        }
        return output.typeId
    }

    private let mp4Restructure: RemoteMp4Restructure

    public let underlyingQueue: DispatchQueue
    let streamOperationQueue: OperationQueue
    let netStatusService: NetStatusProvider
    var waitingForNetwork = false
    let retrierTimeout: Retrier

    init(networking: NetworkingClient,
         metadataStreamSource: MetadataStreamSource,
         icycastHeadersProcessor: IcycastHeadersProcessor,
         netStatusProvider: NetStatusProvider,
         retrier: Retrier,
         url: URL,
         httpMethod: String?,
         httpBody: Data?,
         underlyingQueue: DispatchQueue,
         httpHeaders: [String: String])
    {
        networkingClient = networking
        metadataStreamProcessor = metadataStreamSource
        self.url = url
        self.httpMethod = httpMethod
        self.httpBody = httpBody
        additionalRequestHeaders = httpHeaders
        relativePosition = 0
        seekOffset = 0
        supportsSeek = false
        netStatusService = netStatusProvider
        self.icycastHeadersProcessor = icycastHeadersProcessor
        self.underlyingQueue = underlyingQueue
        streamOperationQueue = OperationQueue()
        streamOperationQueue.underlyingQueue = underlyingQueue
        streamOperationQueue.maxConcurrentOperationCount = 1
        streamOperationQueue.isSuspended = true
        streamOperationQueue.name = "remote.audio.source.data.stream.queue"
        retrierTimeout = retrier
        mp4Restructure = RemoteMp4Restructure(url: url, networking: networkingClient)
        startNetworkService()
    }
    
    convenience init(networking: NetworkingClient,
                     url: URL,
                     httpMethod: String?,
                     httpBody: Data?,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        let metadataParser = MetadataParser()
        let metadataProcessor = MetadataStreamProcessor(parser: metadataParser.eraseToAnyParser())
        let netStatusProvider = NetStatusService(network: NWPathMonitor())
        let icyheaderProcessor = IcycastHeadersProcessor()
        // On the source's own queue, the one `AudioPlayer` calls `seek` and `close` on: the retry
        // calls `seek` too. With `nil` it ran on a global queue.
        let retrierTimeout = Retrier(interval: .seconds(1), maxInterval: 5, underlyingQueue: underlyingQueue)
        self.init(networking: networking,
                  metadataStreamSource: metadataProcessor,
                  icycastHeadersProcessor: icyheaderProcessor,
                  netStatusProvider: netStatusProvider,
                  retrier: retrierTimeout,
                  url: url,
                  httpMethod: httpMethod,
                  httpBody: httpBody,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue,
                     httpHeaders: [String: String])
    {
        self.init(networking: networking,
                  url: url,
                  httpMethod: nil,
                  httpBody: nil,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: httpHeaders)
    }

    convenience init(networking: NetworkingClient,
                     url: URL,
                     underlyingQueue: DispatchQueue)
    {
        self.init(networking: networking,
                  url: url,
                  underlyingQueue: underlyingQueue,
                  httpHeaders: [:])
    }

    public func close() {
        openGeneration &+= 1
        retrierTimeout.cancel()
        streamOperationQueue.isSuspended = false
        streamOperationQueue.cancelAllOperations()
        if let streamTask = streamRequest {
            streamTask.cancel()
            networkingClient.remove(task: streamTask)
        }
        streamRequest = nil
        if let initialTask = initialStreamRequest {
            initialTask.cancel()
            networkingClient.remove(task: initialTask)
        }
        initialStreamRequest = nil
    }

    public func seek(at offset: Int) {
        close()

        relativePosition = 0
        seekOffset = offset

        if !supportsSeek, offset != relativePosition {
            return
        }

        mp4Restructure.clear()
        retrierTimeout.cancel()
        metadataStreamProcessor.reset()
        icycastHeadersProcessor.reset()
        shouldTryParsingIcycastHeaders = false

        performOpen(seek: offset)
    }

    public func suspend() {
        streamOperationQueue.isSuspended = true
    }

    public func resume() {
        streamOperationQueue.isSuspended = false
    }

    // MARK: Private

    private func startNetworkService() {
        netStatusService.start { [weak self] connection in
            // `NWPathMonitor` answers on its own queue (`net.path.queue`), and `seek` → `close`
            // touch `streamRequest` and the task map that the source's queue owns. Hop onto it, as
            // the `Retrier` does since 7a42d1a (radio-tech-docs#2432).
            self?.underlyingQueue.async { [weak self] in
                self?.networkStatusChanged(isConnected: connection.isConnected)
            }
        }
    }

    private func networkStatusChanged(isConnected: Bool) {
        guard isConnected, waitingForNetwork else { return }
        // A network that has just come back is a fresh start, not one more failed attempt.
        retrierTimeout.reset()
        seek(at: supportsSeek ? position : 0)
        waitingForNetwork = false
    }

    private func performOpen(seek seekOffset: Int) {
        if seekOffset == 0 {
            initialRequest { [weak self] in
                guard let self else { return }
                if self.parsedHeaderOutput?.isMp4 == true {
                    self.handleMp4Files()
                } else {
                    self.doPerfomOpen(seek: 0)
                }
            }
        } else {
            if mp4Restructure.dataOptimized {
                let adjustedOffset = mp4Restructure.seekAdjusted(offset: seekOffset)
                doPerfomOpen(seek: adjustedOffset)
            } else {
                doPerfomOpen(seek: seekOffset)
            }
        }
    }

    /// Opens the audio stream. Internal, not private, for the reopen test.
    func doPerfomOpen(seek seekOffset: Int) {
        // The stream this replaces has to leave the networking client's task map: no later `close`
        // reaches it once `streamRequest` points elsewhere, so it stayed there, streaming, for ever
        // (radio-tech-docs#3278).
        if let previous = streamRequest {
            previous.cancel()
            networkingClient.remove(task: previous)
            streamRequest = nil
        }
        let urlRequest = buildUrlRequest(with: url, seekIfNeeded: seekOffset)
        let stream = networkingClient.stream(request: urlRequest)
        streamRequest = stream
        stream.responseStream { [weak self] event in
            // As the header request's answer: on the source's queue, the one `seek` and `close`
            // run on (they reset the state `handleResponse` writes), and only while this stream is
            // still the source's current one (radio-tech-docs#3278).
            self?.underlyingQueue.async { [weak self] in
                guard let self, self.streamRequest == stream else { return }
                self.handleResponse(event: event)
            }
        }
        .resume()

        metadataStreamProcessor.delegate = self
    }

    private func initialRequest(completion: @escaping () -> Void) {
        let urlRequest = fetchUrlForPartialContent(with: url)
        let task: NetworkDataStream = networkingClient.stream(request: urlRequest)
        initialStreamRequest = task
        task.responseStream { [weak self] event in
            // The stream answers on the networking client's queue, while `close` and `seek` write
            // `initialStreamRequest` and `streamRequest` on the source's queue: handle the answer on
            // the source's queue too. And only while this request is still the source's current one:
            // a `close` or `seek` that came first has cancelled it, and opening a stream for it now
            // would leave that stream in the task map for ever (radio-tech-docs#3278).
            self?.underlyingQueue.async { [weak self] in
                guard let self, self.initialStreamRequest == task else { return }
                self.handleInitialResponse(event: event, task: task, completion: completion)
            }
        }.resume()
    }

    /// The header request's answer, on the source's queue, for the source's current header request.
    private func handleInitialResponse(event: NetworkDataStream.ResponseEvent,
                                       task: NetworkDataStream,
                                       completion: () -> Void)
    {
        switch event {
        case let .response(urlResponse):
            parseResponseHeader(response: urlResponse)
            task.cancel()
            networkingClient.remove(task: task)
            initialStreamRequest = nil
            completion()
        case let .stream(.failure(error)):
            // This request is also the first step of every reconnect (`retryOnError` → `seek`),
            // so its failure has to go through the retry path like the stream's own failure;
            // dropping it leaves the source with no request and no pending retry.
            handleFailedStreamEvent(error: error)
        default:
            break
        }
    }

    private func handleMp4Files() {
        let generation = openGeneration
        mp4Restructure.optimizeIfNeeded { [weak self] result in
            // The restructure answers on the networking client's queue; `doPerfomOpen` writes
            // `streamRequest`, which the source's queue owns (radio-tech-docs#3278). And only while
            // no `close` has come since the check started: an answer after `close` used to open a
            // stream on a closed source, which no later `close` took out of the task map
            // (radio-tech-docs#3413).
            self?.underlyingQueue.async { [weak self] in
                guard let self, self.openGeneration == generation else { return }
                self.handleMp4Restructure(result: result)
            }
        }
    }

    private func handleMp4Restructure(result: Result<RemoteMp4Restructure.RestructuredData?, Error>) {
        switch result {
        case let .success(value):
            if let value {
                addStreamOperation {
                    let audioCount = self.processAudio(data: value.initialData)
                    self.relativePosition += audioCount
                }
                doPerfomOpen(seek: value.mdatOffset)
            } else {
                doPerfomOpen(seek: 0)
            }
        case let .failure(failure):
            delegate?.errorOccurred(source: self, error: failure)
        }
    }

    // MARK: - Network Handle Methods

    private func handleResponse(event: NetworkDataStream.ResponseEvent) {
        switch event {
        case let .response(urlResponse):
            parseResponseHeader(response: urlResponse)
            streamOperationQueue.isSuspended = false
        case let .stream(.success(response)):
            handleSuccessfulStreamEvent(response: response)
        case let .stream(.failure(error)):
            handleFailedStreamEvent(error: error)
        case let .complete(event):
            if let error = event.error {
                delegate?.errorOccurred(source: self, error: error)
            } else if hasKnownLength {
                addCompletionOperation { [weak self] in
                    guard let self = self else { return }
                    self.delegate?.endOfFileOccurred(source: self)
                }
            } else {
                // A response with no known length has no end of file: a live stream's server closed
                // the connection (a restart, a mount switch). Reconnect, through the same backoff as
                // a dropped connection, rather than report the end of the file.
                Logger.debug("stream with no known length closed cleanly; reconnecting", category: .networking)
                handleDroppedConnection()
            }
        }
    }

    /// Whether the response gave the resource's full length: a `Content-Length` on a 200, or the
    /// total of a 206's `Content-Range`. Only then is a clean close the end of the file.
    ///
    /// A live stream gives none: no `Content-Length` (a close-delimited or chunked body), a
    /// `Content-Range` total of `*`, or an ICY response. A clean close of such a response is a
    /// dropped connection — the body has no end to reach.
    private var hasKnownLength: Bool {
        length > 0
    }

    private func handleSuccessfulStreamEvent(response: NetworkDataStream.Response) {
        guard let audioData = response.data else {
            delegate?.errorOccurred(source: self, error: NetworkError.missingData)
            return
        }
        // Audio is arriving: the connection works, so the next failure backs off from the start.
        retrierTimeout.reset()
        addStreamOperation { [weak self] in
            guard let self = self else { return }
            if self.shouldTryParsingIcycastHeaders {
                let (header, extractedAudio) = self.icycastHeadersProcessor.process(data: audioData)
                if let header = header {
                    self.shouldTryParsingIcycastHeaders = false
                    let parser = IcycastHeaderParser()
                    self.parsedHeaderOutput = parser.parse(input: header)
                    if let metadataStep = self.parsedHeaderOutput?.metadataStep {
                        self.metadataStreamProcessor.metadataAvailable(step: metadataStep)
                    }
                }
                let audioCount = self.processAudio(data: extractedAudio)
                self.relativePosition += audioCount
                return
            }
            let audioCount = self.processAudio(data: audioData)
            self.relativePosition += audioCount
        }
    }

    private func handleFailedStreamEvent(error _: Error) {
        handleDroppedConnection()
    }

    /// The connection ended before the stream did: wait for the network, or retry with backoff.
    private func handleDroppedConnection() {
        if !netStatusService.isConnected {
            waitingForNetwork = true
            return
        }
        waitingForNetwork = false
        retryOnError()
    }

    /// Processing audio data, extracting metadata if needed.
    /// - Parameter data: The audio to be processed
    /// - Returns: An `Int` value representing the amount of audio data bytes.
    private func processAudio(data: Data) -> Int {
        if metadataStreamProcessor.canProcessMetadata {
            let extractedAudioData = metadataStreamProcessor.processMetadata(data: data)
            delegate?.dataAvailable(source: self, data: extractedAudioData)
            return extractedAudioData.count
        } else {
            delegate?.dataAvailable(source: self, data: data)
            return data.count
        }
    }

    private func parseResponseHeader(response: HTTPURLResponse?) {
        guard let response = response else { return }
        let httpStatusCode = response.statusCode
        let parser = HTTPHeaderParser()
        parsedHeaderOutput = parser.parse(input: response)

        if parsedHeaderOutput == nil {
            shouldTryParsingIcycastHeaders = true
            checkHTTP(statusCode: httpStatusCode)
            return
        }

        if httpStatusCode == 206 {
            supportsSeek = true
        } else if let acceptRanges = parser.value(forHTTPHeaderField: HeaderField.acceptRanges, in: response) {
            supportsSeek = acceptRanges != "none"
        }

        // check to see if we have metadata to process
        if let metadataStep = parsedHeaderOutput?.metadataStep {
            metadataStreamProcessor.metadataAvailable(step: metadataStep)
        }
        checkHTTP(statusCode: httpStatusCode)
    }

    private func checkHTTP(statusCode: Int) {
        // check for error
        if statusCode == 416 { // range not satisfied error
            if length >= 0 { seekOffset = length }
            delegate?.endOfFileOccurred(source: self)
        } else if statusCode >= 300 {
            delegate?.errorOccurred(
                source: self,
                error: NetworkError.serverError
            )
        }
    }

    private func buildUrlRequest(with url: URL, seekIfNeeded seekOffset: Int) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = 60
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")

        if supportsSeek, seekOffset > 0 {
            urlRequest.addValue("bytes=\(seekOffset)-", forHTTPHeaderField: "Range")
        }
        return urlRequest
    }

    private func fetchUrlForPartialContent(with url: URL) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = 60
        urlRequest.httpMethod = httpMethod
        urlRequest.httpBody = httpBody

        for header in additionalRequestHeaders {
            urlRequest.addValue(header.value, forHTTPHeaderField: header.key)
        }
        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("1", forHTTPHeaderField: "Icy-MetaData")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")
        urlRequest.addValue("bytes=0-1", forHTTPHeaderField: "Range")
        return urlRequest
    }

    private func retryOnError() {
        retrierTimeout.retry { [weak self] in
            guard let self = self else { return }
            self.seek(at: self.supportsSeek ? self.position : 0)
        }
    }

    // MARK: - Network Stream Operation Queue

    /// Schedules the given block on the stream operation queue
    ///
    /// - Parameter block: A closure to be executed
    private func addStreamOperation(_ block: @escaping () -> Void) {
        let operation = BlockOperation(block: block)
        operation.qualityOfService = .userInitiated
        streamOperationQueue.addOperation(operation)
    }

    /// Schedules the given block on the stream operation queue as a completion
    ///
    /// - Parameter block: A closure to be executed
    private func addCompletionOperation(_ block: @escaping () -> Void) {
        let operation = BlockOperation(block: block)
        operation.queuePriority = .veryLow
        streamOperationQueue.addOperation(operation)
    }
}

extension RemoteAudioSource: MetadataStreamSourceDelegate {
    func didReceiveMetadata(metadata: Result<[String: String], MetadataParsingError>) {
        guard case let .success(data) = metadata else { return }
        delegate?.metadataReceived(data: data)
    }
}
