//
// Copyright 2022 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import CryptoKit
import GRDB
import Intents
import SignalServiceKit
import SignalUI
import UIKit
import WebRTC

private func uncaughtExceptionHandler(_ exception: NSException) {
    if DebugFlags.internalLogging {
        Logger.error("exception: \(exception)")
        Logger.error("name: \(exception.name)")
        Logger.error("reason: \(String(describing: exception.reason))")
        Logger.error("userInfo: \(String(describing: exception.userInfo))")
    } else {
        let reason = exception.reason ?? ""
        let reasonData = Data(reason.utf8)
        let reasonHash = Data(SHA256.hash(data: reasonData)).base64EncodedString()

        var truncatedReason = reason.prefix(20)
        if let spaceIndex = truncatedReason.lastIndex(of: " ") {
            truncatedReason = truncatedReason[..<spaceIndex]
        }
        let maybeEllipsis = (truncatedReason.endIndex < reason.endIndex) ? "..." : ""
        Logger.error("\(exception.name): \(truncatedReason)\(maybeEllipsis) (hash: \(reasonHash))")
    }
    Logger.error("callStackSymbols: \(exception.callStackSymbols.joined(separator: "\n"))")
    Logger.flush()
}

/// Owns the state and behaviors of the app's lifecycle.
///
/// Lifecycle events are delivered by UIKit to ``AppDelegate``, which forwards
/// them here.
@MainActor
final class AppLifecycleManager: NSObject, UNUserNotificationCenterDelegate {

    static let shared = AppLifecycleManager()

    override private init() {
        super.init()
    }

    // MARK: - Constants

    private enum Constants {
        static let appLaunchesAttemptedKey = "AppLaunchesAttempted"
    }

    // MARK: - Lifecycle

    func willEnterForeground() {
        Logger.info("")

        // The disk may have filled while we were suspended, during which the
        // periodic check can't run. Check before notifying observers, which
        // may write to disk.
        if
            appReadiness.isAppReady,
            !mainAppContext.isRunningTests
        {
            AppEnvironment.shared.lowDiskSpaceMonitoringManager.checkDiskSpaceNow()
        }

        mainAppContext.applicationWillEnterForeground()
    }

    func didBecomeActive() {
        mainAppContext.applicationDidBecomeActive()

        if CurrentAppContext().isRunningTests {
            return
        }

        Logger.warn("")

        if didAppLaunchFail {
            return
        }

        appReadiness.runNowOrWhenAppDidBecomeReadySync { self.handleActivation() }

        // Clear all notifications whenever we become active.
        // When opening the app from a notification,
        // AppDelegate.didReceiveLocalNotification will always
        // be called _before_ we become active.
        clearAppropriateNotificationsAndRestoreBadgeCount()

        // On every activation, clear old temp directories.
        OWSFileSystem.clearOldTemporaryDirectories()

        // Ensure that all windows have the correct frame.
        AppEnvironment.shared.windowManagerRef.updateWindowFrames()
    }

    private let flushQueue = DispatchQueue(label: "org.signal.flush", qos: .utility)

