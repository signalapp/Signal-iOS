//
// Copyright 2020 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalRingRTC
import SignalServiceKit
import SignalUI

protocol CallControlsDelegate: AnyObject {
    func didPressRing()
    func didPressJoin()
    func didPressHangup()
    func didPressMore()
}

class CallControls: UIView {
    private lazy var topStackView = {
        let buttons = [
            audioSourceButton,
            flipCameraButton,
            videoButton,
            muteButton,
            moreButton,
            ringButton,
            hangUpButton,
        ]
        // Don't let the container shrink button's height, which would in turn shrink the width
        // because buttons are constrained to be square.
        buttons.forEach { $0.setContentCompressionResistancePriority(.required, for: .vertical) }
        let stackView = UIStackView(arrangedSubviews: buttons)
        stackView.axis = .horizontal
        stackView.distribution = .fill
        stackView.spacing = LayoutConstants.buttonSpacing
        return stackView
    }()

    // red stateless
    private lazy var hangUpButton = CallButton(
        image: .phoneDownFill28,
        backgroundColor: .Signal.red,
        accessibilityLabel: viewModel.hangUpButtonAccessibilityLabel,
        primaryAction: UIAction { [viewModel] _ in viewModel.didPressHangup() },
    )

    // shows dropdown icon
    private(set) lazy var audioSourceButton = CallButton(
        image: .speakerFill28,
        accessibilityLabel: viewModel.audioSourceAccessibilityLabel,
        primaryAction: UIAction { [viewModel] _ in viewModel.didPressAudioSource() },
    )

    // muted / not muted
    private lazy var muteButton = CallButton(
        image: .micFill28,
        selectedImage: .micSlashFill28,
        accessibilityLabel: viewModel.muteButtonAccessibilityLabel,
        primaryAction: UIAction { [viewModel] _ in viewModel.didPressMute() },
    )

    // camera on / off
    private lazy var videoButton = CallButton(
        image: .videoFill28,
        selectedImage: .videoSlashFill28,
        accessibilityLabel: viewModel.videoButtonAccessibilityLabel,
        primaryAction: UIAction { [viewModel] _ in viewModel.didPressVideo() },
    )

    // ring on / off
    private lazy var ringButton = CallButton(
        image: .bellRingFill28,
        selectedImage: .bellSlashFill28,
        accessibilityLabel: viewModel.ringButtonAccessibilityLabel,
        primaryAction: UIAction { [viewModel] _ in viewModel.didPressRing() },
    )

    // stateless front / back camera
    private lazy var flipCameraButton = CallButton(
        image: .switchCamera28,
        accessibilityLabel: viewModel.flipCameraButtonAccessibilityLabel,
        primaryAction: UIAction { [viewModel] _ in viewModel.didPressFlipCamera() },
    )

    // stateless •••
    private lazy var moreButton = CallButton(
        image: .more28,
        accessibilityLabel: viewModel.moreButtonAccessibilityLabel,
        primaryAction: UIAction { [viewModel] _ in viewModel.didPressMore() },
    )

    /// Not actually shown as part of the controls stack.
    private(set) lazy var internalLogBookmarkButton: CallButton = {
        let button = CallButton(
            image: .errorCircle,
            accessibilityLabel: "Internal: log call issue",
            primaryAction: UIAction { [viewModel] _ in viewModel.didPressLogBookmark() },
        )
        button.configuration?.contentInsets = .init(margin: 12) // 48 dp button
        return button
    }()

    private lazy var joinButtonActivityIndicator = UIActivityIndicatorView(style: .medium)

    // big green "Start Call" / "Join Call"
    private lazy var joinButton = CallButton(
        title: " ", // don't allow button to collapse
        backgroundColor: .Signal.green,
        primaryAction: UIAction { [weak self] _ in
            self?.viewModel.didPressJoin()
        },
    )

    private lazy var joinButtonContainer: UIView = {
        let container = UIView()

        joinButton.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(joinButton)

        joinButtonActivityIndicator.translatesAutoresizingMaskIntoConstraints = false
        joinButton.addSubview(joinButtonActivityIndicator)

        NSLayoutConstraint.activate([
            joinButtonActivityIndicator.centerXAnchor.constraint(equalTo: joinButton.centerXAnchor),
            joinButtonActivityIndicator.centerYAnchor.constraint(equalTo: joinButton.centerYAnchor),

            joinButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 168),
            joinButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 56), // same as typical CallButton
            joinButton.topAnchor.constraint(equalTo: container.topAnchor),
            joinButton.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            joinButton.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            joinButton.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }()

