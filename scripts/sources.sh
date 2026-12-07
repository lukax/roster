#!/bin/sh
# Single source of the application's Swift source list (governance/ADR-0001).
# Every build, test, and lint entry point must consume this list; adding a new
# Swift source is a one-line change here and nowhere else.
app_sources() {
    printf '%s\n' \
        main.swift Dashboard.swift DesignSystem.swift PanelRoutes.swift GGUFReader.swift ModelFootprint.swift CoderModel.swift FetchGate.swift \
        PanelPreferences.swift RuntimeUpdates.swift AppRelease.swift Dependencies.swift HostedRepair.swift RepairAssistant.swift ModelActivity.swift DownloadQueue.swift Downloads.swift ExternalTransfer.swift \
        StarterModels.swift CatalogUI.swift Hub.swift ChatMarkdown.swift ChatAttachment.swift \
        WorkspaceChat.swift WorkspaceFolder.swift SharedWebChat.swift WebChatHTTP.swift OmpPluginSetup.swift
}