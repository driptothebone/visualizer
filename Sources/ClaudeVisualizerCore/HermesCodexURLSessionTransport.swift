import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Fixed-origin, ephemeral, bounded bearer transport. One downloader per request.
public struct HermesCodexURLSessionTransport: HermesCodexQuotaTransport {
    private let protocolClasses: [AnyClass]?
    /// Protocol classes are an explicitly injected synthetic test transport only.
    /// Production never accepts a URL, proxy or inherited environment override.
    public init(protocolClasses: [AnyClass]? = nil) { self.protocolClasses = protocolClasses }

    public static func configuration(timeout: TimeInterval) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.connectionProxyDictionary = [:]
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    public func fetch(_ request: URLRequest, timeout: TimeInterval) async throws -> Data {
        guard request.url == HermesCodexQuotaReader.usageURL, request.httpMethod == "GET" else {
            throw HermesCodexQuotaFailure.providerUnavailable
        }
        let configuration = Self.configuration(timeout: timeout)
        configuration.protocolClasses = protocolClasses
        let download = Download()
        return try await download.fetch(request, configuration: configuration, timeout: timeout)
    }

    private final class Download: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Data, Error>?
        private var terminal: HermesCodexQuotaFailure?
        private var data = Data()
        private var session: URLSession?
        private var task: URLSessionDataTask?

        func fetch(_ request: URLRequest, configuration: URLSessionConfiguration, timeout: TimeInterval) async throws -> Data {
            try await withTaskCancellationHandler(operation: {
                try await withCheckedThrowingContinuation { continuation in
                    lock.lock()
                    if let terminal {
                        lock.unlock()
                        continuation.resume(throwing: terminal)
                        return
                    }
                    self.continuation = continuation
                    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                    self.session = session
                    let task = session.dataTask(with: request)
                    self.task = task
                    lock.unlock()
                    // Resource timeout plus an independent wall-clock deadline,
                    // including test protocol stalls and hosts that never respond.
                    DispatchQueue.global().asyncAfter(deadline: .now() + max(0.01, timeout)) { [weak self] in
                        self?.finish(.failure(.timeout))
                    }
                    task.resume()
                }
            }, onCancel: { self.finish(.failure(.cancelled)) })
        }

        private func finish(_ result: Swift.Result<Data, HermesCodexQuotaFailure>) {
            lock.lock()
            guard terminal == nil else { lock.unlock(); return }
            // terminal is also the completion latch; no callbacks can resume twice.
            terminal = result.failure ?? .cancelled
            let continuation = self.continuation
            self.continuation = nil
            let session = self.session
            self.session = nil
            task = nil
            lock.unlock()
            session?.invalidateAndCancel()
            switch result {
            case .success(let value): continuation?.resume(returning: value)
            case .failure(let error): continuation?.resume(throwing: error)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
            finish(.failure(.providerUnavailable))
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let response = response as? HTTPURLResponse,
                  response.url == HermesCodexQuotaReader.usageURL else {
                completionHandler(.cancel); finish(.failure(.providerUnavailable)); return
            }
            guard response.statusCode == 200 else {
                completionHandler(.cancel)
                finish(.failure(response.statusCode == 401 || response.statusCode == 403 ? .signInRequired : .providerUnavailable))
                return
            }
            guard response.expectedContentLength <= HermesCodexQuotaReader.maximumBytes else {
                completionHandler(.cancel); finish(.failure(.incompatiblePayload)); return
            }
            completionHandler(.allow)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            lock.lock()
            guard terminal == nil else { lock.unlock(); return }
            guard chunk.count <= HermesCodexQuotaReader.maximumBytes - data.count else {
                lock.unlock(); finish(.failure(.incompatiblePayload)); return
            }
            data.append(chunk)
            lock.unlock()
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error = error as? URLError {
                finish(.failure(error.code == .timedOut ? .timeout : error.code == .cancelled ? .cancelled : .providerUnavailable))
            } else if error != nil {
                finish(.failure(.providerUnavailable))
            } else {
                lock.lock(); let value = data; lock.unlock()
                finish(.success(value))
            }
        }
    }
}

private extension Swift.Result where Failure == HermesCodexQuotaFailure {
    var failure: HermesCodexQuotaFailure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
