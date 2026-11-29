import Foundation

/// 指数退避 + 抖动的重试策略。只用于「建立连接/首个字节」阶段，
/// 流式传输中断后由上层决定是否重发，避免重复计费与重复提问。
struct RetryPolicy {
    var maxAttempts: Int = 3
    var baseDelay: TimeInterval = 0.6
    var maxDelay: TimeInterval = 8
    var jitterRatio: Double = 0.2

    static let `default` = RetryPolicy()
    static let aggressive = RetryPolicy(maxAttempts: 5, baseDelay: 0.4, maxDelay: 12)

    func delay(forAttempt attempt: Int) -> TimeInterval {
        // attempt 从 1 开始
        let exponential = baseDelay * pow(2, Double(max(0, attempt - 1)))
        let capped = min(exponential, maxDelay)
        let jitter = capped * jitterRatio * Double.random(in: -1...1)
        return max(0, capped + jitter)
    }

    func shouldRetry(attempt: Int, error: Error) -> Bool {
        guard attempt < maxAttempts else { return false }
        if let appError = error as? AppError { return appError.isRetryable }
        if error is CancellationError { return false }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        switch nsError.code {
        case NSURLErrorTimedOut,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorCannotFindHost,
             NSURLErrorDNSLookupFailed,
             NSURLErrorNotConnectedToInternet,
             NSURLErrorResourceUnavailable,
             NSURLErrorSecureConnectionFailed:
            return true
        default:
            return false
        }
    }
}