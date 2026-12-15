//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

class CallViewController: UIViewController, CallViewControllerWindowReference,
    InCallControlsViewDelegate, CallDrawerSheetDelegate, CallDrawerSheetStateDelegate, SheetPanDelegate
{

    // MARK: Call Data

    let call: SignalCall

    var callService: CallService { AppEnvironment.shared.callService }

    // MARK: Subclassing

    func configureRootViewTapGestureRecognizer(_ tapGestureRecognizer: UITapGestureRecognizer) {
        // Subclasses might call things like `require(toFail:)` on the tap GR before it gets added to the root view.
    }

    // MARK: UIViewController

    init(call: SignalCall) {
        self.call = call

        callControlsConfirmationToastContainerView = UIView()
        callControlsConfirmationToastManager = CallControlsConfirmationToastManager(
            presentingContainerView: callControlsConfirmationToastContainerView,
        )

        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.clipsToBounds = true
        view.backgroundColor = .Signal.background

        // Tap on root view
        let tapGestureRecognizer = UITapGestureRecognizer(target: self, action: #selector(didTapRootView))
        configureRootViewTapGestureRecognizer(tapGestureRecognizer)
        view.addGestureRecognizer(tapGestureRecognizer)
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        return .lightContent
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        return true
    }

    override func present(
        _ viewControllerToPresent: UIViewController,
        animated flag: Bool,
        completion: (() -> Void)? = nil,
    ) {
        super.present(viewControllerToPresent, animated: flag, completion: completion)
        scheduleCallDrawerSheetTimeoutIfNecessary()
    }

    // MARK: Minimizing

    var isCallMinimized = false {
        didSet {
            scheduleCallDrawerSheetTimeoutIfNecessary()
        }
    }

    var canMinimizeCall: Bool { true }

    private func minimize() {
        isCallMinimized = true
        cancelCallDrawerSheetTimeout()
        AppEnvironment.shared.windowManagerRef.leaveCallView()
        updateCallUI()
    }

    // MARK: Dismissal

    var hasDismissed = false

    /// Override point for subclasses.
    func prepareForDismissal() {
        callDrawerSheetStateManager.submitState(.callControls)
    }

    final func dismissIfPossible(shouldHangUp: Bool) {
        guard !hasDismissed else { return }

        dismissCall(shouldHangUp: shouldHangUp)
    }

    final func dismissCall(shouldHangUp: Bool) {
        hasDismissed = true

        if shouldHangUp {
            callService.callUIAdapter.localHangupCall(call)
        }

        guard isViewLoaded else {
            // This can happen if the call is canceled before it's ever shown (ie a
            // ring that's not answered).
            AppEnvironment.shared.windowManagerRef.endCall(viewController: self)
            return
        }

        prepareForDismissal()

        guard
            let homeViewSnapshot = SignalApp.shared.snapshotHomeTabBarController(afterScreenUpdates: false),
            view.superview?.insertSubview(homeViewSnapshot, belowSubview: view) != nil
        else {
            // This can happen if we're in the background when the call is dismissed (say, from CallKit).
            AppEnvironment.shared.windowManagerRef.endCall(viewController: self)
            return
        }

        homeViewSnapshot.autoPinEdgesToSuperviewEdges()

        guard callDrawerSheetIsPresented else {
            dismissSelf(splitViewSnapshot: homeViewSnapshot)
            return
        }

        callDrawerSheet.cancelAnimationAndUpdateConstraints()
        callDrawerSheet.dismiss(animated: true) { [self] in
            dismissSelf(splitViewSnapshot: homeViewSnapshot)
        }
    }

    private func dismissSelf(splitViewSnapshot: UIView) {
        UIView.animate(
            withDuration: 0.2,
            animations: {
                self.view.alpha = 0
            },
            completion: { _ in
                splitViewSnapshot.removeFromSuperview()
                AppEnvironment.shared.windowManagerRef.endCall(viewController: self)
            },
        )
    }

    // MARK: - Incoming Call Controls

    private var incomingCallControlsView: IncomingCallControlsView?

    var areIncomingCallControlsVisible: Bool {
        !(incomingCallControlsView?.isHidden ?? true)
    }

    func showIncomingCallControls() {
        if let incomingCallControlsView {
            incomingCallControlsView.isHidden = false
            return
        }

        let isVideoCall: Bool = switch call.mode {
        case .individual(let individualCall):
            individualCall.offerMediaType == .video
        case .groupThread, .callLink:
            true
        }

        let callControlsView = IncomingCallControlsView(
            isVideoCall: isVideoCall,
            didDeclineCall: { [unowned self] in self.declineIncomingCall() },
            didAcceptCall: { [unowned self] isAudioOnly in self.acceptIncomingCall(isAudioOnly: isAudioOnly) },
        )
        callControlsView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(callControlsView)
        NSLayoutConstraint.activate([
            callControlsView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            callControlsView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            callControlsView.bottomAnchor.constraint(equalTo: view.layoutMarginsGuide.bottomAnchor, constant: -30),
        ])
        self.incomingCallControlsView = callControlsView
    }

    func hideIncomingCallControls() {
        incomingCallControlsView?.removeFromSuperview()
        incomingCallControlsView = nil
    }

    /// Accept incoming ringing call.
    func acceptIncomingCall(isAudioOnly: Bool) {
        Logger.info("isAudioOnly: [\(isAudioOnly)]")
    }

    /// Decline incoming ringing call.
    private func declineIncomingCall() {
        Logger.info("")

        dismissIfPossible(shouldHangUp: true)
    }

    // MARK: - Call Drawer

    enum CallDrawerSheetState {
        /// "Overflow" refers to the "..." menu that shows reactions & "Raise Hand".
        case callControlsAndOverflow
        case callControls
        case callInfo
        case transitioning
        case hidden
    }

    func callDrawerSheetDataSource() -> any CallDrawerSheetDataSource {
        fatalError("Not implemented")
    }

    private(set) lazy var callDrawerSheet = CallDrawerSheet(
        call: call,
        callSheetDataSource: callDrawerSheetDataSource(),
        callService: callService,
        confirmationToastManager: callControlsConfirmationToastManager,
        callControlsDelegate: self,
        delegate: self,
        sheetPanDelegate: self,
    )

    var callDrawerSheetMustBeVisible: Bool {
        UIAccessibility.isVoiceOverRunning
    }

    // MARK: Call Drawer Presentation

    private var callDrawerSheetIsPresented: Bool {
        callDrawerSheet.presentingViewController != nil
    }

    func presentCallDrawerSheet(animated: Bool = true) {
        guard !callDrawerSheetIsPresented else { return }
        callDrawerSheet.setBottomSheetMinimizedHeight()
        present(callDrawerSheet, animated: animated)
    }

    func dismissCallDrawerSheet(animated: Bool = true) {
        guard callDrawerSheetIsPresented else { return }
        callDrawerSheet.dismiss(animated: animated)
    }

    // MARK: Call Drawer State

    var initialCallDrawerSheetState: CallDrawerSheetState { .callControls }

    private(set) lazy var callDrawerSheetStateManager = CallDrawerSheetStateManager(
        delegate: self,
        initialState: initialCallDrawerSheetState,
    )

    func updateCallUI(
        viewSize: CGSize? = nil,
        shouldAnimateViewFrames: Bool = false,
        callDrawerSheetStateChangedFrom oldSheetState: CallDrawerSheetState? = nil,
    ) {
        // Base class does nothing (for now).
    }

    func showCallControlsIfTheyMustBeVisible() {
        if callDrawerSheetMustBeVisible {
            showCallControlsIfHidden()
        }
    }

    func showCallControlsIfHidden() {
        switch callDrawerSheetStateManager.sheetState {
        case .callControlsAndOverflow, .callControls:
            break

        case .hidden:
            callDrawerSheetStateManager.submitState(.callControls)

        case .callInfo, .transitioning:
            break
        }
    }

    @objc
    private func didTapRootView(sender: UIGestureRecognizer) {
        switch callDrawerSheetStateManager.sheetState {
        case .callControlsAndOverflow, .hidden:
            callDrawerSheetStateManager.submitState(.callControls)

        case .callControls:
            if callDrawerSheetMustBeVisible { return }
            callDrawerSheetStateManager.submitState(.hidden)

        case .callInfo:
            callDrawerSheetStateManager.submitState(.callControls)
            callDrawerSheet.minimizeHeight()

        case .transitioning:
            break
        }
    }

    // MARK: Call Drawer Timeout

    private var sheetTimeoutTimer: Timer?

    func scheduleCallDrawerSheetTimeoutIfNecessary() {
        let shouldAutomaticallyDismissDrawer: Bool = {
            switch callDrawerSheetStateManager.sheetState {
            case .callControlsAndOverflow, .hidden:
                return false

            case .callControls:
                break

            case .callInfo, .transitioning:
                return false
            }

            if callDrawerSheetMustBeVisible {
                return false
            }

            if isCallMinimized {
                return false
            }

            let isPresentingOtherSheet = presentedViewController != nil && presentedViewController != callDrawerSheet
            let otherSheetIsPresented = isPresentingOtherSheet || callDrawerSheet.presentedViewController != nil
            if otherSheetIsPresented {
                return false
            }

            return true
        }()

        guard shouldAutomaticallyDismissDrawer else {
            cancelCallDrawerSheetTimeout()
            return
        }

        guard sheetTimeoutTimer == nil else { return }

        sheetTimeoutTimer = .scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
            self?.timeoutCallDrawerSheet()
        }
    }

    func cancelCallDrawerSheetTimeout() {
        sheetTimeoutTimer?.invalidate()
        sheetTimeoutTimer = nil
    }

    private func timeoutCallDrawerSheet() {
        sheetTimeoutTimer = nil
        callDrawerSheetStateManager.submitState(.hidden)
    }

    // MARK: CallDrawerSheetDelegate

    func callDrawerSheet(_ callDrawerSheet: CallDrawerSheet, didPresent viewController: UIViewController) {
        scheduleCallDrawerSheetTimeoutIfNecessary()
    }

    func callDrawerSheetDoneTapped(_ callDrawerSheet: CallDrawerSheet) {
        callDrawerSheetStateManager.submitState(.callControls)
        callDrawerSheet.minimizeHeight()
    }

    // MARK: SheetPanDelegate

    func sheetPanDidBegin() {
        callDrawerSheetStateManager.submitState(.transitioning)
        callControlsConfirmationToastManager.forceDismissToast()
    }

    func sheetPanDidEnd() {
        setBottomSheetStateAfterTransition()
    }

    func sheetPanDecelerationDidBegin() {
        callDrawerSheetStateManager.submitState(.transitioning)
    }

    func sheetPanDecelerationDidEnd() {
        setBottomSheetStateAfterTransition()
    }

    private func setBottomSheetStateAfterTransition() {
        if callDrawerSheet.isPresentingCallInfo() {
            callDrawerSheetStateManager.submitState(.callInfo)
        } else if callDrawerSheet.isPresentingCallControls() {
            callDrawerSheetStateManager.submitState(.callControls)
        } else if callDrawerSheet.isCrossFading() {
            callDrawerSheetStateManager.submitState(.transitioning)
        }
    }

    // MARK: CallDrawerSheetStateDelegate

    func callDrawerSheetStateManagerShouldDiscardChanges(_ manager: CallDrawerSheetStateManager) -> Bool { false }

    func callDrawerSheetStateDidChange(oldState: CallDrawerSheetState) {
        updateCallUI(callDrawerSheetStateChangedFrom: oldState)
        scheduleCallDrawerSheetTimeoutIfNecessary()
    }

    // MARK: InCallControlsViewDelegate

    func didPressRing() { owsFailDebug("must override") }

    func didPressJoin() { owsFailDebug("must override") }

    func didPressHangup() {
        // UI is dismissed via call state tracking so nothing is done here.
    }

    func didPressMore() { owsFailDebug("must override") }

    // MARK: Call Controls

    let callControlsConfirmationToastManager: CallControlsConfirmationToastManager

    let callControlsConfirmationToastContainerView: UIView

    // MARK: - CallViewControllerWindowReference

    var localVideoViewReference: CallMemberView { owsFail("Not implemented") }

    var remoteVideoViewReference: CallMemberView { owsFail("Not implemented") }

    var remoteVideoAddress: SignalServiceAddress { owsFail("Not implemented") }

    var isJustMe: Bool { owsFail("Not implemented") }

    func minimizeIfNeeded() {
        guard !isCallMinimized else { return }

        if canMinimizeCall {
            minimize()
        } else {
            dismissIfPossible(shouldHangUp: true)
        }
    }

    func returnFromPip(pipWindow: UIWindow) {}

    func willMoveToPip(pipWindow: UIWindow) {}
}

// MARK: - CallDrawerSheetStateManager

protocol CallDrawerSheetStateDelegate: AnyObject {
    func callDrawerSheetStateDidChange(oldState: CallViewController.CallDrawerSheetState)
    func callDrawerSheetStateManagerShouldDiscardChanges(_ manager: CallDrawerSheetStateManager) -> Bool
}

final class CallDrawerSheetStateManager {

    private weak var delegate: CallDrawerSheetStateDelegate?

    private(set) var sheetState: CallViewController.CallDrawerSheetState {
        didSet {
            guard sheetState != oldValue else { return }
            delegate?.callDrawerSheetStateDidChange(oldState: oldValue)
        }
    }

    fileprivate init(
        delegate: CallDrawerSheetStateDelegate,
        initialState: CallViewController.CallDrawerSheetState,
    ) {
        self.delegate = delegate
        self.sheetState = initialState
    }

    func submitState(_ state: CallViewController.CallDrawerSheetState) {
        if let delegate, !delegate.callDrawerSheetStateManagerShouldDiscardChanges(self) {
            sheetState = state
        }
    }
}
