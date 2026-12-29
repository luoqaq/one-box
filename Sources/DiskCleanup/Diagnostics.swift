import Foundation
import Darwin
import IOKit.pwr_mgt

public struct OllamaModel: Codable, Sendable {
    public let name: String
    public let digest: String?
    public let size: Int64?
    public let details: Details?
    public struct Details: Codable, Sendable { public let quantization_level: String? }
}
public struct OllamaInventory: Sendable {
    public let status: String
    public let downloaded: [OllamaModel]
    public let downloadedAvailable: Bool
    public let loadedAvailable: Bool
    public let loaded: [OllamaModel]
}
public struct HFVersion: Sendable { public let name: String; public let blobs: [URL]; public let quantizations: [String] }
public struct HFRepository: Sendable { public let name: String; public let versions: [HFVersion]; public let blobBytes: Int64; public let sharedBlobs: Int }
public struct HuggingFaceInventory: Sendable { public let repositories: [HFRepository]; public let incompleteFiles: [URL]; public let issues: [String] }
public struct ModelInventory: Sendable {
    public let ollama: OllamaInventory
    public let huggingFace: HuggingFaceInventory
    public static func load(cacheRoot: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/huggingface/hub")) async -> ModelInventory {
        async let tags = OllamaClient.fetch("tags")
        async let ps = OllamaClient.fetch("ps")
        let (a,b) = await (tags,ps)
        return ModelInventory(ollama: OllamaInventory(status: a == nil || b == nil ? "未运行或状态未知" : "已连接", downloaded: a ?? [], downloadedAvailable: a != nil, loadedAvailable: b != nil, loaded: b ?? []), huggingFace: HFCache.inspect(root: cacheRoot))
    }
}
private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
public enum OllamaClient {
    private struct Response: Decodable { let models: [OllamaModel] }
    public static func parse(_ data: Data) throws -> [OllamaModel] { try JSONDecoder().decode(Response.self, from: data).models }
    public static func fetch(_ endpoint: String) async -> [OllamaModel]? {
        guard endpoint == "tags" || endpoint == "ps", let url = URL(string: "http://127.0.0.1:11434/api/\(endpoint)") else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2; config.timeoutIntervalForResource = 3
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do { let (data, response) = try await session.data(from: url); guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 8_000_000 else { return nil }; return try parse(data) } catch { return nil }
    }
}
public enum HFCache {
    public static func inspect(root: URL) -> HuggingFaceInventory {
        let fm = FileManager.default
        var issues: [String] = []
        var repositories: [HFRepository] = []
        var incomplete: [URL] = []

        func regularStat(_ url: URL) -> stat? {
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
            return info
        }
        func isDirectory(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
        }
        func list(_ directory: URL) -> [URL]? {
            do { return try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
            catch {
                issues.append("无法读取目录 \(directory.path): \(error.localizedDescription)")
                return nil
            }
        }
        guard isDirectory(root) else {
            return HuggingFaceInventory(repositories: [], incompleteFiles: [], issues: ["缓存根不存在、不可访问或为符号链接"])
        }
        guard let entries = list(root) else {
            return HuggingFaceInventory(repositories: [], incompleteFiles: [], issues: issues)
        }
        if entries.contains(where: { $0.lastPathComponent == ".huggingface-shared-blobs" }) {
            issues.append("不支持缓存共享 blob 布局，占用未知")
        }
        for repo in entries where repo.lastPathComponent.hasPrefix("models--") {
            guard isDirectory(repo) else {
                issues.append("未核实缓存目录 \(repo.path)")
                continue
            }
            let blobRoot = repo.appendingPathComponent("blobs").standardizedFileURL
            guard isDirectory(blobRoot), let blobURLs = list(blobRoot) else {
                issues.append("blob 目录缺失或不可读取 \(blobRoot.path)")
                continue
            }
            var identities: Set<String> = []
            var bytes: Int64 = 0
            for blob in blobURLs {
                guard let info = regularStat(blob) else {
                    issues.append("未核实 blob 文件 \(blob.path)")
                    continue
                }
                if blob.lastPathComponent.hasSuffix(".incomplete") { incomplete.append(blob) }
                let identity = "\(info.st_dev):\(info.st_ino)"
                if identities.insert(identity).inserted { bytes += Int64(info.st_blocks) * 512 }
            }
            let snapshots = repo.appendingPathComponent("snapshots")
            var versions: [HFVersion] = []
            var references: [String: Set<String>] = [:]
            if !isDirectory(snapshots) {
                issues.append("版本目录缺失、不可访问或为符号链接 \(snapshots.path)")
            } else if let versionURLs = list(snapshots) {
                for version in versionURLs {
                    guard isDirectory(version) else {
                        issues.append("未核实版本目录 \(version.path)")
                        continue
                    }
                    var found: Set<URL> = []
                    var quants: Set<String> = []
                    var walkError: String?
                    guard let enumerator = fm.enumerator(at: version, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [], errorHandler: { url, error in
                        walkError = "无法读取 \(url.path): \(error.localizedDescription)"
                        return false
                    }) else {
                        issues.append("无法读取版本 \(version.path)")
                        continue
                    }
                    for case let file as URL in enumerator {
                        guard (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true else { continue }
                        guard let destination = try? fm.destinationOfSymbolicLink(atPath: file.path) else {
                            issues.append("无法读取链接 \(file.path)")
                            continue
                        }
                        let target = URL(fileURLWithPath: destination, relativeTo: file.deletingLastPathComponent()).standardizedFileURL
                        guard target.deletingLastPathComponent() == blobRoot, regularStat(target) != nil else {
                            issues.append("未核实链接 \(file.path)")
                            continue
                        }
                        found.insert(target)
                        references[target.path, default: []].insert(version.lastPathComponent)
                        let name = file.lastPathComponent.uppercased()
                        if let range = name.range(of: #"(?:^|[._-])(Q[2-8]_[A-Z0-9_]+|IQ[1-4]_[A-Z0-9_]+)(?:\.|$)"#, options: .regularExpression) {
                            quants.insert(String(name[range]).trimmingCharacters(in: CharacterSet(charactersIn: "._-")))
                        }
                    }
                    if let walkError { issues.append(walkError) }
                    versions.append(HFVersion(name: version.lastPathComponent, blobs: found.sorted { $0.path < $1.path }, quantizations: quants.sorted()))
                }
            }
            repositories.append(HFRepository(name: repo.lastPathComponent, versions: versions.sorted { $0.name < $1.name }, blobBytes: bytes, sharedBlobs: references.values.filter { $0.count > 1 }.count))
        }
        return HuggingFaceInventory(repositories: repositories.sorted { $0.name < $1.name }, incompleteFiles: incomplete.sorted { $0.path < $1.path }, issues: issues)
    }
}
public struct MemoryProcess: Sendable { public let pid: Int; public let name: String; public let residentBytes: UInt64 }
public struct MemorySample: Sendable { public let totalBytes: UInt64; public let usedBytes: UInt64; public let swapUsedBytes: UInt64?; public let processes: [MemoryProcess]; public let processesAvailable: Bool; public let sampledAt: Date; public let pressure: String? }
public enum MemorySampler {
    public static func parseProcesses(_ text: String) -> [MemoryProcess] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.trimmingCharacters(in: .whitespaces).split(maxSplits: 2, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 3, let pid = Int(parts[0]), let kb = UInt64(parts[1]) else { return nil }
            return MemoryProcess(pid: pid, name: String(parts[2]), residentBytes: kb * 1024)
        }
    }
    public static func sample() -> MemorySample? {
        var total: UInt64 = 0; var len = MemoryLayout<UInt64>.size
        guard sysctlbyname("hw.memsize", &total, &len, nil, 0) == 0 else { return nil }
        var stats = vm_statistics64(); var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) } }
        guard result == KERN_SUCCESS else { return nil }
        let page = UInt64(vm_kernel_page_size)
        let used = (UInt64(stats.active_count) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page
        var swap = xsw_usage(); var swapLen = MemoryLayout<xsw_usage>.size
        let swapUsed: UInt64? = sysctlbyname("vm.swapusage", &swap, &swapLen, nil, 0) == 0 ? swap.xsu_used : nil
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/ps"); process.arguments = ["-axo", "pid=,rss=,comm="]
        let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        var processes: [MemoryProcess] = []
        var processesAvailable = false
        if (try? process.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) {
                processes = parseProcesses(text)
                processesAvailable = true
            }
        }
        var pressureLevel: Int32 = 0
        var pressureLen = MemoryLayout<Int32>.size
        let pressure: String?
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &pressureLevel, &pressureLen, nil, 0) == 0 {
            switch pressureLevel {
            case 1: pressure = "压力正常"
            case 2: pressure = "压力偏高"
            case 4: pressure = "压力严重"
            default: pressure = nil
            }
        } else {
            pressure = nil
        }
        return MemorySample(totalBytes: total, usedBytes: used, swapUsedBytes: swapUsed, processes: processes, processesAvailable: processesAvailable, sampledAt: Date(), pressure: pressure)
    }
}
@MainActor public final class KeepAwakeController {
    public static let shared = KeepAwakeController()
    private var assertion: IOPMAssertionID = 0
    public var isEnabled: Bool { assertion != 0 }
    private init() {}
    /// 手动开关只阻止系统空闲休眠，GUI 任务独立管理显示器断言。
    public func setEnabled(_ enabled: Bool) throws {
        if enabled && assertion == 0 {
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(kIOPMAssertionTypeNoIdleSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "OneBox 防休眠" as CFString, &id)
            guard result == kIOReturnSuccess else { throw NSError(domain: "OneBox.KeepAwake", code: Int(result)) }; assertion = id
        } else if !enabled && assertion != 0 {
            let result = IOPMAssertionRelease(assertion); guard result == kIOReturnSuccess else { throw NSError(domain: "OneBox.KeepAwake", code: Int(result)) }; assertion = 0
        }
    }
    deinit { if assertion != 0 { IOPMAssertionRelease(assertion) } }
}

