# Architecture progress — Roster (menu-bar app)

Status: converging. Every round is a closed loop: baseline → migrate → delete → verify → gate → record.

## Architecture map (module → responsibility → depends on)

| Module | Responsibility | Depends on |
|---|---|---|
| main.swift | App lifecycle, status item, popover, refresh/timer, launchd control (models.sh), navigation, notifications, auto-start, menu, clipboard, memory/login | all below |
| Dashboard.swift | Model library view + `PanelModel`/`SettingsStatus` types | Downloads, StarterModels |
| PanelRoutes.swift | Panel shell (header, route switch, log viewer, resize grip) | everything rendered |
| PanelPreferences.swift | Memory budget + Open-at-login panels (admin commands) | — |
| CatalogUI.swift | HF catalog (search/repo/files/install review) | Hub, Downloads |
| Hub.swift | HF API client, downloads (partials/resume/atomic publish), GGUF header validator | — |
| DownloadQueue.swift | Download state machine (pause/resume/dismiss/persist) | Hub, StarterModels |
| Downloads.swift | Download activity rows + install row | DownloadQueue |
| StarterModels.swift | Starter models, setup, API status guide, guide UI | Downloads, Hub, ExternalTransfer |
| WorkspaceChat.swift | ChatSession (SSE stream, tools, transcript, history store, drop reader) + native chat UI | Hub, ChatMarkdown, WorkspaceFolder |
| ChatMarkdown.swift | Markdown parse/render (shared data model) | — |
| WorkspaceFolder.swift | Folder grants + sandboxed read/write/create | — |
| SharedWebChat.swift / WebChatHTTP.swift | In-browser continuation of one general conversation | WorkspaceChat, ChatMarkdown |
| ExternalTransfer.swift | External download detection | StarterModels |
| DesignSystem.swift | Shared surface tokens (row, pill) | SwiftUI |

Dependency direction is acyclic; all Swift is one flat module (deliberate: ~5k LoC, single binary; framework split is a pending-major item).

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

## Offline recovery on this Mac

Keep **both** the trusted `dist/Local Models-this-Mac.zip` and a separate backup of `~/Models` (including `LocalModels/installed` and every model shard). The ZIP contains the app and its inference runtime, not the weights. Protect that backup: it can include chat history.
Settings → Local services and `./repair.sh doctor` report local tool versions. At startup the app checks the bundle signature before running its tools. From the installed app it also checks the offline kit and repairs missing kit files without replacing existing files. Destructive restores and model restarts remain explicit. Stop models and quit the app before running `~/Library/Application Support/Local Models/Recovery/restore.command`.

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

## Category audit (mandate checklist)
| Category | Status | Evidence |
|---|---|---|
| UI components & design system | Remediated (R1, R4) | DesignSystem row/pill tokens; IconTile; SizeText |
| Business logic & domain model | Clean (R7) | PlanContract; display-name contract cross-language parked |
| API interfaces & data contracts | Clean | endpoint/plan, SSE, web-chat state each single-consumer; port contract parked |
| State management & data flow | Clean | Controls single-owner; PanelModel render-projection documented; flat acyclic |
| Data access & caching | Clean | Hub URLSession single; WorkspaceFolder fd sandbox single; TranscriptStore single |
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