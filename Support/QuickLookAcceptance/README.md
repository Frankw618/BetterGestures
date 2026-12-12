# Finder Quick Look acceptance

This trial compares the build 31 routing code at Git commit
`81af6f9677eec061e9a7d8a78a90bdef77f52f2c` with a signed candidate's routing code.
Build 31 is the only baseline here. Each version opens copies of the same two system
samples in Finder Quick Look and sends ⌘W from five supplied coordinates.

| File | Positions |
| --- | --- |
| `article.pdf` | Page center, upper page, title bar, left edge |
| `README.txt` | Text center |

**Build 56 coverage.** The offline builder tests
passed for `df566b4`. Its desktop checks
covered signed startup and five binding cases in the close and return fixture.
The subsequent Finder trial
used build 56’s original fixture, verified input manifest and signed app. It passed all five
positions with Finder in front. The build 54 observations
remain separate. Paths under
`build.noindex/` refer to local evidence outside Git.

## Build the trial without opening Finder

Use Xcode with Swift 6, Ruby and a checkout containing the build 31 commit. The builder
copies `/usr/share/doc/bash/article.pdf` and the last sorted match for
`/usr/share/vim/vim*/compiler/README.txt`. Run from the repository root and keep this
shell open for the steps below.

```sh
mkdir -p build.noindex/validation &&
quick_root=$(mktemp -d "$PWD/build.noindex/validation/finder.XXXXXXXX") &&
quick_package="$quick_root/quick-look" &&
ruby Support/QuickLookAcceptance/build.rb "$quick_package"
```

The builder creates a new package and preserves partial output on failure. Its
`baseline-inputs.json` and `candidate-inputs.json` record original sources, compiled
source hashes, fixture hashes, sample paths and hashes, and the two FinderTrial executable
hashes. The candidate uses the working tree. Its manifest records both HEAD and the
digest of the actual inputs, including local edits.

## Verify the signed candidate

The runner requires the **full** `make verify` directory. If you already have matching
evidence, set `verified` to the exact `<APP_BUILD_DIR>/validation/build-<number>/verify.*`
directory printed by that run. Keep the signed app at the absolute path recorded in
`executable.sha256`. An offline `make verify-build` produces only `BUILD-PASS` and cannot
satisfy this check.

For a fresh verification, get permission for the [signed startup check](../../README.md#signed-startup-check).
It launches the candidate with the existing configuration and needs enabled gestures, a
connected trackpad and Accessibility access. The command below assumes no listener is
running. If explicitly authorized to pause and reopen the daily listener, add
`VERIFY_RESTART_DAILY=1` to the `make verify` command. Otherwise an existing listener
stops the startup check.

```sh
app_output="${quick_root:?Prepare the Quick Look package first}/app" &&
make verify APP_BUILD_DIR="$app_output" &&
pass_file=$(find "$app_output/validation" -type f -path '*/verify.*/PASS' -print) &&
test -f "$pass_file" &&
verified=${pass_file%/PASS}
```

Use a fresh output directory for this example so it selects one passing run. If multiple
passes exist, set `verified` explicitly. Keep the source and fixture snapshots unchanged
between the two builds. The runner compares every fixture digest, including this README,
and the candidate routing inputs with the verified app's matching before/after manifests.
It also checks the app signature, executable digest, helper digests and package sample hashes.

## Run with permission to use Finder

This step opens real Finder windows, changes focus and sends ⌘W to Finder. Use an idle,
visible desktop and leave the keyboard and trackpad alone until both variants finish.
Release modifiers and turn off Caps Lock first. Start with Finder in the foreground on the
test desktop when possible. In the build 56 follow-up, a sample browser that was absent
from a background inventory reappeared when Finder came forward. After each run, bring
Finder to the front and check for sample browsers named by the package’s `sampleFolder`.
Resolve any leftover sample window before another attempt, preserving unrelated windows. Each helper checks Accessibility and event
posting access without requesting a permission dialog.

Use an English-language Finder session with the **File** menu, **Quick Look** command
and a Finder-owned accessibility window with subrole **Quick Look**. Close any existing
Quick Look panel before starting. The preview must expose the sample filename and
**Open with Preview** for PDF or **Open with TextEdit** for text.

```sh
ruby "${quick_package:?Set the prepared package path}/fixture/Support/QuickLookAcceptance/run.rb" \
  "$quick_package" "${verified:?Set the full verification directory}"
```

The runner starts the baseline first and stops if it fails. Each variant creates a dedicated
sample browser in Finder, verifies the panel and its owner, and checks the effect of ⌘W.

## Results and replay

The default evidence directory is `$quick_package/run`. Check `verified-candidate.json`,
`baseline-results.json`, `candidate-results.json` and both `*-cleanup.json` files. A
successful run has five passing observations per variant and no cleanup errors. The
Finder trial writes no separate `PASS` marker. A manifest or signature mismatch can
stop the runner before it creates a run directory.

Each observation requires one production AppKit hit and four ordered events posted to
Finder. Build 31 requires exactly one system-focus read and the `sent` outcome. The
candidate requires at least one such read and `close.alreadyFocused`. Two consecutive
complete Finder inventories must agree on window IDs and Quick Look classifications.
The preview must disappear while the underlying browser and every original Finder
window remain. An unreadable inventory breaks the streak. Each wait has a deadline.

After using Finder, each helper attempts to close only verified sample windows. It leaves
unidentified windows open for inspection. If Finder still owns the foreground, the helper
can reactivate the original app. Failure to confirm that app's return counts as a cleanup
error. The cleanup record retains both trial and cleanup errors when both occur.

Both variants enter `ShortcutSender.capture` after recognition. The candidate links
`FixtureRoutingPlatform.swift` in place of the saved system binding and compiles the
routing sources unchanged. Build 31 uses the saved Ruby adapter and its original event
shim. Use [the controlled receiver](../FocusAcceptance/README.md) for timing comparisons.
Finder dispatch times include extra sample identity checks. Physical TipTaps require
separate testing.

To repeat a trial, use its saved runner, helpers, sample copies and original verification
inputs. The package lock covers all its runs. Wait for each run to finish before starting
another. The optional third argument must name a directory that does not yet exist.

```sh
repeat_root=$(mktemp -d "${quick_package:?Set the prepared package path}/repeat.XXXXXXXX") &&
ruby "$quick_package/fixture/Support/QuickLookAcceptance/run.rb" "$quick_package" \
  "${verified:?Set the full verification directory}" "$repeat_root/run"
```

Keep historical packages paired with their original manifests. Rebuilding from today's
HEAD or editing a fixture changes the inputs. Prepare a new package and matching
verification evidence for the new comparison.
