#!/bin/bash
# Signed CLI smoke test. Never substitute a synthetic session in the app.
set -euo pipefail
app="$(cd "$(dirname "$0")" && pwd)/build/OneBox.app"
cli="$app/Contents/MacOS/OneBox"
codesign --verify --strict "$app"
dir=$(mktemp -d)
cleanup() {
    # Only this script's background children. A stopped wrapper must not survive
    # a failed assertion. Closing its pipe also activates the group guard.
    local pid
    for pid in $(jobs -p); do kill -KILL "$pid" 2>/dev/null || true; done
    wait || true
    rm -rf "$dir"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
wait_bounded() {
    local pid=$1
    local i
    for i in {1..200}; do
        if ! kill -0 "$pid" 2>/dev/null; then
            result=0; wait "$pid" || result=$?
            return
        fi
        sleep 0.05
    done
    echo "wrapper $pid did not exit" >&2; exit 1
}
run() {
    "$cli" --gui-task "$@" > "$dir/out" 2> "$dir/err" &
    wait_bounded "$!"
    status=$result
}
cat > "$dir/probe.swift" <<'SWIFT'
import Foundation
import CoreGraphics
import IOKit
func flag(_ value: Any?) -> String {
    guard let value else { return "missing" }
    guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return "invalid" }
    return (value as? Bool) == false ? "false" : "true"
}
let session = CGSessionCopyCurrentDictionary() as? [String:Any]
let root = IORegistryGetRootEntry(kIOMainPortDefault)
var properties: Unmanaged<CFMutableDictionary>?
var io: Any? = NSNull()
if root != 0, IORegistryEntryCreateCFProperties(root, &properties, kCFAllocatorDefault, 0) == kIOReturnSuccess,
   let snapshot = properties?.takeRetainedValue() as NSDictionary? {
    io = snapshot["IOConsoleLocked"]
}
if root != 0 { IOObjectRelease(root) }
print(flag(session?[kCGSessionOnConsoleKey]), flag(session?[kCGSessionLoginDoneKey]), flag(session?["CGSSessionScreenIsLocked"]), flag(io))
SWIFT
swiftc "$dir/probe.swift" -o "$dir/probe"
before=$("$dir/probe")
run --timeout 5 -- /bin/sh -c 'touch "$1"; exit 42' sh "$dir/sentinel"
after=$("$dir/probe")
echo "session=$before -> $after status=$status sentinel=$(test -f "$dir/sentinel" && echo present || echo absent)"
if [[ $before != "$after" ]]; then echo 'Session changed during smoke test' >&2; exit 1; fi
case "$before" in
    'true true false false'|'true true missing false'|'true true false missing')
        test "$status" = 42 && test -e "$dir/sentinel" || exit 1 ;;
    *)
        test "$status" = 77 && test ! -e "$dir/sentinel" && grep -qx AUTH_REQUIRED "$dir/err" || exit 1
        echo 'AUTH_REQUIRED: cannot run the complete GUI task suite' >&2
        exit 77 ;;
esac
run --timeout 0 -- /usr/bin/true
test "$status" = 64
run -- ONEBOX_TEST=value
test "$status" = 64 && test ! -s "$dir/out" || exit 1

# Exercise process supervision separately, without a real GUI or a lock override
# in the shipped executable. Only fixed sleep/exit commands are used here.
root=$(cd "$(dirname "$0")/.." && pwd)
cat > "$dir/main.swift" <<'SWIFT'
import Foundation
import CoreGraphics
let args = CommandLine.arguments
let mode = args[1]
let path = args[2]
if mode == "chld" { signal(SIGCHLD, SIG_IGN) }
let command = #"""
group=$(/bin/ps -p $$ -o pgid=) || exit 1
if [ "$2" = closed ]; then
    echo "$$ 0 $group" > "$1"
    exec /bin/sleep 10
