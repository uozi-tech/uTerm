import XCTest
@testable import uTerm

/// 程序屏幕会话（消息 70–74）的线格式：编解码、老版本没有的字段、回复帧的长度前缀与截图字节。
final class RemoteComputerUseProtocolTests: XCTestCase {

    func test_message_kinds_and_feature_are_registered() {
        XCTAssertEqual(RemoteMessage.Kind.computerUseOpen.rawValue, 70)
        XCTAssertEqual(RemoteMessage.Kind.computerUseOpened.rawValue, 71)
        XCTAssertEqual(RemoteMessage.Kind.computerUseRequest.rawValue, 72)
        XCTAssertEqual(RemoteMessage.Kind.computerUseReply.rawValue, 73)
        XCTAssertEqual(RemoteMessage.Kind.computerUseClose.rawValue, 74)
        XCTAssertTrue(RemoteConstants.localFeatures.contains(RemoteFeature.computerUse))
        XCTAssertEqual(RemoteFeature.computerUse, "computer-use")
    }

    func test_every_action_round_trips() throws {
        let actions: [RemoteComputerUseAction] = [
            .screenshot(RemoteComputerUseShot(maxLongEdge: 1024, region: .init(x: 0.1, y: 0.2, width: 0.3, height: 0.4),
                                              format: .jpeg, includesCursor: false)),
            .move(x: 0.5, y: 0.25),
            .click(x: 0.1, y: 0.9, button: .right, count: 2, modifiers: ["cmd", "shift"]),
            .mouseDown(x: 0.2, y: 0.2, button: .left),
            .mouseUp(x: 0.3, y: 0.3, button: .middle),
            .drag(path: [.init(x: 0, y: 0), .init(x: 1, y: 1)], button: .left, modifiers: [], durationMillis: 400),
            .scroll(x: 0.5, y: 0.5, dx: 0, dy: 3, unit: .lines, modifiers: ["shift"]),
            .key(combo: "cmd+shift+t", repeatCount: 2),
            .holdKey(combo: "space", durationMillis: 500),
            .type(text: "你好\nworld"),
            .cursor, .windows, .focusWindow(id: 42), .wait(millis: 1200),
        ]
        for action in actions {
            let request = RemoteComputerUseRequest(action: action, settleMillis: 100, screenshotAfter: RemoteComputerUseShot())
            let decoded = try RemoteJSON.decode(RemoteComputerUseRequest.self, from: RemoteJSON.encode(request))
            XCTAssertEqual(decoded, request, "\(action)")
        }
    }

    func test_settle_is_defaulted_and_capped() {
        XCTAssertEqual(RemoteComputerUseRequest(action: .cursor).settle, 250)
        XCTAssertEqual(RemoteComputerUseRequest(action: .cursor, settleMillis: 99_999).settle, 3000)
        XCTAssertEqual(RemoteComputerUseRequest(action: .cursor, settleMillis: -5).settle, 0)
    }

