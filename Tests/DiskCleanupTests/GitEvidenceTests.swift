import Foundation
import Testing
@testable import DiskCleanup

struct GitEvidenceTests {
    private func git(_ root: URL, _ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = root
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test func cleanDirtyAndIgnoredEvidence() throws {
        let root = URL(fileURLWithPath: "/private/tmp/git-evidence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try git(root, ["init", "-q"])
        try Data("node_modules/\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        try git(root, ["add", ".gitignore"])
        try git(root, ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "init"])
        let probe = GitProbe()
        let clean = try #require(probe.inspect(at: root))
        #expect(clean.clean)
        #expect(clean.worktrees.count == 1)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("node_modules"), withIntermediateDirectories: true)
        #expect(probe.isIgnored("node_modules/", at: root) == true)
        try Data("changed".utf8).write(to: root.appendingPathComponent(".gitignore"))
        #expect(probe.inspect(at: root)?.clean == false)
        #expect(probe.isIgnored("../escape", at: root) == nil)
    }
}
