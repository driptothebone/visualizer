import Foundation

/// Posted on the main thread after the CLI (the local control channel)
/// changes a setting that a Settings page keeps its own editable copy of
/// (agent-cli lane). An open page reloads that copy from its owner, so its
/// next change can never write the old values back over the CLI's change.
///
/// Every other setting the CLI can change is read live by its page: through
/// `UsageProviderBudgetCoordinator`, `PricingHealthMonitor`,
/// `ExternalServicesController`, `PeerStateClient`) or `@AppStorage`.
enum SettingsChangeNotice {
    /// `NotificationManager.shared.settings` changed (Settings › Notifications).
    static let notificationSettings = Notification.Name("VisualizerNotificationSettingsChanged")
    /// The self-hosted names changed (Settings › Connections › Self-hosted names).
    static let selfHostedNames = Notification.Name("VisualizerSelfHostedNamesChanged")

    static func post(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: nil)
    }
}
