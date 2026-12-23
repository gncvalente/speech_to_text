#!/bin/sh
# Use Launch Services, like make run. Executing Contents/MacOS directly can
# attribute privacy checks to the invoking terminal/agent instead of this app.
set -eu

bundle=$1
mode=$2
case "$mode" in
    --diagnose-permissions|--check-paste) ;;
    *) printf 'Unknown diagnostic: %s\n' "$mode" >&2; exit 2 ;;
esac

diagnostic_dir=$(mktemp -d "${TMPDIR:-/tmp}/speechtotext-diagnostic.XXXXXX")
output="$diagnostic_dir/stdout"
errors="$diagnostic_dir/stderr"
trap 'rm -f "$output" "$errors"; rmdir "$diagnostic_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
: > "$output"
: > "$errors"

# Diagnostics exit before creating the normal app composition, so a separate
# instance here does not register hotkeys, record audio, or open the database.
# open -W can miss a process that exits quickly and does not return its exit
# status. Wait for the diagnostic's explicit result instead.
open -g -n --stdout "$output" --stderr "$errors" "$bundle" --args "$mode"
attempt=0
while [ "$attempt" -lt 150 ]; do
    if grep -q '^FAIL:' "$output"; then
        cat "$output"
        cat "$errors" >&2
        exit 1
    fi
    if { [ "$mode" = --diagnose-permissions ] && grep -q '^accessibility=true event-posting=true$' "$output"; } ||
       { [ "$mode" = --check-paste ] && grep -q '^PASS:' "$output"; }; then
        cat "$output"
        cat "$errors" >&2
        exit 0
    fi
    sleep 0.1
    attempt=$((attempt + 1))
done
cat "$output"
cat "$errors" >&2
printf 'FAIL: no diagnostic result within 15 seconds; check whether macOS displayed a dialog.\n' >&2
exit 1
