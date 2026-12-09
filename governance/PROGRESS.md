# Architecture progress — Roster (menu-bar app)

Status: converging. Every round is a closed loop: baseline → migrate → delete → verify → gate → record.

## Source map

| Directory | Responsibility |
|---|---|
| `src/App` | Process entry, AppKit lifecycle and navigation (`Controls`), controller subprocesses, notifications |
| `src/Library` | Managed model identity and local discovery |
| `src/Panel` | Dashboard, panel routes, reusable design tokens |
| `src/Settings` | Preferences, service status and component diagnostics |
| `src/Catalog` | Catalog and starter views, GGUF registration, downloads and transfer state |
| `src/Inference` | GGUF reader and memory estimates shared with the admission executable |
| `src/Chat` | `ChatSession` owns the conversation; `LocalChatAPI` handles loopback transport; `ChatView` renders native chat. Folder grants, public fetch policy and browser continuation remain distinct boundaries. |
| `src/Updates`, `src/Repair`, `src/Activity` | Release checks, repair and activity reporting |
| `src/Integrations`, `plugins/` | App-side omp setup, reviewed OpenCode configuration, and the separate omp extension |
| `tests/` | Swift test executables, Python contracts and native panel harness |

One app module, no framework or package dependency for the directory layout. `scripts/sources.sh` defines the app, non-entry sources for tests, and admission helper inputs.

## State ownership
- `Controls` (main): panel path, models/states, busy/refresh, conversations, notices/banners, size state.
- `ChatSession`: per-conversation transcript/tools/status — owned by `Controls`.
- `Downloads.shared`: queue — singleton, persisted to `downloads.json`.
- `CatalogModel`: catalog search/repo/download selection — instance per panel.
- `WorkspaceFolder`: saved grants keyed by stable model id — persisted.

## Duplicate/standardization ledger
- [x] Card-row token `.quaternary.opacity(0.5)` + radius-10 duplicated 7× (Dashboard, PanelPreferences, StarterModels) → `Surface.row` (round 1).
- [x] Pill token `.quaternary.opacity(0.6)` + capsule duplicated 3× → `Surface.pill` (round 1).
- [x] Byte-size formatter duplicated (`Hub.size` + `catalogSize`) → single `SizeText.bytes` (round 4).
- [x] Tinted icon-tile formula duplicated 4× → `IconTile` (round 4).
- [ ] Alias/quant-strip derivation duplicated (Swift `LocalModel.library` vs shell `models.sh`) — cross-language contract, not mergeable; keep as one contract per side (documented, pending decision).
- [x] 6 orphaned Swift unit tests → `scripts/harness-tests.sh` (done pre-governance).
- [ ] Markdown renderer exists twice: Swift `ChatMarkdown` + JS in WebChat.html — accepted dual-surface constraint (browser cannot run Swift); documented.
- [*] Size labels: `SizeText.bytes` (.file) vs `StarterModel.size`/`memoryLabel` (.GiB) — distinct semantics (file-size vs capacity), intentionally separate.

## Deviations / observations
- Search-field radius 9 (CatalogUI) differs from card radius 10 on purpose (field vs card semantics) — kept untokenized, documented.
- `CatalogResults`/`CatalogFileRow`/`CatalogResultRow` are real row views; `CatalogResults` is a shallow List forwarder (fold candidate → round 2).
- Popover rule: never reflow `contentSize` while open (ADR-0001).