    static func joinButtonTitle(for call: SignalCall) -> String {
        CallControlsViewModel.joinButtonLabel(for: call)
    }

    private let viewModel: CallControlsViewModel

    init(
        call: SignalCall,
        callService: CallService,
        confirmationToastManager: CallControlsConfirmationToastManager,
        delegate: CallControlsDelegate,
    ) {
        viewModel = CallControlsViewModel(
            call: call,
            callService: callService,
            confirmationToastManager: confirmationToastManager,
            delegate: delegate,
        )

        super.init(frame: .zero)

        viewModel.refreshView = { [weak self] in
            self?.updateControls()
        }

        let controlsStack = UIStackView(arrangedSubviews: [topStackView, joinButtonContainer])
        controlsStack.axis = .vertical
        controlsStack.spacing = LayoutConstants.stackSpacing
        controlsStack.alignment = .center
        controlsStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(controlsStack)

        let preferredBottomSpacing = controlsStack.bottomAnchor.constraint(
            equalTo: safeAreaLayoutGuide.bottomAnchor,
            constant: -56,
        )
        preferredBottomSpacing.priority = .defaultHigh - 1
        NSLayoutConstraint.activate([
            controlsStack.topAnchor.constraint(equalTo: topAnchor),
            controlsStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            controlsStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            controlsStack.bottomAnchor.constraint(
                lessThanOrEqualTo: safeAreaLayoutGuide.bottomAnchor,
                constant: -LayoutConstants.bottomPadding,
            ),
            preferredBottomSpacing,
        ])

        updateControls()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)

        if traitCollection.horizontalSizeClass != previousTraitCollection?.horizontalSizeClass {
            updateControls()
        }
    }

    private var animator: UIViewPropertyAnimator?

    private func updateControls() {
        // Top row
        hangUpButton.isHidden = viewModel.hangUpButtonIsHidden
        muteButton.isHidden = viewModel.muteButtonIsHidden
        moreButton.isHidden = viewModel.moreButtonIsHidden
        videoButton.isHidden = viewModel.videoButtonIsHidden
        flipCameraButton.isHidden = viewModel.flipCameraButtonIsHidden
        ringButton.isHidden = viewModel.ringButtonIsHidden

        // Bottom row
        joinButtonContainer.isHidden = viewModel.joinButtonIsHidden

        // Shrink spacing between buttons when screen size is small.
        let callButtonCount = topStackView.arrangedSubviews.filter({ !$0.isHidden }).count
        var callButtonSpacing: CGFloat = LayoutConstants.buttonSpacing
        if traitCollection.horizontalSizeClass == .compact, callButtonCount > 4 {
            // Tighter spacing on old devices narrower than iPhone 6.
            if let windowWidth = window?.width, windowWidth < 375 {
                callButtonSpacing = 8
            }
        }
        topStackView.spacing = callButtonSpacing

        videoButton.isSelected = viewModel.videoButtonIsSelected
        muteButton.isSelected = viewModel.muteButtonIsSelected
        audioSourceButton.isSelected = viewModel.audioSourceButtonIsSelected
        ringButton.isSelected = viewModel.ringButtonIsSelected

        if !viewModel.audioSourceButtonIsHidden {
            let config = viewModel.audioSourceButtonConfiguration
            audioSourceButton.showDropdownArrow = config.showDropdownArrow
            audioSourceButton.content = .image(normal: config.image, selected: nil)
        }

        if
            !viewModel.ringButtonIsHidden,
            let ringButtonConfig = viewModel.ringButtonConfiguration
        {
            ringButton.appearance = ringButtonConfig.appearance
        }

        if !viewModel.joinButtonIsHidden {
            let joinButtonConfig = viewModel.joinButtonConfig
            joinButton.appearance = joinButtonConfig.appearance
            joinButton.content = .text(title: joinButtonConfig.title)
            if viewModel.shouldJoinButtonActivityIndicatorBeAnimating {
                joinButtonActivityIndicator.startAnimating()
            } else {
                joinButtonActivityIndicator.stopAnimating()
            }
        }

        hangUpButton.accessibilityLabel = viewModel.hangUpButtonAccessibilityLabel
        audioSourceButton.accessibilityLabel = viewModel.audioSourceAccessibilityLabel
        muteButton.accessibilityLabel = viewModel.muteButtonAccessibilityLabel
        videoButton.accessibilityLabel = viewModel.videoButtonAccessibilityLabel
        ringButton.accessibilityLabel = viewModel.ringButtonAccessibilityLabel
        flipCameraButton.accessibilityLabel = viewModel.flipCameraButtonAccessibilityLabel
        moreButton.accessibilityLabel = viewModel.moreButtonAccessibilityLabel

        let currentHeight = currentHeight()
        if lastReportedHeight != currentHeight {
            // callControlsHeightDidChange will animate changes
            animator?.stopAnimation(true)
            audioSourceButton.isHiddenInStackView = viewModel.audioSourceButtonIsHidden

            callControlsHeightObservers.elements.forEach {
                $0.callControlsHeightDidChange(newHeight: currentHeight)
            }
        } else if audioSourceButton.isHiddenInStackView != viewModel.audioSourceButtonIsHidden {
            // Animate audioSourceButton ourselves
            animator?.stopAnimation(true)
            let animator = UIViewPropertyAnimator(
                duration: 0.5,
                controlPoint1: .init(x: 0.25, y: 1),
                controlPoint2: .init(x: 0.25, y: 1),
            )
            animator.addAnimations { [unowned self] in
                self.audioSourceButton.isHiddenInStackView = self.viewModel.audioSourceButtonIsHidden
            }
            animator.startAnimation()
            self.animator = animator
        }

        lastReportedHeight = currentHeight
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Height Observing

    private var callControlsHeightObservers: WeakArray<any CallControlsHeightObserver> = []

    func addHeightObserver(_ observer: CallControlsHeightObserver) {
        callControlsHeightObservers.append(observer)
    }

    private var lastReportedHeight: CGFloat = 0

    func currentHeight() -> CGFloat {
        let buttonRowHeight = muteButton.intrinsicContentSize.height
        var height = buttonRowHeight + LayoutConstants.bottomPadding
        if !viewModel.joinButtonIsHidden {
            height += (LayoutConstants.stackSpacing + joinButton.intrinsicContentSize.height)
        }
        return height
    }

    private enum LayoutConstants {
        static let stackSpacing: CGFloat = 30
        static let bottomPadding: CGFloat = 40
        static let buttonSpacing: CGFloat = 16
    }
}

