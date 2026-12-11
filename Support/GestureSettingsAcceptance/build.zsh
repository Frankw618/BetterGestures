#!/bin/zsh
# Compile the isolated window only. Run the printed command separately for desktop acceptance.
set -eu
root=${0:A:h:h:h}
out=${1:?Usage: zsh build.zsh NEW_BUILD_DIRECTORY}
mkdir -- "$out"
out=${out:A}
cd "$root"
inputs=(Sources/GestureCore/*.swift Sources/BetterGestures/{ConfigStore,GestureConfigEditor,UI/GestureCatalog,UI/ShortcutField,UI/KeyGlyphs}.swift
        Support/GestureSettingsAcceptance/{Controls.h,Controls.m,Window.swift,build.zsh})
for file in "${inputs[@]}"; do
    mkdir -p "$out/inputs/${file:h}"
    cp "$file" "$out/inputs/$file"
done
cd "$out/inputs"
shasum -a 256 "${inputs[@]}" > "$out/inputs.sha256"
root=$PWD
swiftc=(xcrun swiftc -swift-version 6 -parse-as-library -module-cache-path "$out/module-cache")
"${swiftc[@]}" -emit-module -emit-library -static -module-name GestureCore \
    -emit-module-path "$out/GestureCore.swiftmodule" "$root"/Sources/GestureCore/*.swift -o "$out/libGestureCore.a"
xcrun clang -fobjc-arc -fmodules -fmodules-cache-path="$out/module-cache" -c \
    "$root/Support/GestureSettingsAcceptance/Controls.m" -o "$out/Controls.o"
"${swiftc[@]}" -I "$out" -L "$out" -lGestureCore \
    -import-objc-header "$root/Support/GestureSettingsAcceptance/Controls.h" "$out/Controls.o" \
    "$root"/Sources/BetterGestures/{ConfigStore,GestureConfigEditor,UI/GestureCatalog,UI/ShortcutField,UI/KeyGlyphs}.swift \
    "$root/Support/GestureSettingsAcceptance/Window.swift" -o "$out/GestureSettingsAcceptance"
print -r -- "Run $out/GestureSettingsAcceptance to exercise one isolated window."
