import Foundation
import Testing
@testable import DiskCleanup
import Darwin

/// APFS 核算：clone、修改后的 clone、硬链接、稀疏文件的实占/独占/共享口径。
struct APFSAccountingTests {
    private func makeRoot() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("onebox-apfs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func fullCloneHasZeroPrivateBytes() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let clone = root.appendingPathComponent("clone")
        try Data(repeating: 42, count: 131072).write(to: source)
        try #require(clonefile(source.path, clone.path, 0) == 0)
        let entry = try #require(DiskScanner.measureFile(at: clone))
        #expect(entry.allocatedBytes > 0)
        #expect(entry.privateBytes == 0)
        #expect(!entry.shared)
    }

    @Test func modifiedCloneHasPartialPrivateBytes() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let clone = root.appendingPathComponent("clone")
        try Data(repeating: 42, count: 1_048_576).write(to: source)
        try #require(clonefile(source.path, clone.path, 0) == 0)
        // 修改 clone 的一小部分并刷盘，确保 APFS 延迟分配的 COW 块已落盘后再读独占字节。
        let handle = try FileHandle(forWritingTo: clone)
        try handle.write(contentsOf: Data(repeating: 7, count: 16_384))
        try handle.synchronize()
        try handle.close()
        let entry = try #require(DiskScanner.measureFile(at: clone))
        let privateBytes = try #require(entry.privateBytes)
        #expect(privateBytes > 0)
        #expect(privateBytes < entry.allocatedBytes)
    }

    @Test func hardLinksAreSharedAndCountedOnce() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file")
        try Data(repeating: 1, count: 4096).write(to: file)
        try FileManager.default.linkItem(at: file, to: root.appendingPathComponent("hard"))
        let result = DiskScanner().scan(root: root)
        let files = result.entries.filter { !$0.isDirectory }
        #expect(files.count == 1)
        #expect(files.first?.shared == true)
        #expect(files.first?.privateBytes == nil)

        let summary = OverviewBuilder.build(results: [result], volume: nil)
        // 硬链接不计入已核实独占，也不重复计入可释放量。
        #expect(summary.verifiedReclaimableBytes == 0)
        #expect(summary.sharedOrUnknownBytes == summary.scannedAllocatedBytes)
    }

    @Test func sparseFileLogicalExceedsAllocated() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sparse = root.appendingPathComponent("sparse.img")
        let fd = open(sparse.path, O_RDWR | O_CREAT, 0o644)
        try #require(fd >= 0)
        // 在 100 MB 偏移处写入 1 字节，中间形成空洞。
        try #require(lseek(fd, 100 * 1024 * 1024 - 1, SEEK_SET) >= 0)
        let written = write(fd, "x", 1)
        try #require(written == 1)
        close(fd)
        let entry = try #require(DiskScanner.measureFile(at: sparse))
        #expect(entry.logicalBytes == 100 * 1024 * 1024)
        #expect(entry.allocatedBytes < entry.logicalBytes / 4)
    }

    @Test func overviewAggregatesDirectoryTreeAndLargeFiles() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sub = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 8192).write(to: root.appendingPathComponent("a.bin"))
        try Data(repeating: 2, count: 4096).write(to: sub.appendingPathComponent("b.bin"))
        let result = DiskScanner().scan(root: root)
        let summary = OverviewBuilder.build(results: [result], volume: nil)
        let rootNode = try #require(summary.rootNodes.first)
        #expect(rootNode.allocatedBytes == summary.scannedAllocatedBytes)
        #expect(rootNode.children.contains { $0.name == "sub" && $0.allocatedBytes >= 4096 })
        #expect(summary.largeFiles.isEmpty)
        #expect(summary.verifiedReclaimableBytes > 0)
    }
}
