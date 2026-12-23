#!/bin/sh
# Production targets and the testable app source set. Paths are relative to the checkout.
inference_sources() {
    printf '%s\n' src/Inference/GGUFReader.swift src/Inference/MLXMetadata.swift src/Inference/ModelFootprint.swift src/Inference/CoderModel.swift src/Inference/ModelRuntimeProfile.swift src/Inference/ModelMeasurements.swift src/Inference/SplashCapacity.swift src/Inference/SplashPackage.swift
}

admission_sources() {
    printf '%s\n' packaging/admission.swift
    inference_sources
}

app_library_sources() {
    inference_sources
    printf '%s\n' \
        src/App/Controls.swift src/App/ModelControllerProcess.swift src/App/ModelNotifier.swift src/App/GlobalHotkey.swift \
        src/Inference/LocalModelRouter.swift src/Inference/AutopilotRouter.swift src/Inference/RouterToolLoop.swift src/Inference/ModelBenchmark.swift src/Inference/LoopbackHTTP.swift \
        src/Inference/ModelCapabilities.swift \
        src/Library/LocalModel.swift src/Panel/Dashboard.swift src/Panel/DesignSystem.swift src/Panel/PanelRoutes.swift \
        src/Settings/StarterGuide.swift src/Settings/PanelPreferences.swift src/Settings/Dependencies.swift \
        src/Updates/RuntimeUpdates.swift src/Updates/AppRelease.swift src/Activity/ModelActivity.swift src/Activity/LiveTelemetry.swift \
        src/Settings/OpenCodeConnectionRow.swift \
        src/Updates/AppUpdateInstall.swift src/Updates/AppUpdateDownload.swift src/Updates/AutomaticAppInstaller.swift \
        src/Repair/HostedRepair.swift src/Repair/RepairAssistant.swift \
        src/Integrations/OmpPluginSetup.swift src/Integrations/OmpPluginConnection.swift src/Integrations/ClientSnippets.swift \
        src/Integrations/OpenCodeSetup.swift src/Integrations/RosterCLISetup.swift \
        src/Integrations/QuickAsk.swift src/Panel/QuickAskView.swift src/Integrations/RosterIntents.swift \
        src/Catalog/DownloadQueue.swift src/Catalog/Downloads.swift src/Catalog/ExternalTransfer.swift \
        src/Catalog/StarterModels.swift src/Catalog/CatalogUI.swift src/Catalog/RepositorySearch.swift src/Catalog/CatalogQuality.swift src/Catalog/Hub.swift \
        src/Chat/ChatHistory.swift src/Chat/ChatSession.swift src/Chat/ChatView.swift src/Chat/LocalChatAPI.swift src/Chat/FetchGate.swift \
        src/Chat/ChatMarkdown.swift src/Chat/ChatAttachment.swift src/Chat/WorkspaceFolder.swift src/Chat/ParallelCodeDraft.swift \
        src/Chat/ComputerUse.swift src/Chat/ComputerWindow.swift src/Chat/ComputerUseView.swift \
        src/Chat/SharedWebChat.swift src/Chat/WebChatHTTP.swift
}

app_sources() {
    printf '%s\n' src/App/main.swift
    app_library_sources
}