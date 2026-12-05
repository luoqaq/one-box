import Foundation
import Testing
@testable import DiskCleanup
import Darwin

struct DiskScannerTests {
    @Test func testHardLinksAreCountedOnceAndLinksAreNotFollowed() throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file")
        try Data(repeating: 1, count: 1000).write(to: file)
        try FileManager.default.linkItem(at: file, to: root.appendingPathComponent("hard"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "/")
        let result = DiskScanner().scan(root: root)
        let files = result.entries.filter { !$0.isDirectory }
        #expect(files.count == 1)
        #expect(files.first?.logicalBytes == 1000)
        #expect(files.first?.shared == true)
        #expect(files.first?.privateBytes == nil)
        #expect(result.complete)
    }

    @Test func testCancellationAndUnreadableRootAreNotComplete() {
        let cancelled = DiskScanner().scan(root: URL(fileURLWithPath: "/"), isCancelled: { true })
        #expect(cancelled.cancelled)
        #expect(!cancelled.complete)
        let missing = DiskScanner().scan(root: URL(fileURLWithPath: "/nonexistent-onebox-test-\(UUID())"))
        #expect(!missing.complete)
        #expect(missing.entries.isEmpty)
    }
    @Test func clonePrivateSizeIsNotAllocatedSize() throws {
        let root = URL(fileURLWithPath: "/private/tmp/onebox-apfs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let clone = root.appendingPathComponent("clone")
        try Data(repeating: 42, count: 131072).write(to: source)
        guard clonefile(source.path, clone.path, 0) == 0 else { return }
        let result = DiskScanner().scan(root: root)
        let cloneEntry = try #require(result.entries.first { $0.url.lastPathComponent == "clone" })
        #expect(cloneEntry.privateBytes == 0)
        #expect(cloneEntry.allocatedBytes > 0)
    }
}
