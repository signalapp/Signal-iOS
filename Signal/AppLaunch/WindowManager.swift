//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI
public import UIKit

extension UIWindow.Level {

    // Behind everything, especially the root window.
    public static let _background: UIWindow.Level = .init(rawValue: -1)

    fileprivate static let _returnToCall: UIWindow.Level = .init(rawValue: UIWindow.Level.statusBar.rawValue - 1)

    // In front of the root window, behind the screen blocking window.

    // In front of the root window, behind the screen blocking window.
    fileprivate static let _callView: UIWindow.Level = .init(rawValue: UIWindow.Level.normal.rawValue + 2)

    // In front of the root window, behind CallView. We deliberately sit behind
    // an ongoing call, which doesn't depend on the chat connection.
    fileprivate static let _clockSkewBlocking: UIWindow.Level = .init(rawValue: UIWindow.Level.normal.rawValue + 1)

    // In front of the status bar and CallView, behind the screen blocking window.
    fileprivate static let _toast: UIWindow.Level = .init(rawValue: UIWindow.Level.statusBar.rawValue + 1)

    // In front of the status bar, CallView, and toasts
    fileprivate static let _screenBlocking: UIWindow.Level = .init(rawValue: UIWindow.Level.statusBar.rawValue + 2)
}

class WindowManager: ToastPresenter {

    init() {
        AssertIsOnMainThread()

        windowVisibleObserver = NotificationCenter.default.addObserver(
            name: UIWindow.didBecomeVisibleNotification,
            block: { [weak self] notification in
                guard let window = notification.object as? UIWindow else {
                    return
                }
                self?.windowDidBecomeVisible(window)
            },
        )

        SUIEnvironment.shared.toastPresenter = self
    }

    // MARK: Windows

    /// The app's windows.
    ///
    /// Windows belong to a scene, so these can't exist until one has
    /// connected. If the app launched into the background, that may not happen
    /// until long after the launch finished, or at all — so anything that can
    /// run before then has to cope with their absence.
    private final class SceneWindows {

        // UIWindow.Level.normal
        let root: UIWindow

        // UIWindow.Level._background if inactive,
        // UIWindow.Level._screenBlocking() if active.
        let screenBlocking: UIWindow

        private var windowScene: UIWindowScene
        private var createdWindows = [UIWindow]()

        private var allWindows: [UIWindow] {
            return [root, screenBlocking] + createdWindows
        }

        init(
            root: UIWindow,
            screenBlocking: UIWindow,
            windowScene: UIWindowScene,
        ) {
            AssertIsOnMainThread()

            self.root = root
            self.screenBlocking = screenBlocking
            self.windowScene = windowScene
        }

        // UIWindow.Level._returnToCall
        lazy var returnToCall: UIWindow = {
            let window = newWindow(level: ._returnToCall)
            window.clipsToBounds = true
            window.rootViewController = returnToCallViewController
            return window
        }()

        lazy var returnToCallViewController = ReturnToCallViewController()

        // UIWindow.Level._callView
        lazy var callView: UIWindow = {
            let window = newWindow(level: ._callView)
            window.backgroundColor = .Signal.background
            window.fixedUserInterfaceStyle = .dark
            window.rootViewController = nil
            return window
        }()

        // UIWindow.Level._clockSkewBlocking
        lazy var clockSkewBlocking: UIWindow = {
            let window = newWindow(level: ._clockSkewBlocking)
            window.backgroundColor = Theme.launchScreenBackgroundColor
            window.rootViewController = ClockSkewAppBlockingViewController(
                onSubmitDebugLogs: { viewController in
                    DebugLogs(dumper: .fromGlobals()).promptToSubmitLogs(
                        from: viewController,
                        supportTag: "ClockSkew",
                    )
                },
            )
            return window
        }()

        // UIWindow.Level._toast
        lazy var toast: UIWindow = {
            let window = newWindow(level: ._toast)
            window.rootViewController = toastViewController
            return window
        }()

