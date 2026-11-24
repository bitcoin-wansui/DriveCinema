import XCTest
@testable import DriveCinemaCore

final class ArtworkDiskCacheTests: XCTestCase {
    func testReopenKeysIsolationAndClear() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = "drive:private-account:poster:version1"
        let bytes = Data([1, 2, 3])
        let cache = ArtworkDiskCache(directory: directory)
        await cache.store(bytes, for: key)
        let reopened = ArtworkDiskCache(directory: directory)
        let saved = await reopened.data(for: key)
        XCTAssertEqual(saved, bytes)
        for other in ["drive:other:poster:version1", "drive:private-account:poster:version2", "frame-v1:private-account:poster:version1"] {
            let value = await reopened.data(for: other); XCTAssertNil(value)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(names.count, 1); XCTAssertFalse(names[0].contains("private-account"))
        await reopened.clear()
        let afterClear = await cache.data(for: key); XCTAssertNil(afterClear)
    }
    func testCapacityEvictsLeastRecentlyReadAndRejectsOversizedEntry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ArtworkDiskCache(directory: directory, capacity: 6)
        await cache.store(Data([1, 1, 1]), for: "first")
        await cache.store(Data([2, 2, 2]), for: "second")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for url in files { try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: url.path) }
        _ = await cache.data(for: "first")
        await cache.store(Data([3, 3, 3]), for: "third")
        let first = await cache.data(for: "first"), second = await cache.data(for: "second"), third = await cache.data(for: "third")
        XCTAssertNotNil(first); XCTAssertNil(second); XCTAssertNotNil(third)
        await cache.store(Data(repeating: 4, count: 7), for: "oversized")
        let oversized = await cache.data(for: "oversized"), usage = await cache.usage()
        XCTAssertNil(oversized); XCTAssertLessThanOrEqual(usage, 6)
    }
}
