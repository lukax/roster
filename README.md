# Roster

**Add local LLMs to your roster.** Roster is a macOS menu bar app for running GGUF language models on your Mac. It bundles llama.cpp for native chat and a loopback API. Model weights are not included.

[Install the app](#install-from-a-release) · [Build from source](#install-from-source) · [Contribute](CONTRIBUTING.md)

## Install from a release

Download the Apple Silicon DMG from [Releases](https://github.com/lukax/roster/releases), open it, and copy **Roster.app** to `~/Applications` (create the folder if needed). Eject the image and launch the installed copy. Quit the app and stop running models before replacing an existing installation.

Maintainers: push a `vX.Y.Z` tag to build and publish its DMG, or run **macOS release** manually with an existing tag to rebuild it. The workflow uses the portable app build, not this Mac’s installed runtime. By default the app is ad-hoc signed, not notarized. For Developer ID signing set `APPLE_CERTIFICATE_P12` (base64) and `APPLE_CERTIFICATE_PASSWORD`; for notarization also set `APPLE_API_KEY_P8` (PEM text), `APPLE_API_KEY_ID`, and `APPLE_API_ISSUER` as Actions secrets. The DMG opens a Finder window with an Applications shortcut for drag-and-drop installation.

To release from a Mac instead, store notarization credentials once with `xcrun notarytool store-credentials roster-notary --key AuthKey_KEYID.p8 --key-id KEYID --issuer ISSUER_ID`, then run `APP_VERSION=X.Y.Z CODESIGN_IDENTITY='Developer ID Application: …' ./install.sh --package-only` followed by `CODESIGN_IDENTITY=… NOTARY_PROFILE=roster-notary bash packaging/release-dmg.sh X.Y.Z`. The script fails unless Apple accepts both the app and the DMG, then staples the tickets.

## Install from source

Use an **Apple Silicon Mac (M1 or later) running macOS 14 Sonoma or newer**. Intel Macs are not supported. The source build needs current Xcode Command Line Tools (or Xcode), including `xcrun`, Swift, Clang, the macOS SDK and `/usr/bin/python3`. If the tools are missing, run `xcode-select --install` and finish the installation before continuing.

Download and extract a trusted copy of this repository, or clone it. In Terminal, open the directory containing [install.sh](install.sh) and run:

```sh
./install.sh
```

On a clean Mac, leave the internet connected: the installer fetches a pinned llama.cpp runtime or its build inputs. Node.js with `npm` is needed **only to build the patched runtime**, which supports per-model capability overrides. If that build is unavailable, the installer falls back to a checksum-verified upstream binary without those overrides. You do not need Homebrew or a separate llama.cpp installation.

The installer builds and verifies `~/Applications/Roster.app` and opens it. Click the rooster in the menu bar. Use `./install.sh --no-open` to install without launching. When replacing an installation, stop running models and quit the app first.

## Run your first model

1. Click the menu bar icon and open **Add model**. Choose a recommended model that fits your Mac’s memory budget, or search the Hugging Face catalog. Review the GGUF file and download size before confirming; leave enough free disk space for all shards. Public models do not require a hosted AI account.
2. Already have weights? In **Add model → Scan for local models…**, choose a folder in the macOS access dialog. The app indexes complete GGUFs in that folder and its subfolders without copying weights. Keep the folder mounted and all parts of a split model together. Remove the folder in **Add from Mac** to stop indexing it; this does not delete files. To copy one model instead, drop its GGUF in **Add from Mac** and choose **Copy to library**.
3. In the library, check the start estimate and click a stopped model to start it. Click a serving model to chat. **Settings → Model settings** lists each model’s server controls and Workspace folder. **Chat → … → Model settings** shows tool access for that chat; Back returns to your draft. General chat can fetch public HTTPS URLs but cannot read or create Workspace files. Workspace can read its approved folder and, after opt-in, request a new `.txt` or `.md` file for your approval. **Advanced → API capabilities** changes what the server advertises, not those permissions. Local chat and inference work offline.

**Model settings → Port** defaults to Automatic. Each launch tries loopback port 8091, then 8092 and up, skipping occupied and reserved ports. No administrator privileges are needed. Choose Custom (1024–65535) for clients that need a fixed URL. A collision never stops the other listener; choose **Use available port** to return to Automatic. Applying a port change to a registered model requires restart confirmation. Copy the API URL once the model is serving.

**Settings → Sleep idle models** unloads a managed model after 15 minutes without requests by default. Choose a different timeout or Never; changes apply on the next model start. Sleep keeps the local endpoint available so sending a message loads the model again. Stop ends the server instead.

The status bar combines available RAM and estimated GPU headroom. When the rounded values match it shows one value; otherwise it shows RAM first and GPU second. They share physical memory, but the GPU also has a working-set limit.

Managed downloads and imports live under `~/Models`. A **model folder** supplies weights; a **shared folder** gives one model’s Workspace read-only access to documents. Configure or revoke access in that model’s **Workspace folder** settings. The default Workspace folder is `~/Models/shared`; general chat does not inherit that access.

## Offline install and recovery

If a required check fails, open **Settings → Local services**. Expand the affected component to see the cause, copy the report or run the check again. Model controls stay blocked while required checks fail; the settings panel and offline recovery remain accessible.

**Reinstall without building:** A successful installation saves a recovery kit. Stop the models, quit Roster, then run:

```sh
"$HOME/Library/Application Support/Local Models/Recovery/restore.command"
```

The kit reinstalls the verified app and bundled runtime without the source checkout, compiler or internet. To install on a compatible Mac from a trusted portable ZIP instead, run the following from the source checkout (no compiler required):

```sh
./install.sh --restore "/path/to/Local Models-macOS-arm64.zip"
```

Back up the recovery kit **and** `~/Models` separately. The ZIP does not contain your weights or library registry. For offline recovery, restore the entire `~/Models` tree, including `LocalModels/installed` and all GGUF shards; separately back up any model folders indexed in place.

**Build without downloading:** `./install.sh --offline` still compiles the app. It requires the build tools and an already populated `~/Library/Caches/LocalModels-build` containing the patched runtime or the pinned upstream archive specified in [bundle-runtime.sh](packaging/bundle-runtime.sh). An empty cache is not enough. `./install.sh --reuse-installed-runtime` instead reuses a verified installed app’s runtime; it is not a first-install option and produces a host-specific package targeting this Mac’s macOS version.

## Packaging and trust

Run `./install.sh --package-only` to create `dist/Local Models-macOS-arm64.zip` without installing or opening the app. With `--reuse-installed-runtime`, the output is `dist/Local Models-this-Mac.zip`, not the portable distribution. The installer signs ad hoc by default and verifies the extracted ZIP. That checks integrity, **not publisher identity**: restore only archives from sources you trust. `CODESIGN_IDENTITY` can select a signing identity, but the script does not notarize or staple packages. A downloaded build may be blocked by Gatekeeper.

## Privacy and licenses

Inference runs locally. Catalog searches, model downloads and optional web research use the network. **Settings → Local services → Repair assistant** starts **Not connected**. Select the row to sign in with OpenRouter or enter an Anthropic or OpenAI developer API key. **Ready** means a credential is available, not that a request has been sent. Review the exact diagnostic before sending: chat history, logs and files are not automatically attached. Advice cannot run commands; you approve any local action. You do not need this service to install, restore or chat.

See [LICENSE.md](LICENSE.md) for the project license. llama.cpp and bundled dependencies retain their own licenses; see the [runtime notices](packaging/Runtime-Notices.txt) and `Contents/Resources/Licenses/` inside the app. Downloaded model weights have separate licenses—check the model card before use or redistribution.

Before publishing a binary release, verify the notices for the exact runtime and bundled Web UI dependencies in that build. Keep `Local Models-this-Mac.zip`, recovery backups and model weights out of source releases.
