import XCTest
@testable import OpenClawMobile

final class AppSettingsTests: XCTestCase {
    func testDefaultTargetsMosMacOnTailnet() {
        let settings = AppSettings()
        XCTAssertEqual(settings.host, "100.69.121.57")
        XCTAssertEqual(settings.port, 18789)
        XCTAssertEqual(settings.modelTarget, "openclaw/coordinator")
        XCTAssertEqual(settings.chatCompletionsURL?.absoluteString, "http://100.69.121.57:18789/v1/chat/completions")
        XCTAssertEqual(settings.healthURL?.absoluteString, "http://100.69.121.57:18789/health")
    }

    func testTLSSwitchesScheme() {
        var settings = AppSettings()
        settings.useTLS = true
        XCTAssertEqual(settings.gatewayBaseURL?.scheme, "https")
    }

    func testDefaultAgentAlias() {
        var settings = AppSettings()
        settings.agentID = "default"
        XCTAssertEqual(settings.modelTarget, "openclaw/default")
        settings.agentID = ""
        XCTAssertEqual(settings.modelTarget, "openclaw/default")
    }

    func testValidationCatchesBadPortAndTemperature() {
        var settings = AppSettings()
        settings.port = 0
        settings.temperature = 3
        let issues = settings.validate()
        XCTAssertTrue(issues.contains { $0.contains("端口") })
        XCTAssertTrue(issues.contains { $0.contains("温度") })
    }

    func testSettingsRoundTripThroughStore() {
        var settings = AppSettings()
        settings.agentID = "reviewer"
        settings.host = "100.64.0.9"
        let data = try! JSONEncoder().encode(settings)
        let decoded = try! JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(decoded, settings)
    }

    func testSessionExpiryWindow() {
        let expiring = AuthSession(
            method: .passkey,
            deviceID: "d1",
            sessionToken: "s",
            refreshToken: "r",
            gatewayToken: "t",
            expiresAt: Date().addingTimeInterval(60),
            updatedAt: Date()
        )
        XCTAssertTrue(expiring.needsRefresh)
        XCTAssertFalse(expiring.isExpired)

        let expired = AuthSession(
            method: .passkey,
            deviceID: "d1",
            sessionToken: nil,
            refreshToken: nil,
            gatewayToken: "t",
            expiresAt: Date().addingTimeInterval(-10),
            updatedAt: Date()
        )
        XCTAssertTrue(expired.isExpired)
    }

    func testBase64URLRoundTrip() {
        let data = Data([0xFB, 0xFF, 0x00, 0x3D, 0x7E])
        let encoded = Base64URL.encode(data)
        XCTAssertFalse(encoded.contains("+"))
        XCTAssertFalse(encoded.contains("/"))
        XCTAssertFalse(encoded.contains("="))
        XCTAssertEqual(Base64URL.decode(encoded), data)
    }
}