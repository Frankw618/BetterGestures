#!/bin/zsh
# Keep the real keyboard daemon and the Mac's trackpad preferences out of tests.
set -euo pipefail
cd "${0:A:h:h:h}"
work=$(mktemp -d "${TMPDIR:-/tmp}/BetterGestures-UC.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
zsh Support/UniversalControl/build.zsh "$work" --test-reports
xcrun swiftc -swift-version 6 -parse-as-library -warnings-as-errors \
    Sources/BetterGestures/KeyboardBridge.swift Support/UniversalControl/KeyboardDelivery.swift \
    Tests/UniversalControl/KeyboardDeliveryTests.swift -o "$work/delivery-tests"
"$work/delivery-tests"
xcrun clang -fobjc-arc -Os -Wall -Wextra -Werror -framework Foundation -I Support/UniversalControl \
    Support/UniversalControl/NativeDrag.m Tests/UniversalControl/NativeDragFixture.m -o "$work/fixture"
xcrun swiftc -swift-version 6 -parse-as-library -warnings-as-errors \
    Sources/BetterGestures/KeyboardBridge.swift Sources/BetterGestures/NativeDragController.swift \
    Tests/UniversalControl/NativeDragTests.swift -o "$work/tests"
cd "$work"
HOME="$work" CFFIXED_USER_HOME="$work" ./tests
