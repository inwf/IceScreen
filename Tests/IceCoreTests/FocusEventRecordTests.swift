import XCTest
@testable import IceCore

final class FocusEventRecordTests: XCTestCase {
    func testFullScreenReturnAddressesTheSameNativeWindowOnBothEdges() {
        for held in [false, true] {
            var records: [[UInt8]] = []
            FocusEventRecord.sendPair(windowID: 70961, leftButtonHeld: held) { records.append(Array($0)) }
            XCTAssertEqual(records.map { $0[8] }, [1, 2])
            for bytes in records {
                XCTAssertEqual(bytes.count, 256)
                XCTAssertEqual(bytes[4], 248)
                XCTAssertEqual(bytes[0x3a], 0x10)
                XCTAssertEqual(bytes[0xc4], held ? 1 : 0)
                XCTAssertTrue(bytes.suffix(8).allSatisfy { $0 == 0 })
                bytes.withUnsafeBytes { record in
                    XCTAssertEqual(record.loadUnaligned(fromByteOffset: 0x3c, as: UInt32.self), 70961)
                    for offset in [0x10, 0x18, 0x20, 0x28] {
                        XCTAssertLessThan(record.loadUnaligned(fromByteOffset: offset, as: Double.self), -100_000)
                    }
                }
            }
        }
    }

    func testFailedPressDoesNotPostAnUnmatchedRelease() {
        struct SendFailure: Error {}
        var sends = 0
        XCTAssertThrowsError(try FocusEventRecord.sendPair(windowID: 1, leftButtonHeld: false) { _ in
            sends += 1
            throw SendFailure()
        })
        XCTAssertEqual(sends, 1)
    }
}
