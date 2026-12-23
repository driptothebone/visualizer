#!/bin/bash
set -euo pipefail
: "${QUOTA_TEST_SCRATCH:?Set QUOTA_TEST_SCRATCH to an isolated task scratch directory}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
mkdir -p "$QUOTA_TEST_SCRATCH"
cd "$ROOT"
swiftc -module-cache-path "$QUOTA_TEST_SCRATCH/module-cache" \
    Sources/ClaudeVisualizerCore/QuotaHistory.swift \
    Sources/ClaudeVisualizerCore/QuotaHistoryCapture.swift \
    Sources/ClaudeVisualizerCore/PeerState.swift \
    Sources/ClaudeVisualizerCore/SessionFolderName.swift \
    Sources/ClaudeVisualizerCore/PeerRules.swift \
    Sources/ClaudeVisualizerCore/PeerToolSummary.swift \
    Sources/ClaudeVisualizerCore/HermesConversationMetadata.swift \
    Sources/ClaudeVisualizerCore/ExternalStateRules.swift \
    Sources/ClaudeVisualizerCore/SessionLifecycle.swift \
    Sources/ClaudeVisualizerCore/RateLimits.swift \
    Sources/ClaudeVisualizerCore/RateLimitRowVisibility.swift \
    Sources/ClaudeVisualizerCore/NousUsageWindow.swift \
    Sources/ClaudeVisualizerCore/ClaudeQuotaLoginRules.swift \
    Sources/ClaudeVisualizerCore/QuotaAccountProjection.swift \
    Sources/ClaudeVisualizerCore/DomainTiming.swift \
    Sources/ClaudeVisualizerCore/AccountFingerprintRules.swift \
    Sources/ClaudeVisualizerCore/SubscriptionConnectorModels.swift \
    Sources/ClaudeVisualizerCore/SubscriptionConnectorLane.swift \
    Sources/ClaudeVisualizerCore/NetworkStateProjection.swift \
    Sources/ClaudeVisualizerCore/BoundedMemo.swift \
    Sources/ClaudeVisualizerCore/T3DashboardTitles.swift \
    Sources/ClaudeVisualizerCore/DashboardStateDTO.swift \
    Sources/ClaudeVisualizerCore/DashboardReportDTO.swift \
    Sources/ClaudeVisualizerCore/DashboardNetworkScope.swift \
    Sources/ClaudeVisualizerCore/SecureAtomicFileWriter.swift \
    Sources/ClaudeVisualizerCore/SecureDirectory.swift \
    Tests/QuotaHistoryTests/FixtureDependencies.swift \
    Tests/QuotaHistoryTests/main.swift -o "$QUOTA_TEST_SCRATCH/quota-history-tests"
"$QUOTA_TEST_SCRATCH/quota-history-tests"
