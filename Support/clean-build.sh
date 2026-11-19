#!/bin/zsh
# Let SwiftPM own cleanup and locking inside its cache. Build outputs also contain
# independent releases, rollbacks, validation evidence and user files.
set -euo pipefail
cd "${0:A:h:h}"
[[ -e .build || -L .build ]] || exit 0
if [[ -L .build || ! -d .build || -L .build/CACHEDIR.TAG ]] ||
   ! grep -Fqx 'Signature: 8a477f597d28d172789f06886806bc55' .build/CACHEDIR.TAG 2>/dev/null ||
   ! grep -Fq '(Swift Package Manager)' .build/CACHEDIR.TAG; then
    print -u2 'Keeping unrecognized .build directory.'
    exit 0
fi
# SwiftPM clean removes unknown top-level entries. Leave the cache intact if a
# user has added a file or a newer toolchain has introduced an unfamiliar layout.
for entry in .build/*(DN); do
    case ${entry:t} in
        CACHEDIR.TAG|.lock|.buildSystem_debug|.buildSystem_release|artifacts|checkouts|repositories|workspace-state.json|plugins|out|apple|arm64-apple-macosx|x86_64-apple-macosx|debug|release|build.db|build.db-*|debug.yaml|release.yaml|manifest.db|manifest.pif) ;;
        *) print -u2 "Keeping .build with unrecognized entry: ${entry:t}"; exit 0 ;;
    esac
done
swift package clean
