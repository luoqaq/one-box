import Foundation
import Testing
@testable import DiskCleanup

struct DiagnosticsTests {
    @Test func ollamaParserAndProcesses() throws {
        let models = try OllamaClient.parse(Data(#"{"models":[{"name":"demo:latest","digest":"abc","size":42,"details":{"quantization_level":"Q4_K_M"}}]}"#.utf8))
        #expect(models.first?.details?.quantization_level == "Q4_K_M")
        #expect(models.first?.size == 42)
        let processes = MemorySampler.parseProcesses(" 12  20 /bin/example\n invalid\n")
        #expect(processes.first?.residentBytes == 20480)
    }

    @Test func hfLinksAndIncomplete() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("models--test--model")
        let blobs = repo.appendingPathComponent("blobs")
        let version = repo.appendingPathComponent("snapshots/revision")
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: version, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 1024).write(to: blobs.appendingPathComponent("abc"))
        try Data().write(to: blobs.appendingPathComponent("abc.incomplete"))
        try FileManager.default.createSymbolicLink(atPath: version.appendingPathComponent("model.Q4_K_M.gguf").path, withDestinationPath: "../../blobs/abc")
        try FileManager.default.createSymbolicLink(atPath: version.appendingPathComponent("bad").path, withDestinationPath: "/etc/passwd")
        let result = HFCache.inspect(root: root)
        #expect(result.repositories.first?.versions.first?.blobs.count == 1)
        #expect(result.repositories.first?.versions.first?.quantizations == ["Q4_K_M"])
        #expect(result.incompleteFiles.count == 1)
        #expect(!result.issues.isEmpty)
    }

    @Test func actualMemorySampling() throws {
        let sample = try #require(MemorySampler.sample())
        #expect(sample.totalBytes > 0)
        #expect(sample.usedBytes > 0)
    }
}