## Rounds
- Round 0: map + docs + pools (this).
- Round 1: design-token canonicalization (`Surface.row`/`Surface.pill`), migrate 10 sites, delete inline tokens, gate full suite. VERIFIED (install 0, suite 0, python OK, harness green).
- Round 2: shallow-layer deletion (`CatalogResults` fold). VERIFIED (suite 0, catalog route exercised).
- Round 3: enforceable lint gate (no `@State`, no TODO, compile-list membership). VERIFIED (script clean; negative tests fail; wired into harness).
- Round 4: convergence sweep — canonical `SizeText.bytes` (deleted duplicate `Hub.size` + `catalogSize`) and `IconTile` (4 duplicated tinted-tile formulas merged). VERIFIED (install 0, suite 0, lint clean).
- Round 5: single-source the Swift compile list (`scripts/sources.sh`) consumed by install.sh, check-panel.sh, harness-tests.sh; lint gate validates membership against it. Adds a source file in exactly one place. VERIFIED (install 0, suite 0, python OK, harness + lint green).
- Round 6: naming/deviation audit. Findings: `Dashboard.mark` is a standard static (no `Self`-type deviation); duplicate short type names (`Kind`, `State`, `Entry`, `Function`) are all scope-isolated nested/file-private types with distinct fields — renaming would be cosmetic and is deliberately skipped per the no-formal-uniformity rule; zero production `print()`. No actionable items.
- Round 7: canonical `PlanContract` parse (the "<decision> <detail>" verdict shared with model-admission/models.sh now parsed once; 4 sites migrated). VERIFIED (install 0, suite 0, python OK, harness + lint green).
- Round 8: cross-language name-contract test (`tests/test_name_contract.py`) pins the display-name/alias derivation with fixtures and anchors both implementations (Swift pattern + shell patterns); negative-tested. VERIFIED (harness + lint green). The parked "name contract" item's drift risk is now enforced; only a friendlier single-source remains a possible future nicety.
- Round 9: governance discoverability — AGENTS.md now surfaces `governance/`, the enforced lint gate, the name contract, DesignSystem as the single design source, and the full verify chain, so any agent can operate within the established boundaries. DOC-ONLY.
- Round 10: canonical GGUF low-level reader — `GGUFReader.swift` (bound-safe `take`/`raw` primitives + `GGUFMagic` constant) compiled into BOTH the app and the admission helper; hub's validator and admission's estimator now share one implementation of the format's read rules (each keeps its own endianness/validation semantics). admission's entry converted to `@main` for multi-file builds. VERIFIED except one regression fixed in round 11 (see below).
- Round 11: (a) fix — the shared reader's `UnsafeRawBufferPointer.count` extension shadowed the buffer's own `count` (infinite recursion), crashing the install/registration path (`test_queue`); caught by the full harness after round-10's truncated-tail verification gap, fixed via `distance(from:startIndex,to:endIndex)`. (b) new cross-file launch-contract test `tests/test_deepseek_contract.py` (port/alias/endpoint parity between models.sh and deepseek/run.sh), negative-tested. VERIFIED (install 0, suite 0, python OK, harness rc 0 with all stages + contracts + lint).
- Round 13: truthful model capabilities — llama.cpp b12785 hardcodes `/v1/models` capabilities to `["completion"]`; the app now bundles a patched llama-server (same release, one change: advertise `chat`+`tools` when the model has a chat template). `packaging/llama-capabilities.patch` + `packaging/build-llama-patched.sh` (pinned cmake/source, cache, `@loader_path` runpath) with upstream prebuilt as fallback. Then a per-model selector: the patch v2 adds a `--capabilities` server flag; Preferences → Model capabilities writes `~/Models/LocalModels/caps/<id>` and models.sh passes it at submit (restart applies). VERIFIED: install 0, harness rc 0, live matrix — default `["completion","chat","tools"]`, custom `["completion"]`, reset restores; tool calling and streaming intact.
- Round 12: sandboxed `fetch_url` tool — FetchGate.swift (single network-policy source: https-only, no credentials/cookies, all resolved addresses + every redirect re-validated, 64 KiB/12 s caps), tool schema + bucketed `[access]` output, hermetic contract test `tests/test_fetch_gate.swift` wired into the harness; `test_chat_stream` contract updated; standard App/Edit menu installed so ⌘V works in the composer (main.swift + panel assertion); Qwen refused to call fetch without being told it exists — prompts now announce the tool in both workspace and general chat (user decision: fetch available in ALL chats; folder tools stay Workspace-only, denied per-call in general chat). VERIFIED: install 0; python units OK; harness rc 0; live probes (round 12): example.com fetched, 127.0.0.1 / 169.254.169.254 / http denied by the gate in both workspace and general modes. Panel check caveat unchanged (file-proposal leg needs a tool-calling model; rig model id/port drifted — external).
- Round 14: The pinned DeepSeek IQ2_M starter uses 4K context, one slot and 512/128 batch/microbatch. llama.cpp b12785 `common_fit_measure` on the three installed shards projected 0.42 GiB of context and compute beyond weights. Admission reserves weights + 8 GiB (92.7 GiB total); the 96 GiB wired limit can fit this profile, but live memory and the OS reserve still gate launch. Hub quants keep their generic estimate. The starter guide shares the base estimator.
- Low-memory Macs (up to 8 GiB) launch small Llama GGUFs (up to 256 MiB, known attention metadata) on CPU with one slot, up to 4096 tokens and 128/64 batches. Charge all weight bytes, full KV and 512 MiB overhead. A lone compact job under normal memory pressure retains 1 GiB of live headroom; the physical OS reserve and hard budget still apply. Larger models and unknown metadata retain the conservative profile.
- Round 15: `/research <question>` in any chat. Pass 1 is a tool-free local completion that plans up to three public https URLs; the app fetches each through `FetchGate.fetch` (4 KB per source, 12 KB total) and surfaces every denial or failure; pass 2 is a tool-free completion that answers only from the numbered excerpts with citations. `researchCandidates` drops credentials, fragments, duplicates and non-https strings before the gate. Extracted `boundedHistory`/`streamBuffer` from `answer` (identical behavior) so research streams and reports decoder metrics the same way. Contract test extended: two tool-free requests, no `tools` key, denied addresses delivered as "unavailable". Rejected by design: fetching book files from libgen.li (shadow-library host serving copyrighted works) — the command reaches only public https pages through the audited gate. VERIFIED (chat-stream contract, architecture lint).
- Round 16: Discover separately staged V4.1 Flash GSQ-RCO Coder only after its six pinned shards are present. It has a distinct model ID, endpoint and log. Launch uses mmap and lazy table reads with a 4K context; admission counts the resident transformer plus 8 GiB rather than treating the 103 GiB Engram table as resident. Live-memory and OS-reserve checks remain in force.
- Round 17: Coder offers a one-launch **Start Anyway** confirmation below its live-memory estimate, only when the pinned model fits the hardware budget, no other model is registered, pressure is normal, and the OS reserve remains available. The controller rechecks admission under the lifecycle lock; normal start and restart cannot implicitly accept a trial.
- Manual Coder trials now use the ordinary Start button, without a second confirmation. The inline memory advisory, locked admission checks and switch confirmation remain; auto-start never opts into a trial.
- Round 18: Popover usability pass across the model library, shared header and confirmations, log, settings, model catalog and downloads, native chat/Workspace and browser continuation. Routes use the panel's available content height rather than requesting an additional full panel beneath the header. Saved-folder badges no longer hide runtime status; chat history changes have inline confirmation.
- Round 19: Catalog recovery audit. Similar names lead to a list to review, not an automatic download. A malformed or incomplete shard family no longer hides unrelated valid weights. A same-size file that cannot be registered as a model is not treated as a completed model installation.
- Round 20: Add model marks the largest complete GGUF family whose estimated base footprint fits this Mac. Repository rows and install review use the combined shard size; neither ranking nor review fetches weights, selects files, or starts a download. Launch admission separately checks live capacity and accounts for full-attention layers in hybrids with an explicit recurrent-layer mask.
- Round 21: A live-memory shortfall within the model budget offers a one-time **Start Anyway** warning. Automatic starts do not accept it, and it never authorizes stopping another model.
- Round 22: Bundle llama.cpp v1.1.1 (b12977) for Qwen4. Settings can check stable runtime releases without downloading executables or changing running models. The installed-library vocabulary smoke check uses real GGUF metadata without loading tensors.
- Round 23: Opening Workspace opts that session into reading source files and proposing new text files for individual review. Settings can turn folder access off for all models without deleting their saved folders; ordinary chats never acquire folder tools.
- Round 24: Roster and llama.cpp have independent daily release checks. Settings shows installed and latest versions, supports manual refresh, and alerts once per newer release without installing it or stopping a model.
- Round 25: Moved application sources under `src/` and separated process entry, discovery, platform adapters, Settings, omp setup, conversation transport and chat presentation. Test drivers no longer strip the entry point by filename.
- Round 26: Auto updates stages a verified Roster DMG while the app is running and exchanges the app only on a normal quit with the model controller idle. Opt-out cancels preparation. Standalone llama.cpp releases remain notifications.
- Round 27: Option A local-agent resilience (`src/Inference/ModelRuntimeProfile.swift` shared by app + `model-admission`, per-model `ctx/<id>` with optional Q8 KV cache, `reasoning/<id>` → `--reasoning-budget`, passive `/slots` + log health readout in Model settings, `plugins/omp-roster/index.ts` 10% context headroom / 32K `maxTokens` / explicit `enable_thinking: false`), safe Trash-based Model Delete / Remove (stop-first, multi-shard Trash preserving sibling quants, refuses external scanned folders), and UI/UX polish (Dashboard top-bar Add model + row action menu + loading spinners, Model settings Server/Runtime-first hierarchy + folder chooser + full-log button, Chat multi-command `/` picker + reply Copy button, Catalog heading/over-budget tint/Select-All removal, unified Activity footer).
- Round 28: Dashboard live health warning links (`Context limit hit` / `Output limit hit` from passive 32 KiB log scan on ready models), Model settings header disk-size badge (`Hub.diskSizeBytes`), Settings cleanup (removed 3-second `TimelineView` rebuild, added `omp plugin` status label), and Chat composer file/image attach button (`NSOpenPanel`).
- Rounds 29–32: Unified loopback API router (`LocalModelRouter` on port 11435 with `/v1/models` aggregation + dynamic `max_tokens / 2` thinking-headroom clamp) + copyable client snippets (`ClientSnippets` for omp/OpenCode/Env/curl); Apple Silicon inference controls (`ParallelSlotsPreference` `--parallel 1|2|4`, `DraftModelPreference` `--model-draft` with combined admission, `SlotCachePreference` `--slot-save-path` warm KV cache); live occlusion-aware `/slots` KV telemetry (`LiveTelemetry`) + 1-click llama.cpp timings/RSS benchmark (`ModelBenchmark`); vision `mmproj` auto-detection (`--mmproj-path`), multi-session chat snapshots + Markdown export (`ChatSession`), and Carbon `GlobalHotkey` summon shortcut.
- Round 33: Full macOS UI/UX polish pass across every popover route. Upgraded `DesignSystem.swift` with hairline-bordered `rowSurface`/`pillSurface`, `tintedPill`, `codeWellSurface`, `StatusDot`, `@StateObject`-backed `hoverSurface`, `PanelSection`, and refined `IconTile`/`PanelSearchField`. Polished shared header badges/hover, destructive notice tints, toast positioning above the Activity bar, subtle corner `ResizeGrip`, and Reduce Transparency backing (`PanelRoutes.swift`). Redesigned Dashboard model rows with clean status/spec hierarchy, trailing `Chat ›`/`Start ›` cues, `Serving`/`Library` grouping, and empty-search recovery (`Dashboard.swift`). Wired live draft parallel-slot KV estimates and size-sorted draft model candidates in Model settings (`PanelRoutes.swift`), formatted live slot telemetry (`LiveTelemetry.swift`), and added Copy URL to the Unified API router in Settings (`StarterGuide.swift`). Upgraded Markdown code blocks with Copy/Copied feedback, inline code tinting, framed tables, accent-tinted user chat bubbles, hover-responsive copy buttons, and framed tool/error cards (`ChatView.swift`, `ChatMarkdown.swift`). Replaced raw `List` boxes in Catalog local import with popover-native `ScrollView` cards and added semantic tinted fit badges (`CatalogUI.swift`, `StarterModels.swift`). Polished Activity 3-column metrics, event log cards, and Repair Assistant fields (`ModelActivity.swift`, `RepairAssistant.swift`).
- Round 34: High-impact macOS UX upgrades — dedicated searchable `ChatHistoryView` route (`PanelRoute.history`) replacing nested history submenus, live passive context-window meter (`CompactContextMeter`) in the Chat composer, `Vision` (`mmproj`) badges in Library rows and Model Settings, keyboard-first shortcuts (`⌘K` search focus, `⌘1`–`⌘9` library quick-open/start, `⌘N` new chat, `⇧⌘H` chat history), and consistent `Ready` status wording for Local services → Model connections.
- Round 35: Extended context windows (`512K`, `1M`) with automatic YaRN RoPE scaling (`--rope-scaling yarn --rope-scale <factor> --yarn-orig-ctx <trained>`) when per-slot context exceeds the model's GGUF `trainedContext` (capped at `min(4 × trainedContext, 1M)`). `ModelContextEditor` labels extended presets as `(extended · YaRN)` with an experimental advisory while preserving full KV memory admission.
- Round 36: Model settings UI/UX overhaul — added reusable `MeterBar` in `DesignSystem.swift` for live memory-budget and KV slot bars, split `Server` and `Inference` into focused `PanelSection` cards on a consistent 20pt-icon / 28pt-content grid with inset dividers, switched Parallel slots to a segmented picker, constrained trailing dropdown widths, added 3-metric benchmark readouts, and unified `Chat tool access` and `Storage` under `PanelSection`.
- Round 37: Coding-agent protocol expansion, CLI, and inference presets — expanded `LocalModelRouter` to route Anthropic `/v1/messages` (+ `count_tokens`), OpenAI `/v1/responses` (+ `input_tokens`), and `/v1/embeddings` with safe `anthropic-*` header forwarding; added role-based aliases (`roster/code`, `roster/fast`, `roster/vision` via `ModelRole`), optional router-level tool-call JSON repair + `<tool_call>` rescue, and passive prompt-cache hit telemetry surfaced on Dashboard rows; shipped bundled zero-dependency `scripts/roster` CLI (`roster start claude|codex|opencode|omp`), reviewed `RosterCLISetup` symlink manager, and Claude Code / Codex `ClientSnippet` entries; added per-family `SamplingPreset` (`sampling/<id>` → `--temp`/`--top-p`/`--min-p`/`--repeat-penalty` in `models.sh` + `ModelSamplingEditor` in Model settings); upgraded Catalog `speed` ranking to prioritize Dynamic/imatrix quants (`UD-Q4_K_XL`, `UD-Q4_K_M`, `UD-IQ4_XS`) and added measured benchmark ranking in `ModelBenchmarkRow`.
- Chat and Workspace headers expose the running model’s advertised capabilities and its separate next-start overrides. The menu uses the same per-model store as Settings; selecting an override does not restart the server or grant tools.
- Native file drops are pending, removable attachments until Send. PDF text and scanned-page OCR run locally. Images use the loaded server’s `/props` vision modality and OpenAI-compatible image parts; text-only servers get explicitly labeled OCR or an error. File contents stay out of saved history and unsent native files stay out of browser requests.
- Offline recovery sweep: the library starts, stops and restarts by model ID. The controller serializes restart, and a missing record no longer makes a registered Hub server impossible to stop. A verified chat belongs to a particular worker as well as to a model and port. Downloads are not a prerequisite for opening a local chat.
- The square menu-bar button keeps a light llama with a contrasting outline on both appearances. Only the inset status dot changes color; hover or VoiceOver gives the state in words.
- Workspace defaults to `~/Models/shared/` for each model without a saved choice. Settings → Shared folders manages per-model grants. Existing grants and revocations survive changes to the default; general chat and browser chat never receive folder tools.
- Settings → Local services distinguishes managed Web UI servers (reopen the browser or confirm a model restart) from separately started `llama-server` TCP listeners under the signed-in account. External listeners are observed, not adopted or probed.
- Browse → Add from Mac detects local GGUF files and split models offline. The user selects which model to copy into the managed library; importing neither starts a server nor grants chat access to the source directory.
- A saved model folder is different from a copied import: the library indexes complete local GGUF sets in place, at launch and on periodic or explicit rescan. Removing a source removes its index, not its weights. Back up those folders separately from `~/Models`; a disconnected model drive is not a usable source. This setting gives no folder access to chats.
- Add model is the last library row for both online and local sources. Settings sits beside the library title rather than in the shared header; GPU memory budget is under Settings → Memory.
- The shared panel activity strip leads to a local, bounded operation history. It distinguishes control submission from verified server readiness; operation labels, not prompts, replies, reasoning, tool bodies or attachments, are persisted.
- Prepared app updates now install on normal quit while launchd models keep serving. A model start, stop or other controller mutation still excludes the bundle swap.
- With Auto updates enabled, a prepared release restarts Roster when the panel is closed and app work is idle. Explicit Quit stays quit. The unified API router preference keeps status and URL copying on one line, with the explanation on hover.
- Local services rechecks the installed bundle when its files change and reports broken dependencies without running an unverified tool. Restore a damaged app as a unit.
- A reinstall or stale recovery kit now triggers an offline refresh with the previous kit kept intact. Library row actions stay at the trailing edge with the same compact menu width as the chat header.
- OpenCode setup lives beside omp in Model connections. It offers the running router’s verified model IDs and display names, and requires review before changing the global provider. Per-model config copying remains available separately.

