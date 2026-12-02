import Foundation
import Sparkle

/// Update lifecycle state surfaced inline in the popover instead of Sparkle's
/// native windows — no separate window, no Dock-icon flash, app stays
/// `.accessory` throughout.
enum UpdateUIState: Equatable {
    case idle
    case checking
    case updateAvailable(version: String)
    case downloading(progress: Double?)
    case extracting(progress: Double?)
    case readyToInstall
    case installing
    case upToDate
    case error(String)
}

/// A custom `SPUUserDriver` that renders update state as `@Published` data
/// for PopoverView instead of Sparkle's standard alert windows. Sparkle still
/// owns all the actual download/verify/install mechanics; this only replaces
/// the UI shell.
@MainActor
final class PopoverUpdateDriver: NSObject, ObservableObject {
    static let shared = PopoverUpdateDriver()

    @Published private(set) var state: UpdateUIState = .idle

    /// Single slot: `showUpdateFound` and `showReadyToInstallAndRelaunch` are
    /// never active at the same time, and share the same choice type.
    private var pendingChoiceReply: ((SPUUserUpdateChoice) -> Void)?
    private var checkCancellation: (() -> Void)?
    private var downloadCancellation: (() -> Void)?
    private var expectedContentLength: UInt64 = 0
    private var receivedLength: UInt64 = 0
    private var idleResetWork: DispatchWorkItem?

    private override init() { super.init() }

    // MARK: - Actions from the popover UI

    func install() { pendingChoiceReply?(.install) }
    func skip() { pendingChoiceReply?(.skip) }
    func dismiss() {
        if let reply = pendingChoiceReply { reply(.dismiss) } else { checkCancellation?() ?? downloadCancellation?() }
    }

    private func scheduleIdleReset(after seconds: TimeInterval = 3) {
        idleResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.state = .idle }
        idleResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}

extension PopoverUpdateDriver: SPUUserDriver {
    nonisolated func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        // No UI for the one-time "may we check automatically?" prompt — just
        // default to on, no system-profile sharing.
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    nonisolated func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        MainActor.assumeIsolated {
            idleResetWork?.cancel()
            checkCancellation = cancellation
            state = .checking
        }
    }

    nonisolated func showUpdateFound(with appcastItem: SUAppcastItem, state updateState: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        MainActor.assumeIsolated {
            pendingChoiceReply = reply
            state = .updateAvailable(version: appcastItem.displayVersionString)
        }
    }

    nonisolated func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    nonisolated func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    nonisolated func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        MainActor.assumeIsolated {
            checkCancellation = nil
            state = .upToDate
            scheduleIdleReset()
        }
        acknowledgement()
    }

    nonisolated func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        MainActor.assumeIsolated {
            state = .error(error.localizedDescription)
            scheduleIdleReset(after: 6)
        }
        acknowledgement()
    }

    nonisolated func showDownloadInitiated(cancellation: @escaping () -> Void) {
        MainActor.assumeIsolated {
            downloadCancellation = cancellation
            receivedLength = 0
            expectedContentLength = 0
            state = .downloading(progress: nil)
        }
    }

    nonisolated func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        MainActor.assumeIsolated { self.expectedContentLength = expectedContentLength }
    }

    nonisolated func showDownloadDidReceiveData(ofLength length: UInt64) {
        MainActor.assumeIsolated {
            receivedLength += length
            let progress = expectedContentLength > 0 ? Double(receivedLength) / Double(expectedContentLength) : nil
            state = .downloading(progress: progress)
        }
    }

    nonisolated func showDownloadDidStartExtractingUpdate() {
        MainActor.assumeIsolated { state = .extracting(progress: nil) }
    }

    nonisolated func showExtractionReceivedProgress(_ progress: Double) {
        MainActor.assumeIsolated { state = .extracting(progress: progress) }
    }

    nonisolated func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        MainActor.assumeIsolated {
            pendingChoiceReply = reply
            state = .readyToInstall
        }
    }

    nonisolated func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        MainActor.assumeIsolated { state = .installing }
    }

    nonisolated func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    nonisolated func dismissUpdateInstallation() {
        MainActor.assumeIsolated {
            pendingChoiceReply = nil
            checkCancellation = nil
            downloadCancellation = nil
            // Sparkle calls this right after showUpdateNotFoundWithError /
            // showUpdaterError to tear down the session — but those states
            // already show their message on their own timer, so don't stomp
            // them back to idle immediately.
            switch state {
            case .upToDate, .error: break
            default:
                idleResetWork?.cancel()
                state = .idle
            }
        }
    }
}
