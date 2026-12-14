#!/bin/zsh
# The upstream library is header-only. Build from pinned Git objects, never
# from an editable dependency checkout or an installed privileged binary.
set -euo pipefail
cd "${0:A:h:h:h}"
work=$1
shift
root=Support/UniversalControl
revision=a4477caeb2f02fedb3cdc0b1e5b01cd85ecc8f44
cache="$PWD/build.noindex/dependencies/Karabiner-8.9.0"
if [[ ! -d "$cache/.git" ]]; then
    mkdir -p "${cache:h}"
    git clone --filter=blob:none --depth 1 --no-checkout --branch v8.9.0 \
        https://github.com/pqrs-org/Karabiner-DriverKit-VirtualHIDDevice.git "$cache"
    git -C "$cache" sparse-checkout set --no-cone /include/ /vendor/vendor/include/ /vendor/vendor/src/pqrs/osx/autorelease_pool/ /LICENSE.md
    git -C "$cache" checkout --detach --quiet "$revision"
fi
export GIT_NO_LAZY_FETCH=1
[[ $(git -C "$cache" rev-parse 'v8.9.0^{commit}') == "$revision" ]] || { print -u2 'Wrong Karabiner client version'; exit 1; }
sources="$work/client"
mkdir -p "$sources"
pool=vendor/vendor/src/pqrs/osx/autorelease_pool/PQRSOSXAutoreleasePoolImpl.m
for dir in include vendor/vendor/include vendor/vendor/src/pqrs/osx/autorelease_pool; do
    mkdir -p "$sources/$dir"
    git -C "$cache" --no-replace-objects archive "$revision:$dir" | tar -xf - -C "$sources/$dir"
done
git -C "$cache" --no-replace-objects show "$revision:LICENSE.md" > "$sources/LICENSE.md"
print "Karabiner-DriverKit-VirtualHIDDevice $revision"
typeset -a binaries dragBinaries
reports=0
if [[ $# == 1 && $1 == --test-reports ]]; then
    reports=1
    set -- "$(uname -m)"
fi
for arch in "$@"; do
    flags=(-arch "$arch" -mmacosx-version-min=15.0 -Os -Wall -Werror
        -isystem "$sources/include" -isystem "$sources/vendor/vendor/include")
    xcrun clang "${flags[@]}" -fno-objc-arc -c "$sources/$pool" -o "$work/pool-$arch.o"
    if (( reports )); then
        # Same pinned headers and chord() implementation as the signed helper.
        xcrun clang++ "${flags[@]}" -std=c++23 -UNDEBUG Tests/UniversalControl/ReportTests.cpp \
            "$work/pool-$arch.o" -framework Foundation -framework IOKit -framework CoreGraphics -o "$work/report-tests"
        "$work/report-tests"
        exit 0
    fi
    xcrun clang++ "${flags[@]}" -std=c++23 -c "$root/KeyboardClient.cpp" -o "$work/client-$arch.o"
    xcrun swiftc -O -swift-version 6 -warnings-as-errors -parse-as-library -target "$arch-apple-macosx15.0" \
        -import-objc-header "$root/KeyboardClient.h" "$root/KeyboardService.swift" "$root/KeyboardDelivery.swift" \
        Sources/BetterGestures/KeyboardBridge.swift "$work/client-$arch.o" "$work/pool-$arch.o" \
        -lc++ -framework CoreGraphics -o "$work/keyboard-$arch"
    binaries+=("$work/keyboard-$arch")
    xcrun clang -arch "$arch" -mmacosx-version-min=15.0 -fobjc-arc -Os -Wall -Wextra -Werror \
        -framework Foundation "$root/NativeDrag.m" "$root/NativeDragPlatform.m" -o "$work/drag-$arch"
    dragBinaries+=("$work/drag-$arch")
done
xcrun lipo -create "${binaries[@]}" -output "$work/BetterGesturesKeyboard"
xcrun lipo -create "${dragBinaries[@]}" -output "$work/BetterGesturesDrag"
