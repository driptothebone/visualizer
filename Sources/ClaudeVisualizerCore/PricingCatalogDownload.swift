import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum PricingCatalogRetry {
    public static func delay(failures: Int) -> TimeInterval {
        min(24 * 3600, 10 * 60 * pow(2, Double(min(8, max(0, failures - 1)))))
    }
    public static func due(now: Date, lastAttempt: Date?, failures: Int) -> Bool {
        guard let lastAttempt else { return true }
        return now.timeIntervalSince(lastAttempt) >= delay(failures: failures)
    }
}

/// Receives incrementally; cancels before retaining any byte over the ceiling.
/// Redirects are refused, so only the selected catalogue origin is contacted.
public final class PricingCatalogDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public static let maximumBytes = 32 * 1024 * 1024
    private let limit: Int
    private var data = Data()
    private var refused = false
    private var continuation: CheckedContinuation<Data, Error>?
    public init(limit: Int = maximumBytes) { self.limit = limit }
    public func fetch(_ url: URL, configuration: URLSessionConfiguration = .ephemeral) async throws -> Data {
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            session.dataTask(with: url).resume()
        }
    }
    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= limit else {
            refused = true
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }
    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard !refused, chunk.count <= limit - data.count else { refused = true; dataTask.cancel(); return }
        data.append(chunk)
    }
    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if refused { continuation?.resume(throwing: URLError(.dataLengthExceedsMaximum)) }
        else if let error { continuation?.resume(throwing: error) }
        else { continuation?.resume(returning: data) }
        continuation = nil
    }
}
