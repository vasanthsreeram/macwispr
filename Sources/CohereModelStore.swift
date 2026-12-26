import CryptoKit
import Foundation
import MacWisprCore

/// Downloads and verifies the Cohere Nano weights into Application Support.
/// Interrupted downloads resume; every file is hash-checked before use.
enum CohereModelStore {
    struct StoreError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static var directory: URL {
        if let override = ProcessInfo.processInfo.environment["MACWISPR_COHERE_MODEL"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("MacWispr/models", isDirectory: true)
            .appendingPathComponent(CohereNanoPack.folderName, isDirectory: true)
    }

    static var isReady: Bool { CohereNanoPack.isComplete(at: directory) }

    static func uninstall() {
        try? FileManager.default.removeItem(at: directory)
    }

    static func ensureInstalled(progress: @escaping @Sendable (Double) -> Void) async throws {
        guard !isReady else { return }
        let fm = FileManager.default
        let dir = directory
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let total = Double(CohereNanoPack.totalBytes)
        var finished: Int64 = 0
        for file in CohereNanoPack.files {
            let target = dir.appendingPathComponent(file.name)
            let have = (try? fm.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.int64Value
            if have != file.bytes {
                let base = finished
                try await fetch(file, to: target) { bytes in
                    progress(min(1, Double(base + bytes) / total))
                }
            }
            finished += file.bytes
            progress(Double(finished) / total)
        }
    }

    private static func fetch(
        _ file: CohereNanoPack.File, to target: URL, progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let partial = target.appendingPathExtension("partial")
        var lastError: Error = StoreError(message: "network: no download host answered")
        for mirror in CohereNanoPack.mirrors {
            do {
                try await download(mirror.appendingPathComponent(file.name), to: partial, expected: file.bytes, progress: progress)
                guard try sha256(of: partial) == file.sha256 else {
                    // Bad bytes must not be resumed.
                    try? FileManager.default.removeItem(at: partial)
                    throw StoreError(message: "checksum mismatch for \(file.name) from \(mirror.host ?? "mirror")")
                }
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: partial, to: target)
                return
            } catch {
                // Cancelled, or out of disk: another host will not help.
                if Task.isCancelled { throw CancellationError() }
                if (error as NSError).domain == NSCocoaErrorDomain { throw error }
                NSLog("MacWispr: Cohere download from %@ failed: %@", mirror.host ?? "?", error.localizedDescription)
                lastError = error
            }
        }
        throw lastError
    }

    /// Streams to `partial`, continuing after the bytes already there.
    private static func download(
        _ url: URL, to partial: URL, expected: Int64, progress: @escaping @Sendable (Int64) -> Void
    ) async throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: partial.path) { fm.createFile(atPath: partial.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        var have = Int64(try handle.seekToEnd())
        if have > expected {
            try handle.truncate(atOffset: 0)
            have = 0
        }
        if have == expected { return }

        var request = URLRequest(url: url, timeoutInterval: 30)
        if have > 0 { request.setValue("bytes=\(have)-", forHTTPHeaderField: "Range") }
        let receiver = ChunkReceiver(handle: handle, start: have, expected: expected, progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: receiver, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                receiver.continuation = c
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// URLSession calls these on its own serial queue.
    private final class ChunkReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        var continuation: CheckedContinuation<Void, Error>?
        private let handle: FileHandle
        private let expected: Int64
        private let progress: @Sendable (Int64) -> Void
        private var written: Int64
        private var reported: Int64 = 0
        private var failure: Error?

        init(handle: FileHandle, start: Int64, expected: Int64, progress: @escaping @Sendable (Int64) -> Void) {
            self.handle = handle
            self.written = start
            self.expected = expected
            self.progress = progress
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            do {
                switch status {
                case 206: break
                case 200: // Host ignored the range: start over.
                    try handle.truncate(atOffset: 0)
                    written = 0
                default:
                    throw StoreError(message: "network: HTTP \(status) from \(response.url?.host ?? "host")")
                }
                completionHandler(.allow)
            } catch {
                failure = error
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            do {
                try handle.write(contentsOf: data)
                written += Int64(data.count)
                if written > expected { throw StoreError(message: "checksum: file is larger than expected") }
                if written - reported > 2_000_000 {
                    reported = written
                    progress(written)
                }
            } catch {
                failure = error
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            var result = failure ?? error
            if result == nil, written != expected {
                result = StoreError(message: "connection closed early (\(written) of \(expected) bytes)")
            }
            if let result { continuation?.resume(throwing: result) } else { continuation?.resume() }
            continuation = nil
        }
    }

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
