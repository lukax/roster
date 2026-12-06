# Optimization task pool

Priority order (value ÷ risk). Items requiring product decision or major change are parked at the bottom.

## Active
- (none)

## Parked — pending confirmation
- [ ] Model uninstall / Remove action (destructive; product decision).
- [ ] Split workspaces/model-control/page into frameworks (major architecture; defer past ~10k LoC).
- [ ] Client-side tok/s estimator to stabilize the check-panel metrics step for short generations (product/behavioral decision).
- [ ] Overlay memory-budget and login panels as separate routes vs PresentationKit — no change unless a second entry point appears.

## Done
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