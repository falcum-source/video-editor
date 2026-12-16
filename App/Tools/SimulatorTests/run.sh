#!/bin/bash
# Called from App. Both simulators on a Mac use the same architecture and test products.
set -euo pipefail
out="$GITHUB_WORKSPACE/build"
mkdir -p "$out"
args=(-project Editor.xcodeproj -scheme Editor -derivedDataPath "$RUNNER_TEMP/EditorDerived" CODE_SIGNING_ALLOWED=NO)
case "$1" in
  build)
    run=(build-for-testing -destination "id=$UDID")
    ;;
  ipad)
    # These exercises cover docking and controls that a phone never displays.
    run=(test-without-building -destination "id=$IPAD_UDID" -resultBundlePath "$out/iPad.xcresult"
         -only-testing:EditorUITests/WorkspacePresetUITests -only-testing:EditorUITests/StudioWorkspaceTests
         -only-testing:EditorUITests/PanelWorkspaceTests -only-testing:EditorUITests/ProjectBarTests
         -only-testing:EditorUITests/EffectControlsWindowTests
         -only-testing:EditorUITests/GameDialogueUITests
         -only-testing:EditorUITests/DialogueSubjectUITests
         -only-testing:EditorUITests/ProjectBinTests
         -only-testing:EditorUITests/TransportRangeTests/testWideTabletStepsAndTimelineActions
         -only-testing:EditorUITests/AutoCaptionTests)
    ;;
  iphone)
    # Keep the entire phone suite, including every engine test.
    run=(test-without-building -destination "id=$UDID" -resultBundlePath "$out/Editor.xcresult")
    ;;
  *) exit 2 ;;
esac
export NSUnbufferedIO=YES
log="$out/xcodebuild.log"
echo "=== $1 ===" | tee -a "$log"
show='error:|Test [Cc]ase .*(passed|failed)|Test [Ss]uite .*(passed|failed)|[*][*] [A-Z ]+ [*][*]'
xcodebuild "${run[@]}" "${args[@]}" 2>&1 \
  | tee -a "$log" \
  | { grep --line-buffered -E "$show" || true; } \
  || { tail -n 100 "$log"; exit 1; }
