# Architecture progress — Local Models (menu-bar app)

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