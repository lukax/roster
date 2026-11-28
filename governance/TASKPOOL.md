# Optimization task pool

Priority order (value ÷ risk). Items requiring product decision or major change are parked at the bottom.

## Active
- (none — all structural rounds complete; parked decisions in Parked await product confirmation.)

## Parked — pending confirmation
- [ ] Sandboxed `fetch_url` tool (product decision; design ready): Workspace-only ChatTool; https-only + private/loopback/metadata-range deny (SSRF), no cookies/credentials, mid-stream 64 KiB cap, time budget; result surfaced as `[access]`; contract test for the URL validator. Application-level confinement again (app not OS-sandboxed).
- [ ] Model uninstall / Remove action (destructive; product decision).
- [ ] Split workspaces/model-control/page into frameworks (major architecture; defer past ~10k LoC).
- [ ] Client-side tok/s estimator to stabilize the check-panel metrics step for short generations (product/behavioral decision).
- [ ] Overlay memory-budget and login panels as separate routes vs PresentationKit — no change unless a second entry point appears.

## Done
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