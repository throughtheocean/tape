#!/bin/zsh
# Two Debug Tapes at once, sharing the self-test Untitled folder: no project may be open in both.
# Tape A opens a project with a take and an empty one. Tape B starts, runs what a start opens, tries to open A's
# project by hand, then A is killed (kill -9, so its locks go the way a crash takes them) and B opens it.
# Usage: scripts/selftest-two-tapes.sh   Logs: /tmp/tape-two/a.log and /tmp/tape-two/b.log
cd "$(dirname "$0")/.."
UNTITLED=/tmp/tape-selftest/Untitled
BIN=build/dd/Build/Products/Debug/Tape.app/Contents/MacOS/Tape
rm -rf "$UNTITLED" /tmp/tape-two
mkdir -p /tmp/tape-two
DOMAIN=com.runningoncliffs.tape
SETTINGS=$(mktemp -t tape-settings)
defaults export $DOMAIN "$SETTINGS"

$BIN -TapeSelfTest "$PWD/scripts/selftest/two-tapes-a.txt" -TapeSelfTestLog /tmp/tape-two/a.log -ApplePersistenceIgnoreState YES &
A=$!
for i in $(seq 1 300); do [[ -f /tmp/tape-two/a-empty ]] && break; sleep 0.1; done

$BIN -TapeSelfTest "$PWD/scripts/selftest/two-tapes-b.txt" -TapeSelfTestLog /tmp/tape-two/b.log -ApplePersistenceIgnoreState YES &
B=$!
for i in $(seq 1 300); do [[ -f /tmp/tape-two/b-asked ]] && break; sleep 0.1; done
kill -9 $A
wait $A 2>/dev/null
echo "Tape A killed" > /tmp/tape-two/a-killed
for i in $(seq 1 60); do kill -0 $B 2>/dev/null || break; sleep 1; done
kill $B 2>/dev/null

defaults delete $DOMAIN 2>/dev/null
defaults import $DOMAIN "$SETTINGS"
rm -f "$SETTINGS"
echo "== Tape A"; cat /tmp/tape-two/a.log 2>/dev/null
echo "== Tape B"; cat /tmp/tape-two/b.log
rm -rf "$UNTITLED"
