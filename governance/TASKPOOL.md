# Optimization task pool

Priority order (value ÷ risk). Items requiring product decision or major change are parked at the bottom.

## Active
- [ ] Unified Router custom port & integration test: add custom port input in `StarterGuide.swift` plus an end-to-end loopback HTTP test for `LocalModelRouter` (`/health`, `/v1/models`, streaming `/v1/chat/completions`).
- [ ] Unify Catalog's overlapping `"Add from Mac…"` and `"Scan folder…"` buttons (`src/Catalog/CatalogUI.swift`).
- [ ] Live panel verification & commit: run `sh tests/check-panel.sh MODEL_ID PORT OUT` against a serving model and commit Rounds 27–33 using Conventional Commits.

## Parked — pending confirmation
- [ ] Split workspaces/model-control/page into frameworks (major architecture; defer past ~10k LoC).
- [ ] Client-side tok/s estimator to stabilize the check-panel metrics step for short generations (product/behavioral decision).
- [ ] Overlay memory-budget and login panels as separate routes vs PresentationKit — no change unless a second entry point appears.

## Done
- [x] Round 79: Require Roster Developer ID signing for CI and release DMGs, and default to it locally.
- [x] Round 78: Structured single-step plans, visual grounding, distinct controls and selected menu values, plus a repeatable Roster-on-Roster benchmark.
- [x] Round 77: Default Window screenshots on with verified Vision and both grants. Persist independent opt-outs without restoring window contents.
- [x] Round 76: Run Computer Use in Model Controls with inline access buttons and separate screenshot controls. Refresh component checks when opened.
- [x] Round 75: Group related controls across the popover, keep serving and download actions available together, improve keyboard selection and preserve the reader’s place in chat.
- [x] Round 74: Per-model Vision controls, projector setup guidance and text-only launches.
- [x] Round 73: Adaptive model settings, capability-aware local routing, benchmark-guided optimization, and optional vision projector pairing through catalog review.
- [x] Round 72: Derive available features from verified launches, template properties and GGUF metadata, independently of aliases and tool permissions.
- [x] Round 71: No-selection Quick Ask Service and explicit team signing for native Spotlight actions.
- [x] Round 70: Opt-in Qwen4 Splash vision, package upgrades, memory admission, local image requests and live color checks.
- [x] Round 69: Draft Question in Roster from Spotlight and Shortcuts, with review before sending.
- [x] Round 68: Shared model controls, consistent preference switches and enforced per-model chat tools with session-only file requests.
- [x] Round 67: Quick Ask and custom shortcuts, selected-text Services, App Intents for Shortcuts and Spotlight.
- [x] Round 66: Opt-in Computer Use with local Guide, reviewed Act, optional window screenshots and macOS permission recovery.
- [x] Round 65: Automatic Splash request rotation with live memory admission, two-slot fallback and fixed concurrency overrides.
- [x] Workload-aware Add model recommendations: plan for chat or coding context, prefer a suitable installed model, and separate measured speed and revision-specific quality from download size.
- [x] Round 46: Panel-wide UI/UX pass — `panelColumn` wide-layout cap, icon/count section headings, `PanelEmptyState`, compact dashboard toolbar/rows, chat starters and folder header, consolidated history actions, catalog recommendation cards and review heading, settings Auto reset, and centered confirmation cards. Verified with install, check-panel screens, harness UI stages and the architecture gate; the omp-link contract is failing from an uncommitted test change outside this round.
- [x] Round 43: Compact MoE & Q4 KV quick wins — sparse MoE launch admission (`ModelFootprint.sparseMoEBaseGiB`, GGUF + MLX expert metadata), end-to-end `KVCacheQuantization` (`F16` / `Q8` / `Q4`) across `ModelRuntimeProfile`, `admission.swift`, `models.sh`, `mlx-worker`, `ModelBenchmarkResult`, and `ModelContextEditor`, plus 2–3 bit Dynamic/imatrix catalog speed ranking and 3-bit MLX / Compact MoE recommendation cards.
- [x] Round 41: Fastest-by-default Apple Silicon settings — Warm KV cache across sleep (`SlotCachePreference`) and per-family `SamplingPreset` ON by default, top Native MLX recommendation card in `StarterModels.swift`, and fastest-measured / MLX default model selection in `LocalModelRouter` + `scripts/roster`.
- [x] Round 40: Agent-ready `mlx-worker` (tool calling, multi-turn `KVCache` prefix reuse, Anthropic `/v1/messages` SSE + `count_tokens`, OpenAI `/v1/responses`), MLX local folder scan + Hugging Face MLX catalog downloads + safe MLX Trash deletion (`Hub.swift`, `CatalogUI.swift`), and `Native MLX worker` status + custom Unified Router port editor (`StarterGuide.swift`).
- [x] Round 39: Optional native `mlx-swift` worker backend (`ADR-0002`) — `MLXMetadata.swift` shared by app + `model-admission`, `mode_kind = mlx` admission and `models.sh` lifecycle, `Hub`/`LocalModel`/`Dashboard` `MLX` badge support, standalone `workers/mlx-worker` SwiftPM package + `packaging/build-mlx-worker.sh`, and optional `install.sh` bundling.
- [x] Round 38: Paired `mmproj` visibility in Catalog & Review installation (`Hub.pairedProjector`), config-tagged `ModelBenchmarkResult` with stale-measurement notice and side-by-side `Compare` table in `ModelBenchmarkRow`, and `governance/ADR-0002.md` for an optional isolated native `mlx-worker` backend.
- [x] Round 37: Coding-agent protocol expansion, CLI, and inference presets — Anthropic `/v1/messages` (+ `count_tokens`), OpenAI `/v1/responses` (+ `input_tokens`), and `/v1/embeddings` in `LocalModelRouter`; role aliases (`roster/code`, `roster/fast`, `roster/vision`), optional tool-call JSON repair + `<tool_call>` rescue, and passive prompt-cache telemetry; bundled `scripts/roster` CLI + `RosterCLISetup` + Claude Code/Codex snippets; per-family `SamplingPreset` (`sampling/<id>`); Dynamic/imatrix (`UD-`/`AD-`) quant speed ranking and benchmark rank in Model settings.
- [x] Round 33: Full macOS UI/UX polish pass across DesignSystem, Header/Notices/Model Settings, Dashboard, Chat/Workspace/Markdown, Settings/Preferences, Catalog/Recommended Models, Activity, and Repair Assistant; wired live parallel-slot KV estimate, size-sorted draft candidates, and Unified Router Copy URL.
- [x] Saved chat sessions UI: wired `savedSessions`, restore, save, delete, and Markdown export into the Chat **History** menu (`ChatView.swift`).
- [x] Rounds 29–32: Unified loopback API router (`LocalModelRouter` + dynamic `max_tokens / 2` thinking-headroom clamp) + copyable client snippets (`ClientSnippets`); Apple Silicon inference controls (`--parallel`, `--model-draft`, `--slot-save-path`); live occlusion-aware `/slots` KV telemetry + 1-click llama.cpp timings/RSS benchmark; vision `mmproj` auto-attach (`--mmproj-path`), chat snapshot save + Markdown export, and Carbon `GlobalHotkey`.
- [x] Round 28: Dashboard live health warning links, Model settings header disk-size badge, Settings `TimelineView` cleanup + `omp plugin` status label, and Chat composer file/image attach button.
- [x] Round 27: Option A runtime resilience (admission-gated per-model `ctx/<id>` with optional Q8 KV cache, `reasoning/<id>` → `--reasoning-budget`, passive `/slots` + log health readout, `plugins/omp-roster/index.ts` headroom/maxTokens/`enable_thinking` fixes), safe Trash-based Model Delete / Remove (refuses external scanned folders), and UI/UX polish across Dashboard, Model settings, Chat, Catalog, and Activity footer.
- [x] Round 20: pre-download catalog fit and per-model review headroom from revision sizes; largest fitting complete family highlighted without selecting it. Hybrid launch admission respects the recurrent-layer mask.
- [x] Round 15: `/research` — model-planned public https sources fetched through `FetchGate` (never a tool call), cited synthesis, failed sources surfaced. Out of scope by design: libgen.li or any shadow-library download; the app reaches only public https pages through the audited gate.
- [x] Round 13: truthful `/v1/models` capabilities (patched llama-server build, chat+tools advertised; user decision for a capability-gating client UI). Per-model selector in Preferences → Model capabilities (`--capabilities` flag + caps file); restart applies.
- [x] Round 12: sandboxed `fetch_url` tool implemented per design (FetchGate gate, tool schema, per-call gating, hermetic contract test, live path verified). User decision: fetch available in all chats; folder tools stay Workspace-only.
- [x] Round 11: GGUFReader recursion fix + deepseek launch-contract test; full gate green (rc 0).
- [x] Round 10: shared GGUF low-level reader (`GGUFReader.swift`) compiled into app + admission; admission @main-ified; regression fixed in round 11.
- [x] Round 9: governance discoverability in AGENTS.md (standards + verify chain surface for agents).
- [x] Round 8: contract test `tests/test_name_contract.py` enforces the cross-language display-name rule; negative-tested in verify chain.
- [x] Round 7: canonical `PlanContract` verdict parse (single source; 4 call sites); full gate green.
- [x] Full 12-category audit table recorded in PROGRESS; all clean/remediated or product-gated.
- [x] Round 6: naming/deviation audit — no actionable items (documented).
- [x] Round 5: single-source Swift compile list (`scripts/sources.sh`); all build/lint paths consume it.
- [x] Round 4: canonical `SizeText.bytes` + `IconTile`; deleted duplicate formatter and 4 tile formulas; suite + lint green.
- [x] Convergence audit: no further high-value safe mechanical refactors; remainder gated on parked decisions.
- [x] Round 3: `scripts/check-architecture.sh` lint gate wired into the harness verify chain; negative-tested.
- [x] Round 2: folded shallow `CatalogResults` forwarder into `CatalogBrowser`; deleted its unused `Downloads` state; suite green.
- [x] Round 1: tokenized card-row + pill surfaces (`DesignSystem.swift`), migrated 10 sites, deleted inline tokens; full gate green.
- [x] Wire 6 orphaned Swift unit tests into `scripts/harness-tests.sh`.
- [x] Popover position regression fix (ADR-0001).