#!/bin/bash
# Signed CLI smoke test. Never substitute a synthetic session in the app.
set -euo pipefail
app="$(cd "$(dirname "$0")" && pwd)/build/OneBox.app"
cli="$app/Contents/MacOS/OneBox"
codesign --verify --strict "$app"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
run() {
    status=0
    "$cli" --gui-task "$@" > "$dir/out" 2> "$dir/err" || status=$?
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
let io = root == 0 ? nil : IORegistryEntryCreateCFProperty(root, "IOConsoleLocked" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
if root != 0 { IOObjectRelease(root) }
print(flag(session?[kCGSessionOnConsoleKey]), flag(session?[kCGSessionLoginDoneKey]), flag(session?["CGSSessionScreenIsLocked"]), flag(io))
SWIFT
swiftc "$dir/probe.swift" -o "$dir/probe"
before=$("$dir/probe")
run -- /bin/sh -c 'touch "$1"; exit 42' sh "$dir/sentinel"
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
let command = mode == "exit" ? "sleep 10 & echo $! > \"$1\"; exit 42" : "echo $$ > \"$1\"; exec /bin/sleep 10"
let center = NotificationCenter()
if mode == "event" {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
        center.post(name: .init("com.apple.screenIsLocked"), object: nil)
    }
}
let probe = ["relock", "recancel", "slow", "before", "unknown"].contains(mode)
let argv = probe ? ["/usr/bin/touch", path] : ["/bin/sh", "-c", command, "test", path]
var checks = 0
let status = MainActor.assumeIsolated {
    KeepAwakeController.shared.runGUITask(["--timeout", ["timeout", "hung", "slow"].contains(mode) ? "1" : "8", "--"] + argv, center: center) {
        checks += 1
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return .unknown }
        if mode == "closed" && checks == 2 {
            for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] { close(fd) }
        }
        if checks == 3 {
            if mode == "relock" { center.post(name: .init("com.apple.screenIsLocked"), object: nil) }
            if mode == "recancel" {
                kill(getpid(), SIGTERM)
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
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
swiftc "$root"/Sources/DiskCleanup/*.swift "$dir/main.swift" -o "$dir/runner"
cd "$dir"
start() {
    ./runner "$1" "$1" & wrapper=$!
    for i in {1..100}; do test -s "$1" && return; sleep 0.02; done
    echo "no sentinel for $1" >&2; exit 1
}
assertion() { pmset -g assertions | grep -F "pid $1(" | grep -q 'OneBox GUI task'; }
finished() {
    result=0; wait "$1" || result=$?
    echo "$2 exit=$result"
    test "$result" = "$3"
    for i in {1..100}; do
        if ! kill -0 "$(<"$2")" 2>/dev/null && ! assertion "$1"; then return; fi
        sleep 0.02
    done
    echo "leaked child or assertion: $2" >&2; exit 1
}
for denied in before unknown relock recancel slow; do
    expected=77
    case "$denied" in recancel) expected=130 ;; slow) expected=124 ;; esac
    ./runner "$denied" "$denied" & wrapper=$!
    result=0; wait "$wrapper" || result=$?
    echo "$denied exit=$result sentinel=$(test -e "$denied" && echo present || echo absent)"
    test "$result" = "$expected" && test ! -e "$denied" || exit 1
    if assertion "$wrapper"; then exit 1; fi
done
start closed
child=$(<closed)
leader=$(ps -p "$child" -o pgid= | tr -d ' ')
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
start cancel; first=$wrapper
start timeout; second=$wrapper
assertion "$first"; assertion "$second"
kill -TERM "$first"; finished "$first" cancel 130
assertion "$second"; finished "$second" timeout 124
start death; kill -KILL "$wrapper"; finished "$wrapper" death 137
start guardDeath
group=$(ps -p "$(<guardDeath)" -o pgid= | tr -d ' ')
test "$group" -gt 1 && test "$(ps -p "$group" -o ppid= | tr -d ' ')" = "$wrapper" || exit 1
kill -KILL "$group"; finished "$wrapper" guardDeath 125
start hung
assertion "$wrapper"
kill -STOP "$wrapper"
sleep 3
held=0; assertion "$wrapper" && held=1
kill -CONT "$wrapper"
finished "$wrapper" hung 125
test "$held" = 0
