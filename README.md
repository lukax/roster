<div align="center">
  <img src="AppIcon.svg" width="96" height="96" alt="Roster">

  # Roster

  **Local models for your coding agents, managed from the Mac menu bar.**

  Connect **Claude Code**, **Codex**, **OpenCode**, or **[omp](#use-a-roster-model-in-omp)** to Roster’s unified loopback API (`/v1/chat/completions`, `/v1/messages`, `/v1/responses`, `/v1/embeddings`) and pick any installed **GGUF** or **native Apple Silicon MLX** model. Browsing the picker loads nothing; your first message checks memory and starts the model automatically.

  <p>
    <a href="https://github.com/lukax/roster/releases/latest"><img src="https://img.shields.io/github/v/release/lukax/roster?style=flat-square&color=151618&label=release" alt="Latest release"></a>
    <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-151618?style=flat-square&logo=apple&logoColor=white" alt="macOS 14+ Apple Silicon">
    <a href="LICENSE.md"><img src="https://img.shields.io/github/license/lukax/roster?style=flat-square&color=151618" alt="MIT License"></a>
  </p>

  <p>
    <a href="https://github.com/lukax/roster/releases/latest"><strong>Download for Apple Silicon</strong></a> ·
    <a href="#apple-silicon-performance">Performance</a> ·
    <a href="#quick-start">Quick Start</a> ·
    <a href="#coding-agents">Coding Agents</a> ·
    <a href="#install-from-source">Install from Source</a> ·
    <a href="#contributing">Contribute</a>
  </p>
</div>

---

## How Roster Works

Say Qwen is running and you pick a different model in OpenCode. If both fit in unified memory, Roster leaves Qwen warm. If one needs to yield, Roster switches automatically when a single tracked worker confirms it is still asleep — and asks before interrupting an awake worker.

Roster lives in the Mac menu bar, with a native chat popover and browser view when you don’t need a coding agent. Inference stays on your Mac behind one memory-admission engine, with bundled `llama.cpp` for GGUF, an optional ~22 MB native Swift `mlx-worker` (`mlx-swift`, zero Python or `uv` runtime), and bundled **Splash** Metal acceleration.

```mermaid
flowchart LR
  subgraph Clients
    C1["Claude Code · /v1/messages"]
    C2["Codex · /v1/responses"]
    C3["OpenCode & omp · /v1/chat/completions"]
    C4["Native Chat & Workspace"]
  end

  Router["Roster Loopback Router\nMemory admission · Lazy start · Warm KV sleep"]

  subgraph Engines["Apple Silicon Backends"]
    E1["llama.cpp · GGUF"]
    E2["Splash · Metal DFlash2"]
    E3["mlx-worker · Native Swift MLX"]
  end

  C1 --> Router
  C2 --> Router
  C3 --> Router
  C4 --> Router
  Router --> E1
  Router --> E2
  Router --> E3
```

| Capability | What Roster handles |
| --- | --- |
| **Model library** | Browse Hugging Face (GGUF and MLX repos), import a GGUF, or index GGUF and MLX weights on an external drive without copying them. Complete split models appear once at their combined size, with paired vision projectors (`mmproj`) shown before install. |
| **Smart sizing & recommendations** | **Add model → Automatic** reuses a ready local model — including a Splash server — before suggesting a download. Choose **Chat · 8K** or **Coding · 64K** when you need that much context per chat. Downloads are estimates and always open file review first. |
| **Unified serving & roles** | Start a GGUF, Splash, or native MLX model after a live memory check. Roster chooses context and KV cache for your Mac, leaves sampling to the model and runtime unless you pick a preset, pins role aliases (`roster/code`, `roster/fast`, `roster/vision`), and lets idle models sleep warm. |
| **Native chat & sandboxed Workspace** | Chat in the menu-bar popover or browser view, fetch public HTTPS docs (`fetch_url` and `/research`), or open a model’s Workspace (`~/Models/shared` by default) to read source files and draft code changes. Each new `.txt` or `.md` file requires approval of its exact destination and contents; Workspace never overwrites files or runs code. |

## Apple Silicon Performance

<details>
<summary>Native MLX acceleration for Qwen4 on M5 Max (on by default)</summary>

Roster automatically enables accelerated expert routing for native MLX Qwen4 models on M5 Max. Other GPUs and Splash are unchanged. On macOS 27 or later, compatible Qwen4 layers also use the M5 GPU’s Neural Accelerators to combine projection and mixing while processing prompts. Short or partial tiles keep the standard path.

With Qwen4-35B-A3B oQ4e MTP, both greedy and sampled decoding limit draft proposals to the first 49,152 tokens and avoid projecting unused prompt rows. The target still verifies against the full vocabulary. Text outside the shortlist may need more verification rounds. To opt out when launching `mlx-worker` directly, set `ROSTER_QWEN4_FAST=0`. Unset it and restart the worker to restore the default.

In both modes Qwen4 now uses native MLX sampling: top-p keeps the most likely tokens, then min-p filters relative to the most likely token, then temperature scales the remaining choices. Temperature zero stays greedy.

For a synthetic GPU comparison without downloading weights, run `sh packaging/build-mlx-worker.sh` then `sh tests/bench_mlx_qwen4.sh`. The results are per-operation timings, not chat tokens per second or a reproduction of the [MLX.fast leaderboard](https://www.yukon.org/mlxfast?benchmark=qwen4-35b-a3b&platform=mlx).

To check streaming and multi-turn cache reuse through both worker modes, run `python3 tests/test_mlx_qwen4.py "$HOME/Library/Caches/LocalModels-build/mlx-worker-arm64/mlx-worker"` after building. It creates and removes a temporary synthetic checkpoint; it does not download or register a model.

</details>

**Roster 1.24.0 · Apple M5 Max (128 GiB) · Splash 1.8.1 + Inco DFlash2**  
Single-stream Qwen4-35B-A3B results in tokens per second, with a 25 GiB reservation and no prompt-cache hits. Sustained decode excludes the first batch; peak is the fastest answer. End-to-end includes prompt processing and all output tokens.

| Qwen4 variant | Python workload | Answers | Sustained decode | Peak decode | End-to-end |
| --- | --- | ---: | ---: | ---: | ---: |
| AtomicChat Uncensored AD-IQ4_XS | Fresh scaffolding | 6 | **433.5** | 463.7 | 400.4 |
| Unsloth UD-IQ4_XS | Fresh scaffolding | 6 | **431.6** | 469.7 | 392.4 |
| SC117 Abliterated UD-IQ4_XS | Fresh scaffolding | 6 | **437.3** | 455.4 | 399.3 |
| AtomicChat Uncensored AD-IQ4_XS | Repetitive records | 6 | **532.4** | 651.5 | 484.5 |
| AtomicChat Uncensored AD-IQ4_XS | Whole-module edits | 3 | **725.9** | 771.7 | 546.3 |

**Use fresh scaffolding to compare models.** Records and edits exceeded 500 decode tok/s because speculative decoding can reuse repeated output or unchanged source. All 27 answers parsed with the requested function. All three edited modules matched the expected syntax tree; the benchmark did not execute generated code.

Reproduce one row with [`tests/bench_splash.py`](tests/bench_splash.py) and a prepared package:

```sh
python3 tests/bench_splash.py "$APP" "$FIRST_SHARD" "$NEW_OUTPUT_DIR" --backend splash --reservation-mib 25600 --suite fresh --compact
```

For records, replace `fresh` with `records`. For edits, use `--suite edits` without `--compact`. Splash uses the draft in the package, not the llama.cpp draft selector.

<details>
<summary>Matched comparison: AtomicChat Uncensored AD-IQ4_XS across Splash versions and drafts</summary>

Single stream, 4K context, 25 GiB reservation, greedy, thinking off, zero cached prompt tokens. Each configuration ran twice in mirrored order (A/B/C/C/B/A), reversing prompt order within each suite on the second pass. Decode rates are tokens after the first batch divided by decode time. Wall rates include all output tokens and prompt processing.

| Compact Python suite (tok/s) | A · 1.7.8 + RadixArk | B · 1.8.1 + RadixArk | C · 1.8.1 + Inco | C vs A | C wall |
| --- | ---: | ---: | ---: | ---: | ---: |
| Algorithms (16 answers) | 331.0 | 353.8 | 367.7 | +11.1% | 350.7 |
| Short scaffolding (16) | 381.2 | 429.4 | 434.0 | +13.9% | 393.9 |
| Fresh scaffolding (12) | 386.8 | 423.8 | 437.8 | +13.2% | 406.2 |

The peak was `build_visit` (524 tokens in 1,116.347 ms after the first batch). All 132 answers parsed with the requested function; one `settle_ticks` answer each on A and C hit the 768-token cap and is included. Parsing does not establish correctness. In a separate bounded arithmetic check, each configuration passed 12/12 standard functions and 7/12 harder ones. Outputs can differ between runs.

Add `--repeat 2` to the fresh scaffolding command above for the two-pass result. Use `algorithms` or `scaffolding` for the other suites.

</details>

<details>
<summary>Earlier comparison: llama.cpp vs Splash 1.7.8 with RadixArk DFlash2</summary>

Measured on an **Apple M5 Max (128 GiB)** running **Qwen4-35B-A3B AD-IQ4_XS** (single stream, 4K context, greedy sampling, no prompt-cache hits, all answers finished before the 768-token cap):

| Compact code generation | `llama.cpp` + Q4_K_M DFlash2 | Splash + RadixArk DFlash2 | Speedup |
| --- | ---: | ---: | ---: |
| Algorithms · peak decode | `199 tok/s` | **`327 tok/s`** | **`1.64×`** |
| Algorithms · sustained decode (time-weighted) | `157.2 tok/s` | **`272.5 tok/s`** | **`1.73×`** |
| Algorithms · end-to-end output rate | `144.1 tok/s` | **`257.8 tok/s`** | **`1.79×`** |
| Short scaffolding · peak decode | `232 tok/s` | **`391 tok/s`** | **`1.69×`** |
| Short scaffolding · sustained decode (time-weighted) | `198.1 tok/s` | **`348.1 tok/s`** | **`1.76×`** |
| Fresh scaffolding · peak decode | — | **`411.4 tok/s`** | — |
| Fresh scaffolding · sustained decode (time-weighted) | — | **`385.9 tok/s`** | — |
| Fresh scaffolding · end-to-end output rate | — | **`357.7 tok/s`** | — |

In the paired comparison, each backend generated 16 compact answers per suite: eight algorithm tasks run twice and four short Python scaffolding tasks run four times. A separate Splash-only run used six fresh scaffolding tasks twice each — two of the 12 answers exceeded 400 decode tok/s, and the **411.4 tok/s** peak generated a weather-record CSV serializer (247 tokens after the first batch in 600.35 ms of decode time). All 12 contained a syntactically valid named function; functional correctness was not tested.

Reproduce the paired comparison with [`tests/bench_splash.py`](tests/bench_splash.py) and `--compact --reservation-mib 25600` (add `--suite scaffolding --repeat 2` for short scaffolding). Results vary by Mac chip, model, and context size — run your own side-by-side measurements in **Model Controls → Server → Benchmark**.

</details>

<details>
<summary><strong>Automatic Splash on M5 Max &amp; Qwen4 DFlash2 details</strong></summary>

- **Automatic Splash setup:** In **Add model**, open [Unsloth’s Qwen4 GGUF repository](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF) and select **UD-IQ4_XS** (Qwen’s original weights), or [AtomicChat’s Qwen4 GGUF repository](https://huggingface.co/AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF) and select the root **AD-IQ4_XS** variant. On an **M5 Max running macOS 26.4 or later** with at least **52 GiB of model memory budget**, **Review installation → Include Splash acceleration** is on by default. Roster installs the verified target revision ([Unsloth `3260a77d`](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/tree/3260a77d6f04ad2a5b227b1915b6a1d148140fad) or [AtomicChat `220263cd`](https://huggingface.co/AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF/tree/220263cd4e7087d6f95292b1facd6445b2326a07)) and a [790 MB Inco DFlash2 draft](https://huggingface.co/incoai/Qwen4-35B-A3B-DFlash2/tree/c5a9152602aa9af9165e518f1df3aa09688217fe), verifies their hashes, and prepares the tokenizer locally using copy-on-write where available (keeping the original GGUFs; resumable in the same download row). Existing verified RadixArk packages use the new engine without replacing or downloading weights.
- **Abliterated build:** [SC117’s **UD-IQ4_XS**](https://huggingface.co/SC117/Qwen4-35B-A3B-abliterated-UD-GGUF/tree/8e83888d9935112e126c806a859fa32c17a6cba7) (revision `8e83888d`) is offered the same acceleration in installation review.
- **Existing Splash installs:** RadixArk packages still start offline. To upgrade the draft, select the same variant in **Add model** with **Include Splash acceleration** enabled. Roster verifies the Inco draft and swaps it in without replacing the target weights. Restart the model to use it.
- **llama.cpp on M5 Max:** Auto uses the model’s own two-token MTP when available or your paired DFlash2 draft. Both now use faster verification for compatible Q4_K/Q5_K expert tensors. No draft is silently paired or downloaded.
- **Vision with Splash:** Select the same supported Qwen4 build in **Add model**, keep **Include Splash acceleration** on and choose **Include vision projector** in installation review. Roster verifies the [899 MB Qwen4 F16 projector](https://huggingface.co/AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF/blob/220263cd4e7087d6f95292b1facd6445b2326a07/mmproj-Qwen4-35B-A3B-F16.gguf). Restart the model after preparation. **Model Controls → Inference → Vision** defaults on for installed projectors. If the extra 3 GiB won’t fit, Splash starts text-only and retries Vision at the next start. Turn Vision off to always skip the projector and its reservation. Computer Use screenshots still require macOS permission.
- **Context & reservations:** Automatic picks the largest window up to **64K** that fits. **Model Controls → Inference** also offers fixed windows up to **512K**. Each request can use the selected window; the requests share a memory cap. Vision adds **3 GiB** to the text-only reservations below. Turn off acceleration during installation review to download the ordinary catalog revision.
- **Parallel slots → Auto:** At normal memory pressure, Splash can rotate up to **32 requests** through **8 slots**, so a burst of users can start reading sooner. Streaming pauses can be longer. At 64K this reserves **36 GiB**. If the extra memory doesn't fit alongside other models and macOS headroom, Roster checks the same window with **2 slots** instead (**27 GiB** at 64K). Choose a fixed **1, 2 or 4** to limit concurrency. Changes apply on the next model start.
- **Sampling defaults:** When a client omits sampling settings, Splash applies the values published in the model’s GGUF (for this Qwen4 package: temperature `1.0`, top-k `20`, top-p `0.95`), matching `llama.cpp`. **Model Controls → Inference → Sampling preset** overrides them on the next start; explicit request values such as `temperature: 0` still take precedence.
- **Reasoning:** Splash returns a reply’s reasoning as `reasoning_content`, beside `content`, and reads it back from the assistant turns a client resends, as the `llama.cpp` backend does. Thinking stays off unless the request enables it (`enable_thinking`, `reasoning_effort: high`). Reasoning takes at most half of the reply’s output limit; `thinking_budget_tokens` or `reasoning_budget_tokens` sets another limit, `-1` removes it and `0` turns thinking off.
- **Unsloth DFlash2 drafter (`llama.cpp`):** If you pair the [Unsloth Q4_K_M or Q8_0 DFlash2 drafter](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF/tree/3260a77d6f04ad2a5b227b1915b6a1d148140fad/MTP), the patched worker supplies the attention input it was trained to predict from (a draft declaring its own feature source takes precedence). For longer code generation, select the drafter in **Model Controls → Inference → Advanced decoding**, then choose **Speculative decoding → DFlash2 (code · 7)**. The target still verifies every token; **Auto** keeps a shorter block for chat and copy-edit tasks.

</details>

## Quick Start

**Requires an Apple Silicon Mac (M1 or later) running macOS 14 Sonoma or newer.** Model weights are a separate download.

### 1. Install

1. Download `macOS-arm64.dmg` from [Roster Releases](https://github.com/lukax/roster/releases/latest).
2. Open the disk image and copy **Roster.app** to `~/Applications` (for an upgrade, stop managed models and quit the old app first).
3. Eject the image, launch **Roster.app**, and click the rooster in the menu bar.

In **App Settings → Preferences**:

- **Panel transparency** is on by default at 8%. Turn it off for a solid panel. Click the row or chevron to adjust or reset the level. Your level is preserved when the switch is off or macOS forces a solid backdrop.
- Turn **GPU memory budget** off for **Auto** (macOS manages the limit) or on for **Custom** (choose a limit in GiB). The limit affects all apps. Click **Apply** and approve the change as an administrator in macOS. Closing the row discards unapplied changes.

### 2. Run your first model

1. Type in the library to filter installed models and automatically search Hugging Face below them. **Best match** considers the model name, GGUF or native MLX format, downloads, likes and recent updates. Choose **Most downloads** or **Recently updated** for a strict sort. Select a result or paste a Hugging Face link to review files. For local weights, open **Add model → Add from Mac… → Scan folder…**.
2. Turn on **Fits my Mac** to filter by estimated base memory without downloading weights. Review installation includes the extra size of an optional vision projector when selected. The final launch check still depends on context and available memory.
3. Pick a quantization and click **Review Install…** to inspect download size and estimated memory headroom. Recommendations never select or download anything automatically.
4. Click **Start** in the library. No tuning is required:
   - **llama.cpp & MLX:** Automatic selects up to **64K** native context per chat within this Mac’s model memory budget (including all slots and any paired draft), or at most **8K** when cache metadata is unavailable.
   - **Splash:** Automatic picks the largest tested window up to **64K** that fits.
   - **DeepSeek V4.1 Coder:** Accepts any window up to its native **1M** context, priced from `llama.cpp`’s own sparse-attention memory projection.

### Quick Ask, Services and Shortcuts

- Press **⌘K** anywhere in Roster, even while typing, to open Quick Ask. Press it again to return to the previous page. Finish any open approval first. **⌘F** focuses search in the library, Add model or Settings.
- For access from other apps, turn on **App Settings → Preferences → Global shortcuts** and choose your keys. Turning it off releases both shortcuts without forgetting them. Try **⌥Space** for Quick Ask and **⇧⌥Space** for selected text if available. Roster leaves **⌘Space** to Spotlight.
- Type a question, or use ↑/↓ and Return to choose an action. Clipboard text is read only when you choose **Summarize clipboard**. **Ask about a window** opens the existing Computer Use permission and review flow. Escape dismisses Quick Ask. With no serving model, start one in the library, then press **⌘K** to return to your draft.
- In any build, choose **Services → Open Quick Ask in Roster**. No selection or Accessibility access is needed. On macOS 26+, try **⌘Space → ⌘3 → Open Quick Ask in Roster**. Spotlight can list the Service under the active app (such as Ghostty). Type the question in Roster.
- To work with a selection, select up to 32 KB of plain text and choose **Services → Ask Roster**, **Explain Text**, **Summarize Text**, **Translate Text** or **Rewrite Text**. If missing, check **System Settings → Keyboard → Keyboard Shortcuts → Services**. Only the direct selection shortcut and **Explain selected text** need Accessibility; Services does not.
- Review the selection and edit the instruction before **Send to chat**. This adds a tool-free turn to the displayed model’s general conversation, including any connected browser continuation. It does not send the native draft or pending files, change the source app or use Workspace. The selection is an in-memory attachment; the question and answer follow normal chat history rules.

**Native actions require an Apple team-signed build.** Ad-hoc builds support Services instead.

- On macOS 26 or later, press **⌘Space**, find **Draft Question in Roster** in Spotlight’s Actions, then enter your question and press Return. Quick Ask opens with the editable text (up to 8 KB). Nothing goes to a model until you send. Finish or clear any existing Quick Ask draft first.
- For a direct answer, choose **Ask Roster** instead. **Ask Roster** and **Summarize Text** return plain text using an already serving local model (including a sleeping one). They take up to 32 KB per request, with no conversation, tools, cloud fallback or chat history. **Open Quick Ask**, **Open Model Library** and **List Running Models** are also available.
- All six actions work in **Shortcuts**. For example, connect **Get Clipboard → Summarize Text → Show Result**. Other actions in your shortcut decide where the result goes.

<details>
<summary><strong>Context tuning, warm sleep, Workspace &amp; History</strong></summary>

- **Rename a model:** In **Model Controls**, click the name or pencil at the top. Press Return to save or Escape to cancel. **Reset name** restores the original display name without renaming files or changing the model ID.
- **Custom context:** For adjustable models, open **Model Controls → Inference → Context window → Custom…** to set a window in 1,024-token steps with live memory estimates. A saved context is never silently shortened to make it fit. Fixed worker profiles and Splash keep their qualified settings.
- **Local services:** Failed checks appear automatically. Opening **Component checks** refreshes all results.
- **Model pills:** In the library, a new chat or **Model Controls**, click the lightning bolt or **tok/s** to benchmark output speed without sending your draft. Click again to cancel. On supported models, the context and backend menus change the running configuration. For full agent checks, open **Model Controls → Server → Benchmark**.
- **Tools & Access:** Turn off **Fetch public URLs** to disable public fetches and `/research` for this model. **Read Workspace files** controls folder listing and reading without forgetting the folder. Both switches also apply to existing chats. Turning off reading cancels pending file requests. General chat never receives folder tools.
- **Model support:** Roster uses the launch profile before startup and the running worker’s reported features once available. Renaming a model or editing advertised API capabilities doesn’t enable vision or tools. When a chat template can’t call tools, file controls are unavailable; attachments and `/research` still work. The native MLX worker accepts text only, even for a model with vision weights.
- **Inference:** Selecting Off, n-gram only, or built-in MTP keeps an external draft pairing saved without charging memory for it. If a model fits the hardware budget but free memory is low, **Start Anyway** tries it once.
- **Automatic settings:** Roster uses published sampling values when available, otherwise the worker’s defaults. For adjustable models it favors full-precision cache for short contexts with room to spare and Q8 for longer windows. Eligible llama.cpp models can get a second slot without shrinking the window. Choose a fixed slot count to override Auto, including one. Native chat adjusts response length and supported thinking settings to the task.
- **Optimize for this Mac:** On a running model with both backends available, choose **Backend → Auto** and confirm. Roster tests the current backend, restarts to test the other, then keeps the current choice unless the alternative improves decode speed by more than 5% without a major prefill slowdown or losing validated agent checks. This can restart the model twice and disconnect clients. Auto remembers the result for this Mac, build and weights. Manual choices stay pinned. Right-click the speed pill to measure just the current backend without restarting. All tests use local test prompts, not your chats.
- **Activity & warm sleep:** Activity shows each worker slot separately without keeping a model awake. **Warm KV cache across sleep** is on by default where supported; temporary checkpoints are discarded when the model stops.
- **Workspace & `/parallel`:** Open Workspace from the status chip’s menu (**Ready ⌄**) in native chat. Workspace opens read-only. Enable **Request a new file** in **Access** or **Model Controls → Tools & Access → Workspace folder** for the current session. Turn off **Workspace folder access** in App Settings to disable folder tools for all models. When a model proposes multiple new files, **Approve All Shown** authorizes those exact creations once (existing destinations are skipped with an error). For independent Python functions, type `/` in Workspace and choose **/parallel** with two to four single-line `def` signatures (`#` requirements) to generate one ordered code preview without modifying the folder (requires multiple **Parallel slots** for simultaneous decoding).
- **Computer Use:** Choose **Computer Use** in the chat menu to jump to **Model Controls → Tools & Access**. It turns on when macOS grants Accessibility. **Window screenshots** turns on when Computer Use, Screen Recording and model Vision are available. Turn either switch off to keep it off for that model across restarts. Request or manage each permission beside its switch.
- **Inspect a window:** Only **Inspect** and **Refresh window** capture the selected app’s main window. Review the labels and optional image before sending; covered content can still appear. **Guide** explains what to do. **Act** asks you to review one labeled press or fill an empty text field. Check the target carefully: a press can send or delete immediately. Inspect again to continue. No background control, mouse coordinates or simulated keystrokes. The task stays separate from chat history, browser sessions and Workspace. Back or closing the panel clears the task, not your preferences or macOS grants.
- **Window details:** The preview includes selected menu values when the app exposes them. With screenshots enabled, **Act** first asks the local model to describe relevant visual details. Only a unique labeled control can become a proposed action. If the model’s proposal is ambiguous or malformed, nothing runs.
- **Fix permissions:** Click a blocked switch to open its macOS privacy settings. It stays off until Roster has access. Enable **Accessibility** (on some versions, **Device Control and Data Access**) first, then **Screen & System Audio Recording** for screenshots. Roster checks automatically when you return and after a restart. **Manage…** opens the settings for a granted permission. If an app has no usable labels, try a screenshot for guidance; screenshots never authorize coordinate clicks.
- **History:** Save, restore, and delete snapshots of completed replies. General chat and each Workspace folder maintain separate histories.
- **Reading while a reply streams:** Scroll up to pause automatic scrolling. Choose **Jump to latest** (⌥⌘↓) to follow the reply again.

</details>

## Coding Agents

### Launch with `roster start`

Open **Settings → Local services → Model connections → Install roster CLI** to link `~/.local/bin/roster` to Roster’s zero-dependency launcher, and optionally pin installed models to stable role aliases (`roster/code`, `roster/fast`, `roster/vision`).

```sh
roster status                   # list installed models, roles, context, and status
roster autopilot                # show Autopilot mode, local share %, and est. savings
roster start claude             # launches Claude Code against Roster's /v1/messages endpoint
roster start claude --shield    # keeps primary turns on cloud while offloading fast subagents locally
roster start codex              # launches Codex against Roster's /v1/responses endpoint
roster start opencode           # uses the reviewed roster provider and selected local model
roster start omp --model ID     # launches omp with a specific model or role alias
```

### Autopilot & Hybrid Routing

Roster defaults to **Local Only** (100% air-gapped — zero bytes leave your Mac, while known agent tiers like `claude-haiku-*`, `claude-sonnet-*`, `gpt-5-mini`, and `o4-mini` map automatically to your `roster/fast`, `roster/code`, and `roster/deep` roles). Switch live from the menu-bar popover without restarting your coding agent:

- **Local Only (default):** Strict offline air-gap with automatic local tier routing.
- **Rate-Limit Shield (opt-in):** Keeps primary coding turns on your cloud model while offloading fast subagents, Explore searches, and compaction locally at Apple Silicon speed.
- **Local-First (opt-in):** Runs all turns locally and escalates only when `RouterToolLoop` detects a stuck loop, context approaches the local window, or you prefix a prompt with `@frontier`.

Without `--model`, Roster prefers your `roster/code` role. Otherwise it looks for a usable coding window (at least 32K when available), prefers a ready or sleeping model over a cold start within that group, then compares context up to 64K and measured decode speed. `roster start` never edits global dotfiles — it scopes the choice to that session and relies on the unified router for memory-checked startup.

### Unified API router & OpenCode

- **Unified router (on by default):** Listing or selecting a model loads nothing. The first completion request checks memory and starts the model; if switching is needed, Roster can automatically stop a single tracked sleeping worker. Awake workers, multiple workers, or untracked runtimes still require confirmation. Use the stable model ID from `/v1/models` rather than a shared display alias.
- **OpenCode:** Open **App Settings → Local services → Model connections → Connect OpenCode…**, review the proposed `roster` provider, save, and restart OpenCode. Use **Review changes…** if the library or router port changes; Roster never rewrites your config in the background.
- **Tool-loop protection:** On routed chat, Messages, and Responses requests, repeated identical tool-call cycles trigger a corrective nudge (with bounded thinking) starting at 3 cycles, and return HTTP 400 (`repeated_tool_loop`) if the loop persists past 12 rounds. Changed arguments or results reset the count; `wait` and `poll` are exempt. Direct worker connections bypass this guard.

### Use a Roster model in omp

When opened from `~/Applications/Roster.app`, Roster automatically links its bundled `omp-roster` plugin if `omp` is installed (retry anytime via **Settings → Local services → Model connections → Set up omp plugin**; uninstalling with `omp plugin uninstall omp-roster` is respected).

Open a new `omp` session and pick an installed model under **roster** in `/model`, or run `/roster` to refresh status (`(ready)`, `(sleep)`, `(loading)`, `(stopped)`) and pick a model without starting a worker until your first message. Coding tools and file permissions belong to **omp**, not Roster Workspace.

<details>
<summary><strong>Manual linking, verification &amp; models.yml</strong></summary>

- **Manual link:** `omp plugin link "$HOME/Applications/Roster.app/Contents/Resources/omp-roster"`
- **Imported model IDs:** In the plugin picker, imported models show a readable name with a short installation suffix; the unified API still uses the full installation ID. After updating the plugin, start a new session and reselect if you previously used a `hub-…` ID.
- **Tool-free smoke check:** Replace `MODEL_ID` with the selector under **roster** in `/model` and run in an empty directory:
  ```sh
  PI_AUTO_QA=0 omp -p --tools= --no-title --model roster/MODEL_ID 'Reply with only the word APRICOT.'
  ```
  (`--no-tools` would also disable the plugin; `PI_AUTO_QA=0` disables omp’s optional `report_issue` tool for that invocation only.)
- **Copied `models.yml`:** If you use copied `models.yml` settings instead of the plugin, re-copy the **omp** snippet after updating Roster so it declares the `llama.cpp` endpoint and requests non-thinking responses.
- **Images and thinking:** The plugin offers image input on vision routes and follows omp’s thinking level when the worker supports a thinking switch. Run `/roster` to refresh after a model starts or changes. If reasoning repeats before an answer or tool call, the plugin retries once with a shorter thinking budget. It skips looping reasoning when replaying a session, without changing saved messages or tool results.

</details>

## Install from Source

Use this path for changes not yet in a release. Install full Xcode with the macOS 26.4+ SDK and Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`), then run:

```sh
git clone https://github.com/lukax/roster.git
cd roster
./install.sh
```

`./install.sh` builds, verifies, and opens `~/Applications/Roster.app` (pass `--no-open` to skip launching or `--package-only` to build without replacing your installed copy; a clean build requires internet access). To also bundle the optional native MLX worker (`mlx-worker`), run `sh packaging/build-mlx-worker.sh` before `./install.sh`. Release DMGs require the patched `llama.cpp` server with capability overrides and the checksum-verified Web UI from the matching upstream release; local source builds can fall back to the stock runtime and are ad-hoc signed by default.

For native Spotlight and Shortcuts actions, add an **Apple Development** certificate in **Xcode → Settings → Accounts → Manage Certificates** or use a Developer ID Application identity. Run `./install.sh --spotlight` and relaunch Roster. This selects a single eligible identity and checks the signed app’s Team ID. With multiple identities, use `security find-identity -v -p codesigning`, then `CODESIGN_IDENTITY="<identity hash>" ./install.sh --spotlight`. Use the same option for subsequent builds. Apple Development builds are for local testing; use Developer ID Application for distribution.

<details>
<summary><strong>Auto updates</strong></summary>

**App Settings → Local services → Auto updates** checks daily for stable Roster and `llama.cpp` releases, downloads the official Apple Silicon DMG from [GitHub Releases](https://github.com/lukax/roster/releases/latest), verifies its SHA-256 and app signature, and prepares the update in a writable Applications folder. With the popover closed, Roster installs and reopens once chats, downloads, router requests, and unsent native drafts are idle. Running models stay online on their own ports; the unified router briefly goes offline and shared browser links expire on restart. Standalone `llama.cpp` releases are notifications only. Check status or trigger **Check Now** anytime in **Settings → Local services → Roster app**. Versions through 1.3.1 require a manual installation to get the updater.

</details>

## Privacy & Recovery

### What leaves your Mac

- **Offline by default:** Installed models, native chat, and the loopback API work completely offline.
- **Updates:** Update checks request public release metadata from GitHub (and download the official DMG when Auto updates is enabled). No model names, prompts, or logs are sent.
- **Downloads & web tools:** Library and Add model searches send model names to Hugging Face after a short typing pause. Downloads also contact Hugging Face. `fetch_url` and `/research` contact public HTTPS sources.
- **Optional repair assistant:** Sends a diagnostic only after you connect a provider, review the exact contents, and choose to send. It cannot execute commands.

### Offline recovery

If a model won’t start, check **Settings → Local services** for the failing check. If Roster itself won’t open, run `./repair.sh doctor` from a trusted checkout. To reinstall offline, stop managed models, quit Roster, and run your recovery kit:

```sh
"$HOME/Library/Application Support/Local Models/Recovery/restore.command"
```

The kit restores the app and runtime — **not your models**. Back up `~/Models` for managed weights, library records, and chat history (and any folders indexed in place separately). Roster refreshes the recovery kit offline automatically after updates, keeping the previous copy beside it as `Recovery Backup-…`.

## Contributing

- **Bug reports:** Include your Mac chip, macOS and Roster versions, reproduction steps, and expected vs. actual behavior. Leave out prompts, personal paths, credentials, and model weights.
- **Pull requests:** Branch from `main`, run the checks for what you changed, and report the result. See the [contributor guide](CONTRIBUTING.md), [architecture map](governance/PROGRESS.md), and [task pool](governance/TASKPOOL.md).

Roster is [MIT licensed](LICENSE.md). The [bundled runtime](packaging/Runtime-Notices.txt) and downloaded model weights retain their own licenses.
