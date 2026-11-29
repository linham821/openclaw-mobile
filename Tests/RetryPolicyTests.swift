import XCTest
@testable import OpenClawMobile

final class RetryPolicyTests: XCTestCase {
    func testDelayGrowsExponentiallyAndIsCapped() {
        let policy = RetryPolicy(maxAttempts: 6, baseDelay: 1, maxDelay: 4, jitterRatio: 0)
        XCTAssertEqual(policy.delay(forAttempt: 1), 1, accuracy: 0.001)
        XCTAssertEqual(policy.delay(forAttempt: 2), 2, accuracy: 0.001)
        XCTAssertEqual(policy.delay(forAttempt: 3), 4, accuracy: 0.001)
        XCTAssertEqual(policy.delay(forAttempt: 9), 4, accuracy: 0.001)
    }

    func testRetryableErrorClassification() {
        let policy = RetryPolicy.default
        XCTAssertTrue(policy.shouldRetry(attempt: 1, error: AppError.transport("timeout")))
        XCTAssertFalse(policy.shouldRetry(attempt: 1, error: AppError.unauthorized("bad token")))
        XCTAssertFalse(policy.shouldRetry(attempt: 1, error: AppError.server(code: 400, message: "bad request")))
        XCTAssertTrue(policy.shouldRetry(attempt: 1, error: AppError.server(code: 503, message: "overloaded")))
        XCTAssertFalse(policy.shouldRetry(attempt: 3, error: AppError.transport("timeout")))
        XCTAssertFalse(policy.shouldRetry(attempt: 1, error: CancellationError()))
    }

    func testURLErrorMapping() {
        let policy = RetryPolicy.default
        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        XCTAssertTrue(policy.shouldRetry(attempt: 1, error: timeout))
        let badURL = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL)
        XCTAssertFalse(policy.shouldRetry(attempt: 1, error: badURL))
    }

    func testRateLimitedRetryAfter() {
        let error = AppError.rateLimited(retryAfter: 12)
        XCTAssertTrue(error.isRetryable)
        XCTAssertTrue(error.errorDescription?.contains("12") == true)
    }
}