    func willResignActive() {
        AssertIsOnMainThread()

        Logger.warn("")

        mainAppContext.applicationWillResignActive()

        if didAppLaunchFail {
            return
        }

        appReadiness.runNowOrWhenAppDidBecomeReadySync {
            self.refreshConnection(isAppActive: false)
        }

        clearAppropriateNotificationsAndRestoreBadgeCount()

        let backgroundTask = OWSBackgroundTask(label: #function)
        flushQueue.async {
            defer { backgroundTask.end() }
            Logger.flush()
        }
    }

    func didEnterBackground() {
        Logger.info("")

        mainAppContext.applicationDidEnterBackground()

        if shouldKillAppWhenBackgrounded {
            owsFail("")
        }
    }

    func didReceiveMemoryWarning() {
        Logger.info("")
    }

    func willTerminate() {
        // If we reach this point, the app has launched & terminated successfully,
        // which means this flag can be cleared.
        CurrentAppContext().appUserDefaults().removeObject(forKey: Constants.appLaunchesAttemptedKey)
        Logger.info("")
        Logger.flush()
    }

    // MARK: - App Launch

    private nonisolated let appReadiness = AppReadinessImpl()

    private var mainAppContext: MainAppContext!
    private var launchContext: LaunchContext!

    /// The result of launching, which needs a window to be shown in.
    private enum LaunchOutcome {
        case failure(LaunchFailure)
        case launchInterface(LaunchInterface)
    }

    /// Set once the launch has an outcome, and cleared once it's been shown.
    ///
    /// The launch can finish (or fail) before the app has a window; if it
    /// launched in the background, that may never happen.
    private var pendingLaunchOutcome: LaunchOutcome?

    func didFinishLaunching(launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let launchStartedAt = CACurrentMediaTime()

        NSSetUncaughtExceptionHandler(uncaughtExceptionHandler(_:))

        // This should be the first thing we do.
        let mainAppContext = MainAppContext()
        SetCurrentAppContext(mainAppContext, isRunningTests: false)
        self.mainAppContext = mainAppContext

        let debugLogger = DebugLogger.shared
        debugLogger.enableTTYLoggingIfNeeded()
        DebugLogger.registerLibsignal()
        DebugLogger.registerRingRTC(appContext: mainAppContext)

        if mainAppContext.isRunningTests {
            return true
        }

        debugLogger.enableFileLogging(appContext: mainAppContext, canLaunchInBackground: true)
        DebugLogger.configureSwiftLogging()

        Logger.warn("Launching…")
        Logger.warn("applicationState: \(mainAppContext.reportedApplicationState.logString)")
        defer { Logger.info("Launched.") }

        BenchEventStart(title: "Presenting HomeView", eventId: "AppStart", logInProduction: true)
        appReadiness.runNowOrWhenUIDidBecomeReadySync { BenchEventComplete(eventId: "AppStart") }

        MessageFetchBGRefreshTask.register(appReadiness: appReadiness)

        let deviceSleepManager = DeviceSleepManagerImpl()
        let keychainStorage = KeychainStorageImpl(isUsingProductionService: TSConstants.isUsingProductionService)
        let deviceTransferRestore = DeviceTransferRestoreImpl(
            appReadiness: appReadiness,
            keychainStorage: keychainStorage,
        )

        AppEnvironment.setSharedEnvironment(AppEnvironment(
            appReadiness: appReadiness,
            deviceTransferRestore: deviceTransferRestore,
        ))

        // Check before opening the database, which may itself write to disk.
        if let additionalBytesRequiredToLaunch = LowDiskSpaceManager.additionalBytesRequiredToLaunch() {
            handleLaunchFailure(.preflight(.lowStorageSpaceAvailable(
                bytesRequired: additionalBytesRequiredToLaunch,
            )))
            return true
        }

        // This *must* happen before we try and access or verify the database,
        // since we may be in a state where the database has been partially
        // restored from transfer (e.g. the key was replaced, but the database
        // files haven't been moved into place)
        let didDeviceTransferRestoreSucceed = deviceTransferRestore.launchCleanup()

        let databaseStorage: SDSDatabaseStorage
        do {
            databaseStorage = try SDSDatabaseStorage(
                appReadiness: appReadiness,
                databaseFileUrl: SDSDatabaseStorage.grdbDatabaseFileUrl,
                keychainStorage: keychainStorage,
            )
        } catch KeychainError.notAllowed where mainAppContext.isInBackground() {
            notifyThatPhoneMustBeUnlocked()
        } catch {
            // It's so corrupt that we can't even try to repair it.
            Logger.error("Couldn't launch with broken database: \(error.grdbErrorForLogging)")
            handleLaunchFailure(.databaseLoadFailed(keychainStorage: keychainStorage))
            return true
        }

        // This must happen in appDidFinishLaunching or earlier to ensure we don't
        // miss notifications. Setting the delegate also seems to prevent us from
        // getting the legacy notification notification callbacks upon launch e.g.
        // 'didReceiveLocalNotification'
        UNUserNotificationCenter.current().delegate = self

        // If there's a notification, queue it up for processing. (This processing
        // may happen immediately, after a short delay, or never.)
        if let remoteNotification = launchOptions?[.remoteNotification] as? [AnyHashable: Any] {
            Logger.info("launched in response to an APNs push")
            Task {
                do {
                    try await processRemoteNotification(remoteNotification)
                } catch {
                    Logger.error("Failed to process remote notification: \(error)")
                }
            }
        }

        let appVersion = AppVersionImpl.shared
        appVersion.dumpToLog()
        appVersion.updateFirstVersionIfNeeded()

        let launchContext = LaunchContext(
            appContext: mainAppContext,
            databaseStorage: databaseStorage,
            deviceSleepManager: deviceSleepManager,
            keychainStorage: keychainStorage,
            launchStartedAt: launchStartedAt,
        )
        self.launchContext = launchContext

        let userDefaults = mainAppContext.appUserDefaults()
        if appVersion.lastAppVersionForCrashDetection != appVersion.currentAppVersion {
            userDefaults.removeObject(forKey: Constants.appLaunchesAttemptedKey)
        }
        appVersion.updateLastVersionForCrashDetection()

        // We need to do this _after_ we set up logging, when the keychain is unlocked,
        // but before we access the database or files on disk.
        let preflightError = checkIfAllowedToLaunch(
            mainAppContext: mainAppContext,
            appVersion: appVersion,
            didDeviceTransferRestoreSucceed: didDeviceTransferRestoreSucceed,
        )

        if let preflightError {
            handleLaunchFailure(.preflight(preflightError))
            return true
        }

        // If this is a regular launch, increment the "launches attempted" counter.
        // If repeatedly start launching but never finish them (ie the app is
        // crashing while launching), we'll notice in `checkIfAllowedToLaunch`.
        let appLaunchesAttempted = userDefaults.integer(forKey: Constants.appLaunchesAttemptedKey)
        userDefaults.set(appLaunchesAttempted + 1, forKey: Constants.appLaunchesAttemptedKey)

        // We _must_ register BGProcessingTask handlers synchronously in didFinishLaunching.
        // https://developer.apple.com/documentation/backgroundtasks/bgtaskscheduler/register(fortaskwithidentifier:using:launchhandler:)
        // WARNING: Apple docs say we can only have 10 BGProcessingTasks registered.
        let attachmentBackfillStore = AttachmentValidationBackfillStore()
        let attachmentValidationRunner = AttachmentValidationBackfillRunner(
            db: databaseStorage,
            store: attachmentBackfillStore,
            migrator: { DependenciesBridge.shared.attachmentValidationBackfillMigrator },
        )
        attachmentValidationRunner.registerBGProcessingTask(appReadiness: appReadiness)

        let backupRunner = BackupBGProcessingTaskRunner(
            backgroundMessageFetcherFactory: { DependenciesBridge.shared.backgroundMessageFetcherFactory },
            backupSettingsStore: BackupSettingsStore(),
            dateProvider: { Date() },
            db: databaseStorage,
            exportJobRunner: { DependenciesBridge.shared.backupExportJobRunner },
            tsAccountManager: { DependenciesBridge.shared.tsAccountManager },
        )
        backupRunner.registerBGProcessingTask(appReadiness: appReadiness)

        let localFileBackupRunner = LocalFileBackupBGProcessingTaskRunner(
            backgroundMessageFetcherFactory: { DependenciesBridge.shared.backgroundMessageFetcherFactory },
            localFileBackupStore: LocalFileBackupStore(),
            dateProvider: { Date() },
            db: databaseStorage,
            exportJobRunner: { DependenciesBridge.shared.localFileBackupExportJobRunner },
            tsAccountManager: { DependenciesBridge.shared.tsAccountManager },
        )
        localFileBackupRunner.registerBGProcessingTask(appReadiness: appReadiness)

        let databaseMigratorRunner = LazyDatabaseMigratorRunner(
            databaseStorage: databaseStorage,
            modelReadCaches: { SSKEnvironment.shared.modelReadCachesRef },
            tsAccountManager: { DependenciesBridge.shared.tsAccountManager },
            stickerManager: { DependenciesBridge.shared.stickerManager },
        )
        databaseMigratorRunner.registerBGProcessingTask(appReadiness: appReadiness)

        appReadiness.runNowOrWhenAppDidBecomeReadyAsync {
            Task {
                await attachmentValidationRunner.scheduleBGProcessingTaskIfNeeded()
                await backupRunner.scheduleBGProcessingTaskIfNeeded()
                await databaseMigratorRunner.scheduleBGProcessingTaskIfNeeded()
                await localFileBackupRunner.scheduleBGProcessingTaskIfNeeded()

#if targetEnvironment(simulator)
                // The simulator won't run BGProcessingTasks, but we still want to run
                // these migrations for simulators. So, if they're needed, run them.
                //
                // In production, users might interrupt these migrations, and that might
                // mean they `run()` multiple times (even after they've all finished). To
                // add coverage for these rare scenarios, run them redundantly, sometimes.
                //
                // Lastly, these are one-off migrations, and most test devices will run
                // them immediately and never again, so running them redundantly will help
                // provide coverage for otherwise dead code.
                if databaseMigratorRunner.startCondition() != .never || databaseMigratorRunner.simulatePriorCancellation() {
                    do {
                        try await databaseMigratorRunner.run()
                    } catch {
                        Logger.error("Encountered error during db migration: \(error)")
                    }
                }
#endif
            }
        }

        self.startLaunchPipeline(launchContext: launchContext)
        return true
    }

    private struct LaunchContext {
        let appContext: MainAppContext
        var databaseStorage: SDSDatabaseStorage
        let deviceSleepManager: DeviceSleepManagerImpl
        let keychainStorage: any KeychainStorage
        let launchStartedAt: CFTimeInterval
    }

    /// Runs the launch steps that don't need a window: setting up the app's
    /// environment, and migrating the database.
    private func startLaunchPipeline(launchContext: LaunchContext) {
        Logger.info("")
        Task {
            let (finalContinuation, sleepBlockObject) = await setUpMainAppEnvironment(launchContext: launchContext)
            self.didLoadDatabase(
                finalContinuation: finalContinuation,
                launchContext: launchContext,
                sleepBlockObject: sleepBlockObject,
            )
        }
    }

    // MARK: - UI Launch

    var window: UIWindow?

    /// Gives the app a window in `windowScene`, and shows the launch UI in it.
    ///
    /// The launch may not have finished yet, in which case this shows the
    /// loading view until it does. If the app launched into the background,
    /// this happens whenever a scene first connects, which may be long after
    /// the launch finished, or never.
    func connectUI(in windowScene: UIWindowScene) -> UIWindow {
        Logger.info("applicationState: \(mainAppContext.reportedApplicationState.logString)")

        if let window {
            // Our scene was replaced with a new one. Keep the windows we have,
            // and move them over to it.
            Logger.warn("Reconnecting to a new scene.")
            window.windowScene = windowScene
            AppEnvironment.shared.windowManagerRef.moveWindows(to: windowScene)
            return window
        }

        if mainAppContext.isRunningTests {
            let window = initializeWindow(in: windowScene, rootViewController: UIViewController())
            return window
        }

        switch pendingLaunchOutcome.take() {
        case .failure(let launchFailure):
            Logger.info("Showing a launch failure that was waiting for a window.")
            let viewController = terminalErrorViewController()
            let window = initializeWindow(in: windowScene, rootViewController: viewController)
            showLaunchFailureUI(launchFailure, from: viewController)
            return window

        case .launchInterface(let launchInterface):
            Logger.info("Showing a launch interface that was waiting for a window.")
            let window = initializeWindow(in: windowScene, rootViewController: LoadingViewController())
            configureGlobalUI(in: window)
            showLaunchInterface(
                launchInterface,
                inWindow: window,
                launchStartedAt: launchContext.launchStartedAt,
            )
            return window

        case nil:
            // Show LoadingViewController until the launch finishes.
            Logger.info("The launch hasn't finished; showing the loading view.")
            let window = initializeWindow(in: windowScene, rootViewController: LoadingViewController())
            configureGlobalUI(in: window)
            return window
        }
    }

    /// The app's scene went away.
    func disconnectUI() {
        Logger.info("")
    }

    private func initializeWindow(
        in windowScene: UIWindowScene,
        rootViewController: UIViewController,
    ) -> UIWindow {
        let window = OWSWindow(windowScene: windowScene)
        self.window = window
        mainAppContext.mainWindow = window
        window.rootViewController = rootViewController
        window.makeKeyAndVisible()
        return window
    }

    /// Shows the launch interface, or holds onto it until there's a window to
    /// show it in.
    private func handleLaunchInterface(
        _ launchInterface: LaunchInterface,
        launchStartedAt: CFTimeInterval,
    ) {
        guard let window else {
            Logger.info("The launch finished, but there's no window; waiting for a scene.")
            self.pendingLaunchOutcome = .launchInterface(launchInterface)
            return
        }
        showLaunchInterface(
            launchInterface,
            inWindow: window,
            launchStartedAt: launchStartedAt,
        )
    }

    private func showLaunchInterface(
        _ launchInterface: LaunchInterface,
        inWindow window: UIWindow,
        launchStartedAt: CFTimeInterval,
    ) {
        SignalApp.shared.showLaunchInterface(
            launchInterface,
            in: window,
            appReadiness: appReadiness,
            launchStartedAt: launchStartedAt,
        )
    }

    private func configureGlobalUI(in window: UIWindow) {
        let screenLockUI = AppEnvironment.shared.screenLockUI
        let windowManager = AppEnvironment.shared.windowManagerRef

        Theme.setupAppearance()

        screenLockUI.setupWithRootWindow(window)
        windowManager.setupWithRootWindow(window, screenBlockingWindow: screenLockUI.screenBlockingWindow)
        screenLockUI.startObserving()
    }

    @MainActor
    private func setUpMainAppEnvironment(
        launchContext: LaunchContext,
    ) async -> (AppSetup.FinalContinuation, DeviceSleepBlockObject) {
        let sleepBlockObject = DeviceSleepBlockObject(blockReason: "app launch")
        launchContext.deviceSleepManager.addBlock(blockObject: sleepBlockObject)

        let _currentCall = AtomicValue<SignalCall?>(nil, lock: .init())
        let currentCall = CurrentCall(rawValue: _currentCall)

        let schemaMigrationContinuation = AppSetup().start(
            appContext: launchContext.appContext,
            databaseStorage: launchContext.databaseStorage,
        )
        let globalsContinuation = await schemaMigrationContinuation.migrateDatabaseSchema()
        let dataMigrationContinuation = globalsContinuation.initGlobals(
            appContext: launchContext.appContext,
            appReadiness: appReadiness,
            deviceBatteryLevelManager: DeviceBatteryLevelManagerImpl(),
            deviceSleepManager: launchContext.deviceSleepManager,
            paymentsEvents: PaymentsEventsMainApp(),
            mobileCoinHelper: MobileCoinHelperSDK(),
            callMessageHandler: WebRTCCallMessageHandler(),
            currentCallProvider: currentCall,
            notificationPresenter: NotificationPresenterImpl(),
        )
        SUIEnvironment.shared.setUp(
            appReadiness: appReadiness,
            authCredentialManager: dataMigrationContinuation.authCredentialManager,
        )
        AppEnvironment.shared.setUp(
            appReadiness: appReadiness,
            callService: CallService(
                appContext: launchContext.appContext,
                appReadiness: appReadiness,
                authCredentialManager: dataMigrationContinuation.authCredentialManager,
                callLinkPublicParams: dataMigrationContinuation.callLinkPublicParams,
                callLinkStore: dataMigrationContinuation.dependenciesBridge.callLinkStore,
                callRecordDeleteManager: dataMigrationContinuation.dependenciesBridge.callRecordDeleteManager,
                callRecordStore: dataMigrationContinuation.dependenciesBridge.callRecordStore,
                callServiceSettingsStore: CallServiceSettingsStore(),
                cron: dataMigrationContinuation.dependenciesBridge.cron,
                databaseChangeObserver: dataMigrationContinuation.dependenciesBridge.databaseChangeObserver,
                db: dataMigrationContinuation.dependenciesBridge.db,
                deviceSleepManager: launchContext.deviceSleepManager,
                mutableCurrentCall: _currentCall,
                networkManager: dataMigrationContinuation.sskEnvironment.networkManagerRef,
                remoteConfig: dataMigrationContinuation.sskEnvironment.remoteConfigManagerRef.currentConfig(),
                signalService: dataMigrationContinuation.sskEnvironment.signalServiceRef,
                tsAccountManager: dataMigrationContinuation.dependenciesBridge.tsAccountManager,
            ),
        )
        let finalContinuation = await dataMigrationContinuation.migrateDatabaseData()
        finalContinuation.runLaunchTasksIfNeededAndReloadCaches()

        return (finalContinuation, sleepBlockObject)
    }

    private func didLoadDatabase(
        finalContinuation: AppSetup.FinalContinuation,
        launchContext: LaunchContext,
        sleepBlockObject: DeviceSleepBlockObject,
    ) {
        AssertIsOnMainThread()

        // First thing; clean up any transfer state in case we are launching after a transfer.
        // This needs to happen before we check any registration state.
        DependenciesBridge.shared.registrationStateChangeManager.cleanUpTransferStateOnAppLaunchIfNeeded()

        let regLoader = RegistrationCoordinatorLoaderImpl(dependencies: .from(self))

        // Before we mark ready, block message processing on any pending change numbers.
        let hasPendingChangeNumber = SSKEnvironment.shared.databaseStorageRef.read { transaction in
            regLoader.hasPendingChangeNumber(transaction: transaction)
        }
        if hasPendingChangeNumber {
            // The registration loader will clear the suspension later on.
            SSKEnvironment.shared.messagePipelineSupervisorRef.suspendMessageProcessingWithoutHandle(for: .pendingChangeNumber)
            DependenciesBridge.shared.preKeyManager.setIsChangingNumber(true)
        }

        let launchInterface = buildLaunchInterface(regLoader: regLoader)

        let hasInProgressRegistration: Bool
        switch launchInterface {
        case .registration, .secondaryProvisioning:
            hasInProgressRegistration = true
        case .chatList:
            hasInProgressRegistration = false
        }

        switch finalContinuation.setUpLocalIdentifiers(
            willResumeInProgressRegistration: hasInProgressRegistration,
            canInitiateRegistration: true,
        ) {
        case .corruptRegistrationState:
            handleLaunchFailure(.corruptRegistrationState)
        case nil:
            let backgroundTask = OWSBackgroundTask(label: #function)
            Task { @MainActor in
                defer { backgroundTask.end() }
                if !hasInProgressRegistration {
                    await LaunchJobs.run(databaseStorage: SSKEnvironment.shared.databaseStorageRef)
                }
                DispatchQueue.main.async {
                    self.setAppIsReady(
                        launchInterface: launchInterface,
                        launchContext: launchContext,
                    )
                    finalContinuation.dependenciesBridge.deviceSleepManager?.removeBlock(blockObject: sleepBlockObject)
                }
            }
        }
    }

    @MainActor
    private func setAppIsReady(
        launchInterface: LaunchInterface,
        launchContext: LaunchContext,
    ) {
        owsPrecondition(!appReadiness.isAppReady)
        owsPrecondition(!CurrentAppContext().isRunningTests)

        let appContext = launchContext.appContext
        let dependenciesBridge = DependenciesBridge.shared
        let db = DependenciesBridge.shared.db
        let cron = dependenciesBridge.cron

        // Choose a long interval so that app updates are the "only" trigger.
        cron.schedulePeriodically(
            uniqueKey: .cleanUpObsoleteKeyValueStores,
            approximateInterval: .year,
            mustBeRegistered: false,
            mustBeConnected: false,
            operation: {
                await KeyValueStoreDeleter(db: db).cleanUpDeprecatedCollections()
            },
        )

        let messageSendLog = SSKEnvironment.shared.messageSendLogRef
        cron.schedulePeriodically(
            uniqueKey: .cleanUpMessageSendLog,
            approximateInterval: .day,
            mustBeRegistered: false,
            mustBeConnected: false,
            operation: { try await messageSendLog.cleanUpExpiredEntries() },
        )

        var orphanedDataCleanerFailureCount = 0
        cron.schedulePeriodically(
            uniqueKey: .cleanUpOrphanedData,
            approximateInterval: 2 * .week,
            mustBeRegistered: true,
            mustBeConnected: false,
            operation: {
                // Prior to Cron, if the orphaned data cleaner encountered 3 errors, it
                // would give up until the app restarted. We maintain a similar behavior
                // here by throwing OWSRetryableErrors that bypass the cleanup operation
                // that's likely hitting repeated timeouts.
                // TODO: Make this better; remove this hack.
                if orphanedDataCleanerFailureCount >= 3 {
                    throw OWSRetryableError()
                }
                do {
                    try await OWSOrphanDataCleaner.cleanUp(shouldRemoveOrphanedData: true)
                } catch {
                    orphanedDataCleanerFailureCount += 1
                    throw error
                }
            },
        )

        cron.schedulePeriodically(
            uniqueKey: .cleanUpOrphanedAttachments,
            approximateInterval: 5 * .minute,
            mustBeRegistered: true,
            mustBeConnected: false,
            operation: {
                try await DependenciesBridge.shared.orphanedAttachmentCleaner.runUntilFinished()
            },
        )

        appReadiness.runNowOrWhenAppDidBecomeReadyAsync {
            Task.detached(priority: .low) {
                await FullTextSearchOptimizer(
                    appContext: appContext,
                    db: db,
                ).run()
            }
        }

        appReadiness.runNowOrWhenAppDidBecomeReadyAsync {
            Task.detached(priority: .low) {
                await AuthorMergeHelperBuilder(
                    appContext: appContext,
                    authorMergeHelper: DependenciesBridge.shared.authorMergeHelper,
                    db: db,
                    modelReadCaches: AuthorMergeHelperBuilder.Wrappers.ModelReadCaches(SSKEnvironment.shared.modelReadCachesRef),
                    recipientStore: RecipientStore(),
                ).buildTableIfNeeded()
            }
        }

        // Disable phone number sharing when rolling out PNP.
        //
        // TODO: Remove this once all builds are PNP-enabled.
        //
        // Once all builds are PNP enabled, we can remove this explicit migration
        // and simply treat the default as "nobody". The migration exists to ensure
        // old linked devices respect the setting before they upgrade.
        appReadiness.runNowOrWhenAppDidBecomeReadyAsync {
            guard db.read(block: SSKEnvironment.shared.udManagerRef.phoneNumberSharingMode(tx:)) == nil else {
                return
            }
            db.write { tx in
                guard SSKEnvironment.shared.udManagerRef.phoneNumberSharingMode(tx: tx) == nil else {
                    return
                }
                SSKEnvironment.shared.udManagerRef.setPhoneNumberSharingMode(
                    .nobody,
                    updateStorageServiceAndProfile: true,
                    tx: tx,
                )
            }
        }

        cron.schedulePeriodically(
            uniqueKey: .fetchStaleProfiles,
            approximateInterval: .day,
            mustBeRegistered: true,
            mustBeConnected: true,
            operation: {
                try await StaleProfileFetcher(
                    db: db,
                    profileFetcher: SSKEnvironment.shared.profileFetcherRef,
                    tsAccountManager: DependenciesBridge.shared.tsAccountManager,
                ).fetchSomeStaleProfiles()
            },
        )

        let groupV2Updates = SSKEnvironment.shared.groupV2UpdatesRef
        cron.scheduleFrequently(
            mustBeRegistered: true,
            mustBeConnected: true,
            operation: { try await groupV2Updates.autoRefreshGroups() },
        )

        // Run this even when we're not registered/connected/a primary to ensure we
        // prune any pending groups that have been deleted.
        let groupsV2 = SSKEnvironment.shared.groupsV2Ref
        cron.scheduleFrequently(
            mustBeRegistered: false,
            mustBeConnected: false,
            maxAverageBackoff: 6 * .hour,
            isRetryable: { !$0.isCancellation },
            operation: { try await groupsV2.processProfileKeyUpdates() },
        )

        appReadiness.runNowOrWhenAppDidBecomeReadyAsync {
            Task.detached(priority: .low) {
                YDBStorage.deleteYDBStorage()
                SSKPreferences.clearLegacyDatabaseFlags(from: appContext.appUserDefaults())
                try? launchContext.keychainStorage.removeValue(service: "TSKeyChainService", key: "TSDatabasePass")
                try? launchContext.keychainStorage.removeValue(service: "TSKeyChainService", key: "OWSDatabaseCipherKeySpec")
            }
        }

        let remoteReleaseNotesFetchingManager = RemoteReleaseNotesFetchingManager(
            db: db,
            attachmentContentValidator: DependenciesBridge.shared.attachmentContentValidator,
            attachmentManager: DependenciesBridge.shared.attachmentManager,
            blockingManager: SSKEnvironment.shared.blockingManagerRef,
            tsAccountManager: DependenciesBridge.shared.tsAccountManager,
            notificationPresenter: SSKEnvironment.shared.notificationPresenterRef,
            threadStore: DependenciesBridge.shared.threadStore,
            interactionStore: DependenciesBridge.shared.interactionStore,
            appVersion: AppVersionImpl.shared,
            dateProvider: { Date() },
            remoteReleaseNotesService: DependenciesBridge.shared.remoteReleaseNotesService,
            releaseNoteStore: ReleaseNoteStore(),
        )
        cron.schedulePeriodically(
            uniqueKey: .fetchMegaphones,
            approximateInterval: 3 * .day,
            mustBeRegistered: true,
            mustBeConnected: true,
            operation: { try await remoteReleaseNotesFetchingManager.syncRemoteReleaseNotes() },
        )

        appReadiness.runNowOrWhenAppDidBecomeReadyAsync {
            DependenciesBridge.shared.orphanedAttachmentCleaner.beginObserving()
        }

        appReadiness.runNowOrWhenMainAppDidBecomeReadyAsync {
            AttachmentDownloadRetryRunner.shared.beginObserving()
        }

        appReadiness.runNowOrWhenMainAppDidBecomeReadyAsync {
            let fetchJobRunner = CallLinkFetchJobRunner(
                callLinkStore: DependenciesBridge.shared.callLinkStore,
                callLinkStateUpdater: AppEnvironment.shared.callService.callLinkStateUpdater,
                db: db,
            )
            fetchJobRunner.observeDatabase(DependenciesBridge.shared.databaseChangeObserver)
            fetchJobRunner.setMightHavePendingFetchAndFetch()
            AppEnvironment.shared.ownedObjects.append(fetchJobRunner)
        }

        cron.schedulePeriodically(
            uniqueKey: .cleanUpViewOnceMessages,
            approximateInterval: .day,
            mustBeRegistered: false,
            mustBeConnected: false,
            operation: { try await ViewOnceMessages.expireIfNecessary() },
        )

        let tsAccountManager = DependenciesBridge.shared.tsAccountManager

        let backupRefreshManager = BackupRefreshManager(
            accountKeyStore: DependenciesBridge.shared.accountKeyStore,
            backupRequestManager: DependenciesBridge.shared.backupRequestManager,
            backupSettingsStore: BackupSettingsStore(),
            db: db,
            networkManager: SSKEnvironment.shared.networkManagerRef,
        )
        cron.schedulePeriodically(
            uniqueKey: .refreshBackup,
            approximateInterval: BackupRefreshManager.backupRefreshTimeInterval,
            mustBeRegistered: true,
            mustBeConnected: true,
            operation: {
                let registeredState = try tsAccountManager.registeredStateWithMaybeSneakyTransaction()
                try await backupRefreshManager.refreshBackup(
                    localIdentifiers: registeredState.localIdentifiers,
                    logger: PrefixedLogger(prefix: "[Backups][Refresh]"),
                )
            },
        )

        let preKeyManager = DependenciesBridge.shared.preKeyManager
        cron.scheduleFrequently(
            mustBeRegistered: true,
            mustBeConnected: true,
            operation: { try await preKeyManager.checkPreKeysIfNecessary() },
        )

        let storageServiceManager = SSKEnvironment.shared.storageServiceManagerRef
        storageServiceManager.registerForCron(cron)

        let keyTransparencyManager = dependenciesBridge.keyTransparencyManager
        keyTransparencyManager.registerSelfCheckForCron(cron: cron)

        // Note that this does much more than set a flag; it will also run all deferred blocks.
        appReadiness.setAppIsReadyUIStillPending()

        Task {
            let backgroundTask = OWSBackgroundTask(label: "AppLaunchesAttemptedCleanup")
            defer { backgroundTask.end() }

            // Wait a few seconds after the app has launched to clear the
            // counter, in case something is causing us to repeatedly crash not
            // *during* launch, but just after.
            try! await Task.sleep(nanoseconds: 3.clampedNanoseconds)
            appContext.appUserDefaults().removeObject(forKey: Constants.appLaunchesAttemptedKey)
        }

        let recipientStore = RecipientStore()
        let registeredState = try? tsAccountManager.registeredStateWithMaybeSneakyTransaction()
        SSKEnvironment.shared.databaseStorageRef.read { tx in
            if let registeredState {
                let localIdentifiers = registeredState.localIdentifiers
                let deviceId = tsAccountManager.storedDeviceId(tx: tx)
                let localRecipient = recipientStore.fetchRecipient(serviceId: localIdentifiers.aci, transaction: tx)
                let deviceCount = localRecipient?.deviceIds.count ?? 0
                let linkedDeviceMessage = deviceCount > 1 ? "\(deviceCount) devices including the primary" : "no linked devices"
                Logger.info("localAci: \(localIdentifiers.aci), deviceId: \(deviceId) (\(linkedDeviceMessage))")
            } else {
                Logger.info("localAcI: not yet registered!")
            }
        }

        let profileManager = SSKEnvironment.shared.profileManagerRef
        cron.schedulePeriodically(
            uniqueKey: .fetchLocalProfile,
            approximateInterval: .day,
            mustBeRegistered: true,
            mustBeConnected: true,
            operation: {
                do {
                    _ = try await profileManager.fetchLocalUsersProfile(authedAccount: .implicit)
                    // Don't remove this -- fetching the local user's profile is special-cased
                    // and won't download the avatar via the normal mechanism.
                    try await profileManager.downloadAndDecryptLocalUserAvatarIfNeeded(authedAccount: .implicit)
                } catch {
                    Logger.warn("Couldn't fetch local user profile or avatar: \(error)")
                    throw error
                }
            },
        )

        cron.schedulePeriodically(
            uniqueKey: .fetchEmojiSearch,
            approximateInterval: 3 * .day,
            mustBeRegistered: false,
            mustBeConnected: true,
            operation: { try await EmojiSearchIndex.updateManifest() },
        )

        let blockingManager = SSKEnvironment.shared.blockingManagerRef
        cron.scheduleFrequently(
            mustBeRegistered: true,
            mustBeConnected: true,
            operation: { try await blockingManager.syncBlockListIfNecessary(force: false) },
        )

        let svr = DependenciesBridge.shared.svr

        // We must refresh our SVR2 credentials periodically. We typically do this
        // when updating to a new version, but we want to refresh it after 14 days
        // if we haven't upgraded.
        cron.schedulePeriodically(
            uniqueKey: .refreshSVRCredentials,
            approximateInterval: 14 * .day,
            mustBeRegistered: true,
            mustBeDeviceType: .primary,
            mustBeConnected: true,
            operation: { try await svr.refreshCredentialsIfNecessary() },
        )

        cron.scheduleFrequently(
            mustBeRegistered: true,
            mustBeDeviceType: .primary,
            mustBeConnected: true,
            operation: { try await svr.refreshBackupIfNecessary() },
        )

        cron.scheduleFrequently(
            mustBeRegistered: false,
            mustBeConnected: false,
            operation: { try await preKeyManager.cullPreKeys() },
        )

        // Warm the "available emoji" cache, intentionally off the main thread.
        Task.detached {
            Emoji.warmAvailableCache()
        }

        // Fetch messages as soon as possible after launching. In particular, when
        // launching from the background, without this, we end up waiting some extra
        // seconds before receiving an actionable push notification.
        if !appContext.isMainAppAndActive {
            self.refreshConnection(isAppActive: false)
        }

        if registeredState != nil {
            // This should happen at any launch, background or foreground.
            SyncPushTokensJob.run()
        }

        if registeredState != nil {
            Task {
                do {
                    try await APNSRotationStore.rotateIfNeededOnAppLaunchAndReadiness(
                        waitForFetchingAndProcessing: { () async throws(CancellationError) -> Void in
                            try await SSKEnvironment.shared.messageProcessorRef.waitForFetchingAndProcessing()
                        },
                        performRotation: {
                            try await SyncPushTokensJob(mode: .rotateIfEligible).run()
                        },
                    )
                } catch {
                    Logger.warn("\(error)")
                }
            }
        }

        DebugLogger.shared.postLaunchLogCleanup(appContext: appContext)
        AppVersionImpl.shared.mainAppLaunchDidComplete()

        scheduleBgAppRefresh()
        Self.updateApplicationShortcutItems(isRegistered: registeredState != nil)

        let notificationCenter = NotificationCenter.default
        notificationCenter.addObserver(
            self,
            selector: #selector(registrationStateDidChange),
            name: .registrationStateDidChange,
            object: nil,
        )

        handleLaunchInterface(launchInterface, launchStartedAt: launchContext.launchStartedAt)
    }

    private func scheduleBgAppRefresh() {
        MessageFetchBGRefreshTask.getShared(appReadiness: appReadiness)?.scheduleTask()
    }

    /// The user must unlock the device once after reboot before the database encryption key can be accessed.
    private func notifyThatPhoneMustBeUnlocked() -> Never {
        Logger.warn("Exiting because we are in the background and the database password is not accessible.")

        let notificationContent = UNMutableNotificationContent()
        notificationContent.body = String.nonPluralLocalizedStringWithFormat(
            OWSLocalizedString(
                "NOTIFICATION_BODY_PHONE_LOCKED_FORMAT",
                comment: "Lock screen notification text presented after user powers on their device without unlocking. Embeds {{device model}} (either 'iPad' or 'iPhone')",
            ),
            UIDevice.current.localizedModel,
        )

        let notificationRequest = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: notificationContent,
            trigger: nil,
        )

        let application: UIApplication = .shared
        let userNotificationCenter: UNUserNotificationCenter = .current()

        NotificationPresenterImpl().clearNotificationsForAppActivate()
        application.applicationIconBadgeNumber = 0

        userNotificationCenter.add(notificationRequest)
        application.applicationIconBadgeNumber = 1

        // Wait a few seconds for XPC calls to finish and for rate limiting purposes.
        Thread.sleep(forTimeInterval: 3)
        Logger.flush()
        exit(0)
    }

    // MARK: - Registration

    private func buildLaunchInterface(regLoader: RegistrationCoordinatorLoader) -> LaunchInterface {
        let (
            tsRegistrationState,
            lastMode,
        ) = SSKEnvironment.shared.databaseStorageRef.read { tx in
            return (
                DependenciesBridge.shared.tsAccountManager.registrationState(tx: tx),
                regLoader.restoreLastMode(transaction: tx),
            )
        }

        if let lastMode {
            Logger.info("Found ongoing registration; continuing")
            return .registration(regLoader, lastMode)
        }
        switch tsRegistrationState {
        case .registered, .provisioned:
            // We're already registered.
            return .chatList

        case .deregistered:
            // If we are deregistered, go to the chat list in the deregistered state.
            // The user can kick of re-registration from there, which will set the
            // 'lastMode' var and short circuit before we get here next time around.
            return .chatList

        case .delinked:
            // If we are delinked, go to the chat list in the delinked state.
            // The user can kick of re-linking from there.
            return .chatList

        case
            .transferringIncoming,
            .transferringPrimaryOutgoing,
            .transferringLinkedOutgoing,
            .transferred:
            fallthrough

        case .unregistered:
            if RegistrationUtils.isPrimaryByDefault {
                return .registration(regLoader, .registering)
            } else {
                return .secondaryProvisioning
            }
        }
    }

    // MARK: - Launch Failures

    private var didAppLaunchFail: Bool = false {
        didSet {
            if !didAppLaunchFail {
                self.shouldKillAppWhenBackgrounded = false
            }
        }
    }

    private var shouldKillAppWhenBackgrounded: Bool = false

    /// A failure that keeps the app from launching.
    private enum LaunchFailure: CustomStringConvertible {
        case databaseLoadFailed(keychainStorage: any KeychainStorage)
        case preflight(LaunchPreflightError)
        case corruptRegistrationState

        var description: String {
            switch self {
            case .databaseLoadFailed: "databaseLoadFailed"
            case .preflight(let error): "preflight: \(error.supportTag)"
            case .corruptRegistrationState: "corruptRegistrationState"
            }
        }
    }

    /// Marks the launch as failed, and shows the failure to the user. If there
    /// isn't a window yet, the failure waits for one.
    private func handleLaunchFailure(_ launchFailure: LaunchFailure) {
        Logger.warn("Launch failed: \(launchFailure)")

        didAppLaunchFail = true

        guard let window else {
            Logger.info("There's no window to show the failure in; waiting for a scene.")
            self.pendingLaunchOutcome = .failure(launchFailure)
            return
        }
        let viewController = terminalErrorViewController()
        window.rootViewController = viewController
        showLaunchFailureUI(launchFailure, from: viewController)
    }

    private func showLaunchFailureUI(
        _ launchFailure: LaunchFailure,
        from viewController: UIViewController,
    ) {
        switch launchFailure {
        case .databaseLoadFailed(let keychainStorage):
            presentLaunchFailureActionSheet(
                from: viewController,
                supportTag: "LaunchFailure_DatabaseLoadFailed",
                logDumper: .preLaunch(),
                title: OWSLocalizedString(
                    "APP_LAUNCH_FAILURE_COULD_NOT_LOAD_DATABASE",
                    comment: "Error indicating that the app could not launch because the database could not be loaded.",
                ),
                message: OWSLocalizedString(
                    "APP_LAUNCH_FAILURE_ALERT_MESSAGE",
                    comment: "Default message for the 'app launch failed' alert.",
                ),
                actions: [
                    .submitDebugLogsAndCrash,
                    .wipeAppDataAndCrash(keyFetcher: GRDBKeyFetcher(keychainStorage: keychainStorage)),
                ],
            )

        case .preflight(let preflightError):
            showPreflightErrorUI(preflightError, from: viewController)

        case .corruptRegistrationState:
            presentLaunchFailureActionSheet(
                from: viewController,
                supportTag: "CorruptRegistrationState",
                logDumper: .fromGlobals(),
                title: OWSLocalizedString(
                    "APP_LAUNCH_FAILURE_CORRUPT_REGISTRATION_TITLE",
                    comment: "Title for an error indicating that the app couldn't launch because some unexpected error happened with the user's registration status.",
                ),
                message: OWSLocalizedString(
                    "APP_LAUNCH_FAILURE_CORRUPT_REGISTRATION_MESSAGE",
                    comment: "Message for an error indicating that the app couldn't launch because some unexpected error happened with the user's registration status.",
                ),
                actions: [.submitDebugLogsAndCrash],
            )
        }
    }

    private enum LaunchPreflightError {
        case unknownDatabaseVersion
        case couldNotRestoreTransferredData
        case databaseCorrupted
        case lastAppLaunchCrashed
        case lowStorageSpaceAvailable(bytesRequired: UInt64)

        var supportTag: String {
            switch self {
            case .unknownDatabaseVersion:
                return "LaunchFailure_UnknownDatabaseVersion"
            case .couldNotRestoreTransferredData:
                return "LaunchFailure_CouldNotRestoreTransferredData"
            case .databaseCorrupted:
                return "LaunchFailure_DatabaseCorrupted"
            case .lastAppLaunchCrashed:
                return "LaunchFailure_LastAppLaunchCrashed"
            case .lowStorageSpaceAvailable:
                return "LaunchFailure_NoDiskSpaceAvailable"
            }
        }
    }

    private func checkIfAllowedToLaunch(
        mainAppContext: MainAppContext,
        appVersion: AppVersion,
        didDeviceTransferRestoreSucceed: Bool,
    ) -> LaunchPreflightError? {
        guard didDeviceTransferRestoreSucceed else {
            return .couldNotRestoreTransferredData
        }

        // Prevent:
        // * Users with an unknown GRDB schema revert to using an earlier GRDB schema.
        if SSKPreferences.hasUnknownGRDBSchema() {
            return .unknownDatabaseVersion
        }

        let userDefaults = mainAppContext.appUserDefaults()

        let databaseCorruptionState = DatabaseCorruptionState(userDefaults: userDefaults)
        switch databaseCorruptionState.status {
        case .notCorrupted:
            break
        case .corrupted, .corruptedButAlreadyDumpedAndRestored:
            guard !UIDevice.current.isIPad else {
                // Database recovery theoretically works on iPad,
                // but we haven't built the UI for it.
                return .lastAppLaunchCrashed
            }
            return .databaseCorrupted
        }

        let launchAttemptFailureThreshold = DebugFlags.betaLogging ? 2 : 3
        if userDefaults.integer(forKey: Constants.appLaunchesAttemptedKey) >= launchAttemptFailureThreshold {
            return .lastAppLaunchCrashed
        }

        return nil
    }

    private func showPreflightErrorUI(
        _ preflightError: LaunchPreflightError,
        from viewController: UIViewController,
    ) {
        let title: String
        let message: String
        let actions: [LaunchFailureActionSheetAction]

        switch preflightError {
        case .databaseCorrupted:
            title = OWSLocalizedString(
                "APP_LAUNCH_FAILURE_DATABASE_CORRUPTED_TITLE",
                comment: "Title for an action sheet explaining that Signal can't launch because the database is corrupted.",
            )
            message = OWSLocalizedString(
                "APP_LAUNCH_FAILURE_DATABASE_CORRUPTED_MESSAGE",
                comment: "Message for an action sheet explaining that Signal can't launch because the database is corrupted.",
            )
            actions = [
                .presentDatabaseRecovery,
                .submitDebugLogsAndCrash,
                .launchApp,
                .wipeAppDataAndCrash(keyFetcher: GRDBKeyFetcher(keychainStorage: launchContext.keychainStorage)),
            ]

        case .unknownDatabaseVersion:
            title = OWSLocalizedString(
                "APP_LAUNCH_FAILURE_INVALID_DATABASE_VERSION_TITLE",
                comment: "Error indicating that the app could not launch without reverting unknown database migrations.",
            )
            message = OWSLocalizedString(
                "APP_LAUNCH_FAILURE_INVALID_DATABASE_VERSION_MESSAGE",
                comment: "Error indicating that the app could not launch without reverting unknown database migrations.",
            )
            actions = [.submitDebugLogsAndCrash]

        case .couldNotRestoreTransferredData:
            title = OWSLocalizedString(
                "APP_LAUNCH_FAILURE_RESTORE_FAILED_TITLE",
                comment: "Error indicating that the app could not restore transferred data.",
            )
            message = OWSLocalizedString(
                "APP_LAUNCH_FAILURE_RESTORE_FAILED_MESSAGE",
                comment: "Error indicating that the app could not restore transferred data.",
            )
            actions = [.submitDebugLogsAndCrash]

        case .lastAppLaunchCrashed:
            title = OWSLocalizedString(
                "APP_LAUNCH_FAILURE_LAST_LAUNCH_CRASHED_TITLE",
                comment: "Error indicating that the app crashed during the previous launch.",
            )
            message = OWSLocalizedString(
                "APP_LAUNCH_FAILURE_LAST_LAUNCH_CRASHED_MESSAGE",
                comment: "Error indicating that the app crashed during the previous launch.",
            )
            actions = [
                .submitDebugLogsAndLaunchApp,
                .launchApp,
            ]

        case .lowStorageSpaceAvailable(let bytesRequired):
            shouldKillAppWhenBackgrounded = true

            let localizedDeviceModel = UIDevice.current.localizedModel
            let formattedBytesRequired = OWSByteCountFormatStyle(zeroPadFractionDigits: false)
                .format(bytesRequired)

            title = OWSLocalizedString(
                "APP_LAUNCH_FAILURE_NOT_ENOUGH_STORAGE_SPACE_TITLE",
                comment: "Title for an error sheet shown when the app cannot launch because the device is out of storage space.",
            )
            message = String(
                format: OWSLocalizedString(
                    "APP_LAUNCH_FAILURE_NOT_ENOUGH_STORAGE_SPACE_MESSAGE_FORMAT",
                    comment: "Message for an error sheet shown when the app cannot launch because the device is out of storage space. Embeds 1:{{ the localized name of the user's device model, e.g. iPhone }}; 2:{{ an amount of storage space as a file size, e.g. 1 GB }}.",
                ),
                localizedDeviceModel,
                formattedBytesRequired,
            )
            actions = [
                .submitDebugLogsAndCrash,
                .exitApp,
            ]
        }

        presentLaunchFailureActionSheet(
            from: viewController,
            supportTag: preflightError.supportTag,
            logDumper: .preLaunch(),
            title: title,
            message: message,
            actions: actions,
        )
    }

    private func presentDatabaseRecovery(from viewController: UIViewController) {
        guard let window = self.window else {
            owsFail("Missing window!")
        }
        let recoveryViewController = DatabaseRecoveryViewController<(AppSetup.FinalContinuation, DeviceSleepBlockObject)>(
            appReadiness: appReadiness,
            corruptDatabaseStorage: launchContext.databaseStorage,
            deviceSleepManager: launchContext.deviceSleepManager,
            keychainStorage: launchContext.keychainStorage,
            setupSskEnvironment: { databaseStorage in
                return Task {
                    self.launchContext.databaseStorage = databaseStorage
                    return await self.setUpMainAppEnvironment(launchContext: self.launchContext)
                }
            },
            launchApp: { finalContinuation, sleepBlockObject in
                // Pretend we didn't fail!
                self.didAppLaunchFail = false
                self.configureGlobalUI(in: window)
                self.didLoadDatabase(
                    finalContinuation: finalContinuation,
                    launchContext: self.launchContext,
                    sleepBlockObject: sleepBlockObject,
                )
            },
        )

        // Prevent dismissal.
        recoveryViewController.isModalInPresentation = true

        if let presentationController = recoveryViewController.sheetPresentationController {
            presentationController.detents = [.medium()]
            presentationController.prefersEdgeAttachedInCompactHeight = true
            presentationController.widthFollowsPreferredContentSizeWhenEdgeAttached = true
        }

        viewController.present(recoveryViewController, animated: true)
    }

    private enum LaunchFailureActionSheetAction {
        case exitApp
        case submitDebugLogsAndCrash
        case submitDebugLogsAndLaunchApp
        case presentDatabaseRecovery
        case wipeAppDataAndCrash(keyFetcher: GRDBKeyFetcher)
        case launchApp
    }

    private func presentLaunchFailureActionSheet(
        from viewController: UIViewController,
        supportTag: String,
        logDumper: DebugLogDumper,
        title: String,
        message: String,
        actions: [LaunchFailureActionSheetAction],
    ) {
        let actionSheet = ActionSheetController(title: title, message: message)

        if DebugFlags.internalSettings {
            actionSheet.addAction(.init(title: "Export Database (internal)") { [unowned viewController] _ in
                SignalApp.shared.showExportDatabaseUI(from: viewController) {
                    self.presentLaunchFailureActionSheet(
                        from: viewController,
                        supportTag: supportTag,
                        logDumper: logDumper,
                        title: title,
                        message: message,
                        actions: actions,
                    )
                }
            })
        }

        func addSubmitDebugLogsAction(handler: @escaping () -> Void) {
            let actionTitle = OWSLocalizedString("SETTINGS_ADVANCED_SUBMIT_DEBUGLOG", comment: "")
            actionSheet.addAction(.init(title: actionTitle) { _ in
                handler()
            })
        }

        func ignoreErrorAndLaunchApp() {
            guard let window = self.window else {
                owsFail("Missing window!")
            }

            // Pretend we didn't fail!
            self.didAppLaunchFail = false

            // If we're wrong about this, we'll find out pretty quickly when a
            // database operation fails.
            DatabaseCorruptionState.flagDatabaseAsNotCorrupted(
                userDefaults: self.launchContext.appContext.appUserDefaults(),
            )

            window.rootViewController = LoadingViewController()
            self.configureGlobalUI(in: window)
            self.startLaunchPipeline(launchContext: self.launchContext)
        }

        for action in actions {
            switch action {
            case .exitApp:
                actionSheet.addAction(ActionSheetAction(
                    title: OWSLocalizedString(
                        "APP_LAUNCH_FAILURE_EXIT_APP_ACTION_TITLE",
                        comment: "Action in an action sheet offering to exit the app.",
                    ),
                    handler: { _ in
                        owsFail("Exiting.")
                    },
                ))

            case .submitDebugLogsAndCrash:
                addSubmitDebugLogsAction {
                    DebugLogs(dumper: logDumper).promptToSubmitLogs(
                        from: viewController,
                        supportTag: supportTag,
                    ) {
                        owsFail("Exiting after submitting debug logs")
                    }
                }

            case .submitDebugLogsAndLaunchApp:
                addSubmitDebugLogsAction {
                    DebugLogs(dumper: logDumper).promptToSubmitLogs(
                        from: viewController,
                        supportTag: supportTag,
                    ) {
                        ignoreErrorAndLaunchApp()
                    }
                }

            case .presentDatabaseRecovery:
                actionSheet.addAction(.init(
                    title: OWSLocalizedString(
                        "APP_LAUNCH_FAILURE_DATABASE_RECOVERY_ACTION_TITLE",
                        comment: "Action in an action sheet offering to attempt recovery of a corrupted database.",
                    ),
                    handler: { [self] _ in
                        presentDatabaseRecovery(from: viewController)
                    },
                ))

            case .wipeAppDataAndCrash(let keyFetcher):
                let wipeAppDataActionTitle = OWSLocalizedString(
                    "APP_LAUNCH_FAILURE_WIPE_APP_DATA_ACTION_TITLE",
                    comment: "Action in an action sheet offering to wipe all app data.",
                )

                actionSheet.addAction(.init(
                    title: wipeAppDataActionTitle,
                    style: .destructive,
                    handler: { _ in
                        OWSActionSheets.showConfirmationAlert(
                            title: OWSLocalizedString(
                                "APP_LAUNCH_FAILURE_WIPE_APP_DATA_CONFIRMATION_TITLE",
                                comment: "Title for an action sheet confirming the user wants to wipe all app data.",
                            ),
                            message: OWSLocalizedString(
                                "APP_LAUNCH_FAILURE_WIPE_APP_DATA_CONFIRMATION_MESSAGE",
                                comment: "Message for an action sheet confirming the user wants to wipe all app data.",
                            ),
                            proceedTitle: wipeAppDataActionTitle,
                            proceedStyle: .destructive,
                            proceedAction: { _ in
                                ModalActivityIndicatorViewController.present(
                                    fromViewController: viewController,
                                    title: CommonStrings.deletingModal,
                                ) { _ in
                                    SignalApp.shared.resetAppDataAndExit(keyFetcher: keyFetcher)
                                }
                            },
                        )
                    },
                ))

            case .launchApp:
                actionSheet.addAction(.init(
                    title: OWSLocalizedString(
                        "APP_LAUNCH_FAILURE_CONTINUE",
                        comment: "Button to try launching the app even though the last launch failed",
                    ),
                    handler: { _ in
                        ignoreErrorAndLaunchApp()
                    },
                ))
            }
        }

        viewController.presentActionSheet(actionSheet)
    }

    // MARK: -

    private func terminalErrorViewController() -> UIViewController {
        let storyboard = UIStoryboard(name: "Launch Screen", bundle: nil)
        guard let viewController = storyboard.instantiateInitialViewController() else {
            owsFail("No initial view controller")
        }
        return viewController
    }

    // MARK: - Activation

    private var hasActivated = false

    private func handleActivation() {
        AssertIsOnMainThread()

        defer {
            Logger.info("Activated.")
        }

        let tsAccountManager = DependenciesBridge.shared.tsAccountManager
        let registeredState = try? tsAccountManager.registeredStateWithMaybeSneakyTransaction()

        if !hasActivated {
            hasActivated = true

            RTCInitializeSSL()

            if registeredState == nil {
                // Unregistered user should have no unread messages. e.g. if you delete your account.
                SSKEnvironment.shared.notificationPresenterRef.clearAllNotifications()
            }
        }

        refreshConnection(isAppActive: true)

        // Every time we become active...
        if registeredState != nil {
            // TODO: Should we run this immediately even if we would like to process already decrypted envelopes handed to us by the NSE?
            Task {
                await SSKEnvironment.shared.groupMessageProcessorManagerRef.startAllProcessors()
            }

            // At this point, potentially lengthy DB locking migrations could be running.
            // Avoid blocking app launch by putting all further possible DB access in async block
            DispatchQueue.main.async {
                SSKEnvironment.shared.contactManagerImplRef.fetchSystemContactsOnceIfAlreadyAuthorized()

                if !UIApplication.shared.isRegisteredForRemoteNotifications {
                    Logger.info("Retrying to register for remote notifications since user hasn't registered yet.")
                    // Push tokens don't normally change while the app is launched, so checking once during launch is
                    // usually sufficient, but e.g. on iOS11, users who have disabled "Allow Notifications" and disabled
                    // "Background App Refresh" will not be able to obtain an APN token. Enabling those settings does not
                    // restart the app, so we check every activation for users who haven't yet registered.
                    SyncPushTokensJob.run()
                }
            }
        }

        // We want to defer this so that we never call this method until
        // [UIApplicationDelegate applicationDidBecomeActive:] is complete.
        let identityManager = DependenciesBridge.shared.identityManager
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { identityManager.tryToSyncQueuedVerificationStates() }
    }

    // MARK: - Cron

    private func runCron() async {
        let cron = DependenciesBridge.shared.cron
        let chatConnectionManager = DependenciesBridge.shared.chatConnectionManager
        let tsAccountManager = DependenciesBridge.shared.tsAccountManager
        await cron.runOnce(ctx: CronContext(
            chatConnectionManager: chatConnectionManager,
            tsAccountManager: tsAccountManager,
        ))
    }

    // MARK: - Connections & Fetching

    /// Tokens to keep the web socket open when the app is in the foreground.
    private var activeConnectionTokens = [OWSChatConnection.ConnectionToken]()

    /// Task that should be continued/waited for/canceled in the background.
    @MainActor
    private var cronTask: Task<Void, Never>?

    @MainActor
    private func startCronTask() {
        self.cronTask?.cancel()
        self.cronTask = Task {
            await self.runCron()
            if Task.isCancelled {
                return
            }
            self.cronTask = nil
        }
    }

    /// A background fetching task that keeps the web socket open while the app
    /// is in the background.
    private var backgroundFetchHandle: BackgroundTaskHandle?
    private var expirationJobTask: Task<Void, Never>?

    @MainActor
    private func refreshConnection(isAppActive: Bool) {
        let chatConnectionManager = DependenciesBridge.shared.chatConnectionManager

        let oldActiveConnectionTokens = self.activeConnectionTokens
        if isAppActive {
            // If we're active, open a connection.
            self.activeConnectionTokens = chatConnectionManager.requestConnections()
            oldActiveConnectionTokens.forEach { $0.releaseConnection() }

            // Start a new Cron task on activate.
            self.startCronTask()

            // Start expiration jobs on activation.
            let oldExpirationJobTask = self.expirationJobTask
            oldExpirationJobTask?.cancel()
            self.expirationJobTask = Task {
                await oldExpirationJobTask?.value
                await self.runExpirationJobs()
            }

            // We're back in the foreground. We've passed off connection management to
            // the foreground logic, so just tear it down without waiting for anything.
            self.backgroundFetchHandle?.interrupt()
            self.backgroundFetchHandle = nil
        } else {
            let backgroundFetcher = DependenciesBridge.shared.backgroundMessageFetcherFactory.buildFetcher()
            self.activeConnectionTokens = []
            self.backgroundFetchHandle?.interrupt()
            let cronTask = self.cronTask.take()
            let startDate = MonotonicDate()
            let isPastRegistration = SignalApp.shared.homeTabBarController != nil
            let expirationJobTask = self.expirationJobTask
            self.backgroundFetchHandle = UIApplication.shared.beginBackgroundTask(
                backgroundBlock: {
                    do {
                        await backgroundFetcher.start()
                        oldActiveConnectionTokens.forEach { $0.releaseConnection() }

                        // If there's a Cron task running that was started in the foreground, wait
                        // for it to finish.
                        await withTaskCancellationHandler(
                            operation: { await cronTask?.value },
                            onCancel: { cronTask?.cancel() },
                        )

                        // This will usually be limited to 30 seconds rather than 3 minutes.
                        let waitDeadline = startDate.adding(180)
                        if isPastRegistration {
                            try await backgroundFetcher.waitUntil(deadline: waitDeadline)
                        } else {
                            let now = MonotonicDate()
                            if now < waitDeadline {
                                try await Task.sleep(nanoseconds: (waitDeadline - now).nanoseconds)
                            }
                        }
                    } catch {
                        // We were canceled, either because we entered the foreground or our
                        // background execution time expired.
                    }
                    expirationJobTask?.cancel()
                },
                completionHandler: { result in
                    switch result {
                    case .interrupted:
                        await backgroundFetcher.reset()
                    case .finished, .expired:
                        await backgroundFetcher.stopAndWaitBeforeSuspending()
                        await expirationJobTask?.value
                    }
                },
            )
        }
    }

    /// Run our various expiration jobs. Callers who add a new "expiring
    /// element" should call .restart() on the appropriate job.
    private func runExpirationJobs() async {
        let dependenciesBridge = DependenciesBridge.shared
        do {
            try await withThrowingTaskGroup { taskGroup in
                taskGroup.addTask { try await dependenciesBridge.deletedCallRecordExpirationJob.run() }
                taskGroup.addTask { try await dependenciesBridge.disappearingMessagesExpirationJob.run() }
                taskGroup.addTask { try await dependenciesBridge.decryptionPlaceholderExpirationJob.run() }
                taskGroup.addTask { try await dependenciesBridge.storyMessageExpirationJob.run() }
                taskGroup.addTask { try await dependenciesBridge.pinnedMessageExpirationJob.run() }
                taskGroup.addTask { try await dependenciesBridge.favoriteStickerExpirationJob.run() }
                taskGroup.addTask { try await dependenciesBridge.installedStickerPackExpirationJob.run() }
                taskGroup.addTask { try await dependenciesBridge.hiddenStickerPackExpirationJob.run() }
                taskGroup.addTask { try await AppEnvironment.shared.groupSendEndorsementExpirationJob.run() }
                taskGroup.addTask { try await AppEnvironment.shared.senderKeyExpirationJob.run() }
                try await taskGroup.waitForAll()
            }
        } catch is CancellationError {
            // This is expected.
        } catch {
            owsFailDebug("expiration jobs must throw CancellationError")
        }
    }

    // MARK: - Orientation

    func supportedInterfaceOrientations(for window: UIWindow?) -> UIInterfaceOrientationMask {
        if CurrentAppContext().isRunningTests || didAppLaunchFail {
            return .portrait
        }

        // The call-banner window is only suitable for portrait display on iPhone
        if appReadiness.isAppReady, AppEnvironment.shared.callService.callServiceState.currentCall != nil, !UIDevice.current.isIPad {
            return .portrait
        }

        guard let rootViewController = self.window?.rootViewController else {
            return UIDevice.current.defaultSupportedOrientations
        }

        return rootViewController.supportedInterfaceOrientations
    }

    // MARK: - Notifications

    func didRegisterForRemoteNotifications(deviceToken: Data) {
        AssertIsOnMainThread()

        if didAppLaunchFail {
            return
        }

        Logger.info("")
        self.appReadiness.runNowOrWhenAppDidBecomeReadySync {
            AppEnvironment.shared.pushRegistrationManagerRef.didReceiveVanillaPushToken(deviceToken)
        }
    }

    func didFailToRegisterForRemoteNotifications(error: Error) {
        AssertIsOnMainThread()

        if didAppLaunchFail {
            return
        }

        Logger.warn("")
        self.appReadiness.runNowOrWhenAppDidBecomeReadySync {
#if DEBUG
            AppEnvironment.shared.pushRegistrationManagerRef.didReceiveVanillaPushToken(Data(count: 32))
#else
            AppEnvironment.shared.pushRegistrationManagerRef.didFailToReceiveVanillaPushToken(error: error)
#endif
        }
    }

    func didReceiveRemoteNotification(
        _ userInfo: [AnyHashable: Any],
        completionHandler: @escaping (UIBackgroundFetchResult) -> Void,
    ) {
        AssertIsOnMainThread()

        if DebugFlags.verboseNotificationLogging {
            Logger.info("")
        }

        Task {
            defer {
                // TODO: Report the actual outcome.
                completionHandler(.newData)
            }
            do {
                try await withCooperativeTimeout(seconds: 27) {
                    try await self.appReadiness.waitForAppReady()

                    // Mark down that the APNS token is working because we got a push.
                    let databaseStorage = SSKEnvironment.shared.databaseStorageRef
                    async let _ = databaseStorage.awaitableWrite { tx in
                        APNSRotationStore.didReceiveAPNSPush(transaction: tx)
                    }

                    try await self.processRemoteNotification(userInfo)
                }
            } catch {
                Logger.error("Failed to process remote notification: \(error)")
            }
        }
    }

    private enum HandleSilentPushContentResult {
        case handled
        case notHandled
    }

    // TODO: NSE Lifecycle, is this invoked when the NSE wakes the main app?
    @concurrent
    private func processRemoteNotification(_ remoteNotification: [AnyHashable: Any]) async throws {
        try await self.appReadiness.waitForAppReady()
        switch try await self.handleSilentPushContent(remoteNotification) {
        case .handled:
            break
        case .notHandled:
            let tsAccountManager = DependenciesBridge.shared.tsAccountManager
            _ = try tsAccountManager.registeredStateWithMaybeSneakyTransaction()
            let backgroundMessageFetcher = DependenciesBridge.shared.backgroundMessageFetcherFactory.buildFetcher()
            await backgroundMessageFetcher.start()

            // If we get canceled, we want to ignore the contact sync in this method
            // and return control to the caller.
            let syncContacts = CancellableContinuation<Void>()
            Task {
                // If the main app gets woken to process messages in the background, check
                // for any pending NSE requests to fulfill.
                let result = await Result(catching: {
                    try await SSKEnvironment.shared.syncManagerRef.syncAllContactsIfFullSyncRequested()
                })
                syncContacts.resume(with: result)
            }

            let result = await Result(catching: {
                // If the contact sync fails, ignore it. In this method, we care about the
                // result of fetching messages, not sending opportunistic contact syncs.
                try? await syncContacts.wait()
                try await backgroundMessageFetcher.waitForFetchingProcessingAndSideEffects()
            })
            await backgroundMessageFetcher.stopAndWaitBeforeSuspending()
            try result.get()
        }
    }

    @concurrent
    private func handleSilentPushContent(_ remoteNotification: [AnyHashable: Any]) async throws -> HandleSilentPushContentResult {
        if let spamChallengeToken = remoteNotification["rateLimitChallenge"] as? String {
            SSKEnvironment.shared.spamChallengeResolverRef.handleIncomingPushChallengeToken(spamChallengeToken)
            // TODO: Wait only until the token has been submitted.
            try await Task.sleep(nanoseconds: 20.clampedNanoseconds)
            return .handled
        }

        if let preAuthChallengeToken = remoteNotification["challenge"] as? String {
            AppEnvironment.shared.pushRegistrationManagerRef.didReceiveVanillaPreAuthChallengeToken(preAuthChallengeToken)
            // TODO: Wait only until the token has been submitted.
            try await Task.sleep(nanoseconds: 20.clampedNanoseconds)
            return .handled
        }

        return .notHandled
    }

    private func clearAppropriateNotificationsAndRestoreBadgeCount() {
        appReadiness.runNowOrWhenAppDidBecomeReadySync {
            guard RemoteConfig.current.clearNotificationsOnAppActivate else {
                return
            }

            let oldBadgeValue = UIApplication.shared.applicationIconBadgeNumber
            SSKEnvironment.shared.notificationPresenterRef.clearNotificationsForAppActivate()
            UIApplication.shared.applicationIconBadgeNumber = oldBadgeValue
        }
    }

    // MARK: - Handoff

    /// Among other things, this is used by "call back" CallKit dialog and calling from the Contacts app.
    ///
    /// We always return true if we are going to try to handle the user activity
    /// since we never want iOS to contact us again using a URL.
    ///
    /// From https://developer.apple.com/documentation/uikit/uiapplicationdelegate/1623072-application?language=objc:
    ///
    /// If you do not implement this method or if your implementation returns
    /// false, iOS tries to create a document for your app to open using a URL.
    @available(iOS, deprecated: 13.0)
    func handle(userActivity: NSUserActivity) -> Bool {
        AssertIsOnMainThread()

        if didAppLaunchFail {
            return false
        }

        Logger.info("\(userActivity.activityType)")

        switch userActivity.activityType {
        case "INSendMessageIntent":
            let intent = userActivity.interaction?.intent
            guard let intent = intent as? INSendMessageIntent else {
                owsFailDebug("Wrong type for intent: \(type(of: intent))")
                return false
            }
            guard let threadUniqueId = intent.conversationIdentifier else {
                owsFailDebug("Missing threadUniqueId for intent")
                return false
            }
            appReadiness.runNowOrWhenAppDidBecomeReadySync {
                let tsAccountManager = DependenciesBridge.shared.tsAccountManager
                guard tsAccountManager.registrationStateWithMaybeSneakyTransaction.isRegistered else {
                    Logger.warn("Ignoring user activity; not registered.")
                    return
                }
                SignalApp.shared.presentConversationAndScrollToFirstUnreadMessage(
                    threadUniqueId: threadUniqueId,
                    animated: false,
                )
            }
            return true
        case "INStartVideoCallIntent":
            return handleStartCallIntent(
                INStartVideoCallIntent.self,
                userActivity: userActivity,
                contacts: \.contacts,
                isVideoCall: { _ in true },
            )
        case "INStartAudioCallIntent":
            return handleStartCallIntent(
                INStartAudioCallIntent.self,
                userActivity: userActivity,
                contacts: \.contacts,
                isVideoCall: { _ in false },
            )
        case "INStartCallIntent":
            return handleStartCallIntent(
                INStartCallIntent.self,
                userActivity: userActivity,
                contacts: \.contacts,
                isVideoCall: { $0.callCapability == .videoCall },
            )
        case NSUserActivityTypeBrowsingWeb:
            guard let webpageUrl = userActivity.webpageURL else {
                owsFailDebug("Missing webpageUrl.")
                return false
            }
            return handleOpenUrl(webpageUrl)
        default:
            return false
        }
    }

    private func handleStartCallIntent<T: INIntent>(
        _ intentType: T.Type,
        userActivity: NSUserActivity,
        contacts: KeyPath<T, [INPerson]?>,
        isVideoCall: (T) -> Bool,
    ) -> Bool {
        let intent = userActivity.interaction?.intent
        guard let intent = intent as? T else {
            owsFailDebug("Wrong type for intent: \(type(of: intent))")
            return false
        }
        guard let handle = intent[keyPath: contacts]?.first?.personHandle?.value else {
            owsFailDebug("Missing handle for intent")
            return false
        }
        let isVideo = isVideoCall(intent)

        Task { @MainActor [appReadiness] in
            do {
                try await appReadiness.waitForAppReady()
            } catch {
                return
            }

            let callService = AppEnvironment.shared.callService!
            let screenLockUI = AppEnvironment.shared.screenLockUI
            let tsAccountManager = DependenciesBridge.shared.tsAccountManager

            do {
                try await screenLockUI.waitForScreenUnlockThrowingPrevious()
            } catch {
                return
            }

            guard let registeredState = try? tsAccountManager.registeredStateWithMaybeSneakyTransaction() else {
                Logger.warn("Ignoring user activity; not registered.")
                return
            }
            let callTarget = CallKitCallManager.callTargetForHandleWithSneakyTransaction(handle, registeredState: registeredState)
            guard let callTarget else {
                Logger.warn("Ignoring user activity; unknown user.")
                return
            }
            // This intent can be received from more than one user interaction.
            //
            // * It can be received if the user taps the "video" button in the CallKit
            // UI for an an ongoing call. If so, the correct response is to try to
            // activate the local video for that call.
            //
            // * It can be received if the user taps the "video" button for a contact
            // in the contacts app. If so, the correct response is to try to initiate a
            // new call to that user - unless there is another call in progress.
            if let currentCall = callService.callServiceState.currentCall {
                if isVideo, case .individual = currentCall.mode, currentCall.mode.matches(callTarget) {
                    Logger.info("Upgrading existing call to video")
                    callService.updateIsLocalVideoMuted(isLocalVideoMuted: false)
                } else {
                    Logger.warn("Ignoring user activity; already on another call")
                }
                return
            }
            callService.initiateCall(to: callTarget, isVideo: isVideo)
        }

        return true
    }

    // MARK: - Events

    @objc
    private func registrationStateDidChange() {
        AssertIsOnMainThread()

        Logger.info("")

        scheduleBgAppRefresh()

        let attachmentDownloadManager = DependenciesBridge.shared.attachmentDownloadManager
        let tsAccountManager = DependenciesBridge.shared.tsAccountManager

        let registeredState = try? tsAccountManager.registeredStateWithMaybeSneakyTransaction()
        if let registeredState {
            Logger.info("localAci: \(registeredState.localIdentifiers.aci)")

            attachmentDownloadManager.beginDownloadingIfNecessary()

            // Schedule a Cron run if we're in the foreground.
            if !self.activeConnectionTokens.isEmpty {
                self.startCronTask()
            }
        }

        Self.updateApplicationShortcutItems(isRegistered: registeredState != nil)
    }

    // MARK: - Shortcut Items

    func performAction(
        for shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void,
    ) {
        AssertIsOnMainThread()

        if didAppLaunchFail {
            completionHandler(false)
            return
        }

        appReadiness.runNowOrWhenUIDidBecomeReadySync {
            let tsAccountManager = DependenciesBridge.shared.tsAccountManager
            guard tsAccountManager.registrationStateWithMaybeSneakyTransaction.isRegistered else {
                let controller = ActionSheetController(
                    title: OWSLocalizedString("REGISTER_CONTACTS_WELCOME", comment: ""),
                    message: OWSLocalizedString("REGISTRATION_RESTRICTED_MESSAGE", comment: ""),
                )
                controller.addAction(ActionSheetAction(title: CommonStrings.okButton))
                UIApplication.shared.frontmostViewController?.present(controller, animated: true, completion: {
                    completionHandler(false)
                })
                return
            }
            SignalApp.shared.showNewConversationView()
            completionHandler(true)
        }
    }

    static func updateApplicationShortcutItems(isRegistered: Bool) {
        guard CurrentAppContext().isMainApp else { return }
        UIApplication.shared.shortcutItems = applicationShortcutItems(isRegistered: isRegistered)
    }

    static func applicationShortcutItems(isRegistered: Bool) -> [UIApplicationShortcutItem] {
        guard isRegistered else { return [] }
        return [.init(
            type: "\(Bundle.main.bundleIdPrefix).quickCompose",
            localizedTitle: OWSLocalizedString(
                "APPLICATION_SHORTCUT_NEW_MESSAGE",
                comment: "On the iOS home screen, if you tap and hold the Signal icon, this shortcut will appear. Tapping it will let users send a new message. You may want to refer to similar behavior in other iOS apps, such as Messages, for equivalent strings.",
            ),
            localizedSubtitle: nil,
            icon: UIApplicationShortcutIcon(type: .compose),
        )]
    }

    // MARK: - URL Handling

    func handleOpenUrl(_ url: URL) -> Bool {
        AssertIsOnMainThread()

        if didAppLaunchFail {
            return false
        }

        guard let parsedUrl = UrlOpener.parseUrl(url) else {
            return false
        }
        self.appReadiness.runNowOrWhenUIDidBecomeReadySync {
            let urlOpener = UrlOpener(
                databaseStorage: SSKEnvironment.shared.databaseStorageRef,
                donationSubscriptionManager: DependenciesBridge.shared.donationSubscriptionManager,
                idealStore: DependenciesBridge.shared.pendingIDEALDonationStore,
                profileBadgeManager: DependenciesBridge.shared.profileBadgeManager,
                tsAccountManager: DependenciesBridge.shared.tsAccountManager,
            )

            urlOpener.openUrl(parsedUrl, in: self.window!)
        }
        return true
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void,
    ) {
        appReadiness.runNowOrWhenAppDidBecomeReadySync {
            // We need to respect the in-app notification sound preference. This method, which is called
            // for modern UNUserNotification users, could be a place to do that, but since we'd still
            // need to handle this behavior for legacy UINotification users anyway, we "allow" all
            // notification options here, and rely on the shared logic in NotificationPresenterImpl to
            // honor notification sound preferences for both modern and legacy users.
            let options: UNNotificationPresentationOptions = [.badge, .banner, .list, .sound]
            completionHandler(options)
        }
    }

    // The method will be called on the delegate when the user responded to the notification by opening the application,
    // dismissing the notification or choosing a UNNotificationAction. The delegate must be set before the application
    // returns from application:didFinishLaunchingWithOptions:.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void,
    ) {
        let startDate = MonotonicDate()
        Task { @MainActor [appReadiness] () -> Void in
            defer { completionHandler() }

            do {
                try await self.appReadiness.waitForAppReady()
            } catch {
                return
            }

            let screenLockUI = AppEnvironment.shared.screenLockUI
            let backgroundMessageFetcherFactory = DependenciesBridge.shared.backgroundMessageFetcherFactory

            let backgroundMessageFetcher = backgroundMessageFetcherFactory.buildFetcher()
            // So that we open up a connection for replies.
            await backgroundMessageFetcher.start()

            do {
                let elapsedDuration = (MonotonicDate() - startDate).seconds
                try await withCooperativeTimeout(seconds: 27 - elapsedDuration) {
                    // Do the actual thing we care about.
                    try await NotificationActionHandler.handleNotificationResponse(
                        response,
                        appReadiness: appReadiness,
                        screenLockUI: screenLockUI,
                    )

                    // Then wait for any enqueued messages (e.g., read receipts) to be sent.
                    try await backgroundMessageFetcher.waitForFetchingProcessingAndSideEffects()
                }
            } catch {
                Logger.warn("\(error)")
            }

            // So that we tear down gracefully.
            await backgroundMessageFetcher.stopAndWaitBeforeSuspending()
        }
    }
}

// MARK: -

private extension UIApplication.State {
    var logString: String {
        switch self {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
    }
}
