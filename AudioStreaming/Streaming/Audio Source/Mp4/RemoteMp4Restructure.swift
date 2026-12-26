//
//  Created by Dimitrios Chatzieleftheriou on 10/03/2024.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation
import OSLog

/// Confined to the source's queue: `RemoteAudioSource` calls it there, and the answers of its own
/// requests, which arrive on the networking client's queue, hop onto it before they touch any state
/// or call a completion (radio-tech-docs#3822). One exception, as for the source itself:
/// `AudioPlayer.deinit` closes its entry off that queue, which reaches `cancel`.
final class RemoteMp4Restructure {
    struct RestructuredData {
        var initialData: Data
        var mdatOffset: Int
    }

    private var audioData: Data

    private var atomOffset: Int = 0
    private var atoms: [MP4Atom] = []
    private var ftyp: MP4Atom?
    private var foundMoov = false
    private var foundMdat = false

    private var task: NetworkDataStream?
    private var moovTask: URLSessionDataTask?
    /// Bumped by every `cancel`. An answer remembers the generation its request was made in, and one
    /// that was already waiting on the queue when `cancel` ran is dropped (radio-tech-docs#3413).
    private var generation = 0

    private(set) var dataOptimized: Bool = false

    private var moovAtomSize: Int = 0

    private let url: URL
    private let networking: NetworkingClient
    private let underlyingQueue: DispatchQueue

    private let mp4Restructure: Mp4Restructure

    private var ignoreFailureDueToCancel: Bool = false

    init(url: URL,
         networking: NetworkingClient,
         underlyingQueue: DispatchQueue,
         restructure: Mp4Restructure = Mp4Restructure())
    {
        self.url = url
        self.networking = networking
        self.underlyingQueue = underlyingQueue
        self.audioData = Data()
        self.mp4Restructure = restructure
    }

    func clear() {
        cancel()
        mp4Restructure.clear()
        audioData = Data()
    }

    /// Ends the check: its request, or the `moov` fetch that follows it, stops downloading, leaves
    /// the networking client's task map and answers nothing more.
    func cancel() {
        generation &+= 1
        if let task {
            task.cancel()
            networking.remove(task: task)
        }
        task = nil
        moovTask?.cancel()
        moovTask = nil
    }

    /// Adjust the seekOffset of subtracting the moovAtomSize
    /// - Parameter offset: A byte offset
    /// - Returns: An adjusted byte offset
    func seekAdjusted(offset: Int) -> Int {
        mp4Restructure.seekAdjusted(offset: offset)
    }

    ///
    /// Gather audio and parse along the way, if moov atom is found, continue as usual
    /// if mdat is found before moov:
    ///  - Get mdat size and make a byte request Range: bytes=mdatAtomSize- for possible moov atom
    ///  - once the request is complete search for an moov atom and restructure it
    ///  - finally, make a byte request Range: bytes=mdatOffset- to get the mdat
    /// Atoms needs to be as following for the AudioFileStreamParse to work
    /// [ftyp][moov][mdat]
    ///
    /// `completion` is called on the source's queue, at most once, and never after `cancel`.
    func optimizeIfNeeded(completion: @escaping (Result<RestructuredData?, Error>) -> Void) {
        let generation = self.generation
        task = networking.stream(request: urlForPartialContent(with: url, offset: 0))
            .responseStream { [weak self] event in
                self?.underlyingQueue.async { [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.handleCheck(event: event, completion: completion)
                }
            }
        task?.resume()
    }

    private func handleCheck(event: NetworkDataStream.ResponseEvent,
                             completion: @escaping (Result<RestructuredData?, Error>) -> Void)
    {
        switch event {
        case .response:
            break
        case let .stream(.success(response)):
            guard let data = response.data else {
                audioData = Data()
                cancel()
                completion(.failure(Mp4RestructureError.unableToRestructureData))
                return
            }
            audioData.append(data)
            do {
                switch try mp4Restructure.checkIsOptimized(data: audioData) {
                case .undetermined:
                    break // keep streaming until decision can be made
                case .optimized:
                    audioData = Data()
                    ignoreFailureDueToCancel = true
                    cancel()
                    completion(.success(nil))
                case let .needsRestructure(moovOffset):
                    // stop request, fetch moov and restructure
                    audioData = Data()
                    cancel()
                    guard response.response?.statusCode == 206 else {
                        Logger.error("⛔️ mp4 error: no moov before mdat and the stream is not seekable", category: .networking)
                        completion(.failure(Mp4RestructureError.nonOptimizedMp4AndServerCannotSeek))
                        return
                    }
                    ignoreFailureDueToCancel = true
                    fetchAndRestructureMoovAtom(offset: moovOffset) { [weak self] result in
                        switch result {
                        case let .success(value):
                            self?.dataOptimized = true
                            completion(.success(RestructuredData(initialData: value.data, mdatOffset: value.offset)))
                        case let .failure(error):
                            completion(.failure(Mp4RestructureError.networkError(error)))
                        }
                    }
                }
            } catch {
                cancel()
                completion(.failure(Mp4RestructureError.invalidAtomSize))
            }
        case let .stream(.failure(error)):
            // Ignore the error if it was caused by our intentional cancel
            if ignoreFailureDueToCancel {
                ignoreFailureDueToCancel = false
                break
            }
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                break
            }
            cancel()
            completion(.failure(Mp4RestructureError.networkError(error)))
        case .complete:
            break
        }
    }

    func fetchAndRestructureMoovAtom(offset: Int, completion: @escaping (Result<(data: Data, offset: Int), Error>) -> Void) {
        let generation = self.generation
        moovTask = networking.task(request: urlForPartialContent(with: url, offset: offset)) { [weak self] result in
            self?.underlyingQueue.async { [weak self] in
                guard let self, self.generation == generation else { return }
                self.moovTask = nil
                switch result {
                case let .success(data):
                    do {
                        let (initialData, mdatOffset) = try self.mp4Restructure.restructureMoov(data: data)
                        completion(.success((initialData, mdatOffset)))
                    } catch {
                        completion(.failure(error))
                    }
                case let .failure(failure):
                    completion(.failure(Mp4RestructureError.networkError(failure)))
                }
            }
        }
    }

    // removed warmup range helper

    private func urlForPartialContent(with url: URL, offset: Int) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.networkServiceType = .avStreaming
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.timeoutInterval = 60

        urlRequest.addValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.addValue("identity", forHTTPHeaderField: "Accept-Encoding")
        urlRequest.addValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        return urlRequest
    }
}