        lazy var toastViewController: ToastViewController = {
            let viewController = ToastViewController()
            viewController.didDismissLastToast = { [weak self] in
                self?.toast.isHidden = true
            }
            return viewController
        }()

        private func newWindow(level: UIWindow.Level) -> OWSWindow {
            AssertIsOnMainThread()

            let window: OWSWindow
            switch level {
            case ._toast:
                window = ToastWindow(windowScene: windowScene)
                window.isOpaque = false
            default:
                window = OWSWindow(windowScene: windowScene)
                window.isOpaque = true
            }

            window.frame = root.bounds
            window.windowLevel = level
            window.isHidden = true

            createdWindows.append(window)
            return window
        }

        /// Moves the windows that exist into `windowScene`.
        func move(to windowScene: UIWindowScene) {
            AssertIsOnMainThread()

            self.windowScene = windowScene
            for window in allWindows {
                window.windowScene = windowScene
            }
        }
    }

    private var windows: SceneWindows?

    /// The app's windows, for callers that only run once its UI is up.
    private var connectedWindows: SceneWindows {
        guard let windows else {
            owsFail("No scene has connected!")
        }
        return windows
    }

    var rootWindow: UIWindow { connectedWindows.root }

    var callViewWindow: UIWindow { connectedWindows.callView }

    var captchaWindow: UIWindow {
        return shouldShowCallView ? callViewWindow : rootWindow
    }

    func setupWithRootWindow(_ rootWindow: UIWindow, screenBlockingWindow: UIWindow) {
        AssertIsOnMainThread()
        owsAssertBeta(self.windows == nil)
        guard let windowScene = rootWindow.windowScene else {
            owsFail("Missing root window scene!")
        }
        Logger.info("")

        self.windows = SceneWindows(
            root: rootWindow,
            screenBlocking: screenBlockingWindow,
            windowScene: windowScene,
        )

        // These may have become visible before we knew which was which.
        windowDidBecomeVisible(rootWindow)
        windowDidBecomeVisible(screenBlockingWindow)

        // A call may have started before there was a window to show it in.
        presentCallViewControllerIfNeeded()

        ensureWindowState()
    }

    /// Moves the app's windows into `windowScene`, for when the scene they
    /// were in is replaced with a new one.
    func moveWindows(to windowScene: UIWindowScene) {
        AssertIsOnMainThread()

        windows?.move(to: windowScene)
    }

    var isScreenBlockActive: Bool = false {
        didSet {
            AssertIsOnMainThread()
            ensureWindowState()
        }
    }

    /// Whether the app should be blocked because the device's clock is skewed.
    var isClockSkewBlockActive: Bool = false {
        didSet {
            AssertIsOnMainThread()
            ensureWindowState()
        }
    }

    func updateWindowFrames() {
        guard let windows else { return }

        let desiredFrame = CurrentAppContext().frame
        for window in [windows.root, windows.callView, windows.clockSkewBlocking, windows.screenBlocking] {
            guard window.frame != desiredFrame else { continue }
            window.frame = desiredFrame
        }
    }

    // MARK: Screenshot Blocking

    /// Whether the app's windows should be Screenshot Block-ed. Default value
    /// here used until the app is ready and `ScreenshotBlockingManager` has
    /// started.
    private(set) var blocksScreenshots: Bool = ScreenshotBlockingManager.isAvailable(remoteConfig: nil)

    private var windowVisibleObserver: NotificationCenter.Observer?

    /// Every window that's become visible, including those UIKit creates
    /// itself, such as the one hosting the keyboard.
    private var visibleWindows = WeakArray<UIWindow>()

    private func windowDidBecomeVisible(_ window: UIWindow) {
        if !visibleWindows.contains(window) {
            visibleWindows.append(window)
        }
        applyBlocksScreenshots(to: window)
    }

