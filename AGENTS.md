All app-owned UI stays in the existing menu-bar popover. Add destinations to `PanelRoute`, keep Back in the shared shell, and preserve the originating screen. Do not open new windows, browser tabs, or Finder for normal workflows. Only explicit macOS permission requests may leave the panel.

Show installation progress and Pause/Resume in the model’s existing row. Do not repeat the model in a separate downloads section.

Open chat renders native text over the popover backdrop and calls the verified loopback API directly. Only Workspace may use a folder or offer file tools. Resizing must preserve drafts and in-flight replies. Keep the transcript clear and use a solid background for Reduce Transparency.

Chat rendering checks on macOS:

- After `./install.sh --no-open`, run `sh tests/check-panel.sh MODEL_ID PORT OUTPUT_DIRECTORY` with a ready model. The test sends a native chat message and checks the draft and reply survive Back and resizing.
- For Workspace, run `xcrun swiftc WorkspaceChat.swift WorkspaceFolder.swift tests/test_chat_stream.swift -o "$TMPDIR/test-chat-stream" && python3 tests/test_chat_stream.py "$TMPDIR/test-chat-stream"`. The loopback fixture withholds the end of a reply until its first text is visible.
