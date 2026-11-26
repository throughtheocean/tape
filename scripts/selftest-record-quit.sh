#!/bin/zsh
# Stop Recording on quit, then the next start: Tape A records, gets Command Q, answers Stop Recording and quits.
# Tape B then starts on the same Untitled folder and opens what a start opens.
# Usage: scripts/selftest-record-quit.sh   Logs: /tmp/tape-recquit/a.log and /tmp/tape-recquit/b.log
cd "$(dirname "$0")/.."
UNTITLED=/tmp/tape-selftest/Untitled
BIN=build/dd/Build/Products/Debug/Tape.app/Contents/MacOS/Tape
rm -rf "$UNTITLED" /tmp/tape-recquit
mkdir -p /tmp/tape-recquit
DOMAIN=com.runningoncliffs.tape
SETTINGS=$(mktemp -t tape-settings)
defaults export $DOMAIN "$SETTINGS"

$BIN -TapeSelfTest "$PWD/scripts/selftest/record-stop-quit-a.txt" -TapeSelfTestLog /tmp/tape-recquit/a.log -ApplePersistenceIgnoreState YES &
A=$!
for i in $(seq 1 60); do kill -0 $A 2>/dev/null || break; sleep 1; done
kill $A 2>/dev/null && echo "Tape A had to be killed"
echo "folder after A: $(ls "$UNTITLED")"

$BIN -TapeSelfTest "$PWD/scripts/selftest/record-stop-quit-b.txt" -TapeSelfTestLog /tmp/tape-recquit/b.log -ApplePersistenceIgnoreState YES &
B=$!
for i in $(seq 1 60); do kill -0 $B 2>/dev/null || break; sleep 1; done
kill $B 2>/dev/null

defaults delete $DOMAIN 2>/dev/null
defaults import $DOMAIN "$SETTINGS"
rm -f "$SETTINGS"
echo "== Tape A"; cat /tmp/tape-recquit/a.log
echo "== Tape B"; cat /tmp/tape-recquit/b.log
rm -rf "$UNTITLED"
