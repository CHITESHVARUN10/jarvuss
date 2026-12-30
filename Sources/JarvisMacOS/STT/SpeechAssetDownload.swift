import Darwin
import Foundation

/// A single file in the model's private staging directory. URLSession serializes
/// the delegate callbacks. A pause finishes closing the file before a retry.
final class SpeechAssetDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let file: SpeechModels.Asset
    private let handle: FileHandle
    private let report: @Sendable (Int) -> Void
    private var written: Int
    private var failure: Error?
    private var completion: CheckedContinuation<Void, Error>?

    init(_ file: SpeechModels.Asset, to target: URL, progress: @escaping @Sendable (Int) -> Void) throws {
        self.file = file
        report = progress
        // A resumed transfer can truncate the file if the server ignores Range.
        let fd = open(target.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw SpeechModelError(message: "The speech download needs a private, regular file.")
        }
        written = Int(try handle.seekToEnd())
        super.init()
    }

    func run(configuration: URLSessionConfiguration = .ephemeral) async throws {
        configuration.timeoutIntervalForResource = 1800
        // Even an already-cancelled task must install its continuation first.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.isSuspended = true
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: file.url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if written > 0 { request.setValue("bytes=\(written)-", forHTTPHeaderField: "Range") }
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                task.resume()
                queue.isSuspended = false
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            let http = response as? HTTPURLResponse
            if http?.statusCode == 200 {
                // The server ignored Range. Start this file over instead of appending twice.
                try handle.truncate(atOffset: 0)
                written = 0
            } else if http?.statusCode != 206 ||
                        http?.value(forHTTPHeaderField: "Content-Range") != "bytes \(written)-\(file.bytes - 1)/\(file.bytes)" {
                if http?.statusCode == 416 { try handle.truncate(atOffset: 0) }
                throw SpeechModelError(message: "Couldn’t download \(file.name). Check your connection and try again.")
            }
            completionHandler(.allow)
        } catch {
            failure = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard written + data.count <= file.bytes else {
                throw SpeechModelError(message: "Unexpected file size. Check your connection and try again.")
            }
            try handle.write(contentsOf: data)
            let before = written
            written += data.count
            if written / 1_000_000 != before / 1_000_000 || written == file.bytes { report(written) }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do { try handle.close() } catch { failure = failure ?? error }
        if let error = failure ?? error { completion?.resume(throwing: error) }
        else { completion?.resume() }
        completion = nil
    }
}
