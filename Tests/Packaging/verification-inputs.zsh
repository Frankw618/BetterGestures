#!/bin/zsh
# Changes to tested scripts or bundled resources invalidate the evidence set.
set -eu
root=${0:A:h:h:h}
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
cd "$fixture"
mkdir -p Sources Tests Support Userscripts bin
cp "$root/Support/verify-build.zsh" "$root/Support/publish-app.swift" "$root/Support/Info.plist" Support/
touch LICENSE Makefile Package.swift Support/helper.swift 'Userscripts/Companion Script.user.js'
cat > bin/make <<'STUB'
#!/bin/sh
if [ "$1" = test-packaging ]; then echo 'changed during tests' >> "$MUTATE_INPUT"; fi
STUB
chmod +x bin/make
for input in Support/helper.swift LICENSE 'Userscripts/Companion Script.user.js'; do
    if PATH="$fixture/bin:$PATH" APP_BUILD_DIR="$fixture/output" MUTATE_INPUT="$input" zsh Support/verify-build.zsh >check.log 2>&1; then
        print -u2 "Verification accepted a change to $input"
        exit 1
    fi
    grep -q 'Inputs changed during verification' check.log || { print -u2 "Untracked verification input: $input"; exit 1; }
done
[[ -z $(find output -name PASS) ]]
print 'OK: changing build or test inputs during verification prevents a passing manifest'
