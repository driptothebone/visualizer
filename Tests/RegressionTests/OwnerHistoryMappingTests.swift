import Foundation
import ClaudeVisualizerCore

func runEmptyOwnerHistoryMappingTests() {
    precondition(OwnerHistoryMapping.current == .empty)
    precondition(UsageBillingRouteRules.route(provider: "lab-node", baseURL: nil).billingClass == .unknown)
    precondition(UsageBillingRouteRules.route(provider: "custom", baseURL: "http://server.local:8000").providerID == "self-hosted")
    precondition(UsagePricingResolution.model("lab-node", provider: "lab-node", billing: .localSelfHosted, day: "2026-09-15") == "lab-node")
    precondition(UsageHistoryLabels.provider("self-hosted").key == "local")
    let counts = UsageLedgerCounts(inputTokens: 1000, outputTokens: 100)
    precondition(UsagePricingResolution.apiEquivalent(provider: "self-hosted", billing: .localSelfHosted, model: "deepseek-flash", counts: counts) != nil)
    precondition(UsagePricingResolution.apiEquivalent(provider: "self-hosted", billing: .localSelfHosted, model: "unidentified-local-model", counts: counts) == nil)
    print("Owner mapping absent: generic local pricing and unknown attribution passed")
}

func runOwnerHistoryMappingTests() {
    func check(_ value: @autoclosure () -> Bool, _ reason: String) {
        if !value() { fatalError("Owner mapping: " + reason) }
    }
    let imported = OwnerHistoryMapping.current
    check(imported.routes["lab-node"]?.displayName == "Lab node (local)", "explicit imported label")
    check(UsageBillingRouteRules.route(provider: "lab-node", baseURL: nil, ownerMapping: .empty).billingClass == .unknown,
          "without import a private provider name proves no route")
    let local = UsageBillingRouteRules.route(provider: "lab-node", baseURL: "http://server.local:8000", ownerMapping: .empty)
    check(local.billingClass == .localSelfHosted && local.providerID == "self-hosted", "generic private host works without owner knowledge")
    check(UsagePricingResolution.model("lab-node", provider: "lab-node", billing: .localSelfHosted,
          day: "2026-09-15", ownerMapping: .empty) == "lab-node", "no implicit owner calendar")
    check(UsagePricingResolution.model("lab-node", provider: "lab-node", billing: .localSelfHosted,
          day: "2026-09-15", ownerMapping: imported) == "LibertAIDAI/GLM-5.3-Flash-NVFP4", "import restores attribution")
    check(UsagePricingResolution.model("lab-node", provider: "lab-node", billing: .localSelfHosted,
          day: "2026-09-16", ownerMapping: imported) == "lab-node", "transition day stays ambiguous")
    check(UsageHistoryLabels.provider("lab-node", ownerMapping: .empty).key == "lab-node", "generic history keeps an unknown provider")
    check(UsageHistoryLabels.provider("lab-node", ownerMapping: imported).key == "local", "import restores history family")
    check(OwnerHistoryMapping.read(from: URL(fileURLWithPath: "/nonexistent/owner-history-mapping.json")) == .empty,
          "missing import is harmless")
    check((try? OwnerHistoryMapping.decode(Data("{\"schemaVersion\":99}".utf8))) == nil, "unsupported import rejected")
    print("Owner-only history mapping: imported attribution and generic defaults passed")
}
