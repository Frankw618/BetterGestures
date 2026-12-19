# Maintaining TrackpadGestures

Before changing behavior, check [BetterGestures](https://github.com/ozberkdicle/BetterGestures) commits and releases against the v1.1 base and changes already incorporated here. Keep local gesture mappings and focus checks intact. Credit the upstream commit for any code you reuse and test the affected behavior.

Use a full clone for the historical comparison fixtures. Keep the Git revisions in the builders and their tests consistent. Check the [validation guide](docs/validation.md) before running desktop trials. Keep raw captures, diagnostics, settings, signed packages and machine-specific verification records out of Git.

Preserve the last complete, validly signed, distinct installation for rollback. Reinstalling identical contents must leave it intact. Never choose an archived candidate as a new rollback version automatically. After an authorized install or rollback, check the complete installed bundle, running version and backup.
