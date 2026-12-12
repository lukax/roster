Keep app-owned UI in the menu-bar popover, with Back at the leading edge of the shared header. Only explicit macOS permission requests and the user’s Web chat links may leave the panel.

Show installation progress and Pause/Resume in the model’s existing row. Do not repeat the model in a separate downloads section.

Open chat renders native text over the popover backdrop and calls the verified loopback API directly. Only Workspace may use a folder or offer file tools. Resizing must preserve drafts and in-flight replies. Keep the transcript clear and use a solid background for Reduce Transparency.

Web chat defaults to the model's own llama.cpp chat (http://127.0.0.1:PORT/). Continuing the same native general conversation in the browser stays available from the same control's menu, and that view must send through the session, never a second frontend. Never expose Workspace tools or an unsent native draft. New conversation, a stopped model, or quitting the app invalidates old browser access.

Format completed assistant replies from one Markdown representation on both surfaces. Streaming text, tool output and file reviews stay literal. Never execute embedded markup or fetch linked images.

While generating, show llama.cpp’s cumulative output tokens and decode rate on both chat surfaces. Never infer token counts from text or stream events, or expose reasoning text.

Open on chat when a verified model is ready, otherwise show the model library. The chat header names the model; its status chip is the chat’s one menu (conversation actions, Web chat, Workspace, copying the OpenAI-compatible base URL, Model settings, Stop). Switch models from the library, which applies the memory checks and switch confirmation.

The library shows Chat on each serving model and identifies its read-only Workspace folder separately. Key saved grants by stable model ID, never by display name or port. A legacy bookmark without a model owner must not restore access.

Workspace may request a new `.txt` or `.md` file only after the user opts in for the open workspace. Preview the exact destination and complete text in the popover. A matching, explicit approval authorizes one create, never an overwrite, shell command, or standing write permission.

Any chat may fetch a public https URL with the sandboxed `fetch_url` tool: https-only, no credentials/cookies, every resolved address (and every redirect target) must be public — private, loopback, link-local (`169.254.x.x` metadata included), CGNAT, ULA and multicast are denied; pages larger than 64 KiB return their first 64 KiB marked as truncated, fetches time out at 12 s. `FetchGate.swift` is the single source of that policy and has a hermetic contract test. The folder tools (`list_directory`, `read_file`, `create_text_file`) remain Workspace-only and are denied in general chat.

`/research <question>` is client-side and available in any chat: a tool-free local completion plans up to three public https URLs, the app fetches each through `FetchGate.fetch` (4 KB per source, 12 KB total), and a second tool-free completion answers only from the numbered excerpts, citing them and marking every failed source unavailable. The plan text never enters the transcript and no tool call is offered in either pass.

Launch llama.cpp models with up to a 64K context so coding agents fit. Size the attention cache from GGUF metadata in memory admission; when it cannot be sized, keep the 8K context the base estimate covers.

Chat rendering checks on macOS:

- After `./install.sh --no-open`, run `sh tests/check-panel.sh MODEL_ID PORT OUTPUT_DIRECTORY` with a ready model. The test sends a native chat message and checks the draft and reply survive Back and resizing.
- For Workspace, run `xcrun swiftc $(. ./scripts/sources.sh; app_library_sources) tests/test_chat_stream.swift -o "$TMPDIR/test-chat-stream" && python3 tests/test_chat_stream.py "$TMPDIR/test-chat-stream"`. The loopback fixture withholds the end of a reply until its first text is visible.

Header icons (gear, expand, New chat, History, Web chat) are aligned by putting a uniform 26x24 `frame` + `contentShape` on each control, not on its label. Panel size is user-owned: the corner grip persists width/height (`panelCustomWidth`/`panelCustomHeight`), Expand always goes to the large default, collapse returns to the grip size (never factory), and navigation never resizes the popover.

App Settings has one entry point: the header cog immediately before Expand (⌘,), shown on every route except Settings itself. Do not add Settings buttons or menu items to the library, chat menus or Model settings. The Roster mark appears only on the library root; elsewhere Back takes the leading edge.

The check-panel "live generation metrics" step is sensitive to llama.cpp sending its `timings` object only at a coarse cadence (first event around 800 output tokens): short or cached generations can finish before any timing event, so "tok/s" never appears and the step fails. That is model/server timing behavior, not an app defect — verify with a longer generation before treating it as a regression.

Never change `panel.contentSize` while the popover is shown from a background pass (the status refresh): reflowing an open popover makes NSPopover's anchored frame stale, so the next open lands off-position. Apply size when closed (next open) or only from the user's explicit Expand/Restore or corner-grip gestures.

## Engineering standards (enforced)

- Use Conventional Commits 1.0.0 for every commit, including agent-authored commits. Follow the [commit message guidelines](CONTRIBUTING.md#commit-messages).
- `governance/` holds PROGRESS.md (architecture map + rounds ledger), ADR-0001.md (decisions), and TASKPOOL.md (open/parked work). Read them before large changes; record new rounds there.
- `scripts/check-architecture.sh` enforces: no raw `@State` (use `@StateObject`), no TODO/FIXME/HACK markers, every Swift source under `src/` declared once in `scripts/sources.sh`, governance artifacts present. It runs as the final stage of `scripts/harness-tests.sh`.
- `sh tests/check-launch-contracts.sh` checks the actual library names and worker aliases against `tests/model-names.tsv`, and pins the DeepSeek worker's compact launch profile.
- Design-system tokens live in `DesignSystem.swift` (rowSurface/pillSurface, SizeText, IconTile, PanelSection, PanelEmptyState, panelColumn, MeterBar) — the single source for surfaces and page rhythm.
- Full verify chain: `./install.sh --no-open` → `sh tests/check-panel.sh MODEL_ID PORT OUT` → `python3 -m unittest test_lifecycle test_status` (in tests/) → `sh scripts/harness-tests.sh`.
