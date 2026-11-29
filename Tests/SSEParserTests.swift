import XCTest
@testable import OpenClawMobile

final class SSEParserTests: XCTestCase {
    func testParsesSingleEvent() {
        var parser = SSEParser()
        XCTAssertNil(parser.ingest(line: "data: {\"a\":1}"))
        let event = parser.ingest(line: "")
        XCTAssertEqual(event?.data, "{\"a\":1}")
        XCTAssertNil(event?.event)
    }

    func testHandlesCRLFAndCommentHeartbeat() {
        var parser = SSEParser()
        XCTAssertNil(parser.ingest(line: ": ping\r"))
        XCTAssertNil(parser.ingest(line: "data: hello\r"))
        let event = parser.ingest(line: "\r")
        XCTAssertEqual(event?.data, "hello")
    }

    func testMultiLineDataJoinsWithNewline() {
        var parser = SSEParser()
        _ = parser.ingest(line: "data: line1")
        _ = parser.ingest(line: "data: line2")
        let event = parser.ingest(line: "")
        XCTAssertEqual(event?.data, "line1\nline2")
    }

    func testFinishFlushesTrailingEventWithoutBlankLine() {
        var parser = SSEParser()
        _ = parser.ingest(line: "data: [DONE]")
        let event = parser.finish()
        XCTAssertEqual(event?.data, SSEParser.doneMarker)
    }

    func testNamedEventWithID() {
        var parser = SSEParser()
        _ = parser.ingest(line: "event: chat")
        _ = parser.ingest(line: "id: 42")
        _ = parser.ingest(line: "data: payload")
        let event = parser.ingest(line: "")
        XCTAssertEqual(event?.event, "chat")
        XCTAssertEqual(event?.id, "42")
        XCTAssertEqual(event?.data, "payload")
    }

    func testEmptyInputProducesNothing() {
        var parser = SSEParser()
        XCTAssertNil(parser.finish())
        XCTAssertNil(parser.ingest(line: ""))
    }

    /// URLSession 的行序列会吞掉空行，必须能主动取走单行事件
    func testDrainBufferedEventWithoutBlankLine() {
        var parser = SSEParser()
        XCTAssertNil(parser.ingest(line: "data: {\"choices\":[]}"))
        XCTAssertEqual(parser.drainBufferedEvent()?.data, "{\"choices\":[]}")
        XCTAssertNil(parser.drainBufferedEvent())
    }
}