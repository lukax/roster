# Local agent resilience — compaction, thinking budgets, and context cliffs

Design note capturing Roster-side mitigations for local coding-agent edge cases (such as `omp` compaction failures on local reasoning models).

## Problem context

Observed when running coding agents (e.g. `omp` via `setup-omp`) against a Roster-served local reasoning model (e.g. Qwen4 at `n_ctx = 65,536`):

1. **Runaway thinking exhausts the completion cap (`finish_reason: "length"`).**
   - Compaction/summarization requests can carry a tight `max_tokens` (e.g. 13,107 for `omp` default compaction; 16,384 hardcoded for handoff) while inheriting `enable_thinking: true` / `reasoning_effort: "high"` (or leaving the flag absent, where the Qwen4 chat template defaults to high-effort thinking).
   - `llama-server` spends the entire completion budget thinking before finishing the summary and stops with `finish_reason: "length"`, which the harness treats as a hard failure.
2. **Fixed 64K `n_ctx` ceiling + tokenizer undercounting hits an HTTP 400 wall.**
   - Client token estimators slightly undercount llama.cpp's real token count (e.g. 65,522 estimated vs 65,874 actual).
   - Once compaction has been failing silently, the session reaches the real `n_ctx` limit; both normal turns and handoff fail with HTTP 400 (`request exceeds the available context size`), wedging the session until local elision (`/shake`) is run manually.
3. **Low visibility into repeated failures.**
   - Repeated compaction failures and 199-second length-truncated generations happen silently until the session wedges, requiring manual inspection of `~/Models/LocalModels/installed/local.roster.*.log`.

## Proposed mitigations

### Layer 1 — Server & launch controls (protects all clients, including sandboxed `setup-omp`)

Currently, `packaging/admission.swift` hardcodes `longContext = 65_536` and `scripts/models.sh` launches `llama-server` with no thinking cap and no per-model context override.

- **Per-model Context Window (`~/Models/LocalModels/ctx/<id>`)**
  - Follow the existing per-model store pattern (`ports/<id>`, `caps/<id>`) in **Model settings**, with presets such as `Auto (64K)`, `128K`, `256K` capped by `trainedContext`.
  - Gate selection and launch in `packaging/admission.swift` using its existing `GGUFMetadata.trainedContext` and `kvBytesPerToken` (including hybrid recurrent-layer masks, where extra context is relatively inexpensive in RAM). Require explicit restart confirmation when changing a running model.
  - Optionally pair >64K presets with KV-cache quantization (`--cache-type-k q8_0 --cache-type-v q8_0`) to stay within the Mac's GPU/RAM budget.
- **Per-model Thinking / Reasoning Budget cap**
  - Add a thinking budget control in **Model settings → Advanced** passed to `llama-server` (e.g. `--reasoning-budget`: Unlimited / Capped / Off; verify exact flags supported by the bundled `b12977` runtime before implementing).
  - Guarantees no client request can spend 100% of its `max_tokens` inside `<think>` and return an empty or truncated completion.
- **Context-cliff headroom**
  - Allocate a small hidden `--ctx-size` slack above the nominal tier when KV cost fits (or advertise a conservative window), so client-vs-llama.cpp tokenizer drift triggers compaction before hitting HTTP 400.

### Layer 2 — Host `omp` plugin hardening (`plugins/omp-roster/index.ts`)

- **Raise `maxTokens`** from `Math.min(8192, Math.floor(r.context / 2))` (line 47) to e.g. `Math.min(32768, Math.floor(r.context / 2))` so host `omp` sessions do not hit an even tighter 8,192-token cap.
- **Advertise a conservative `contextWindow`** with ~10% safety margin (e.g. `Math.floor(r.context * 0.9)` or `r.context - 8192` at ≥64K) instead of raw `r.context`, giving `omp` room to compact before reaching llama.cpp's hard limit.
- **Align `reasoning` and `onPayload`** (lines 46, 56–60): explicitly send `enable_thinking: false` when thinking is off/unrequested so chat templates do not silently default to high effort, and consider clamping or disabling thinking for tight-budget compaction requests.

### Layer 3 — Early-warning diagnostics in Roster UI

- In `src/Panel/PanelRoutes.swift` and `src/Activity/ModelActivity.swift`, detect repeated context-overflow 400s (`exceeds the available context size`) or max-token truncation loops from the running model's log and surface a non-intrusive activity notice pointing to the model's settings.

## Scope boundaries (non-goals)

- OMP-internal settings such as `compaction.summaryMaxTokens` belong in `omp` / `setup-omp`. Roster must not mutate `~/.omp` user configuration (`src/Integrations/OmpPluginConnection.swift`).

## Recommended starting slice

1. Admission-gated per-model context window (`ctx/<id>`) + server-side thinking budget cap (`--reasoning-budget`).
2. `plugins/omp-roster/index.ts` hardening (`contextWindow` margin, higher `maxTokens`, explicit `enable_thinking` handling in `onPayload`).
