#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "Usage: [MIC_TEST=1|quiet|stereo] $0 /path/to/FSDD/recordings [dev|held|all] [git-revision]" >&2
    exit 2
}

[[ $# -ge 1 && $# -le 3 && -d $1 ]] || usage
case ${2:-dev} in dev|held|all) ;; *) usage ;; esac
case ${MIC_TEST:-0} in 0|1|quiet|stereo) ;; *) usage ;; esac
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
if [[ ${MIC_TEST:-0} != 0 ]]; then
    copy_source SpeakerCapture.swift
    flags+=(-D MICROPHONES)
    if [[ $MIC_TEST == quiet ]]; then flags+=(-D QUIET_OVERLAP); fi
    if [[ $MIC_TEST == stereo ]]; then flags+=(-D STEREO_TEST); fi
fi
swiftc "${flags[@]}" -whole-module-optimization "$work"/*.swift "$here/main.swift" -o "$work/evaluate"
if [[ ${MIC_TEST:-0} == stereo ]]; then
    for percent in 6 20; do
        for route in downmix split; do
            "$work/evaluate" "$1" "${2:-dev}" "$percent" "$route"
        done
    done
else
    "$work/evaluate" "$1" "${2:-dev}"
fi
