#!/bin/bash
# Builds Recorder.app and installs it as /Applications/Recorder.app.
#
# The steps must run in this order: the running copy is quit before its bundle is
# replaced (replacing the bundle of a running app leaves it executing the old binary
# from a deleted file), and the new copy is launched from /Applications, which is the
# copy the Microphone and System Audio Recording permissions were granted to.
#
# The built Recorder.app is removed from the repo after it is copied: a second bundle
# with the same identifier shows up in Spotlight and Launchpad, and macOS may launch
# that copy instead of the installed one.
#
# Refuses to run while a recording is in progress: quitting would cut it short. A
# recording is detected by the app holding a file open for writing under
# ~/Documents/Recordings, where it streams the raw desktop and mic audio.
set -euo pipefail

cd "$(dirname "$0")"

BUNDLE_ID="io.github.gekich.Recorder"
DEST="/Applications/Recorder.app"
RECORDINGS="$HOME/Documents/Recordings/"

recording_in_progress() {
    local pid
    for pid in $(pgrep -x Recorder); do
        # -F an: one "a<access mode>" and one "n<path>" line per open file.
        lsof -p "$pid" -F an 2>/dev/null | awk -v dir="$RECORDINGS" '
            /^a/ { writable = ($0 ~ /[wu]/) }
            /^n/ { if (writable && index(substr($0, 2), dir) == 1) found = 1 }
            END  { exit !found }' && return 0
    done
    return 1
}

if recording_in_progress; then
    echo "✗ Recorder is recording; save or discard the recording, then run install.sh again." >&2
    exit 1
fi

./build.sh

if pgrep -xq Recorder; then
    echo "==> quitting the running Recorder"
    osascript -e "quit app id \"$BUNDLE_ID\"" >/dev/null 2>&1 || true
    for _ in $(seq 1 10); do
        pgrep -xq Recorder || break
        sleep 0.5
    done
    if pgrep -xq Recorder; then
        echo "✗ Recorder is still running; quit it and run install.sh again." >&2
        exit 1
    fi
fi

echo "==> installing to $DEST"
rm -rf "$DEST"
ditto Recorder.app "$DEST"
rm -rf Recorder.app

open "$DEST"
echo "done: installed and launched $DEST"
