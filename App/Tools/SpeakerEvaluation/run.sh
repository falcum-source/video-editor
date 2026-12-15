#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: $0 /path/to/FSDD/recordings [dev|held|all] [git-revision]" >&2
    exit 2
}

[[ $# -ge 1 && $# -le 3 && -d $1 ]] || usage
case ${2:-dev} in dev|held|all) ;; *) usage ;; esac
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/speaker-eval.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
revision=
if [[ -n ${3:-} ]]; then
    revision=$(git -C "$root" rev-parse --verify --end-of-options "$3^{commit}")
fi

copy_source() {
    local path="App/Sources/Engine/Analysis/$1"
    if [[ -n ${revision:-} ]]; then
        git -C "$root" show "$revision:$path" > "$work/$1"
    else
        cp "$root/$path" "$work/$1"
    fi
}

copy_source SpeakerGrouping.swift
if grep -q SpeechOverlap "$work/SpeakerGrouping.swift"; then copy_source SpeechOverlap.swift; fi
flags=(-O)
if [[ ${MIC_TEST:-0} == 1 ]]; then
    copy_source SpeakerCapture.swift
    flags=(-O -D MICROPHONES)
fi
swiftc "${flags[@]}" -whole-module-optimization "$work"/*.swift "$here/main.swift" -o "$work/evaluate"
"$work/evaluate" "$1" "${2:-dev}"