    private func applyBlocksScreenshots(to window: UIWindow) {
        // The screen blocking window is excluded, so it can stand in for the
        // app in the App Switcher when screenshots are blocked. (Note that
        // this is the same window used by Screen Lock.)
        let blocksScreenshots = blocksScreenshots && window !== windows?.screenBlocking
        ScreenshotBlocking.setBlocksScreenshots(blocksScreenshots, of: window)
    }

    /// Sets whether the app's windows are blocked from appearing in
    /// screenshots.
    @MainActor
    func setBlocksScreenshots(_ blocksScreenshots: Bool) {
        if blocksScreenshots == self.blocksScreenshots {
            return
        }

        Logger.info("\(blocksScreenshots)")

        self.blocksScreenshots = blocksScreenshots
        for window in visibleWindows.elements {
            applyBlocksScreenshots(to: window)
        }
    }

    // MARK: Window State

    private func ensureWindowState() {
        AssertIsOnMainThread()

        guard let windows else {
            // This runs again when a scene connects.
            Logger.info("Ignoring window state change; no scene has connected.")
            return
        }

        // To avoid bad frames, we never want to hide the blocking window, so we manipulate
        // its window level to "hide" it behind other windows.  The other windows have fixed
        // window level and are shown/hidden as necessary.
        //
        // Note that we always "hide" before we "show".
        //
        // Hide screen block window first so its orientation doesn't force
        // portrait-only screens to rotate underneath it.
        if isScreenBlockActive {
            ensureScreenBlockWindowShown(windows)
            ensureRootWindowHidden(windows)
            ensureReturnToCallWindowHidden(windows)
            ensureCallViewWindowHidden(windows)
            ensureClockSkewBlockWindowHidden(windows)
        }
        // Show Call View
        else if shouldShowCallView, callViewController != nil {
            ensureScreenBlockWindowHidden(windows)
            ensureCallViewWindowShown(windows)
            ensureRootWindowHidden(windows)
            ensureReturnToCallWindowHidden(windows)
            ensureClockSkewBlockWindowHidden(windows)
        }
        // Show Clock Skew Block
        else if isClockSkewBlockActive {
            ensureScreenBlockWindowHidden(windows)
            ensureClockSkewBlockWindowShown(windows)
            ensureRootWindowHidden(windows)
            ensureReturnToCallWindowHidden(windows)
            ensureCallViewWindowHidden(windows)
        }
        // Show Root Window
        else {
            ensureScreenBlockWindowHidden(windows)
            ensureRootWindowShown(windows)
            ensureClockSkewBlockWindowHidden(windows)

            // Add "Return to Call" banner
            if callViewController != nil {
                ensureReturnToCallWindowShown(windows)
            } else {
                ensureReturnToCallWindowHidden(windows)
            }

            ensureCallViewWindowHidden(windows)
        }
    }

    private func ensureRootWindowShown(_ windows: SceneWindows) {
        AssertIsOnMainThread()

        if windows.root.isHidden {
            Logger.info("showing root window.")
        }

        // By calling makeKeyAndVisible we ensure the rootViewController becomes first responder.
        // In the normal case, that means the SignalViewController will call `becomeFirstResponder`
        // on the vc on top of its navigation stack.
        if !windows.root.isKeyWindow || windows.root.isHidden {
            windows.root.makeKeyAndVisible()
        }

        workAroundRotationIssue(windows.root)
    }

    private func ensureRootWindowHidden(_ windows: SceneWindows) {
        AssertIsOnMainThread()

        guard !windows.root.isHidden else { return }

        Logger.info("hiding root window.")
        windows.root.isHidden = true
    }

    private func ensureReturnToCallWindowShown(_ windows: SceneWindows) {
        AssertIsOnMainThread()

        guard windows.returnToCall.isHidden else { return }

        guard let callViewController else {
            owsFailBeta("callViewController is nil")
            return
        }

        Logger.info("showing 'return to call' window.")
        windows.returnToCall.isHidden = false
        windows.returnToCallViewController.displayForCallViewController(callViewController)
    }

