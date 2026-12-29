import Darwin
import Foundation

/// The guard is group leader, so even a command that exits before its children
/// cannot orphan the group. Only this wrapper owns the write end of the pipe.
final class GUITaskGroup {
    private var guardPipe: Pipe?
    private(set) var pgid: pid_t = 0
    private var command: pid_t = 0
    var send: (pid_t, Int32) -> Int32 = Darwin.kill

    private func spawn(_ args: [String], group: pid_t, input: Int32? = nil) throws -> pid_t {
        var attr: posix_spawnattr_t?
        var files: posix_spawn_file_actions_t?
        func check(_ code: Int32) throws {
            if code != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        }
        try check(posix_spawnattr_init(&attr))
        defer { posix_spawnattr_destroy(&attr) }
        try check(posix_spawn_file_actions_init(&files))
        defer { posix_spawn_file_actions_destroy(&files) }
        try check(posix_spawnattr_setpgroup(&attr, group))
        var defaults = sigset_t()
        for sig in [SIGINT, SIGTERM, SIGHUP, SIGPIPE] { sigaddset(&defaults, sig) }
        try check(posix_spawnattr_setsigdefault(&attr, &defaults))
        try check(posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        if let input {
            try check(posix_spawn_file_actions_adddup2(&files, input, STDIN_FILENO))
        } else {
            // Pipe() may reuse a closed standard descriptor. Never pass the
            // guard's pipe to the command, or a dead wrapper cannot signal EOF.
            let reader = guardPipe?.fileHandleForReading.fileDescriptor
            let writer = guardPipe?.fileHandleForWriting.fileDescriptor
            for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
                guard fd != reader, fd != writer, fcntl(fd, F_GETFD) >= 0 else { continue }
                try check(posix_spawn_file_actions_addinherit_np(&files, fd))
            }
        }
        var argv = args.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        try check(posix_spawnp(&pid, args[0], &files, &attr, &argv, environ))
        return pid
    }

    func launch(_ args: [String], timeout: Double, authorize: () throws -> Void) throws {
        let pipe = Pipe()
        guardPipe = pipe
        // A fixed script with no user command interpolation. EOF means the
        // wrapper exited (including SIGKILL). read -t also bounds a hung wrapper.
        let guardScript = #"trap '' INT HUP TERM; read -t "$1" ignored; kill -KILL -- -$$"#
        pgid = try spawn(["/bin/bash", "-p", "-c", guardScript, "guard", String(Int(timeout.rounded(.up)) + 1)],
                         group: 0, input: pipe.fileHandleForReading.fileDescriptor)
        let leader = pgid
        do {
            guard leader > 0 else { throw GUITask.Failure.cancelled }
            try authorize()
            // A synchronous notification during authorization can reap this
            // group. Never substitute zero (which would create a new group).
            guard pgid == leader else { throw GUITask.Failure.cancelled }
            command = try spawn(args, group: leader)
            guard pgid == leader else {
                kill(command, SIGKILL)
                reap([command])
                command = 0
                throw GUITask.Failure.cancelled
            }
        } catch {
            stop()
            throw error
        }
    }

    func status() -> Int32? {
        var status: Int32 = 0
        guard command > 0 else { return nil }
        if waitpid(pgid, nil, WNOHANG) == pgid { return 125 }
        guard waitpid(command, &status, WNOHANG) == command else { return nil }
        command = 0
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    func stop(signal: Int32 = SIGKILL) {
        guard pgid > 0 else { return }
        if signal != SIGKILL { _ = send(-pgid, signal) }
        let failed = send(-pgid, SIGKILL) != 0 && errno != ESRCH
        // EOF also lets the guard kill the group if our own kill failed.
        guardPipe?.fileHandleForWriting.closeFile()
        guardPipe = nil
        let children = [command, pgid].filter { $0 > 0 }
        command = 0
        pgid = 0
        reap(children, failed: failed)
    }

    private func reap(_ children: [pid_t], failed: Bool = false) {
        var pending = children
        for _ in 0..<50 {
            pending.removeAll { pid in
                let result = waitpid(pid, nil, WNOHANG)
                return result == pid || (result < 0 && errno == ECHILD)
            }
            if pending.isEmpty { return }
            usleep(10_000)
        }
        fputs(failed ? "GUI_TASK_KILL_FAILED\n" : "GUI_TASK_REAP_TIMEOUT\n", stderr)
    }

    deinit { stop() }
}
