<img src="AppIcon.svg" width="88" height="88" alt="Roster rooster">

# Roster

**Pick a local model in your coding agent. Let Roster handle what runs on your Mac.** Connect Claude Code, Codex, [omp](#use-a-roster-model-in-omp), or OpenCode to Roster’s unified loopback API (`/v1/chat/completions`, `/v1/messages`, `/v1/responses`, `/v1/embeddings`) and choose from your installed GGUF or native Apple Silicon MLX models, not just the ones already running. Browsing the picker loads nothing. Your first message triggers a memory check and starts the selected model if needed.

[Download for Apple Silicon](https://github.com/lukax/roster/releases/latest) · [Build from source](#install-from-source) · [Contribute](#contributing)

## What Roster is for

Say Qwen is running and you pick a different model in OpenCode. If both fit, Roster leaves Qwen running. If one needs to stop, Roster can switch automatically when a single tracked worker confirms it is still asleep. If another request wakes Qwen first, that request keeps its turn: Roster asks before stopping an awake worker.

Roster lives in the Mac menu bar. You can also chat in its native panel or browser view without a coding agent. Inference stays on your Mac; the app bundles llama.cpp, so there’s no account or separate server to set up.

| In the current source build | What you can decide |
| --- | --- |
| **Model library** | Browse Hugging Face (GGUF and MLX repos), import a GGUF, or index GGUF and MLX weights on an external drive without copying them. Complete split models appear once, at their combined size, with paired vision projectors (`mmproj`) shown before install. |
| **Hardware recommendations** | **Add model → Automatic** reuses a ready local model, including a 4K Splash server, before suggesting a download. Choose **Chat · 8K** or **Coding · 64K** when you need that much context per chat. Downloads are estimates and always open file review first. |
| **Serving** | Start a GGUF or native MLX model after a live memory check. Roster chooses the context and cache for your Mac and leaves sampling to the model and runtime unless you choose a preset. Copy a verified loopback endpoint, pin a role (`roster/code`, `roster/fast`, `roster/vision`), or let an idle model sleep. |
| **Workspace** | Open a model’s Workspace to read source files, draft code changes, and fetch public HTTPS documentation. Models default to `~/Models/shared`; a model’s custom folder or removed access takes precedence. Each new `.txt` or `.md` file requires approval of its destination and exact contents. Workspace cannot overwrite files or run code. |

## Apple Silicon performance

Roster bundles `llama.cpp` for GGUF models and supports an optional ~22 MB native Swift `mlx-worker` (`mlx-swift`, zero Python or `uv` runtime) behind the same memory admission engine and unified loopback router.

Measured on an **Apple M5 Max (128 GiB)** running `Qwen2.5-3B-Instruct` 4-bit (`mlx-community/Qwen2.5-3B-Instruct-4bit` vs. `bartowski/Qwen2.5-3B-Instruct-GGUF` `Q4_K_M`, `ctx=8192`, 84 prompt / 192 output tokens, `temperature=0`, `cache_prompt=false`, median of 3 streaming runs):

| Metric | `llama-server` (GGUF `Q4_K_M`) | Native `mlx-worker` (`mlx-swift` 4-bit) | Delta |
| --- | ---: | ---: | ---: |
| **Cold start (`/health` 200)** | `0.46 s` | **`0.33 s`** | **28% faster** |
| **TTFT (time to first token)** | `39.1 ms` | **`32.4 ms`** | **17% lower** |
| **Prefill (`pp`)** | `2,189.0 tok/s` | **`2,712.6 tok/s`** | **+23.9% faster** |
| **Decode (`tg`)** | `160.6 tok/s` | **`218.9 tok/s`** | **+36.3% faster** |
| **Total wall time (192 tok)** | `1.23 s` | **`0.91 s`** | **26% faster** |
| **Resident memory (RSS)** | `2.23 GiB` | **`1.71 GiB`** | **23% less RAM** |

**Qwen4-35B-A3B AD-IQ4_XS on Apple M5 Max (128 GiB).** Single stream, 4K context, greedy sampling, no prompt-cache hits. In the paired comparison, each backend generated 16 compact answers per suite: eight algorithm tasks run twice and four short Python scaffolding tasks run four times. A separate Splash-only run used six fresh scaffolding tasks twice each. All answers finished before the 768-token cap.

| Compact code generation | llama.cpp + Q4_K_M DFlash2 | Splash + RadixArk DFlash2 |
| --- | ---: | ---: |
| Algorithms: peak decode | 199 tok/s | **327 tok/s** |
| Algorithms: sustained decode (time-weighted) | 157.2 tok/s | 272.5 tok/s |
| Algorithms: end-to-end output rate | 144.1 tok/s | 257.8 tok/s |
| Short scaffolding: peak decode | 232 tok/s | **391 tok/s** |
| Short scaffolding: sustained decode (time-weighted) | 198.1 tok/s | 348.1 tok/s |
| Fresh scaffolding: peak decode | Not measured | **411.4 tok/s** |
| Fresh scaffolding: sustained decode (time-weighted) | Not measured | 385.9 tok/s |
| Fresh scaffolding: end-to-end output rate | Not measured | 357.7 tok/s |

The **411.4 tok/s** answer generated a weather-record CSV serializer: 247 tokens after the first batch in 600.35 ms of decode time. Two of the 12 fresh answers exceeded 400 decode tok/s. All 12 contained a syntactically valid named function; functional correctness was not tested.

Reproduce the paired comparison with [`tests/bench_splash.py`](tests/bench_splash.py) and `--compact --reservation-mib 53248`; add `--suite scaffolding --repeat 2` for short scaffolding.

Results vary by Mac chip, model, and context size. Run your own hardware measurements and compare installed models side-by-side in **Model settings → Local benchmark**.

**Qwen4 Uncensored (GGUF).** If you use the [Unsloth Q4_K_M or Q8_0 DFlash2 drafter](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/tree/3260a77d6f04ad2a5b227b1915b6a1d148140fad/MTP), the patched worker supplies the attention input that this drafter was trained to predict from. A draft that declares its own feature source takes precedence; an unrecognized draft keeps the previous behavior. No target weights or sampling settings change.

For longer code generation, select the drafter in **Model settings**, then choose **Speculative decoding → Qwen4 code (DFlash2 · 7)** and restart the model. This preset needs a compatible Qwen4 target whose extra verification memory can be sized. The target still verifies every token. Longer blocks helped new code but slowed some chat and copy-edit tasks; **Auto** keeps its shorter block.
On M5 Max the code preset also enables a Metal verifier optimization. On 24 original Python requests, it improved sustained single-stream decode from 130 to 138 tok/s; all greedy outputs matched with it on or off. This is not a 300 tok/s claim.

**Automatic Splash on M5 Max.** In **Add model**, open [AtomicChat’s Qwen4 GGUF repository](https://huggingface.co/AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF) and select the root **AD-IQ4_XS** variant. On an **M5 Max running macOS 26.4 or later**, with at least **52 GiB of model memory budget**, **Review installation → Include Splash acceleration** is on by default. Roster installs the [verified target revision `220263cd`](https://huggingface.co/AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF/tree/220263cd4e7087d6f95292b1facd6445b2326a07) and a [790 MB RadixArk DFlash2 draft](https://huggingface.co/RadixArk/Qwen4-35B-A3B-Dflash2/tree/162f0a55c9d0649a91eaf7d4514df15f6c5c95c8), checks their hashes, and prepares the tokenizer locally. The engine ships in the app; no Xcode, shell command or separate drafter selection is needed. Preparation keeps the original GGUFs and uses copy-on-write where available. If setup is interrupted, resume in the same download row.

On the next start, **Automatic** uses Splash for that verified package: text only, one slot. Its **Automatic context** is the largest of **4K, 8K, 16K, 32K or 64K** whose reservation (**52, 53, 55, 59 and 67 GiB**) fits the model memory budget, so coding agents fit by default. In **Model settings → Advanced inference** you can also choose a fixed window, including **128K, 256K and 512K**, which share an **88 GiB** reservation. You can save any supported window; an over-budget choice is marked and won’t automatically restart a running model. Launch memory checks still apply. The choice is saved separately from llama.cpp. Choose **llama.cpp** for concurrent slots. Turn off acceleration in the installation review to download the ordinary catalog revision instead. Other Macs and variants keep their usual backend. An app update alone does not download weights or change a running chat.

When a client omits sampling settings, Splash uses the sampling settings published in the model’s GGUF (for this Qwen4 package: temperature 1.0, top-k 20, top-p 0.95), the same values the llama.cpp backend applies. **Model settings → Advanced inference → Sampling preset** overrides them on the next start. Explicit request values, such as `temperature: 0` for benchmarks, still take precedence.

Splash returns a reply’s reasoning as `reasoning_content`, beside `content`, and reads it back from the assistant turns a client resends, as the llama.cpp backend does. Thinking stays off unless the request enables it (`enable_thinking`, `reasoning_effort: high`). Reasoning takes at most half of the reply’s output limit; `thinking_budget_tokens` or `reasoning_budget_tokens` sets another limit, `-1` removes it and `0` turns thinking off.

On the M5 Max above, an old/new/new/old comparison with the **AtomicChat Uncensored-AD IQ4_XS** target and Q4_K_M drafter improved single-stream decode from **104 to 147 output tok/s** on four fresh code prompts. All four greedy token sequences matched (4K context, 128 output tokens, depth 7, `p_min=0.4`, prompt cache off). Reproduce with `python3 tests/bench_dflash.py OLD_SERVER NEW_SERVER TARGET.gguf DRAFT.gguf NEW_OUTPUT_DIR --tokens 128`. Aggregate throughput from simultaneous requests is not the speed of one answer.

## Install from a release

**Requires an Apple Silicon Mac (M1 or later) running macOS 14 Sonoma or newer.** Model weights are a separate download.

1. Download the `macOS-arm64.dmg` from [Roster Releases](https://github.com/lukax/roster/releases/latest). See the release notes for what shipped in that build.
2. Open the disk image and copy **Roster.app** to `~/Applications`. Create the folder if needed. For an upgrade, stop managed models and quit the old app first.
3. Eject the image, launch the installed copy, and click the rooster in the menu bar.

## Run your first model

1. Open **Add model**. Search or paste a Hugging Face model link. **Filters** changes the workload used for recommendations and, inside a repository, filters file paths. For weights already on disk, choose **Add from Mac… → Scan folder…**.
2. For a download, choose a quantization and select **Review Install…**. Check the download size and estimated memory headroom. A recommendation does not select or install anything.
3. Click **Start** in the library. No tuning is required. For llama.cpp and MLX models with adjustable context, Automatic chooses up to 64K of native context per chat within this Mac’s model memory budget, including all selected slots and any paired draft. Without enough cache metadata it uses at most 8K. Splash defaults to 4K unless you select a larger window. Current memory pressure and other running models are checked again before launch.
   For an adjustable model, choose **Model settings → Advanced inference → Context window → Custom…** to enter a window in steps of 1,024 tokens. The memory estimate updates before you apply it. The picker also includes the model’s native limit rounded down to the nearest step when selectable. Fixed worker profiles and Splash keep their qualified settings.

**Model settings** also lets you start or stop that model and open Chat once its endpoint is verified. While it starts, the library row and model settings show progress; you don’t need to click Start again.

**Model settings → Next start** shows the actual backend, context per chat, slot count, KV format and reservation. Open **Advanced inference** only if you want a different tradeoff. A saved context is not silently shortened to make it fit. Selecting Off, n-gram only, or built-in MTP leaves an external draft pairing saved without charging memory for it.

If the model fits the hardware budget but available memory is low, **Start Anyway** tries it once. Your Mac may slow down or the model may fail to load. Cancel leaves it stopped.

Activity shows each worker slot separately on the patched runtime. Opening Activity does not keep a model awake. **Warm KV cache across sleep** is on by default where the worker supports it. Temporary checkpoints are discarded when the model stops.

Open Workspace from the ⋯ menu in native chat. Use **Access** there to turn off new file requests for the current session, or uncheck **Workspace folder access** in Settings to disable folder tools for all models. General chat and browser chat have no Workspace folder access.

When a model proposes several new files together, Workspace previews every destination and its full contents. **Approve All Shown** authorizes those file creations once. Later proposals require another review. If a destination already exists, that file is skipped with an error; the others can still be created.

For independent Python functions, type `/` in Workspace and choose **/parallel**. Replace the example with two to four single-line `def` signatures, each followed by `#` and its requirements. You can put shared context above the signatures. Each tool-free request sees the entire contract but implements only one function; Workspace returns one code preview in the original order. Review and test it yourself: Roster does not run it or change the folder. For simultaneous decoding, the serving model needs multiple **Parallel slots** in Model settings; the command does not change the model’s memory allocation.

History can save, restore, and delete snapshots of completed replies. General chat and each Workspace folder keep separate histories. Older history without a recorded chat mode is not offered for restore; clearing the model’s saved history also removes that older data.

Copy client settings from a verified, running model. Direct configurations use the worker’s reported model name and context size. With the unified router enabled, use the stable model ID from its `/v1/models` response rather than a display alias shared by several models.

The **Unified API router** is on by default. Listing or selecting a model does not load it. The first completion request for a stopped model checks memory and starts it; if both models fit, the other stays running. If switching is necessary, Roster can automatically stop a single tracked worker that accepts shutdown while still asleep. An awake worker, multiple workers, or an older runtime that cannot safely hand off still requires confirmation. A worker started without memory tracking still blocks admission. Turning the router off disables this path.

For routed chat, Messages, and Responses requests, six consecutive completed tool rounds with identical calls and results return HTTP 400 (`repeated_tool_loop`) before a worker starts or generates. Send a new user instruction or change the operation rather than retrying the same history. Changed arguments or results, including pagination, reset the count; `wait` and `poll` are exempt. Direct worker connections bypass this guard.

To connect OpenCode, open **App Settings → Local services → Model connections → Connect OpenCode…**. Review the destination and proposed `roster` provider before saving. Restart OpenCode to load the configuration. When the library or router port changes, use **Review changes…** to update it; Roster does not rewrite your configuration in the background. For a manual connection to one worker, leave the router off and use the model’s **Connect clients → OpenCode → Copy**.

## Launch coding agents with `roster start`

Open **Settings → Local services → Model connections → Install roster CLI** to link `~/.local/bin/roster` to Roster’s bundled zero-dependency launcher. You can also assign installed models to stable role aliases (`roster/code`, `roster/fast`, `roster/vision`) in the same section.

```sh
roster status                   # list installed models, roles, context, and status
roster start claude             # launches Claude Code against Roster's /v1/messages endpoint
roster start codex              # launches Codex against Roster's /v1/responses endpoint
roster start opencode           # uses the reviewed roster provider and selected local model
roster start omp --model ID     # launches omp with a specific model or role alias
```

Without `--model`, Roster prefers your `roster/code` role. Otherwise it looks for a usable coding window (at least 32K when available), prefers a ready or sleeping model over a cold start within that group, then compares context up to 64K and measured decode speed. A shorter-window model still works if it is the only choice. `roster start` does not edit global dotfiles: it passes the choice to that client session and relies on the unified router for memory-checked startup.

## Use a Roster model in omp

When opened from `~/Applications/Roster.app`, Roster automatically links its bundled `omp-roster` plugin if omp is installed. No checkout or download is needed. If setup fails or you install omp later, choose **Settings → Local services → Model connections → Set up omp plugin** to retry without restarting Roster. Existing plugins are left alone, and removing the plugin with `omp plugin uninstall omp-roster` won't cause Roster to reinstall it on the next launch.

Open a new omp session and select an installed model under **roster** in `/model`. Sending the first message can start the selected model; opening the picker does not. Use `/roster` to refresh after changing the library. With the router off, only verified running workers are available. To link manually, run `omp plugin link "$HOME/Applications/Roster.app/Contents/Resources/omp-roster"`.

In stock omp, `/roster` refreshes model status and opens a picker. Choose a model with Enter, or cancel with Escape. The labels show `(ready)`, `(sleep)`, `(loading)`, or `(stopped)` without changing the model ID or starting a worker. Non-interactive clients receive a status list instead.

In the plugin’s model picker, imported models use a readable name and a short installation suffix so different copies stay selectable. The unified API still uses the full installation ID. After updating the plugin, start a new omp session and reselect the model if you previously selected a `hub-…` ID.

The plugin sends the selected model’s chat requests to Roster on loopback. Roster owns model startup; no weights or API key are copied to omp. Coding tools and file permissions belong to **omp**, not Roster Workspace. Selecting a local chat model does not change omp’s other model roles or fallback settings.

The plugin follows omp’s thinking level. With thinking off, replies skip reasoning. At any other level the model reasons before it answers or calls a tool, and omp sends that reasoning back with the conversation so the model can read why it made its earlier calls.

To check generation without tools, replace `MODEL_ID` with the selector shown under **roster** in `/model` and run `PI_AUTO_QA=0 omp -p --tools= --no-title --model roster/MODEL_ID 'Reply with only the word APRICOT.'` in an empty directory. `--no-tools` would also disable the plugin; `--tools=` alone can still offer omp’s optional `report_issue` tool. `PI_AUTO_QA=0` disables that tool for this invocation only. For coding, keep the tools you need.

If you use copied `models.yml` settings instead of the plugin, re-copy the **omp** snippet after updating Roster. It declares the llama.cpp endpoint and requests non-thinking responses, so omp does not queue reasoning probes ahead of your first prompt.

## Install from source

Use this path for changes not yet in a release. To build the portable app, install full Xcode with the macOS 26.4+ SDK and Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`), then run:

```sh
git clone https://github.com/lukax/roster.git
cd roster
./install.sh
```

The installer builds, verifies, and opens `~/Applications/Roster.app`. Use `--no-open` to install without launching or `--package-only` to build without replacing your installed copy. A clean build needs internet access. To also bundle the optional native MLX worker (`mlx-worker`), install Xcode’s Metal Toolchain (`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -downloadComponent MetalToolchain`) and run `sh packaging/build-mlx-worker.sh` before `./install.sh`. Release DMGs require the patched llama.cpp server with capability overrides and the checksum-verified Web UI from the matching upstream release. Local source builds can fall back to the stock runtime and are ad-hoc signed by default: signature verification checks integrity, not publisher identity.

**Settings → Auto updates**, below **Open at login**, checks daily for stable Roster and llama.cpp releases. Roster downloads the official Apple Silicon DMG from [GitHub Releases](https://github.com/lukax/roster/releases/latest), verifies its SHA-256 and app signature, and prepares the newer app in a writable Applications folder. With the popover closed, Roster installs and reopens automatically once chats, downloads and router requests are idle. An unsent native draft also postpones the restart. Running models stay online on their own ports; the unified router briefly goes offline, and shared native chat links expire on restart. Each model uses the updated bundled runtime on its next start. Quitting Roster yourself can install a prepared update but leaves the app closed. Turning off Auto updates discards a prepared update. Standalone llama.cpp releases are notifications only. **Settings → Local services → Roster app** shows update status and offers **Check Now**, even when automatic installation is off. Versions through 1.3.1 require a manual installation to get the updater.

## What leaves your Mac

Installed models, native chat, and the loopback API work offline. Update checks request public release metadata from GitHub. With Auto updates enabled, Roster also downloads the new app from GitHub’s release asset service. Neither request includes model names, prompts or logs. Catalog searches and downloads contact Hugging Face. Web fetches and `/research` contact public HTTPS sources. The optional hosted repair assistant sends a diagnostic only after you connect a provider, review the contents, and choose to send. It cannot execute commands.

## Recovery

If a model won’t start, open **Settings → Local services** for the failed check. Roster rechecks its installation when bundled files change. If `llama-server` or a required library is missing, reinstall the whole app from the official release rather than copying in a binary from another version. If Roster itself won’t open, run `./repair.sh doctor` from a trusted checkout. To reinstall offline, stop managed models, quit Roster, and run your trusted recovery kit:

```sh
"$HOME/Library/Application Support/Local Models/Recovery/restore.command"
```

The kit restores the app and runtime, **not your models**. Back up `~/Models` for managed weights, library records, and chat history. Back up any folders indexed in place separately.

The copy in `~/Applications` checks its recovery kit automatically. After an update or reinstall, or if the archive or restore scripts have changed, Roster builds a fresh kit offline and keeps the old folder beside it as `Recovery Backup-…`. Models keep running. If the kit contains unexpected files or links, Roster leaves it alone and shows a warning.

## Contributing

For a bug report, include your Mac chip, macOS and Roster versions, reproduction steps, and expected versus actual behavior. Leave out prompts, personal paths, credentials, and model weights.

For a pull request, branch from `main`, run the checks for the behavior you changed, and report the result. The [contributor guide](CONTRIBUTING.md) covers builds, panel tests, and commit conventions. The [architecture map](governance/PROGRESS.md) explains ownership; the [task pool](governance/TASKPOOL.md) tracks open work.

Roster is [MIT licensed](LICENSE.md). The [bundled runtime](packaging/Runtime-Notices.txt) and downloaded model weights retain their own licenses.
