# Finder Quick Look acceptance

This trial compares the build 31 routing code at commit `81af6f9677eec061e9a7d8a78a90bdef77f52f2c` with the routing code used to build a signed candidate. Each version opens the same two system samples in Finder Quick Look and sends ⌘W from five supplied coordinates.

| File | Positions |
| --- | --- |
| `article.pdf` | Page center, upper page, title bar, left edge |
| `README.txt` | Text center |

## Build the trial without opening Finder

From the repository root, run the following command with a fresh evidence directory.

```sh
mkdir -p build.noindex/validation
run_root=$(mktemp -d "$PWD/build.noindex/validation/finder.XXXXXXXX")
prepared="$run_root/quick-look"
ruby Support/QuickLookAcceptance/build.rb "$prepared"
```

The builder snapshots the production sources, fixture, shared sender restrictions, original digests, compiler input digests and executable SHA-256 for each version. The candidate manifest identifies the checkout commit and the digest of the actual working-tree inputs. Each copy of the two samples comes from the system Bash and Vim documentation. The manifest records their source paths and SHA-256 digests. Compilation requires Xcode with Swift 6, Ruby and Git. The builder exclusively creates its output directory and preserves a partial build on failure.

## Run on an available desktop

Use an English-language Finder session with the **File** menu, **Quick Look** command and a Finder-owned accessibility window with subrole **Quick Look**. The preview must show the sample filename and **Open with Preview** for PDF or **Open with TextEdit** for text. The required source files are `/usr/share/doc/bash/article.pdf` and a system `/usr/share/vim/vim*/compiler/README.txt`. The runner needs an existing Accessibility and event-posting grant, a visible desktop, released keyboard modifiers and an idle Finder without an open Quick Look panel. Give the trial exclusive use of the foreground through both variants.

After a successful `make verify`, supply its specific verification directory. For example, from the repository root with the two variables set to the prepared package and the passing `verify.*` directory, run:

```sh
ruby "$prepared/fixture/Support/QuickLookAcceptance/run.rb" "$prepared" "$verified"
```

The runner checks the signed app's identity by verifying its code signature and recorded executable digest. It checks the candidate routing inputs and fixture against the same build's stable verification manifests. It runs the baseline first, then the candidate. Each creates a dedicated Finder sample window, confirms its owner and the identity of the Quick Look panel, and observes what happens to both after ⌘W. The helper closes its own test windows and restores the prior foreground application. An unverified preview is preserved for inspection.

## Results and replay

The default evidence directory is `$prepared/run`. A pass requires one production AppKit hit and four ordered events posted to Finder. Build 31 also requires exactly one system-focus read. The candidate records the reads used to capture the original window and validate the target, and must identify the already-focused preview. To confirm closure, the helper checks two consecutive complete Finder window inventories with the same window IDs and Quick Look classifications. The preview's number must have disappeared while its underlying browser and every original Finder window remain. An unreadable inventory restarts the check. A deadline bounds each wait.

After each variant starts using Finder, its helper attempts to close the verified sample panel and browser, restore the original foreground app, and write a cleanup record. An unverified panel or browser stays open. If a trial and its cleanup both fail, the record preserves the trial error and the cleanup errors. A failed baseline stops the run before the candidate starts.

Both versions call the production `ShortcutSender.capture` entry point. The candidate compiles its routing sources byte-for-byte and links `FixtureRoutingPlatform.swift` to supply the measured coordinate, restrict event posting to the verified sample, and observe the production hit and focus queries. Its manifest retains the app's system binding for comparison. The pinned build 31 uses the archived Ruby adapter and its original event type. The Quick Look region's AX role and window relationships are observed independently. Finder's actual panel closure is the user-visible delivery check. Dispatch times include the fixture's extra identity checks. Use the controlled receiver for timing comparisons. A physical TipTap is a separate acceptance step.

To replay the compiled pair with the same signed verification inputs, supply a new directory as the third argument. Successful and failed runs both retain their evidence. The runner refuses an existing destination.

```sh
ruby "$prepared/fixture/Support/QuickLookAcceptance/run.rb" "$prepared" "$verified" "$new_run_directory"
```
