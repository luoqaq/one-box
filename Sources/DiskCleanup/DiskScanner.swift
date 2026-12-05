import Foundation
import Darwin

private func privateSize(_ fd: Int32) -> UInt64? {
    var attributes = attrlist()
    attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    attributes.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS)
    attributes.forkattr = UInt32(ATTR_CMNEXT_PRIVATESIZE)
    var buffer = [UInt8](repeating: 0, count: 32)
    let result = buffer.withUnsafeMutableBytes { bytes in
        fgetattrlist(fd, &attributes, bytes.baseAddress, bytes.count, UInt32(FSOPT_ATTR_CMN_EXTENDED))
    }
    guard result == 0 else { return nil }
    let length = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }
    let returnedFork = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 20, as: UInt32.self) }
    guard length >= 32, returnedFork & UInt32(ATTR_CMNEXT_PRIVATESIZE) != 0 else { return nil }
    return buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: UInt64.self) }
}


/// 文件系统身份仅在同一设备上有意义；扫描结果不是移动授权。
public struct FileIdentity: Hashable, Codable, Sendable {
    public let device: UInt64
    public let inode: UInt64
}

public struct DiskEntry: Sendable {
    public let url: URL
    public let identity: FileIdentity
    public let logicalBytes: UInt64
    public let allocatedBytes: UInt64
    /// 无法证明私有空间时为 nil；零表示明确核实为零。
    public let privateBytes: UInt64?
    public let shared: Bool
    public let isDirectory: Bool
}

public struct ScanIssue: Sendable {
    public let url: URL
    public let reason: String
}

public struct ScanProgress: Sendable {
    public let currentPath: String
    public let filesScanned: Int
    public let directoriesScanned: Int
    public let allocatedBytes: UInt64

    public init(currentPath: String, filesScanned: Int, directoriesScanned: Int, allocatedBytes: UInt64) {
        self.currentPath = currentPath
        self.filesScanned = filesScanned
        self.directoriesScanned = directoriesScanned
        self.allocatedBytes = allocatedBytes
    }
}

public struct DiskScanResult: Sendable {
    public let root: URL
    public let entries: [DiskEntry]
    public let issues: [ScanIssue]
    public let cancelled: Bool
    public let scannedAt: Date
    public var complete: Bool { !cancelled && issues.isEmpty }
}

/// 不跟随符号链接，不跨设备，不把未知 APFS 私有大小推定为独占。
public struct DiskScanner: Sendable {
    public init() {}

