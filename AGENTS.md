Keep app-owned UI in the menu-bar popover, with Back at the leading edge of the shared header. Only explicit macOS permission requests and the user’s Web chat links may leave the panel.

Show installation progress and Pause/Resume in the model’s existing row. Do not repeat the model in a separate downloads section.

Open chat renders native text over the popover backdrop and calls the verified loopback API directly. Only Workspace may use a folder or offer file tools. Resizing must preserve drafts and in-flight replies. Keep the transcript clear and use a solid background for Reduce Transparency.

Web chat is a browser view of the same native general conversation. It must send through that session, not the model's standalone frontend. Never expose Workspace tools or an unsent native draft. New conversation, a stopped model, or quitting the app invalidates old browser access.

Format completed assistant replies from one Markdown representation on both surfaces. Streaming text, tool output and file reviews stay literal. Never execute embedded markup or fetch linked images.

While generating, show llama.cpp’s cumulative output tokens and decode rate on both chat surfaces. Never infer token counts from text or stream events, or expose reasoning text.

Open on chat when a verified model is ready, otherwise show the model library. The chat header selects the model and copies its OpenAI-compatible base URL. Model selection must respect the same memory checks and switch confirmation as the library.

The library shows Chat on each serving model and identifies its read-only Workspace folder separately. Key saved grants by stable model ID, never by display name or port. A legacy bookmark without a model owner must not restore access.

Workspace may request a new `.txt` or `.md` file only after the user opts in for the open workspace. Preview the exact destination and complete text in the popover. A matching, explicit approval authorizes one create, never an overwrite, shell command, or standing write permission.

Launch llama.cpp models with up to a 64K context so coding agents fit. Size the attention cache from GGUF metadata in memory admission; when it cannot be sized, keep the 8K context the base estimate covers.

Chat rendering checks on macOS:

- After `./install.sh --no-open`, run `sh tests/check-panel.sh MODEL_ID PORT OUTPUT_DIRECTORY` with a ready model. The test sends a native chat message and checks the draft and reply survive Back and resizing.
- For Workspace, run `xcrun swiftc ChatMarkdown.swift WorkspaceChat.swift WorkspaceFolder.swift tests/test_chat_stream.swift -o "$TMPDIR/test-chat-stream" && python3 tests/test_chat_stream.py "$TMPDIR/test-chat-stream"`. The loopback fixture withholds the end of a reply until its first text is visible.