public struct SnapshotEntry: Sendable {
    public let name: String
    public let kind: String
}

public struct SnapshotDiagnostic: Sendable {
    public let volume: URL
    public let names: [String]
    public let status: String
    public let entries: [SnapshotEntry]

    public static func parse(_ data: Data) throws -> [SnapshotEntry] {
        guard let dictionary = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let snapshots = dictionary["Snapshots"] as? [[String: Any]] else {
            throw NSError(domain: "OneBox.Snapshots", code: 1)
        }
        return snapshots.compactMap { snapshot in
            guard let name = snapshot["Name"] as? String else { return nil }
            let kind: String
            if name.hasPrefix("com.apple.os.update-") { kind = "系统更新" }
            else if name.hasPrefix("com.apple.TimeMachine.") { kind = "Time Machine" }
            else { kind = "其他或未知" }
            return SnapshotEntry(name: name, kind: kind)
        }
    }

    public static func inspect(volume: URL) -> SnapshotDiagnostic {
        func unknown(_ message: String) -> SnapshotDiagnostic {
            SnapshotDiagnostic(volume: volume, names: [], status: message, entries: [])
        }
        guard volume.isFileURL,
              let root = try? volume.resourceValues(forKeys: [.volumeURLKey]).volume,
              root.standardizedFileURL.path == volume.standardizedFileURL.path else {
            return unknown("未知：仅支持已挂载卷根目录")
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        task.arguments = ["apfs", "listSnapshots", "-plist", volume.path]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in finished.signal() }
        guard (try? task.run()) != nil else { return unknown("未知：无法查询") }
        let dataBox = SnapshotDataBox()
        let readFinished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            while true {
                let chunk = pipe.fileHandleForReading.readData(ofLength: 65536)
                if chunk.isEmpty { break }
                if dataBox.data.count + chunk.count <= 4_000_000 { dataBox.data.append(chunk) }
                else { dataBox.exceeded = true }
            }
            readFinished.signal()
        }
        guard finished.wait(timeout: .now() + 3) == .success else {
            task.terminate()
            return unknown("未知：查询超时")
        }
        guard readFinished.wait(timeout: .now() + 1) == .success,
              task.terminationStatus == 0, !dataBox.exceeded,
              let entries = try? parse(dataBox.data) else {
            return unknown("未知：不支持、权限受限或响应过大")
        }
        return SnapshotDiagnostic(volume: volume, names: entries.map(\.name), status: "已查询；系统更新快照应保留", entries: entries)
    }
}
private final class SnapshotDataBox: @unchecked Sendable {
    var data = Data()
    var exceeded = false
}