## Offline recovery on this Mac

Keep **both** the trusted `dist/Local Models-this-Mac.zip` and a separate backup of `~/Models` (including `LocalModels/installed` and every model shard). The ZIP contains the app and its inference runtime, not the weights. Protect that backup: it can include chat history.
Settings → Local services and `./repair.sh doctor` report local tool versions. At startup the app checks the bundle signature before running its tools. The user installation repairs missing recovery files or refreshes a stale kit while retaining the previous folder. Restoring the app and restarting models remain explicit. Stop models and quit the app before running `~/Library/Application Support/Local Models/Recovery/restore.command`.

1. A failed launch shows the model’s live log directly in the popover. **Copy report** omits raw log text; use the log’s **Copy** button to copy the displayed lines. **Restart** (or **Retry**) targets just that model. **Stop** removes its job even when a model record or weight has gone missing. Do not delete lifecycle locks to force another start.
2. If local files are missing, restore them to their original paths from the backup. Restore the installation record as well as the GGUFs for a catalog model. Check available memory and port conflicts before retrying.
3. To restore the application, stop its models, quit Roster, then run `./install.sh --restore "$PWD/dist/Local Models-this-Mac.zip" --no-open`. Reopen `~/Applications/Roster.app`. Restoring the trusted ZIP does not compile code or download models.
4. Without the menu bar, run `./repair.sh list` from this checkout. Use `./repair.sh plan ID`, `start ID`, `status ID`, `restart ID`, or `stop ID` (each via `./repair.sh`). Stop works without weights or an intact app bundle. To reinstall without opening the UI, use `./repair.sh restore "dist/Local Models-this-Mac.zip"`. Keep the checkout with the recovery archive and run as your normal macOS user, not root.

