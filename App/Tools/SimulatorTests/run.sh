#!/bin/bash
# Called from App. Both simulators on a Mac use the same architecture and test products.
set -euo pipefail
out="$GITHUB_WORKSPACE/build"
mkdir -p "$out"
args=(-project Editor.xcodeproj -scheme Editor -derivedDataPath "$RUNNER_TEMP/EditorDerived" CODE_SIGNING_ALLOWED=NO)
# Use the same list to include and exclude these suites. Newly added
# suites still run in the final, unfiltered phone pass.
controls=(AutoCaptionTests BasicColorKeyframeTests CaptionTimingPanelTests ColourGradingTests
          CropEffectTests EditorLayoutTests EffectStackTests ExportScreenTests ExportTextTests
          GalleryTests GradeAdjustmentTests GradeCurveUITests InspectorTests KeyframeGraphTests
          MotionBlurTests PictureLayoutTests SecondaryColourTests SecondaryStackTests TranscriptPanelTests)
case "$1" in
  build)
    run=(build-for-testing -destination "id=$UDID")
    ;;
  layout)
    # Keep the first simulator screenshots available while the rest runs.
    run=(test-without-building -destination "id=$IPAD_UDID" -resultBundlePath "$out/Layout.xcresult"
         -only-testing:EditorUITests/WorkspacePresetUITests
         -only-testing:EditorUITests/EffectControlsWindowTests
         -only-testing:EditorUITests/GameDialogueUITests
         -only-testing:EditorUITests/DialogueSubjectUITests)
    ;;
  ipad)
    # These exercises cover docking and controls that a phone never displays.
    run=(test-without-building -destination "id=$IPAD_UDID" -resultBundlePath "$out/iPad.xcresult"
         -only-testing:EditorUITests/StudioWorkspaceTests
         -only-testing:EditorUITests/PanelWorkspaceTests -only-testing:EditorUITests/ProjectBarTests
         -only-testing:EditorUITests/ProjectBinTests
         -only-testing:EditorUITests/TransportRangeTests/testWideTabletStepsAndTimelineActions
         -only-testing:EditorUITests/SubjectStillUITests
         -only-testing:EditorUITests/CaptionTimingPanelTests/testCaptionExitAtLargeTextInBothOrientations
         -only-testing:EditorUITests/AutoCaptionTests)
    ;;
  engine)
    run=(test-without-building -destination "id=$UDID" -resultBundlePath "$out/Engine.xcresult"
         -only-testing:EditorTests)
    ;;
  controls)
    run=(test-without-building -destination "id=$UDID" -resultBundlePath "$out/Controls.xcresult")
    for suite in "${controls[@]}"; do run+=("-only-testing:EditorUITests/$suite"); done
    ;;
  iphone)
    # Every remaining suite, even if a new target is added.
    run=(test-without-building -destination "id=$UDID" -resultBundlePath "$out/Editor.xcresult"
         -skip-testing:EditorTests)
    for suite in "${controls[@]}"; do run+=("-skip-testing:EditorUITests/$suite"); done
    ;;
  *) exit 2 ;;
esac
if [[ "$1" != build ]]; then
  # Avoid running multiple simulator clones alongside the editor on small
  # hosts. A single stuck test must not consume the entire job's allowance.
  args+=(-parallel-testing-enabled NO -test-timeouts-enabled YES -default-test-execution-time-allowance 600)
fi
export NSUnbufferedIO=YES
log="$out/xcodebuild.log"
echo "=== $1 ===" | tee -a "$log"
df -h "$out"
show='error:|Test [Cc]ase .*(started|passed|failed|skipped)|Test [Ss]uite .*(passed|failed)|[*][*] [A-Z ]+ [*][*]'
xcodebuild "${run[@]}" "${args[@]}" 2>&1 \
  | tee -a "$log" \
  | { grep --line-buffered -E "$show" || true; } \
  || { tail -n 100 "$log"; exit 1; }
