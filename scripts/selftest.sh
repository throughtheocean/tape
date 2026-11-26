#!/bin/zsh
# Runs a self-test script against the Debug build and prints the log.
# Usage: scripts/selftest.sh <script> [timeout seconds]
# The binary is started directly (not through `open`), so it runs as a child of this shell.
cd "$(dirname "$0")/.."
SCRIPT="$1"
LIMIT="${2:-120}"
# The Debug build puts a self-test's untitled documents here, never in ~/Library/Application Support/Tape/Untitled.
UNTITLED=/tmp/tape-selftest/Untitled
rm -rf "$UNTITLED"
# Settings a script changes (device, pre-roll, monitoring, view) are put back afterwards.
DOMAIN=com.runningoncliffs.tape
SETTINGS=$(mktemp -t tape-settings)
defaults export $DOMAIN "$SETTINGS"
rm -f /tmp/tape-selftest.log
build/dd/Build/Products/Debug/Tape.app/Contents/MacOS/Tape -TapeSelfTest "$PWD/$SCRIPT" -ApplePersistenceIgnoreState YES &
PID=$!
for i in $(seq 1 $LIMIT); do
  sleep 1
  kill -0 $PID 2>/dev/null || break
done
kill $PID 2>/dev/null
# Import merges, so keys the run added would stay: clear the domain first.
defaults delete $DOMAIN 2>/dev/null
defaults import $DOMAIN "$SETTINGS"
rm -f "$SETTINGS"
cat /tmp/tape-selftest.log
# Remove the packages the run created.
rm -rf "$UNTITLED"