    /// 老主控端发的请求没有 `consentConfirmed`：解成 nil（没确认）；带上的原样往返。
    func test_consent_confirmation_is_optional_and_round_trips() throws {
        var request = RemoteComputerUseRequest(action: .key(combo: "return", repeatCount: 1))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: RemoteJSON.encode(request)) as? [String: Any])
        XCTAssertNil(json["consentConfirmed"], "没确认时不写这个字段，老被控端照旧解得开")
        json.removeValue(forKey: "consentConfirmed")
        let old = try RemoteJSON.decode(RemoteComputerUseRequest.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.consentConfirmed)
        request.consentConfirmed = true
        let decoded = try RemoteJSON.decode(RemoteComputerUseRequest.self, from: RemoteJSON.encode(request))
        XCTAssertEqual(decoded.consentConfirmed, true)
        XCTAssertEqual(RemoteComputerUseError.Code.consentPrompt, "consent_prompt")
        XCTAssertEqual(ControlErrorCode.consent_denied.rawValue, "consent_denied")
    }

    func test_missing_fields_decode_with_defaults_and_unknown_enums_degrade() throws {
        let shot = try JSONDecoder().decode(RemoteComputerUseShot.self, from: Data("{}".utf8))
        XCTAssertEqual(shot, RemoteComputerUseShot())
        XCTAssertEqual(shot.maxLongEdge, 1456)
        XCTAssertEqual(shot.format, .png)
        XCTAssertTrue(shot.includesCursor)

        let target = try JSONDecoder().decode(RemoteComputerUseTarget.self, from: Data(#"{"width":10}"#.utf8))
        XCTAssertEqual(target.width, 10)
        XCTAssertNil(target.windowID)

        let info = try JSONDecoder().decode(RemoteComputerUseInfo.self, from: Data(
            #"{"requestID":"6F1D0A7E-0000-4000-8000-000000000001","failure":"newReasonFromTheFuture"}"#.utf8))
        XCTAssertEqual(info.failure, .captureFailed, "认不出的失败原因按截图失败处理，不让解码失败")
        XCTAssertFalse(info.canControl)

        let close = try JSONDecoder().decode(RemoteComputerUseClose.self, from: Data(#"{"reason":"later"}"#.utf8))
        XCTAssertEqual(close.reason, .error)
    }

    func test_reply_frame_carries_json_and_image_bytes() throws {
        var reply = RemoteComputerUseReply(requestID: UUID())
        reply.image = .init(width: 1456, height: 945, region: nil, format: .png, capturedAt: Date(timeIntervalSince1970: 1))
        reply.cursor = .init(x: 0.5, y: 0.25)
        reply.humanActive = true
        let image = Data((0..<5000).map { UInt8($0 % 251) })
        let frame = RemoteComputerUseReplyFrame.encode(reply, image: image)
        let length = frame.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        XCTAssertEqual(4 + length + image.count, frame.count, "前 4 字节是大端的 JSON 长度")
        let decoded = try RemoteComputerUseReplyFrame.decode(frame)
        XCTAssertEqual(decoded.reply, reply)
        XCTAssertEqual(decoded.image, image)

        let bare = try RemoteComputerUseReplyFrame.decode(RemoteComputerUseReplyFrame.encode(reply, image: nil))
        XCTAssertNil(bare.image)
        // 从中间切出来的帧（startIndex 不为 0）也照样解。
        let sliced = (Data([9, 9]) + frame).dropFirst(2)
        XCTAssertEqual(try RemoteComputerUseReplyFrame.decode(sliced).image, image)
    }

    func test_truncated_reply_frame_is_rejected() {
        let frame = RemoteComputerUseReplyFrame.encode(RemoteComputerUseReply(requestID: UUID()), image: nil)
        XCTAssertThrowsError(try RemoteComputerUseReplyFrame.decode(frame.prefix(3)))
        XCTAssertThrowsError(try RemoteComputerUseReplyFrame.decode(frame.prefix(frame.count - 2)))
    }

    func test_image_budget_fits_in_one_frame() {
        XCTAssertLessThan(RemoteComputerUseReplyFrame.maxBytes, RemoteConstants.maxFrameBytes)
        XCTAssertLessThan(RemoteComputerUseCapture.imageBudget, RemoteComputerUseReplyFrame.maxBytes)
    }

    func test_action_classification() {
        XCTAssertTrue(RemoteComputerUseAction.type(text: "a").typesKeys)
        XCTAssertTrue(RemoteComputerUseAction.key(combo: "a", repeatCount: 1).typesKeys)
        XCTAssertFalse(RemoteComputerUseAction.click(x: 0, y: 0, button: .left, count: 1, modifiers: []).typesKeys)
        XCTAssertTrue(RemoteComputerUseAction.move(x: 0, y: 0).injectsInput)
        XCTAssertFalse(RemoteComputerUseAction.screenshot(.init()).injectsInput)
        XCTAssertFalse(RemoteComputerUseAction.focusWindow(id: 1).injectsInput)
    }
}

/// 截图像素 ↔ 归一化坐标（两端同一份）。
final class RemoteComputerUseGeometryTests: XCTestCase {

    func test_default_shot_shrinks_retina_display_by_long_edge_and_pixel_budget() {
        // 3024×1964 → 长边 1456 → 1456×945（945×1456 = 1.37 M > 1.15 M，再按像素上限缩）。
        let size = RemoteComputerUseGeometry.imageSize(native: (3024, 1964), shot: RemoteComputerUseShot())
        XCTAssertLessThanOrEqual(size.width, 1456)
        XCTAssertLessThanOrEqual(size.width * size.height, 1_150_000)
        XCTAssertEqual(Double(size.width) / Double(size.height), 3024.0 / 1964.0, accuracy: 0.01, "等比")
    }

    func test_never_upscales_and_never_reaches_zero() {
        XCTAssertEqual(RemoteComputerUseGeometry.imageSize(native: (800, 600), shot: RemoteComputerUseShot()).width, 800)
        let tiny = RemoteComputerUseGeometry.imageSize(native: (10_000, 1), shot: RemoteComputerUseShot(maxLongEdge: 100))
        XCTAssertEqual(tiny.width, 100)
        XCTAssertEqual(tiny.height, 1)
    }

    func test_long_edge_only_when_pixel_budget_disabled() {
        let size = RemoteComputerUseGeometry.imageSize(native: (3024, 1964), shot: RemoteComputerUseShot(maxLongEdge: 2000, maxPixels: 0))
        XCTAssertEqual(size.width, 2000)
        XCTAssertEqual(size.height, 1298)
    }

    func test_region_crops_before_scaling() {
        let shot = RemoteComputerUseShot(region: .init(x: 0.5, y: 0.5, width: 0.25, height: 0.25))
        let size = RemoteComputerUseGeometry.imageSize(native: (3024, 1964), shot: shot)
        XCTAssertEqual(size.width, 756)
        XCTAssertEqual(size.height, 491)
    }

    func test_pixel_and_normalized_are_inverse() {
        let image = (width: 1456, height: 945)
        let point = RemoteComputerUseGeometry.normalized(pixel: (364, 236.25), imageSize: image)
        XCTAssertEqual(point.x, 0.25, accuracy: 1e-9)
        XCTAssertEqual(point.y, 0.25, accuracy: 1e-9)
        let back = RemoteComputerUseGeometry.pixel(normalized: point, imageSize: image)
        XCTAssertEqual(back.x, 364, accuracy: 1e-9)
        XCTAssertEqual(back.y, 236.25, accuracy: 1e-9)
    }

    func test_region_coordinates_map_into_the_crop() {
        let region = RemoteComputerUseRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
        let point = RemoteComputerUseGeometry.normalized(pixel: (50, 25), imageSize: (100, 50), region: region)
        XCTAssertEqual(point.x, 0.75, accuracy: 1e-9)
        XCTAssertEqual(point.y, 0.75, accuracy: 1e-9)
        let back = RemoteComputerUseGeometry.pixel(normalized: point, imageSize: (100, 50), region: region)
        XCTAssertEqual(back.x, 50, accuracy: 1e-9)
    }

    func test_rect_clamps_into_unit_square() {
        let rect = RemoteComputerUseRect(x: -0.5, y: 0.8, width: 1, height: 1).clamped
        XCTAssertEqual(rect, RemoteComputerUseRect(x: 0, y: 0.8, width: 0.5, height: 0.2), accuracy: 1e-9)
    }
}

private func XCTAssertEqual(_ a: RemoteComputerUseRect, _ b: RemoteComputerUseRect, accuracy: Double,
                            file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(a.x, b.x, accuracy: accuracy, file: file, line: line)
    XCTAssertEqual(a.y, b.y, accuracy: accuracy, file: file, line: line)
    XCTAssertEqual(a.width, b.width, accuracy: accuracy, file: file, line: line)
    XCTAssertEqual(a.height, b.height, accuracy: accuracy, file: file, line: line)
}