    private func ensureReturnToCallWindowHidden(_ windows: SceneWindows) {
        AssertIsOnMainThread()

        guard !windows.returnToCall.isHidden else { return }

        Logger.info("hiding 'return to call' window.")
        windows.returnToCall.isHidden = true
    }

    private func ensureCallViewWindowShown(_ windows: SceneWindows) {
        AssertIsOnMainThread()

        if windows.callView.isHidden {
            Logger.info("showing call window.")
        }

        windows.callView.makeKeyAndVisible()
    }

    private func ensureCallViewWindowHidden(_ windows: SceneWindows) {
        AssertIsOnMainThread()

        guard !windows.callView.isHidden else { return }

        Logger.info("hiding call window.")
        windows.callView.isHidden = true
    }

    private func ensureClockSkewBlockWindowShown(_ windows: SceneWindows) {
        AssertIsOnMainThread()

        if windows.clockSkewBlocking.isHidden {
            Logger.info("showing clock skew window.")
        }

        windows.clockSkewBlocking.makeKeyAndVisible()
    }

    private func ensureClockSkewBlockWindowHidden(_ windows: SceneWindows) {
        AssertIsOnMainThread()

        guard !windows.clockSkewBlocking.isHidden else { return }

        Logger.info("hiding clock skew window.")
        windows.clockSkewBlocking.isHidden = true
    }

    private func ensureScreenBlockWindowShown(_ windows: SceneWindows) {
        AssertIsOnMainThread()

        if windows.screenBlocking.windowLevel != ._screenBlocking {
            Logger.info("showing block window.")
        }

        windows.screenBlocking.windowLevel = ._screenBlocking
        windows.screenBlocking.makeKeyAndVisible()
    }

    private func ensureScreenBlockWindowHidden(_ windows: SceneWindows) {
        AssertIsOnMainThread()

        guard windows.screenBlocking.windowLevel != ._background else { return }

        Logger.info("hiding block window.")

        // Never hide the blocking window (that can lead to bad frames).
        // Instead, manipulate its window level to move it in front of
        // or behind the root window.
        windows.screenBlocking.windowLevel = ._background
    }

    // MARK: Calls

    var shouldShowCallView: Bool = false

    var hasCall: Bool {
        AssertIsOnMainThread()
        return callViewController != nil
    }

    private var callViewController: (UIViewController & CallViewControllerWindowReference)?

    func startCall<T: UIViewController & CallViewControllerWindowReference>(viewController: T) {
        AssertIsOnMainThread()
        Logger.info("startCall")

        callViewController = viewController

        presentCallViewControllerIfNeeded()

        shouldShowCallView = true

        // CallViewController only supports portrait for iPhones, but if we're _already_ landscape it won't
        // automatically switch.
        if !UIDevice.current.isIPad, windows?.root.ignoresSupportedInterfaceOrientations != true {
            UIDevice.current.ows_setOrientation(.portrait)
        }

        ensureWindowState()
    }

    /// Attaches the call view controller to the call window, if there's a
    /// scene to show it in. If there isn't, this runs again when one connects.
    private func presentCallViewControllerIfNeeded() {
        AssertIsOnMainThread()

        guard let callViewController else {
            return
        }
        guard let windows else {
            Logger.warn("Waiting for a scene to show the call view in.")
            return
        }
        guard windows.callView.rootViewController == nil else {
            // It's already showing.
            return
        }
        Logger.info("Showing the call view.")

        let callNavigationController: UINavigationController = {
            let viewController = WindowRootViewController()
            viewController.view.backgroundColor = .Signal.background

            // We don't use OWSNavigationController for the call window, since
            // it adjusts the size of the nav bar to reflect the call window. We
            // don't want those adjustments made within the call window itself.
            let navigationController = WindowRootNavigationViewController(rootViewController: viewController)
            navigationController.isNavigationBarHidden = true
            return navigationController
        }()
        windows.callView.rootViewController = callNavigationController
        callNavigationController.pushViewController(callViewController, animated: false)
    }

