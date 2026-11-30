# Contributing to Roster

Fork the repository, create a branch from `main`, and follow [Install from source](README.md#install-from-source) on an Apple Silicon Mac. The installer replaces the copy in `~/Applications`; stop managed models and quit Roster first. For a build that leaves your installed copy alone, run `./install.sh --package-only`.

## Test your change

Run the checks that exercise the behavior you changed. For model start, stop, or status changes, use:

```sh
(cd tests && python3 -m unittest test_lifecycle test_status)
```

For popover changes, install with `./install.sh --no-open`, open Roster, and start a model. From the checkout, run `sh tests/check-panel.sh MODEL_ID PORT OUTPUT_DIRECTORY`, substituting the running model’s ID, its loopback port, and a temporary directory for screenshots. The check sends a chat message.

Declare new root Swift files in `scripts/sources.sh`. Run `sh scripts/check-architecture.sh` for architecture changes. The [architecture map](governance/PROGRESS.md) explains module ownership.

## Submit a change or report a bug

Describe what changed, the user-visible result, and which checks you ran. For a bug report, include the app and macOS versions, Mac chip, steps to reproduce, and expected versus actual behavior. Use a synthetic prompt or file when sharing screenshots. Redact credentials, personal paths, chat text and identifying model names from logs. Do not attach model weights, signing materials or a host recovery archive.
