import Foundation
import Network
import Sparkle

@MainActor
final class UpdateAvailabilityObserver: NSObject, SPUUpdaterDelegate {
    typealias CancelToken = () -> Void
    typealias RetryTimerScheduler = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> CancelToken
    typealias NetworkRecoveryMonitorStarter = @MainActor (@escaping @MainActor () -> Void) -> CancelToken

    nonisolated static let defaultBackgroundRetryDelays: [TimeInterval] = [15, 60, 300, 900]
    nonisolated static let defaultNetworkRecoveryDelay: TimeInterval = 3

    var onUpdateReady: ((Bool) -> Void)?
    var onUpdateError: ((any Error) -> Void)?
    var onRetryBackgroundCheck: (() -> Void)?

    var hasReadyUpdate: Bool {
        immediateInstallHandler != nil
    }

    private let backgroundRetryDelays: [TimeInterval]
    private let networkRecoveryDelay: TimeInterval
    private let scheduleTimer: RetryTimerScheduler
    private let startNetworkRecoveryMonitor: NetworkRecoveryMonitorStarter

    private var userInitiatedUpdateCheck = false
    private var immediateInstallHandler: (() -> Void)?
    private var backgroundRetryAttempt = 0
    private var pendingRetryCancel: CancelToken?
    private var pendingNetworkMonitorCancel: CancelToken?

    init(
        backgroundRetryDelays: [TimeInterval] = UpdateAvailabilityObserver.defaultBackgroundRetryDelays,
        networkRecoveryDelay: TimeInterval = UpdateAvailabilityObserver.defaultNetworkRecoveryDelay,
        scheduleTimer: RetryTimerScheduler? = nil,
        startNetworkRecoveryMonitor: NetworkRecoveryMonitorStarter? = nil
    ) {
        self.backgroundRetryDelays = backgroundRetryDelays
        self.networkRecoveryDelay = networkRecoveryDelay
        self.scheduleTimer = scheduleTimer ?? UpdateAvailabilityObserver.defaultScheduleTimer
        self.startNetworkRecoveryMonitor = startNetworkRecoveryMonitor ?? UpdateAvailabilityObserver.defaultStartNetworkRecoveryMonitor
        super.init()
    }

    func markUserInitiatedUpdateCheck() {
        userInitiatedUpdateCheck = true
    }

    func cancelScheduledRetry() {
        clearPendingRetryHandles()
        backgroundRetryAttempt = 0
    }

    @discardableResult
    func installAndRelaunch() -> Bool {
        guard let immediateInstallHandler else { return false }
        cancelScheduledRetry()
        userInitiatedUpdateCheck = true
        immediateInstallHandler()
        return true
    }

    func updater(
        _: SPUUpdater,
        willInstallUpdateOnQuit _: SUAppcastItem,
        immediateInstallationBlock: @escaping () -> Void
    ) -> Bool {
        cancelScheduledRetry()
        immediateInstallHandler = immediateInstallationBlock
        onUpdateReady?(true)
        return true
    }

    func updater(_: SPUUpdater, willInstallUpdate _: SUAppcastItem) {
        cancelScheduledRetry()
        onUpdateReady?(false)
    }

    func updaterDidNotFindUpdate(_: SPUUpdater, error _: any Error) {
        userInitiatedUpdateCheck = false
        immediateInstallHandler = nil
        cancelScheduledRetry()
        onUpdateReady?(false)
    }

    func updater(_: SPUUpdater, didAbortWithError error: any Error) {
        immediateInstallHandler = nil
        onUpdateReady?(false)
        guard userInitiatedUpdateCheck else {
            return
        }
        userInitiatedUpdateCheck = false

        let nsError = error as NSError
        if nsError.domain == SUSparkleErrorDomain,
           nsError.code == SUError.noUpdateError.rawValue ||
           nsError.code == SUError.installationCanceledError.rawValue {
            return
        }

        onUpdateError?(error)
    }

    func updater(
        _: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: (any Error)?
    ) {
        handleCompletedUpdateCycle(updateCheck: updateCheck, error: error)
    }

    func handleCompletedUpdateCycle(updateCheck: SPUUpdateCheck, error: (any Error)?) {
        guard let error else {
            cancelScheduledRetry()
            return
        }

        guard updateCheck == .updatesInBackground else {
            let nsError = error as NSError
            if nsError.domain == SUSparkleErrorDomain,
               nsError.code == SUError.noUpdateError.rawValue {
                cancelScheduledRetry()
            }
            return
        }

        guard immediateInstallHandler == nil,
              Self.isRetryableBackgroundError(error) else {
            cancelScheduledRetry()
            return
        }

        scheduleNextBackgroundRetry()
    }

