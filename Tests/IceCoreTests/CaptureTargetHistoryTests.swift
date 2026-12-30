import Foundation
import XCTest
import IceCore

final class CaptureTargetHistoryTests: XCTestCase {
    @MainActor
    func testPickerLaunchAndActivationKeepTheOriginalFallback() async throws {
        let targets = CaptureTargetHistory()
        let picker = ImagePickerProcess()
        defer { picker.cancel() }
        let source: Int32 = 96372
        targets.remember(source, frontmostPID: source)
        try targets.launchPicker(picker) {
            // An activation can arrive before Process.run has published the PID.
            targets.remember(96373, frontmostPID: 96373)
            try picker.start(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "read -r line"]) { _ in
                XCTFail("The cancelled helper must not deliver a result")
            }
        }
        let child = try XCTUnwrap(picker.processIdentifier)
        XCTAssertEqual(targets.pickerPID, child)
        targets.remember(child, frontmostPID: child)
        XCTAssertEqual(targets.preferredPID(externalPID: child), source)
        targets.remember(96373, frontmostPID: 96373)
        XCTAssertEqual(targets.preferredPID(externalPID: 96373), 96373)
        XCTAssertEqual(targets.preferredPID(externalPID: nil), source)
        picker.cancel()
        XCTAssertNil(targets.pickerPID)
        targets.remember(child, frontmostPID: source)
        XCTAssertEqual(targets.preferredPID(externalPID: nil), source)
        targets.remember(96373, frontmostPID: 96373)
        XCTAssertEqual(targets.preferredPID(externalPID: nil), 96373)
    }

    @MainActor
    func testFailedLaunchResumesTrackingAndRejectsLateActivations() async {
        struct LaunchError: Error {}
        let targets = CaptureTargetHistory()
        let picker = ImagePickerProcess()
        XCTAssertThrowsError(try targets.launchPicker(picker) {
            targets.remember(12, frontmostPID: 12)
            throw LaunchError()
        })
        XCTAssertNil(targets.preferredPID(externalPID: nil))
        targets.remember(13, frontmostPID: 13)
        targets.remember(14, frontmostPID: 13)
        targets.didTerminate(14)
        XCTAssertEqual(targets.preferredPID(externalPID: nil), 13)
        targets.didTerminate(13)
        XCTAssertNil(targets.preferredPID(externalPID: nil))
    }

    @MainActor
    func testSelectionClearsPickerIdentityBeforeNextCapture() async throws {
        let targets = CaptureTargetHistory()
        let picker = ImagePickerProcess()
        targets.remember(42, frontmostPID: 42)
        let done = expectation(description: "Picker selection delivered")
        try targets.launchPicker(picker) {
            try picker.start(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "printf bookmark"]) { result in
                XCTAssertEqual(result, .selected(Data("bookmark".utf8)))
                XCTAssertNil(targets.pickerPID)
                XCTAssertEqual(targets.preferredPID(externalPID: nil), 42)
                targets.remember(43, frontmostPID: 43)
                XCTAssertEqual(targets.preferredPID(externalPID: nil), 43)
                done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 3)
    }
}