    /// 单文件核算：不跟随符号链接；身份变化或不可读时 privateBytes 为 nil。
    public static func measureFile(at url: URL) -> DiskEntry? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return nil }
        var verified: UInt64?
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd >= 0 {
            var opened = stat()
            if fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
               (opened.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), opened.st_nlink == 1 {
                verified = privateSize(fd)
            }
            close(fd)
        }
        return DiskEntry(url: url, identity: FileIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino)),
                         logicalBytes: UInt64(max(0, info.st_size)), allocatedBytes: UInt64(max(0, info.st_blocks)) * 512,
                         privateBytes: verified, shared: info.st_nlink > 1, isDirectory: false)
    }

    public func scan(
        root: URL,
        isCancelled: @Sendable () -> Bool = { false },
        onProgress: (@Sendable (ScanProgress) -> Void)? = nil
    ) -> DiskScanResult {
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        var entries: [DiskEntry] = []
        var issues: [ScanIssue] = []
        var seen = Set<FileIdentity>()
        var cancelled = false
        var filesCount = 0
        var dirsCount = 0
        var totalAllocated: UInt64 = 0
        var lastEmitTime: CFAbsoluteTime = 0

        func emitProgress(_ path: String, force: Bool = false) {
            guard let onProgress else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if force || now - lastEmitTime >= 0.06 {
                lastEmitTime = now
                onProgress(ScanProgress(
                    currentPath: path,
                    filesScanned: filesCount,
                    directoriesScanned: dirsCount,
                    allocatedBytes: totalAllocated
                ))
            }
        }

        // Resolve every component with O_NOFOLLOW, anchored at /, so a symlink in
        // an ancestor cannot silently redirect the scan outside the chosen scope.
        var rootFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if rootFD >= 0 {
            let rootPath = root.path
            let physicalPath = rootPath == "/tmp" || rootPath.hasPrefix("/tmp/") || rootPath == "/var" || rootPath.hasPrefix("/var/") ? "/private" + rootPath : rootPath
            for component in physicalPath.split(separator: "/").map(String.init) {
                let next = openat(rootFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                close(rootFD)
                rootFD = next
                if next < 0 { break }
            }
        }
        guard rootFD >= 0 else {
            return DiskScanResult(root: root, entries: [],
                issues: [ScanIssue(url: root, reason: "无法安全打开目录：\(String(cString: strerror(errno)))")],
                cancelled: false, scannedAt: Date())
        }
        var rootInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0 else {
            close(rootFD)
            return DiskScanResult(root: root, entries: [], issues: [ScanIssue(url: root, reason: "无法读取根目录身份")], cancelled: false, scannedAt: Date())
        }
        let rootDevice = rootInfo.st_dev
        func visit(_ fd: Int32, _ url: URL, _ depth: Int) {
            if isCancelled() { close(fd); cancelled = true; return }
            if depth > 128 { close(fd); issues.append(ScanIssue(url: url, reason: "目录层级超过限制")); return }
            var directoryInfo = stat()
            guard fstat(fd, &directoryInfo) == 0 else {
                close(fd); issues.append(ScanIssue(url: url, reason: "目录身份不可读")); return
            }
            let directoryID = FileIdentity(device: UInt64(UInt32(bitPattern: directoryInfo.st_dev)), inode: UInt64(directoryInfo.st_ino))
            if !seen.insert(directoryID).inserted { close(fd); return }
            dirsCount += 1
            emitProgress(url.path, force: dirsCount == 1)
            entries.append(DiskEntry(url: url, identity: directoryID, logicalBytes: 0, allocatedBytes: 0,
                                     privateBytes: nil, shared: false, isDirectory: true))
            guard let directory = fdopendir(fd) else {
                close(fd); issues.append(ScanIssue(url: url, reason: "无法枚举目录")); return
            }
            errno = 0
            while let item = readdir(directory) {
                if isCancelled() { cancelled = true; break }
                let name = withUnsafePointer(to: &item.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                let child = url.appendingPathComponent(name)
                var info = stat()
                guard fstatat(dirfd(directory), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    issues.append(ScanIssue(url: child, reason: "文件已变化或无法读取")); continue
                }
                let type = info.st_mode & mode_t(S_IFMT)
                // Links are deliberately skipped, not counted as incomplete coverage.
                if type == mode_t(S_IFLNK) { continue }
                guard info.st_dev == rootDevice else {
                    issues.append(ScanIssue(url: child, reason: "其他卷未扫描")); continue
                }
                if type == mode_t(S_IFDIR) {
                    if ["app", "bundle", "framework", "photoslibrary"].contains(child.pathExtension.lowercased()) {
                        issues.append(ScanIssue(url: child, reason: "应用或数据包未展开")); continue
                    }
                    let next = openat(dirfd(directory), name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    var opened = stat()
                    guard next >= 0 else {
                        issues.append(ScanIssue(url: child, reason: "目录已变化或无法打开")); continue
                    }
                    guard fstat(next, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
                        close(next); issues.append(ScanIssue(url: child, reason: "目录身份已变化")); continue
                    }
                    visit(next, child, depth + 1)
                    if cancelled { break }
                } else if type == mode_t(S_IFREG) {
                    let identity = FileIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino))
                    guard seen.insert(identity).inserted else { continue }
                    var verifiedPrivate: UInt64?
                    let fileFD = openat(dirfd(directory), name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                    if fileFD >= 0 {
                        var opened = stat()
                        if fstat(fileFD, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino, (opened.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), opened.st_nlink == 1 {
                            verifiedPrivate = privateSize(fileFD)
                        } else if opened.st_dev != info.st_dev || opened.st_ino != info.st_ino {
                            issues.append(ScanIssue(url: child, reason: "文件身份已变化"))
                        }
                        close(fileFD)
                    }
                    let allocBytes = UInt64(max(0, info.st_blocks)) * 512
                    filesCount += 1
                    totalAllocated &+= allocBytes
                    if filesCount % 64 == 0 { emitProgress(url.path) }
                    entries.append(DiskEntry(url: child, identity: identity,
                        logicalBytes: UInt64(max(0, info.st_size)), allocatedBytes: allocBytes,
                        privateBytes: verifiedPrivate, shared: info.st_nlink > 1, isDirectory: false))
                } else {
                    issues.append(ScanIssue(url: child, reason: "特殊文件未扫描"))
                }
                errno = 0
            }
            if !cancelled && errno != 0 { issues.append(ScanIssue(url: url, reason: "目录枚举不完整")) }
            closedir(directory)
        }
        visit(rootFD, root, 0)
        emitProgress(root.path, force: true)
        return DiskScanResult(root: root, entries: entries, issues: issues, cancelled: cancelled, scannedAt: Date())
    }

    /// 去除互相包含的重叠根目录（如同时选了 `~` 和 `~/Projects` 时只保留顶层 `~`），避免重复遍历与内存翻倍。
    public static func deduplicatedRoots(_ roots: [URL]) -> [URL] {
        let normalized = roots.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        let sorted = normalized.sorted { $0.path.count < $1.path.count }
        var kept: [URL] = []
        for url in sorted {
            let path = url.path
            let covered = kept.contains { existing in
                let base = existing.path
                return path == base || (base == "/" ? true : path.hasPrefix(base + "/"))
            }
            if !covered { kept.append(url) }
        }
        return kept
    }

    /// 流式测量单个目录的实占与独占字节：不创建 `DiskEntry` 数组，供规则引擎核算大型 `node_modules` / `target` / `DerivedData`。
    public static func measureDirectory(
        at root: URL,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> (allocated: UInt64, exclusive: UInt64?, unknown: Bool) {
        let resolved = root.standardizedFileURL.resolvingSymlinksInPath()
        let rootFD = openRootSecurely(resolved)
        guard rootFD >= 0 else { return (0, nil, true) }
        var rootInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0 else {
            close(rootFD)
            return (0, nil, true)
        }
        let rootDevice = rootInfo.st_dev
        var seen = Set<FileIdentity>()
        var allocated: UInt64 = 0
        var exclusive: UInt64 = 0
        var unknown = false
        var cancelled = false

        func visit(_ fd: Int32, _ depth: Int) {
            if isCancelled() { close(fd); cancelled = true; return }
            if depth > 128 { close(fd); unknown = true; return }
            var dirInfo = stat()
            guard fstat(fd, &dirInfo) == 0 else { close(fd); unknown = true; return }
            let dirID = FileIdentity(device: UInt64(UInt32(bitPattern: dirInfo.st_dev)), inode: UInt64(dirInfo.st_ino))
            if !seen.insert(dirID).inserted { close(fd); return }
            guard let dir = fdopendir(fd) else { close(fd); unknown = true; return }
            defer { closedir(dir) }

            while let item = readdir(dir) {
                if isCancelled() { cancelled = true; return }
                let name = withUnsafePointer(to: &item.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                var info = stat()
                guard fstatat(dirfd(dir), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { unknown = true; continue }
                let type = info.st_mode & mode_t(S_IFMT)
                if type == mode_t(S_IFLNK) { continue }
                guard info.st_dev == rootDevice else { continue }
                if type == mode_t(S_IFDIR) {
                    let next = openat(dirfd(dir), name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    var opened = stat()
                    guard next >= 0 else { unknown = true; continue }
                    guard fstat(next, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
                        close(next); unknown = true; continue
                    }
                    visit(next, depth + 1)
                    if cancelled { return }
                } else if type == mode_t(S_IFREG) {
                    let identity = FileIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino))
                    guard seen.insert(identity).inserted else { continue }
                    let alloc = UInt64(max(0, info.st_blocks)) * 512
                    allocated &+= alloc
                    var verified: UInt64?
                    let fileFD = openat(dirfd(dir), name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                    if fileFD >= 0 {
                        var opened = stat()
                        if fstat(fileFD, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
                           (opened.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), opened.st_nlink == 1 {
                            verified = privateSize(fileFD)
                        }
                        close(fileFD)
                    }
                    if let v = verified { exclusive &+= v } else { unknown = true }
                }
            }
        }

        visit(rootFD, 0)
        return (allocated, unknown && exclusive == 0 ? nil : exclusive, unknown)
    }

    /// 流式磁盘总览扫描：边遍历边汇总目录字节，只保留矩形树图与下钻所需的剪枝节点（深度 ≤ 5、每层前 24 大子节点）
    /// 与前 200 大文件，避免在扫描全主目录时把百万个 `DiskEntry` / `URL` 常驻内存。
    public func scanOverview(
        roots: [URL],
        volume: VolumeInfo?,
        maxTreeDepth: Int = 5,
        maxChildrenPerNode: Int = 24,
        maxLargeFiles: Int = 200,
        isCancelled: @Sendable () -> Bool = { false },
        onProgress: (@Sendable (ScanProgress) -> Void)? = nil
    ) -> DiskOverviewSummary {
        let uniqueRoots = Self.deduplicatedRoots(roots)
        var seenFiles = Set<FileIdentity>()
        var seenDirs = Set<FileIdentity>()
        var issues: [ScanIssue] = []
        var largeFiles: [LargeFile] = []
        var rootNodes: [OverviewNode] = []
        var cancelled = false
        var totalAllocated: UInt64 = 0
        var totalLogical: UInt64 = 0
        var totalExclusive: UInt64 = 0
        var filesCount = 0
        var dirsCount = 0
        var lastEmitTime: CFAbsoluteTime = 0
        let bundleExts: Set<String> = ["app", "bundle", "framework", "photoslibrary"]
        let maxIssues = 200

        func recordIssue(_ path: String, _ reason: String) {
            if issues.count < maxIssues {
                issues.append(ScanIssue(url: URL(fileURLWithPath: path), reason: reason))
            }
        }

        func emitProgress(_ path: String, force: Bool = false) {
            guard let onProgress else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if force || now - lastEmitTime >= 0.08 {
                lastEmitTime = now
                onProgress(ScanProgress(
                    currentPath: path,
                    filesScanned: filesCount,
                    directoriesScanned: dirsCount,
                    allocatedBytes: totalAllocated
                ))
            }
        }

        func insertPrunedChild(_ child: OverviewNode, into list: inout [OverviewNode]) {
            guard child.allocatedBytes > 0 else { return }
            if list.count < maxChildrenPerNode {
                list.append(child)
                return
            }
            var minIndex = 0
            for i in 1..<list.count where list[i].allocatedBytes < list[minIndex].allocatedBytes {
                minIndex = i
            }
            if child.allocatedBytes > list[minIndex].allocatedBytes {
                list[minIndex] = child
            }
        }

        func insertLargeFile(_ path: String, allocated: UInt64, exclusive: UInt64, shared: Bool) {
            let entry = LargeFile(id: path, url: URL(fileURLWithPath: path),
                                  allocatedBytes: allocated, exclusiveBytes: exclusive, shared: shared)
            if largeFiles.count < maxLargeFiles {
                largeFiles.append(entry)
                return
            }
            var minIndex = 0
            for i in 1..<largeFiles.count where largeFiles[i].allocatedBytes < largeFiles[minIndex].allocatedBytes {
                minIndex = i
            }
            if allocated > largeFiles[minIndex].allocatedBytes {
                largeFiles[minIndex] = entry
            }
        }

        func visit(
            _ fd: Int32,
            path: String,
            name: String,
            rootDevice: dev_t,
            depth: Int
        ) -> (allocated: UInt64, exclusive: UInt64, node: OverviewNode?) {
            if isCancelled() { close(fd); cancelled = true; return (0, 0, nil) }
            if depth > 128 { close(fd); recordIssue(path, "目录层级超过限制"); return (0, 0, nil) }
            var dirInfo = stat()
            guard fstat(fd, &dirInfo) == 0 else {
                close(fd); recordIssue(path, "目录身份不可读"); return (0, 0, nil)
            }
            let dirID = FileIdentity(device: UInt64(UInt32(bitPattern: dirInfo.st_dev)), inode: UInt64(dirInfo.st_ino))
            if !seenDirs.insert(dirID).inserted { close(fd); return (0, 0, nil) }
            dirsCount += 1
            emitProgress(path, force: dirsCount == 1)
            guard let dir = fdopendir(fd) else {
                close(fd); recordIssue(path, "无法枚举目录"); return (0, 0, nil)
            }
            defer { closedir(dir) }

            let keepChildren = depth < maxTreeDepth
            var keptChildren: [OverviewNode] = []
            var dirAllocated: UInt64 = 0
            var dirExclusive: UInt64 = 0
            let pathPrefix = path == "/" ? "/" : path + "/"

            errno = 0
            while let item = readdir(dir) {
                if isCancelled() { cancelled = true; break }
                let childName = withUnsafePointer(to: &item.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
                }
                if childName == "." || childName == ".." { continue }
                let childPath = pathPrefix + childName
                var info = stat()
                guard fstatat(dirfd(dir), childName, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    recordIssue(childPath, "文件已变化或无法读取"); continue
                }
                let type = info.st_mode & mode_t(S_IFMT)
                if type == mode_t(S_IFLNK) { continue }
                guard info.st_dev == rootDevice else {
                    recordIssue(childPath, "其他卷未扫描"); continue
                }
                if type == mode_t(S_IFDIR) {
                    if let dot = childName.lastIndex(of: ".") {
                        let ext = childName[childName.index(after: dot)...].lowercased()
                        if bundleExts.contains(ext) {
                            recordIssue(childPath, "应用或数据包未展开"); continue
                        }
                    }
                    let next = openat(dirfd(dir), childName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    var opened = stat()
                    guard next >= 0 else {
                        recordIssue(childPath, "目录已变化或无法打开"); continue
                    }
                    guard fstat(next, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else {
                        close(next); recordIssue(childPath, "目录身份已变化"); continue
                    }
                    let sub = autoreleasepool {
                        visit(next, path: childPath, name: childName, rootDevice: rootDevice, depth: depth + 1)
                    }
                    dirAllocated &+= sub.allocated
                    dirExclusive &+= sub.exclusive
                    if keepChildren, let subNode = sub.node {
                        insertPrunedChild(subNode, into: &keptChildren)
                    }
                    if cancelled { break }
                } else if type == mode_t(S_IFREG) {
                    let identity = FileIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: UInt64(info.st_ino))
                    guard seenFiles.insert(identity).inserted else { continue }
                    var verifiedPrivate: UInt64?
                    let fileFD = openat(dirfd(dir), childName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                    if fileFD >= 0 {
                        var opened = stat()
                        if fstat(fileFD, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
                           (opened.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), opened.st_nlink == 1 {
                            verifiedPrivate = privateSize(fileFD)
                        } else if opened.st_dev != info.st_dev || opened.st_ino != info.st_ino {
                            recordIssue(childPath, "文件身份已变化")
                        }
                        close(fileFD)
                    }
                    let allocBytes = UInt64(max(0, info.st_blocks)) * 512
                    let logicBytes = UInt64(max(0, info.st_size))
                    let exclBytes = verifiedPrivate ?? 0
                    filesCount += 1
                    totalAllocated &+= allocBytes
                    totalLogical &+= logicBytes
                    totalExclusive &+= exclBytes
                    dirAllocated &+= allocBytes
                    dirExclusive &+= exclBytes
                    if filesCount % 128 == 0 { emitProgress(path) }
                    if allocBytes >= OverviewBuilder.largeFileThreshold {
                        insertLargeFile(childPath, allocated: allocBytes, exclusive: exclBytes, shared: info.st_nlink > 1)
                    }
                    if keepChildren && allocBytes > 0 {
                        let shared = allocBytes > exclBytes ? allocBytes - exclBytes : 0
                        let fileNode = OverviewNode(
                            id: childPath, name: childName, path: childPath, isDirectory: false,
                            allocatedBytes: allocBytes, exclusiveBytes: exclBytes,
                            sharedOrUnknownBytes: shared, children: []
                        )
                        insertPrunedChild(fileNode, into: &keptChildren)
                    }
                } else {
                    recordIssue(childPath, "特殊文件未扫描")
                }
                errno = 0
            }
            if !cancelled && errno != 0 { recordIssue(path, "目录枚举不完整") }

            guard depth <= maxTreeDepth else { return (dirAllocated, dirExclusive, nil) }
            let dirShared = dirAllocated > dirExclusive ? dirAllocated - dirExclusive : 0
            let sortedChildren = keptChildren.sorted { $0.allocatedBytes > $1.allocatedBytes }
            let node = OverviewNode(
                id: path, name: name, path: path, isDirectory: true,
                allocatedBytes: dirAllocated, exclusiveBytes: dirExclusive,
                sharedOrUnknownBytes: dirShared, children: sortedChildren
            )
            return (dirAllocated, dirExclusive, node)
        }

        for root in uniqueRoots {
            if isCancelled() { cancelled = true; break }
            let rootFD = Self.openRootSecurely(root)
            guard rootFD >= 0 else {
                recordIssue(root.path, "无法安全打开目录：\(String(cString: strerror(errno)))")
                continue
            }
            var rootInfo = stat()
            guard fstat(rootFD, &rootInfo) == 0 else {
                close(rootFD)
                recordIssue(root.path, "无法读取根目录身份")
                continue
            }
            let result = autoreleasepool {
                visit(rootFD, path: root.path, name: root.lastPathComponent, rootDevice: rootInfo.st_dev, depth: 0)
            }
            if let node = result.node {
                rootNodes.append(node)
            }
        }
        emitProgress(uniqueRoots.last?.path ?? "", force: true)
        let totalSharedOrUnknown = totalAllocated > totalExclusive ? totalAllocated - totalExclusive : 0
        return DiskOverviewSummary(
            volume: volume,
            roots: uniqueRoots,
            rootNodes: rootNodes.sorted { $0.allocatedBytes > $1.allocatedBytes },
            scannedAllocatedBytes: totalAllocated,
            scannedLogicalBytes: totalLogical,
            verifiedReclaimableBytes: totalExclusive,
            sharedOrUnknownBytes: totalSharedOrUnknown,
            largeFiles: largeFiles.sorted { $0.allocatedBytes > $1.allocatedBytes },
            issues: issues,
            cancelled: cancelled,
            scannedAt: Date()
        )
    }

    private static func openRootSecurely(_ root: URL) -> Int32 {
        var rootFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else { return -1 }
        let rootPath = root.path
        let physicalPath = rootPath == "/tmp" || rootPath.hasPrefix("/tmp/") || rootPath == "/var" || rootPath.hasPrefix("/var/")
            ? "/private" + rootPath : rootPath
        for component in physicalPath.split(separator: "/").map(String.init) {
            let next = openat(rootFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            close(rootFD)
            rootFD = next
            if next < 0 { break }
        }
        return rootFD
    }
}