Installed models, native chat, Workspace and the loopback web chat can run without internet. Downloading uncached models, searching the public catalog, and fetching public sources for research require connectivity.

## Compact panel controls
- Settings expands the GPU budget slider in place. Releasing it applies the change with macOS approval; double-click resets to Automatic.
- Local services keeps each service status visible; each row independently discloses details and controls.
- Chat actions live in the ellipsis beside Expand. Chat and Workspace omit the Activity footer. The corner remains draggable without a second expand glyph.
- Settings → Model settings lists running models first and filters by model name or stable ID. Chat → … → Model settings opens the same model directly. Chat tool access describes the originating chat; Advanced API overrides do not change its permissions.
- The panel status bar shows the latest activity or error alongside live system-wide CPU and available RAM. GPU sampling is reserved for the full Activity view.
- Library rows start a stopped model or open a serving chat. A stopped row shows its admission decision before a click; server Stop and Restart live in Model settings.
- Add model sits first in the library. Drop a Hugging Face model link there or in the catalog, or paste a model link or `owner/repository` into catalog search. Repository results use the panel backdrop. Only GGUF model choices appear; complete split weights appear once with their combined size, and installation still requires review.
- Model settings → Port delegates preferences and collision handling to the lifecycle controller. Port changes on a registered model require explicit restart confirmation; UI clients use only the inspected, verified endpoint.
- Settings → Sleep idle models configures llama.cpp at launch. The server unloads weights after inactivity and wakes on inference; explicit Stop in chat ends the server instead.
- Activity displays live system-wide CPU, GPU and available memory without writing samples into the event history.