protocol CallControlsHeightObserver {
    func callControlsHeightDidChange(newHeight: CGFloat)
}

// MARK: - View Model

@MainActor
private class CallControlsViewModel {
    private let call: SignalCall
    private let callService: CallService
    private weak var delegate: CallControlsDelegate?
    private let confirmationToastManager: CallControlsConfirmationToastManager
    fileprivate var refreshView: (() -> Void)?

    @MainActor
    init(
        call: SignalCall,
        callService: CallService,
        confirmationToastManager: CallControlsConfirmationToastManager,
        delegate: CallControlsDelegate,
    ) {
        self.call = call
        self.callService = callService
        self.confirmationToastManager = confirmationToastManager
        self.delegate = delegate
        switch call.mode {
        case .individual(let call):
            call.addObserverAndSyncState(self)
        case .groupThread(let call as GroupCall), .callLink(let call as GroupCall):
            call.addObserver(self, syncStateImmediately: true)
        }
        callService.audioService.delegate = self
    }

    private var didOverrideDefaultMuteState = false

    @MainActor
    private var hasExternalAudioInputsAndAudioSource: Bool {
        let audioService = callService.audioService
        return audioService.hasExternalInputs && audioService.currentAudioSource != nil
    }

    @MainActor
    var audioSourceButtonIsHidden: Bool {
        if hasExternalAudioInputsAndAudioSource {
            return false
        } else if UIDevice.current.isIPad {
            // iPad *only* supports speaker mode, if there are no external
            // devices connected, so we don't need to show the button unless
            // we have alternate audio sources.
            return true
        } else {
            return !call.isOutgoingVideoMuted
        }
    }

    struct AudioSourceButtonConfiguration {
        let showDropdownArrow: Bool
        let image: UIImage
    }

    @MainActor
    var audioSourceButtonConfiguration: AudioSourceButtonConfiguration {
        let showDropdownArrow: Bool
        let image: UIImage
        if
            callService.audioService.hasExternalInputs,
            let audioSource = callService.audioService.currentAudioSource
        {
            showDropdownArrow = true
            if audioSource.isBuiltInEarPiece {
                image = .phoneFill28
            } else if audioSource.isBuiltInSpeaker {
                image = .speakerFill28
            } else {
                image = .speakerBtFill28
            }
        } else {
            // No bluetooth audio detected
            showDropdownArrow = false
            image = .speakerFill28
        }
        return AudioSourceButtonConfiguration(showDropdownArrow: showDropdownArrow, image: image)
    }

