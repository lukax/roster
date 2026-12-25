# Contributing to Roster

Fork the repository, create a branch from `main`, and follow [Install from source](README.md#install-from-source) on an Apple Silicon Mac. The installer replaces the copy in `~/Applications`; stop managed models and quit Roster first. For a local build that leaves your installed copy alone, run `CODESIGN_IDENTITY=- ./install.sh --package-only`. Use `export CODESIGN_IDENTITY=-` for subsequent local commands if you don’t have an Apple signing identity.

## Test your change

Run the checks that exercise the behavior you changed. For model start, stop, or status changes, use:

```sh
(cd tests && python3 -m unittest test_lifecycle test_status)
```

For the unified API and client connections, run `sh tests/check-model-connections.sh`. It uses loopback fixture workers and temporary client homes. Put `omp` and `opencode` on `PATH` to exercise the real clients; the runner reports either one as skipped if absent.

For popover changes, install with `./install.sh --no-open`, open Roster, and start a model. From the checkout, run `sh tests/check-panel.sh MODEL_ID PORT OUTPUT_DIRECTORY`, substituting the running model’s ID, its loopback port, and a temporary directory for screenshots. The check sends a chat message.

For the optional Computer Use benchmark, start a vision model and run `sh tests/check-inference-settings.sh --computer-use PORT splash 4` (use `llama` for llama.cpp). Each pair compares labels alone with labels plus screenshots against a separate Roster panel with test data. Four pairs cover empty and populated chat, 8K and 16K contexts, and Vision on and off. The target exposes only its own AppKit controls and images, without macOS privacy grants. The harness approves only the expected navigation or test transparency switch and checks the result; missed prerequisites are staged separately. Compare the action counts and median response times, and review the printed Guide answers alongside their field scores. Model scores vary; missing or ambiguous controls and failed presses fail the check.

After changing the bundled llama.cpp version, run `python3 tests/test_packaging.py`. With a patched source build installed and a local Qwen4 GGUF, `sh tests/check-qwen4-runtime.sh /path/to/first-shard.gguf` loads the actual vocabulary with the installed library and round-trips text without allocating the model weights.

Portable source builds need full Xcode with the macOS 26.4+ SDK and Metal toolchain. `./install.sh --package-only` builds the release archive without replacing your app; add `--offline` once the pinned llama.cpp and Splash inputs are cached. Splash uses Xcode's Python at build time only. The release recovery installer needs neither Python nor Xcode. `sh tests/check-runtime-tool.sh` checks Mach-O staging and the Web UI inventory.

For the MLX worker, build with `sh packaging/build-mlx-worker.sh`, then run the offline test on a Mac with Metal:

```sh
xcrun swiftc -parse-as-library tests/test_mlx_worker.swift -o "$TMPDIR/test-mlx-worker"
"$TMPDIR/test-mlx-worker" "$HOME/Library/Caches/LocalModels-build/mlx-worker-arm64/mlx-worker"
```

Keep application Swift in the owning feature directory under `src/` and tests in `tests/`. Declare new sources in `scripts/sources.sh`; use `app_library_sources` for tests that provide their own entry point. Run `sh scripts/check-architecture.sh` for architecture changes. The [architecture map](governance/PROGRESS.md) describes ownership.

## Commit messages

Write commits as [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/): `<type>[optional scope]: <description>`, for example `feat(chat): show decode rate while generating` or `fix(packaging): keep the DMG window size`. Use `feat` for user-visible features, `fix` for bug fixes, and `docs`, `refactor`, `test`, `build`, `ci` or `chore` for everything else. Mark a breaking change with `!` after the type or a `BREAKING CHANGE:` footer. Keep the description in the imperative mood, lowercase, without a trailing period.

## Submit a change or report a bug

Describe what changed, the user-visible result, and which checks you ran. For a bug report, include the app and macOS versions, Mac chip, steps to reproduce, and expected versus actual behavior. Use a synthetic prompt or file when sharing screenshots. Redact credentials, personal paths, chat text and identifying model names from logs. Do not attach model weights, signing materials or a host recovery archive.
