import Foundation
import XCTest
import IceCore

final class ImagePickerProcessTests: XCTestCase {
    private let shell = URL(fileURLWithPath: "/bin/sh")

    @MainActor
    func testSelectionIsDeliveredAfterExitWithoutModifyingBytes() async throws {
        let picker = ImagePickerProcess()
        let done = expectation(description: "Picker exited")
        let path = "/tmp/照片 #1\n100%.png "
        try picker.start(executable: shell, arguments: ["-c", "printf %s \"$1\"", "picker", path]) { response in
            XCTAssertNil(picker.processIdentifier)
            XCTAssertEqual(response, .selected(Data(path.utf8)))
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 3)
    }

    @MainActor
    func testBinaryResponseLargerThanPipeCapacityDoesNotBlockExit() async throws {
        let picker = ImagePickerProcess()
        let done = expectation(description: "Drain a large response before waiting for exit")
        try picker.start(executable: URL(fileURLWithPath: "/bin/dd"),
                         arguments: ["if=/dev/zero", "bs=4096", "count=256"]) { result in
            XCTAssertEqual(result, .selected(Data(count: 1_048_576)))
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
    }

    @MainActor
    func testUserCancellationAndHelperFailureAreDistinct() async throws {
        let picker = ImagePickerProcess()
        for (script, expected) in [("exit 0", ImagePickerProcess.Response.cancelled),
                                   ("exit 1", .failed), ("printf partial; exit 1", .failed)] {
            let done = expectation(description: script)
            try picker.start(executable: shell, arguments: ["-c", script]) { response in
                XCTAssertEqual(response, expected)
                done.fulfill()
            }
            await fulfillment(of: [done], timeout: 3)
        }
    }

    @MainActor
    func testCloseStopsHelperAndRejectsLateSelectionAfterReopen() async throws {
        let picker = ImagePickerProcess()
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let stale = expectation(description: "Cancelled picker must not deliver")
        stale.isInverted = true
        let script = "read -r line || :; printf /tmp/stale.png; touch \"$1\""
        try picker.start(executable: shell, arguments: ["-c", script, "picker", marker.path]) { _ in stale.fulfill() }
        let pid = try XCTUnwrap(picker.processIdentifier)
        try picker.start(executable: shell, arguments: ["-c", "exit 1"]) { _ in stale.fulfill() }
        XCTAssertEqual(picker.processIdentifier, pid)
        picker.cancel()
        XCTAssertNil(picker.processIdentifier)
        let done = expectation(description: "New picker exited")
        try picker.start(executable: shell, arguments: ["-c", "printf /tmp/new.png"]) { response in
            XCTAssertEqual(response, .selected(Data("/tmp/new.png".utf8)))
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 3)
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "The old picker must receive EOF")
        await fulfillment(of: [stale], timeout: 0.1)
    }

    @MainActor
    func testReleasingPickerClosesTheChildInput() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        var picker: ImagePickerProcess? = ImagePickerProcess()
        weak var reference = picker
        try picker?.start(executable: shell, arguments: ["-c", "read -r line || touch \"$1\"", "picker", marker.path]) { _ in
            XCTFail("A released picker must not deliver a result")
        }
        picker = nil
        XCTAssertNil(reference)
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "The helper must receive EOF after deinit")
    }

    @MainActor
    func testLaunchFailureDoesNotLeavePickerOpen() async {
        let picker = ImagePickerProcess()
        XCTAssertThrowsError(try picker.start(executable: URL(fileURLWithPath: "/nonexistent/Picker"), arguments: []) { _ in
            XCTFail("An unsuccessful launch has no selection")
        })
        XCTAssertNil(picker.processIdentifier)
    }
}