    func endCall<T: UIViewController & CallViewControllerWindowReference>(viewController: T) {
        AssertIsOnMainThread()

        guard callViewController === viewController else {
            Logger.warn("Ignoring end call request from obsolete call view controller.")
            return
        }
        Logger.info("")

        windows?.callView.rootViewController = nil
        callViewController = nil

        shouldShowCallView = false
        ensureWindowState()
    }

    /// Minimizes the current call (or exits if it's not yet started).
    @MainActor
    func minimizeCallIfNeeded() {
        callViewController?.minimizeIfNeeded()
    }

    func leaveCallView() {
        AssertIsOnMainThread()

        guard let callViewController else {
            owsFailBeta("callViewController == nil")
            return
        }
        owsAssertBeta(shouldShowCallView)

        callViewController.willMoveToPip(pipWindow: connectedWindows.returnToCall)

        shouldShowCallView = false
        ensureWindowState()
    }

    func returnToCallView() {
        AssertIsOnMainThread()

        guard let callViewController else {
            return
        }

        guard !shouldShowCallView else {
            ensureWindowState()
            return
        }

        shouldShowCallView = true

        connectedWindows.returnToCallViewController.resignCall()
        callViewController.returnFromPip(pipWindow: connectedWindows.returnToCall)

        ensureWindowState()
    }

    var isCallInPip: Bool {
        return connectedWindows.returnToCallViewController.isCallInPip
    }

    // MARK: - ToastPresenter

    @MainActor
    func presentToast(_ toast: Toast) {
        guard let windows else {
            owsFailDebug("Nowhere to present toast; no scene has connected.")
            return
        }
        windows.toast.isHidden = false
        windows.toastViewController.presentToast(toast)
    }
}

private final class ToastWindow: OWSWindow {
    override var canBecomeKey: Bool { false }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hitView = super.hitTest(point, with: event)
        return hitView === self ? nil : hitView
    }
}

// This VC can become first responder
// when presented to ensure that the input accessory is updated.
private class WindowRootViewController: UIViewController {

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        UIDevice.current.defaultSupportedOrientations
    }
}

private class WindowRootNavigationViewController: UINavigationController {

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        UIDevice.current.defaultSupportedOrientations
    }
}