    var hangUpButtonIsHidden: Bool {
        switch call.mode {
        case .individual:
            return false
        case .groupThread(let call as GroupCall), .callLink(let call as GroupCall):
            return !call.hasJoinedOrIsWaitingForAdminApproval
        }
    }

    var muteButtonIsHidden: Bool {
        return false
    }

    var videoButtonIsHidden: Bool {
        return false
    }

    var flipCameraButtonIsHidden: Bool {
        if call.isOutgoingVideoMuted {
            return true
        }

        switch call.mode {
        case .individual(let call):
            return ![.idle, .dialing, .remoteRinging, .localRinging_Anticipatory, .localRinging_ReadyToAnswer].contains(call.state)
        case .groupThread(let call as GroupCall), .callLink(let call as GroupCall):
            if call.isJustMe {
                return true
            }
            return call.hasJoinedOrIsWaitingForAdminApproval
        }
    }

    var joinButtonIsHidden: Bool {
        switch call.mode {
        case .individual:
            // TODO: Introduce lobby for starting 1:1 video calls.
            return true
        case .groupThread(let call as GroupCall), .callLink(let call as GroupCall):
            return call.hasJoinedOrIsWaitingForAdminApproval
        }
    }

    struct JoinButtonConfiguration {
        let title: String
        let appearance: CallButton.Appearance
    }

    @MainActor
    var joinButtonConfig: JoinButtonConfiguration {
        if call.isFull {
            // Make the button look disabled, but don't actually disable it.
            // We want to show a toast if the user taps anyway.
            return JoinButtonConfiguration(
                title: OWSLocalizedString(
                    "GROUP_CALL_IS_FULL",
                    comment: "Text explaining the group call is full",
                ),
                appearance: .renderAsDisabled,
            )
        }
        if call.joinState == .joining {
            return JoinButtonConfiguration(
                title: " ", // prevent button from collapsing when activity indicator is spinning.
                appearance: .disabled,
            )
        }
        return JoinButtonConfiguration(
            title: Self.joinButtonLabel(for: call),
            appearance: .normal,
        )
    }

    @MainActor
    static func joinButtonLabel(for call: SignalCall) -> String {
        switch call.mode {
        case .individual:
            // We only show a lobby for 1:1 calls when the call is being initiated.
            // TODO: The work of adding the lobby for 1:1 calls in the unified call view
            // controller (currently GroupCallViewController) is not yet complete.
            return startCallText()
        case .groupThread(let call):
            return call.ringRestrictions.contains(.callInProgress) ? CallStrings.joinGroupCall : startCallText()
        case .callLink(let call):
            return call.mayNeedToAskToJoin ? askToJoinText() : CallStrings.joinGroupCall
        }
    }

    private static func startCallText() -> String {
        return OWSLocalizedString(
            "CALL_START_BUTTON",
            comment: "Button to start a call",
        )
    }

    private static func askToJoinText() -> String {
        return OWSLocalizedString(
            "ASK_TO_JOIN_CALL",
            comment: "Button to try to join a call. The admin may need to approve the request before the user can join.",
        )
    }

    var shouldJoinButtonActivityIndicatorBeAnimating: Bool {
        return (call.joinState == .joining || call.joinState == .pending) && !joinButtonIsHidden
    }

    @MainActor
    var ringButtonIsHidden: Bool {
        switch call.mode {
        case .individual:
            return true
        case .groupThread(let call):
            return call.joinState == .joined || call.ringRestrictions.contains(.callInProgress)
        case .callLink:
            return true
        }
    }

    struct RingButtonConfiguration {
        let isSelected: Bool
        let appearance: CallButton.Appearance
    }

    @MainActor
    var ringButtonConfiguration: RingButtonConfiguration? {
        switch call.mode {
        case .individual:
            // We never show the ring button for 1:1 calls.
            return nil
        case .groupThread(let call):
            let isSelected: Bool
            if call.ringRestrictions.isEmpty, case .shouldRing = call.groupCallRingState {
                isSelected = false
            } else {
                isSelected = true
            }
            // Leave the button visible but locked if joining, like the "join call" button.
            var appearance: CallButton.Appearance = (call.joinState == .notJoined ? .normal : .disabled)
            // Leave the button enabled so we can present an explanatory toast, but show it disabled.
            if !call.ringRestrictions.isEmpty, appearance == .normal {
                appearance = .renderAsDisabled
            }
            return RingButtonConfiguration(
                isSelected: isSelected,
                appearance: appearance,
            )
        case .callLink:
            return nil
        }
    }

