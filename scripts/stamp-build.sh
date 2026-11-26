#!/bin/bash
# Build phase: stamps the built app's Info.plist with where the build came from, for the About box.
#   CFBundleVersion  the number of commits on the branch (goes up with every commit)
#   TapeCommit       the short commit hash
#   TapeBuildDate    when this build was made, local time
#   TapeModified     YES when tracked files had uncommitted changes (the same rule as release.sh)
# Without git or a repository the plist keeps CURRENT_PROJECT_VERSION and gets no commit.
set -u
PLIST="$TARGET_BUILD_DIR/$INFOPLIST_PATH"
BUDDY=/usr/libexec/PlistBuddy
set_key() { "$BUDDY" -c "Delete :$1" "$PLIST" >/dev/null 2>&1; "$BUDDY" -c "Add :$1 $2 $3" "$PLIST"; }

cd "$SRCROOT" || exit 0
set_key TapeBuildDate string "$(date '+%Y-%m-%d %H:%M')"
if git rev-parse --git-dir >/dev/null 2>&1; then
  set_key CFBundleVersion string "$(git rev-list --count HEAD)"
  set_key TapeCommit string "$(git rev-parse --short HEAD)"
  if git diff --quiet HEAD --; then set_key TapeModified bool false; else set_key TapeModified bool true; fi
fi