## Hardware recommendations and optional hosted troubleshooting
- Add model ranks curated GGUFs against the Mac’s GPU limit and macOS reserve, including a context estimate. Recommendations require no network; loading catalog files or downloading weights does.
- Local services → Repair assistant is off by default. OpenRouter sign-in opens macOS web authentication and returns a one-time code; direct Anthropic and OpenAI connections require developer API keys. The assistant freezes the diagnostic for one explicit send. It includes the user-entered symptom, checklist flags, memory limits and model counts, not logs, names, paths or chat history. Credentials and advice are not saved by the app. Hosted inference requires internet and may be billed.
- The provider returns text only. A local checklist or restart uses app-owned controls and explicit approval; cloud advice is never interpreted as a command. The startup checklist never contacts a hosted provider.

## Review round: lifecycle, privacy and inference contracts
- Deletion approval covers concrete files and a specific worker, not a future occupant of the same port or a recursively removed directory. Candidate launch settings are distinct from reservations for running workers.
- Saved conversations belong to a model and chat mode; a Workspace grant is not a general-chat or browser grant. Fetch authorization applies to each connection, not just a URL string.
- Slot counts come from the non-waking metrics route on the patched worker. Optional idle checkpoints belong to the lifetime of that worker. `tests/test_runtime_idle.py` exercises both settings against an actual GGUF and server binary.

