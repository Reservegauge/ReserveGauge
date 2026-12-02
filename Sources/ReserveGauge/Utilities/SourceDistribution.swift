import Foundation

/// The local source bundle has its own identity. It leaves shared provider
/// hooks, the global shortcut and official download counters alone.
enum SourceDistribution {
    static var allowsBundledIntegrations: Bool {
        Bundle.main.bundleIdentifier == "com.reservegauge.app"
    }
}