private func workAroundRotationIssue(_ window: UIWindow) {
    // ### Symptom
    //
    // The app can get into a degraded state where the main window will incorrectly remain locked in
    // portrait mode. Worse yet, the status bar and input window will continue to rotate with respect
    // to the device orientation. So once you're in this degraded state, the status bar and input
    // window can be in landscape while simultaneoulsy the view controller behind them is in portrait.
    //
    // ### To Reproduce
    //
    // On an iPhone6 (not reproducible on an iPhoneX)
    //
    // 0. Ensure "screen protection" is enabled (not necessarily screen lock)
    // 1. Enter Conversation View Controller
    // 2. Pop Keyboard
    // 3. Begin dismissing keyboard with one finger, but stopping when it's about 50% dismissed,
    //    keep your finger there with the keyboard partially dismissed.
    // 4. With your other hand, hit the home button to leave Signal.
    // 5. Re-enter Signal
    // 6. Rotate to landscape
    //
    // Expected: Conversation View, Input Toolbar window, and Settings Bar should all rotate to landscape.
    // Actual: The input toolbar and the settings toolbar rotate to landscape, but the Conversation
    //         View remains in portrait, this looks super broken.
    //
    // ### Background
    //
    // Some debugging shows that the `ConversationViewController.view.window.isInterfaceAutorotationDisabled`
    // is true. This is a private property, whose function we don't exactly know, but it seems like
    // `interfaceAutorotation` is disabled when certain transition animations begin, and then
    // re-enabled once the animation completes.
    //
    // My best guess is that autorotation is intended to be disabled for the duration of the
    // interactive-keyboard-dismiss-transition, so when we start the interactive dismiss, autorotation
    // has been disabled, but because we hide the main app window in the middle of the transition,
    // autorotation doesn't have a chance to be re-enabled.
    //
    // ## So, The Fix
    //
    // If we find ourself in a situation where autorotation is disabled while showing the rootWindow,
    // we re-enable autorotation.

    // let encodedSelectorString1 = "isInterfaceAutorotationDisabled".encodedForSelector
    let encodedSelectorString1 = "egVaAAZ2BHdydHZSBwYBBAEGcgZ6AQBVegVyc312dQ=="
    guard let selectorString1 = encodedSelectorString1.decodedForSelector else {
        owsFailDebug("selectorString1 was unexpectedly nil")
        return
    }
    let selector1 = NSSelectorFromString(selectorString1)

    guard window.responds(to: selector1) else {
        owsFailDebug("failure: doesn't respond to selector1")
        return
    }
    let imp1 = window.method(for: selector1)
    typealias Selector1MethodType = @convention(c) (UIWindow, Selector) -> Bool
    let func1: Selector1MethodType = unsafeBitCast(imp1, to: Selector1MethodType.self)
    let isDisabled = func1(window, selector1)

    guard isDisabled else {
        return
    }

    Logger.info("autorotation is disabled.")

    // The remainder of this method calls:
    //   [[UIScrollToDismissSupport supportForScreen:window.screen] finishScrollViewTransition]
    // after verifying the methods/classes exist.

    // let encodedKlassString = "UIScrollToDismissSupport".encodedForSelector
    let encodedKlassString = "ZlpkdAQBfX1lAVV6BX56BQVkBwICAQQG"
    guard let klassString = encodedKlassString.decodedForSelector else {
        owsFailDebug("klassString was unexpectedly nil")
        return
    }
    guard let klass = NSClassFromString(klassString) else {
        owsFailDebug("klass was unexpectedly nil")
        return
    }

    // let encodedSelector2String = "supportForScreen:".encodedForSelector
    let encodedSelector2String = "BQcCAgEEBlcBBGR0BHZ2AEs="
    guard let selector2String = encodedSelector2String.decodedForSelector else {
        owsFailDebug("selector2String was unexpectedly nil")
        return
    }
    let selector2 = NSSelectorFromString(selector2String)
    guard klass.responds(to: selector2) else {
        owsFailDebug("klass didn't respond to selector")
        return
    }
    let imp2 = klass.method(for: selector2)
    typealias Selector2MethodType = @convention(c) (AnyClass, Selector, UIScreen) -> AnyObject?
    let func2: Selector2MethodType = unsafeBitCast(imp2, to: Selector2MethodType.self)
    guard let dismissSupport = func2(klass, selector2, window.screen) else {
        owsFailDebug("selector2String call unexpectedly returned nil")
        return
    }

    // let encodedSelector3String = "finishScrollViewTransition".encodedForSelector
    let encodedSelector3String = "d3oAegV5ZHQEAX19Z3p2CWUEcgAFegZ6AQA="
    guard let selector3String = encodedSelector3String.decodedForSelector else {
        owsFailDebug("selector3String was unexpectedly nil")
        return
    }
    let selector3 = NSSelectorFromString(selector3String)
    guard dismissSupport.responds(to: selector3) else {
        owsFailDebug("dismissSupport didn't respond to selector")
        return
    }
    let imp3 = dismissSupport.method(for: selector3)
    typealias Selector3MethodType = @convention(c) (AnyObject, Selector) -> Void
    let func3: Selector3MethodType = unsafeBitCast(imp3, to: Selector3MethodType.self)
    func3(dismissSupport, selector3)

    Logger.info("finished scrollView transition")
}