## Review round: on-demand client serving
- Model discovery is passive. The unified router advertises installed models by stable ID; only a completion request may enter the app's launch admission flow. Never infer a ready worker from a library entry.
- A routed switch can retire one tracked sleeper only by asking that worker to commit a sleep-only shutdown. A status snapshot cannot authorize stopping a worker. Awake and unsupported peers keep the normal reviewed switch; admission is checked again after the old registration drains.

## Category audit (mandate checklist)
| Category | Status | Evidence |
|---|---|---|
| UI components & design system | Remediated (R1, R4) | DesignSystem row/pill tokens; IconTile; SizeText |
| Business logic & domain model | Clean (R7) | PlanContract; display-name contract cross-language parked |
| API interfaces & data contracts | Clean | endpoint/plan, SSE, web-chat state each single-consumer; port contract parked |
| State management & data flow | Clean | Controls single-owner; PanelModel render-projection documented; flat acyclic |
| Data access & caching | Reviewed | Hub URLSession; WorkspaceFolder descriptor sandbox; ChatHistory scoped by model and grant |
| Configuration & environment | Clean (R5) | sources.sh; UserDefaults keys single-use |
| Error handling & retry | Clean | typed errors per layer; downloads pause/retry; refresh busy-guard |
| Logging & observability | Clean | PanelLog sole tail; errorMarkers single; zero production print |
| Permissions & authentication | Clean | WorkspaceFolder grants, WebChatHTTP bearer, SMAppService — one each |
| Naming, directories, modules | Audit-clean (R6) | scope-isolated shorthands kept; flat module per ADR-0001 |
| Utilities & shared infrastructure | Remediated (R1, R4, R5) | tokens, SizeText, IconTile, sources.sh |
| Testing/build/toolchain | Remediated (R3, R5) | check-architecture.sh in verify chain; harness wiring; single source list |

## Pending (product-gated; see TASKPOOL Parked)
Alias/display-name cross-language contract; model uninstall; client-side tok/s estimator; framework split; panel route presentation.

## Verify chain
`./install.sh --no-open` → `sh tests/check-panel.sh qwen 8089 OUT` → `python3 -m unittest test_lifecycle test_status` (in tests/) → `sh scripts/harness-tests.sh`.