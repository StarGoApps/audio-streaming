@testable import AudioStreaming
import XCTest

/// radio-tech-docs#3822. The bytes `Mp4Restructure` keeps between its two steps.
final class Mp4RestructureTests: XCTestCase {
    /// The check gathers everything up to the end of the `mdat`, and only the `ftyp` of it is needed
    /// later. Red before the fix: the kept `ftyp` was a slice, which held the whole buffer.
    func test_The_Kept_Ftyp_Does_Not_Hold_The_Buffer() throws {
        let ftyp = atom("ftyp", size: 24)
        let mdat = atom("mdat", size: 1 << 20)
        let moov = atom("moov", size: 32)
        let restructure = Mp4Restructure()

        var isBufferReleased = false
        try autoreleasepool {
            let file = ftyp + mdat
            let bytes = UnsafeMutableRawPointer.allocate(byteCount: file.count, alignment: 1)
            file.withUnsafeBytes { bytes.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            let buffer = Data(bytesNoCopy: bytes, count: file.count, deallocator: .custom { pointer, _ in
                pointer.deallocate()
                isBufferReleased = true
            })
            XCTAssertEqual(try restructure.checkIsOptimized(data: buffer), .needsRestructure(moovOffset: file.count))
        }
        XCTAssertTrue(isBufferReleased, "the kept ftyp holds the whole gathered buffer")

        let (initialData, mdatOffset) = try restructure.restructureMoov(data: moov)
        XCTAssertEqual(initialData, ftyp + moov, "the stream must start with the ftyp and the moov")
        XCTAssertEqual(mdatOffset, ftyp.count)
    }

    private func atom(_ type: String, size: Int) -> Data {
        var data = withUnsafeBytes(of: UInt32(size).bigEndian) { Data($0) }
        data.append(contentsOf: type.utf8)
        data.append(Data(count: size - data.count))
        return data
    }
}