fi
/bin/sleep 10 &
echo "$$ $! $group" > "$1"
case "$2" in exit|chld) exit 42 ;; esac
wait
"""#
let center = NotificationCenter()
if mode == "event" {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
        center.post(name: .init("com.apple.screenIsLocked"), object: nil)
    }
}
let probe = ["relock", "recancel", "slow", "before", "unknown", "root", "read"].contains(mode)
let argv = probe ? ["/usr/bin/touch", path] : ["/bin/sh", "-c", command, "test", path, mode]
var checks = 0
let status = MainActor.assumeIsolated {
    KeepAwakeController.shared.runGUITask(["--timeout", ["timeout", "hung", "slow"].contains(mode) ? "1" : "8", "--"] + argv, center: center) {
        checks += 1
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return .unknown }
        if mode == "root" || mode == "read" {
            let io = GUISession.consoleLock(root: { mode == "root" ? 0 : 42 }, properties: { _ in nil }, release: { _ in })
            return GUISession.read([kCGSessionOnConsoleKey: true, kCGSessionLoginDoneKey: true,
                                    "CGSSessionScreenIsLocked": false], io: io)
        }
        if mode == "closed" && checks == 2 {
            for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] { close(fd) }
        }
        if checks == 3 {
            if mode == "relock" { center.post(name: .init("com.apple.screenIsLocked"), object: nil) }
            if mode == "recancel" {
                kill(getpid(), SIGTERM)
                usleep(30_000) // Do not drain the main queue during authorization.
            }
            if mode == "slow" { usleep(1_100_000) }
        }
        if mode == "unknown" { return .unknown }
        if mode == "before" && checks >= 3 { return .locked }
        if mode == "during" && FileManager.default.fileExists(atPath: path) { return .unknown }
        return .unlocked
    }
}
exit(status)
SWIFT
swiftc -target "$(uname -m)-apple-macosx15.2" "$root"/Sources/DiskCleanup/*.swift "$dir/main.swift" -o "$dir/runner"
cd "$dir"
start() {
    ./runner "$1" "$1" & wrapper=$!
    for i in {1..100}; do test -s "$1" && return; sleep 0.02; done
    echo "no sentinel for $1" >&2; exit 1
}
assertion() {
    local snapshot
    snapshot=$(pmset -g assertions) || { echo "pmset query failed" >&2; exit 1; }
    [[ -n "$snapshot" ]] || { echo "empty pmset result" >&2; exit 1; }
    printf '%s\n' "$snapshot" | grep -F "pid $1(" | grep 'OneBox GUI task' >/dev/null
}
released() {
    local child grandchild group
    read -r child grandchild group < "$2"
    test "$child" -gt 1 && test "$group" -gt 1 || exit 1
    if [[ "$2" != closed ]]; then test "$grandchild" -gt 1; fi
    for i in {1..100}; do
        if ! kill -0 -- "-$group" 2>/dev/null && ! kill -0 "$group" 2>/dev/null &&
           ! kill -0 "$child" 2>/dev/null &&
           { [[ "$grandchild" = 0 ]] || ! kill -0 "$grandchild" 2>/dev/null; } && ! assertion "$1"; then
            echo "$2 released pid=$1 group=$group child=$child grandchild=$grandchild"
            return
        fi
        sleep 0.02
    done
    echo "leaked group, descendant or assertion: $2" >&2; exit 1
}
finished() {
    wait_bounded "$1"
    echo "$2 exit=$result"
    test "$result" = "$3"
    released "$1" "$2"
}
for denied in before unknown root read relock recancel slow; do
    expected=77
    case "$denied" in recancel) expected=130 ;; slow) expected=124 ;; esac
    ./runner "$denied" "$denied" & wrapper=$!
    wait_bounded "$wrapper"
    echo "$denied exit=$result sentinel=$(test -e "$denied" && echo present || echo absent)"
    test "$result" = "$expected" && test ! -e "$denied" || exit 1
    if assertion "$wrapper"; then exit 1; fi
done
start closed
read -r child _ leader < closed
test "$leader" -gt 1
# The final command is sleep, which uses no pipes. Check before killing the
# wrapper so the guard's timeout cannot mask a leaked write descriptor.
lsof -nP -p "$child" > closed.fds
kill -KILL "$wrapper"; finished "$wrapper" closed 137
if grep -q ' PIPE ' closed.fds || kill -0 -- "-$leader" 2>/dev/null; then
    echo 'leaked guard pipe or process group' >&2; exit 1
fi
start during; finished "$wrapper" during 77
start event; finished "$wrapper" event 77
start exit; finished "$wrapper" exit 42
start chld; finished "$wrapper" chld 42
start cancel; first=$wrapper
start timeout; second=$wrapper
assertion "$first"; assertion "$second"
kill -TERM "$first"; finished "$first" cancel 130
assertion "$second"; finished "$second" timeout 124
start death; kill -KILL "$wrapper"; finished "$wrapper" death 137
start guardDeath
read -r child _ group < guardDeath
test "$group" -gt 1 && test "$(ps -p "$group" -o ppid= | tr -d ' ')" = "$wrapper" || exit 1
kill -KILL "$group"; finished "$wrapper" guardDeath 125
start hung
assertion "$wrapper"
kill -STOP "$wrapper"
sleep 3
read -r child grandchild group < hung
test "$group" -gt 1
# A stopped parent cannot waitpid. Darwin retains its two direct children as
# zombies until CONT. Require no live group member and no grandchild before CONT,
# then require every PID (including both zombies) to disappear after waitpid.
if kill -0 -- "-$group" 2>/dev/null || kill -0 "$grandchild" 2>/dev/null || assertion "$wrapper"; then
    echo 'hung wrapper still has a live group, grandchild or assertion' >&2; exit 1
fi
ps -axo pid=,ppid=,pgid=,state= | awk -v w="$wrapper" -v g="$group" -v c="$child" '
    $1 == w && $4 ~ /^T/ { stopped=1 }
    $3 == g || $1 == c || $1 == g {
        if ($2 != w || ($1 != g && $1 != c) || $4 !~ /^Z/) bad=1
    }
    END { exit (!stopped || bad) }
'
echo "hung before CONT: group=$group has no live members, grandchild and assertion gone"
kill -CONT "$wrapper"
finished "$wrapper" hung 125
