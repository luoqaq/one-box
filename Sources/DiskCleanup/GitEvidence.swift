import Foundation
import Darwin

public struct GitWorktreeEvidence: Sendable {
    public let path: String
    public let locked: Bool
    public let prunable: Bool
}

public struct GitEvidence: Sendable {
    public let commonDirectory: String
    public let worktrees: [GitWorktreeEvidence]
    public let clean: Bool
}

/// 所有 Git 调用均为只读探针；失败、超时、截断均不产生安全证据。
public struct GitProbe: Sendable {
    public init() {}

    private func run(_ arguments: [String], at root: URL) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = root
        process.arguments = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "core.untrackedCache=false"] + arguments
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": "/var/empty", "LC_ALL": "C",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
            "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1", "GIT_PAGER": "cat"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        pipe.fileHandleForWriting.closeFile()
        let fd = pipe.fileHandleForReading.fileDescriptor
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let deadline = Date().addingTimeInterval(3)
        var output = Data()
        var failed = false
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(fd, &bytes, bytes.count)
            if count > 0 {
                output.append(contentsOf: bytes.prefix(count))
                if output.count > 1_048_576 { failed = true; break }
                continue
            }
            if count == 0 { break }
            if errno != EAGAIN && errno != EINTR { failed = true; break }
            if Date() >= deadline { failed = true; break }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            _ = poll(&descriptor, 1, 50)
        }
        while process.isRunning && !failed && Date() < deadline {
            usleep(10_000)
        }
        if process.isRunning {
            failed = true
            _ = kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
        pipe.fileHandleForReading.closeFile()
        return !failed && process.terminationStatus == 0 ? output : nil
    }

    public func inspect(at root: URL) -> GitEvidence? {
        guard let commonData = run(["rev-parse", "--path-format=absolute", "--git-common-dir"], at: root),
              let common = String(data: commonData, encoding: .utf8)?.trimmingCharacters(in: .newlines), !common.isEmpty,
              let status = run(["status", "--porcelain=v1", "-z", "--untracked-files=all"], at: root),
              let treeData = run(["worktree", "list", "--porcelain", "-z"], at: root),
              let treeText = String(data: treeData, encoding: .utf8) else { return nil }
        var trees: [GitWorktreeEvidence] = []
        var path: String?, locked = false, prunable = false
        for field in treeText.split(separator: "\u{0}", omittingEmptySubsequences: false) {
            if field.isEmpty {
                if let path { trees.append(GitWorktreeEvidence(path: path, locked: locked, prunable: prunable)) }
                path = nil; locked = false; prunable = false
            } else if field.hasPrefix("worktree ") { path = String(field.dropFirst(9)) }
            else if field == "locked" || field.hasPrefix("locked ") { locked = true }
            else if field == "prunable" || field.hasPrefix("prunable ") { prunable = true }
        }
        guard !trees.isEmpty else { return nil }
        return GitEvidence(commonDirectory: common, worktrees: trees, clean: status.isEmpty)
    }

    /// 忽略规则必须由 Git 自己判断，任何错误均表示未知。
    public func isIgnored(_ relativePath: String, at root: URL) -> Bool? {
        guard !relativePath.hasPrefix("/"), !relativePath.split(separator: "/").contains("..") else { return nil }
        guard let data = run(["check-ignore", "--", relativePath], at: root) else { return nil }
        return !data.isEmpty
    }

    /// 目录下被 Git 跟踪的文件；失败表示未知（nil），空数组表示确认无跟踪。
    public func trackedFiles(under relativePath: String, at root: URL) -> [String]? {
        guard !relativePath.hasPrefix("/"), !relativePath.split(separator: "/").contains("..") else { return nil }
        guard let data = run(["ls-files", "-z", "--", relativePath], at: root) else { return nil }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return text.split(separator: "\u{0}", omittingEmptySubsequences: true).map(String.init)
    }
}