    var moreButtonIsHidden: Bool {
        switch call.mode {
        case .individual:
            return true
        case .groupThread(let call as GroupCall), .callLink(let call as GroupCall):
            return call.ringRtcCall.localDeviceState.joinState != .joined
        }
    }

    var videoButtonIsSelected: Bool {
        return call.isOutgoingVideoMuted
    }

    var muteButtonIsSelected: Bool {
        return call.isOutgoingAudioMuted
    }

    @MainActor
    var ringButtonIsSelected: Bool {
        if let config = ringButtonConfiguration {
            return config.isSelected
        }
        // Ring button shouldn't be shown in this case anyway.
        return false
    }

    @MainActor
    var audioSourceButtonIsSelected: Bool {
        return callService.audioService.isSpeakerEnabled
    }
}

extension CallControlsViewModel: GroupCallObserver {
    func groupCallLocalDeviceStateChanged(_ call: GroupCall) {
        refreshView?()
    }

    func groupCallPeekChanged(_ call: GroupCall) {
        // Mute if there's more than 8 people in the call.
        if call.shouldMuteAutomatically(), !didOverrideDefaultMuteState, !muteButtonIsSelected {
            callService.updateIsLocalAudioMuted(isLocalAudioMuted: true)
        }
        refreshView?()
    }

    func groupCallRemoteDeviceStatesChanged(_ call: GroupCall) {
        refreshView?()
    }

    func groupCallEnded(_ call: GroupCall, reason: CallEndReason) {
        refreshView?()
    }
}

extension CallControlsViewModel: IndividualCallObserver {
    func individualCallStateDidChange(_ call: IndividualCall, state: CallState) {
        refreshView?()
    }

    func individualCallLocalVideoMuteDidChange(_ call: IndividualCall, isVideoMuted: Bool) {
        refreshView?()
    }

    func individualCallLocalAudioMuteDidChange(_ call: IndividualCall, isAudioMuted: Bool) {
        refreshView?()
    }

    func individualCallHoldDidChange(_ call: IndividualCall, isOnHold: Bool) {
        refreshView?()
    }

    func individualCallRemoteVideoMuteDidChange(_ call: IndividualCall, isVideoMuted: Bool) {
        refreshView?()
    }

    func individualCallRemoteSharingScreenDidChange(_ call: IndividualCall, isRemoteSharingScreen: Bool) {
        refreshView?()
    }
}

extension CallControlsViewModel: CallAudioServiceDelegate {
    func callAudioServiceDidChangeAudioSession(_ callAudioService: CallAudioService) {
        refreshView?()
    }

    func callAudioServiceDidChangeAudioSource(_ callAudioService: CallAudioService, audioSource: AudioSource?) {
        refreshView?()
    }
}

extension CallControlsViewModel {
    @MainActor
    func didPressHangup() {
        callService.callUIAdapter.localHangupCall(call)
        delegate?.didPressHangup()
    }

    @MainActor
    func didPressAudioSource() {
        if callService.audioService.hasExternalInputs {
            callService.audioService.presentRoutePicker()
        } else {
            let shouldEnableSpeakerphone = !audioSourceButtonIsSelected
            callService.audioService.requestSpeakerphone(call: self.call, isEnabled: shouldEnableSpeakerphone)
            confirmationToastManager.toastInducingCallControlChangeDidOccur(state: .speakerphone(isOn: shouldEnableSpeakerphone))
        }
        refreshView?()
    }

    @MainActor
    func didPressMute() {
        let shouldMute = !muteButtonIsSelected
        callService.updateIsLocalAudioMuted(isLocalAudioMuted: shouldMute)
        callService.callUIAdapter.setIsMuted(call: call, isMuted: shouldMute)
        confirmationToastManager.toastInducingCallControlChangeDidOccur(state: .mute(isOn: shouldMute))
        didOverrideDefaultMuteState = true
        refreshView?()
    }

    @MainActor
    func didPressLogBookmark() {
        callService.callManager.logBookmarkMessage()
        confirmationToastManager.toastInducingCallControlChangeDidOccur(state: .logBookmark)
    }

