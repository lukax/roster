# Optimization task pool

Priority order (value ÷ risk). Items requiring product decision or major change are parked at the bottom.

## Active
- (none — all structural rounds complete; parked decisions in Parked await product confirmation.)

## Parked — pending confirmation
- [ ] Friendlier single source for the model display-name contract between Swift and `models.sh` (cross-language; requires accepting a contract test instead of shared code).
- [ ] Split workspaces/model-control/page into frameworks (major architecture; defer past ~10k LoC).
- [ ] Model uninstall/Remove action (destructive; product decision).
- [ ] Client-side tok/s estimator to stabilize the check-panel metrics step for short generations (product/behavioral decision).
- [ ] Overlay memory-budget and login panels as separate routes vs PresentationKit — no change unless a second entry point appears.

## Done
- [x] Round 7: canonical `PlanContract` verdict parse (single source; 4 call sites); full gate green.
- [x] Round 8: full 12-category audit table recorded; all clean/remediated or product-gated. CONVERGED.
- [x] Round 6: naming/deviation audit — no actionable items (documented).
- [x] Round 5: single-source Swift compile list (`scripts/sources.sh`); all build/lint paths consume it.
- [x] Round 4: canonical `SizeText.bytes` + `IconTile`; deleted duplicate formatter and 4 tile formulas; suite + lint green.
- [x] Convergence audit: no further high-value safe mechanical refactors; remainder gated on parked decisions.
- [x] Round 3: `scripts/check-architecture.sh` lint gate wired into the harness verify chain; negative-tested.
- [x] Round 2: folded shallow `CatalogResults` forwarder into `CatalogBrowser`; deleted its unused `Downloads` state; suite green.
- [x] Round 1: tokenized card-row + pill surfaces (`DesignSystem.swift`), migrated 10 sites, deleted inline tokens; full gate green.
- [x] Wire 6 orphaned Swift unit tests into `scripts/harness-tests.sh`.
- [x] Popover position regression fix (ADR-0001).