#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 || ! -d $1 ]]; then
    echo "Usage: $0 /path/to/pyannote-audio/tests/data [trusted-local-git-revision]" >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/meeting-eval.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
revision=
if [[ -n ${2:-} ]]; then
    revision=$(git -C "$root" rev-parse --verify --end-of-options "$2^{commit}")
fi
copy_source() {
    local path="App/Sources/Engine/Analysis/$1"
    if [[ -n $revision ]]; then
        git -C "$root" show "$revision:$path" > "$work/$1"
    else
        cp "$root/$path" "$work/$1"
    fi
}
copy_source SpeakerGrouping.swift
if grep -q SpeechOverlap "$work/SpeakerGrouping.swift"; then copy_source SpeechOverlap.swift; fi
if [[ ${BOUNDARY:-0} == 1 && ( ${FIXED:-0} == 1 || ${RESCAN:-0} == 1 || -n ${CORRECTIONS:-} ) ]]; then
    echo "Run BOUNDARY separately from FIXED, RESCAN and CORRECTIONS." >&2
    exit 2
fi
if [[ ${FIXED:-0} == 1 ]]; then
    if [[ ${RESCAN:-0} == 1 || -n ${CORRECTIONS:-} ]]; then
        echo "Run FIXED separately from RESCAN and CORRECTIONS." >&2
        exit 2
    fi
    copy_source SpeakerCapture.swift
    cp "$here/MeetingWindows.swift" "$work/"
fi
sources=("$work"/*.swift)

cd "$1"
files=(dev0{0,1} tst0{0,1} trñ00 trn0{1..9})
digest=$(cat debug.{development,test,train}.rttm "${files[@]/%/.wav}" | shasum -a 256)
if [[ ${digest%% *} != b5393bfe63568c29a46a340d692c76eb07ed2611055a56d7ee5de98a0cb1f306 ]]; then
    echo "Unexpected meeting fixtures. Check the revision and original line endings." >&2
    exit 1
fi

ffmpeg -version | sed -n "1p"
shasum -a 256 "${sources[@]}" "$here/main.swift"
flags=(-O -whole-module-optimization)
if [[ ${FIXED:-0} == 1 ]]; then flags+=(-D FIXED); fi
if [[ ${RESCAN:-0} == 1 ]]; then flags+=(-D RESCAN); fi
swiftc -module-cache-path "$work/cache" "${flags[@]}" "${sources[@]}" "$here/main.swift" -o "$work/evaluate"
for id in "${files[@]}"; do
    ffmpeg -nostdin -loglevel error -i "$id.wav" -ar 48000 -ac 1 -f f32le "$work/${id/ñ/n}.pcm"
done
"$work/evaluate" "$work"
