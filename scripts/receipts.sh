#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product IsolatedSend
bin="$(swift build --show-bin-path)/IsolatedSend"
run=$(uuidgen)
root="$HOME/Library/Application Support/ResumeMacLab0411/$run"
echo "$root"
"$bin" receipts "$run"
# The sending process has exited. Restart a separately signed copy in read-only mode.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp "$bin" "$tmp/reader"
codesign -f -s - -i local.isolated.readback "$tmp/reader"
codesign --verify --strict "$tmp/reader"
check() {
    local output
    output=$("$tmp/reader" recover "$run")
    echo "$output"
    grep -Fxq "delivered started attempts=1" <<<"$output"
    grep -Fxq "failed failed attempts=1" <<<"$output"
    grep -Fxq "unrelated unknown attempts=1" <<<"$output"
    grep -Fxq "timeout $1 attempts=1" <<<"$output"
}
printf disconnect > "$root/timeout/mock-phase"
check unknown
printf started > "$root/timeout/mock-phase"
check started
check started
