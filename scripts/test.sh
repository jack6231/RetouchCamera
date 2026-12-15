#!/usr/bin/env bash
# 跑 RetouchCameraTests 单元测试
#
# 用法：
#   ./scripts/test.sh                          在模拟器上跑全部测试
#   ./scripts/test.sh FocusBracketingTests     只跑某个测试套件
set -uo pipefail

cd "$(dirname "$0")/.."

DESTINATION="${RC_TEST_DESTINATION:-}"
if [[ -z "$DESTINATION" ]]; then
    UDID=$(xcrun simctl list devices available | grep -E '^\s+iPhone.*\(Booted\)' | head -1 | grep -oE '[0-9A-F-]{36}')
    [[ -z "$UDID" ]] && UDID=$(xcrun simctl list devices available | awk '/^-- iOS/ { seen = 0 } /^[ \t]+iPhone/ && !seen { last = $0; seen = 1 } END { print last }' | grep -oE '[0-9A-F-]{36}')
    if [[ -z "$UDID" ]]; then
        echo "找不到可用的 iPhone 模拟器" >&2
        exit 1
    fi
    DESTINATION="platform=iOS Simulator,id=$UDID"
fi

RESULT="${RC_TEST_RESULT:-$(mktemp -d -t retouchcamera-ios-test)/result.xcresult}"
BUNDLE_ID="${RC_TEST_BUNDLE_ID:-local.retouchcamera.test}"
ONLY=()
[[ -n "${1:-}" ]] && ONLY=(-only-testing "RetouchCameraTests/$1")

SPM_FLAGS=()
if [[ -d "../RetouchStudio-iOS/build/DerivedData/SourcePackages" ]]; then
    SPM_FLAGS=(-clonedSourcePackagesDirPath "../RetouchStudio-iOS/build/DerivedData/SourcePackages" -disableAutomaticPackageResolution)
fi

echo "目标：${DESTINATION}，包名：${BUNDLE_ID}"
xcodebuild test -project RetouchCamera.xcodeproj -scheme RetouchCamera -destination "$DESTINATION" \
    -derivedDataPath build/DerivedData \
    ${SPM_FLAGS[@]+"${SPM_FLAGS[@]}"} \
    RC_BUNDLE_ID="$BUNDLE_ID" -resultBundlePath "$RESULT" ${ONLY[@]+"${ONLY[@]}"} 2>&1 \
    | grep -E '^(✔|✘|􀢄|Test run|Test Suite|Test Case|.*error:|\*\* TEST)'
STATUS=${PIPESTATUS[0]}
echo "结果包：$RESULT"
exit "$STATUS"