    static func isRetryableBackgroundError(_ error: any Error) -> Bool {
        let topError = error as NSError
        if topError.domain == SUSparkleErrorDomain {
            let nonRetryableCodes: Set<Int> = [
                Int(SUError.noUpdateError.rawValue),
                Int(SUError.installationCanceledError.rawValue),
                Int(SUError.runningFromDiskImageError.rawValue),
                Int(SUError.runningTranslocated.rawValue),
                Int(SUError.downgradeError.rawValue),
                Int(SUError.signatureError.rawValue),
                Int(SUError.validationError.rawValue),
                Int(SUError.noPublicDSAFoundError.rawValue),
                Int(SUError.insufficientSigningError.rawValue),
                Int(SUError.insecureFeedURLError.rawValue),
                Int(SUError.invalidFeedURLError.rawValue),
                Int(SUError.invalidUpdaterError.rawValue),
                Int(SUError.invalidHostBundleIdentifierError.rawValue),
                Int(SUError.invalidHostVersionError.rawValue),
                Int(SUError.incorrectAPIUsageError.rawValue),
                Int(SUError.installationWriteNoPermissionError.rawValue),
                Int(SUError.authenticationFailure.rawValue),
                Int(SUError.installationAuthorizeLaterError.rawValue)
            ]
            if nonRetryableCodes.contains(topError.code) {
                return false
            }
        }

        var queue: [NSError] = [topError]
        var inspected = 0
        while !queue.isEmpty, inspected < 16 {
            let current = queue.removeFirst()
            inspected += 1

            if current.domain == NSURLErrorDomain,
               retryableURLErrorCodes.contains(current.code) {
                return true
            }
            if current.domain == (kCFErrorDomainCFNetwork as String) {
                return true
            }
            if current.domain == SUSparkleErrorDomain,
               current.code == Int(SUError.downloadError.rawValue) ||
               current.code == Int(SUError.appcastError.rawValue) {
                return true
            }

            if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError {
                queue.append(underlying)
            }
            if let multiple = current.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
                queue.append(contentsOf: multiple)
            }
        }

        return false
    }

    private static let retryableURLErrorCodes: Set<Int> = [
        NSURLErrorTimedOut,
        NSURLErrorCannotFindHost,
        NSURLErrorCannotConnectToHost,
        NSURLErrorNetworkConnectionLost,
        NSURLErrorDNSLookupFailed,
        NSURLErrorResourceUnavailable,
        NSURLErrorNotConnectedToInternet,
        NSURLErrorBadServerResponse,
        NSURLErrorInternationalRoamingOff,
        NSURLErrorCallIsActive,
        NSURLErrorDataNotAllowed,
        NSURLErrorSecureConnectionFailed,
        NSURLErrorCannotLoadFromNetwork
    ]

    private func scheduleNextBackgroundRetry() {
        clearPendingRetryHandles()
        guard backgroundRetryAttempt < backgroundRetryDelays.count else {
            return
        }

        let delay = backgroundRetryDelays[backgroundRetryAttempt]
        backgroundRetryAttempt += 1

        pendingRetryCancel = scheduleTimer(delay) { [weak self] in
            self?.fireScheduledBackgroundRetry()
        }

        pendingNetworkMonitorCancel = startNetworkRecoveryMonitor { [weak self] in
            self?.accelerateRetryAfterNetworkRecovery()
        }
    }

    private func accelerateRetryAfterNetworkRecovery() {
        guard pendingRetryCancel != nil else { return }
        clearPendingRetryHandles()
        pendingRetryCancel = scheduleTimer(networkRecoveryDelay) { [weak self] in
            self?.fireScheduledBackgroundRetry()
        }
    }

    private func fireScheduledBackgroundRetry() {
        clearPendingRetryHandles()
        guard immediateInstallHandler == nil else { return }
        onRetryBackgroundCheck?()
    }

    private func clearPendingRetryHandles() {
        pendingRetryCancel?()
        pendingRetryCancel = nil
        pendingNetworkMonitorCancel?()
        pendingNetworkMonitorCancel = nil
    }

    private static func defaultScheduleTimer(
        delay: TimeInterval,
        action: @escaping @MainActor () -> Void
    ) -> CancelToken {
        let workItem = DispatchWorkItem {
            Task { @MainActor in
                action()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        return {
            workItem.cancel()
        }
    }

    private static func defaultStartNetworkRecoveryMonitor(
        onRecovered: @escaping @MainActor () -> Void
    ) -> CancelToken {
        final class RecoveryState: @unchecked Sendable {
            var sawUnsatisfied = false
            var didNotify = false
        }

        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "com.colerm.app.update-network-monitor")
        let state = RecoveryState()

        monitor.pathUpdateHandler = { path in
            if path.status != .satisfied {
                state.sawUnsatisfied = true
            } else if state.sawUnsatisfied, !state.didNotify {
                state.didNotify = true
                monitor.cancel()
                DispatchQueue.main.async {
                    Task { @MainActor in
                        onRecovered()
                    }
                }
            }
        }
        monitor.start(queue: queue)
        return {
            monitor.cancel()
        }
    }
}