    @MainActor
    func didPressVideo() {
        callService.updateIsLocalVideoMuted(isLocalVideoMuted: !call.isOutgoingVideoMuted)

        // When turning off video, default speakerphone to on.
        if call.isOutgoingVideoMuted, !callService.audioService.hasExternalInputs {
            callService.audioService.requestSpeakerphone(call: self.call, isEnabled: true)
        }
        refreshView?()
    }

    @MainActor
    func didPressRing() {
        switch call.mode {
        case .individual:
            owsFailDebug("Can't control ringing for an individual call.")
        case .groupThread(let call):
            if call.ringRestrictions.isEmpty {
                switch call.groupCallRingState {
                case .shouldRing:
                    call.groupCallRingState = .doNotRing
                    confirmationToastManager.toastInducingCallControlChangeDidOccur(state: .ring(isOn: false))
                case .doNotRing:
                    call.groupCallRingState = .shouldRing
                    confirmationToastManager.toastInducingCallControlChangeDidOccur(state: .ring(isOn: true))
                default:
                    owsFailBeta("Ring button should not have been available to press!")
                }
                refreshView?()
            }
            delegate?.didPressRing()
        case .callLink:
            owsFailDebug("Can't ring Call Link call.")
        }
    }

    @MainActor
    func didPressFlipCamera() {
        if let isUsingFrontCamera = call.videoCaptureController.isUsingFrontCamera {
            callService.updateCameraSource(call: call, isUsingFrontCamera: !isUsingFrontCamera)
            refreshView?()
        }
    }

    func didPressJoin() {
        delegate?.didPressJoin()
    }

    func didPressMore() {
        delegate?.didPressMore()
    }
}

// MARK: - Accessibility

extension CallControlsViewModel {
    var hangUpButtonAccessibilityLabel: String {
        switch call.mode {
        case .individual:
            return OWSLocalizedString(
                "CALL_VIEW_HANGUP_LABEL",
                comment: "Accessibility label for hang up call",
            )
        case .groupThread, .callLink:
            return OWSLocalizedString(
                "CALL_VIEW_LEAVE_CALL_LABEL",
                comment: "Accessibility label for leaving a call",
            )
        }
    }

    var audioSourceAccessibilityLabel: String {
        // TODO: This is not the most helpful descriptor.
        return OWSLocalizedString(
            "CALL_VIEW_AUDIO_SOURCE_LABEL",
            comment: "Accessibility label for selection the audio source",
        )
    }

    var muteButtonAccessibilityLabel: String {
        if call.isOutgoingAudioMuted {
            return OWSLocalizedString(
                "CALL_VIEW_UNMUTE_LABEL",
                comment: "Accessibility label for unmuting the microphone",
            )
        } else {
            return OWSLocalizedString(
                "CALL_VIEW_MUTE_LABEL",
                comment: "Accessibility label for muting the microphone",
            )
        }
    }

    var videoButtonAccessibilityLabel: String {
        if call.isOutgoingVideoMuted {
            return OWSLocalizedString(
                "CALL_VIEW_TURN_VIDEO_ON_LABEL",
                comment: "Accessibility label for turning on the camera",
            )
        } else {
            return OWSLocalizedString(
                "CALL_VIEW_TURN_VIDEO_OFF_LABEL",
                comment: "Accessibility label for turning off the camera",
            )
        }
    }

    var ringButtonAccessibilityLabel: String? {
        switch call.mode {
        case .individual, .callLink:
            // These call types do not use the ring button.
            break
        case .groupThread(let call):
            switch call.groupCallRingState {
            case .shouldRing:
                return OWSLocalizedString(
                    "CALL_VIEW_TURN_OFF_RINGING",
                    comment: "Accessibility label for turning off call ringing",
                )
            case .doNotRing:
                return OWSLocalizedString(
                    "CALL_VIEW_TURN_ON_RINGING",
                    comment: "Accessibility label for turning on call ringing",
                )
            default:
                // Ring button shouldn't be available.
                break
            }
        }
        return nil
    }

    var flipCameraButtonAccessibilityLabel: String {
        return OWSLocalizedString(
            "CALL_VIEW_SWITCH_CAMERA_DIRECTION",
            comment: "Accessibility label to toggle front- vs. rear-facing camera",
        )
    }

    var moreButtonAccessibilityLabel: String {
        return OWSLocalizedString(
            "CALL_VIEW_MORE_LABEL",
            comment: "Accessibility label for the More button in the Call Controls row.",
        )
    }
}
