/// SkyLight consumes a native event record synchronously. Keep the trailing
/// padding accessible even though the record itself declares 248 bytes.
public enum FocusEventRecord {
    public static func sendPair(windowID: UInt32, leftButtonHeld: Bool,
                                post: (UnsafeRawBufferPointer) throws -> Void) rethrows {
        precondition(windowID != 0)
        var storage = [UInt8](repeating: 0, count: 256)
        try storage.withUnsafeMutableBytes { (record: UnsafeMutableRawBufferPointer) in
            record[4] = 248
            record[0x3a] = 0x10
            record.storeBytes(of: windowID, toByteOffset: 0x3c, as: UInt32.self)
            // Keep both local and global coordinates outside interactive content,
            // including the top-left controls of a full-screen window.
            for offset in stride(from: 0x10, to: 0x30, by: 8) {
                record.storeBytes(of: -1_000_000.0, toByteOffset: offset, as: Double.self)
            }
            record[0xc4] = leftButtonHeld ? 1 : 0
            for type: UInt8 in [1, 2] {
                record[8] = type
                try post(UnsafeRawBufferPointer(record))
            }
        }
    }
}
