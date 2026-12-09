//
// Copyright 2022 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import UIKit

class IncomingCallControlsView: UIView {

    private func createDeclineButton() -> UIView {
        CallButtonWithTitle(
            title: OWSLocalizedString(
                "CALL_CONTROLS_INCOMING_DECLINE",
                comment: "Text for the big red \"Decline\" button on the incoming call screen.",
            ),
            image: .phoneDownFill40,
            backgroundColor: .Signal.red,
            primaryAction: UIAction { [weak self] _ in self?.didDeclineCall() },
        )
    }

    private func createAnswerButton(isAudioOnlyCall: Bool) -> UIView {
        CallButtonWithTitle(
            title: OWSLocalizedString(
                "CALL_CONTROLS_INCOMING_ANSWER",
                comment: "Text for the big green \"Answer\" button on the incoming call screen.",
            ),
            image: isAudioOnlyCall ? .phoneFill40 : .videoFill40,
            backgroundColor: .Signal.green,
            primaryAction: UIAction { [weak self] _ in self?.didAcceptCall(false) },
        )
    }

    private func createAnswerWithoutVideoButton() -> UIView {
        CallButtonWithTitle(
            title: OWSLocalizedString(
                "CALL_CONTROLS_INCOMING_ANSWER_WITHOUT_VIDEO",
                comment: "Text for the smaller \"Answer\" button on the incoming video call screen.",
            ),
            image: .videoSlashFill28,
            primaryAction: UIAction { [weak self] _ in self?.didAcceptCall(true) },
        )
    }

    private let didDeclineCall: () -> Void

    private let didAcceptCall: (_ isAudioOnly: Bool) -> Void

    init(isVideoCall: Bool, didDeclineCall: @escaping () -> Void, didAcceptCall: @escaping (_ isAudioOnly: Bool) -> Void) {
        self.didDeclineCall = didDeclineCall
        self.didAcceptCall = didAcceptCall

        super.init(frame: .zero)

        let mainButtonsContainer = UIView()

        let declineButton = createDeclineButton()
        declineButton.translatesAutoresizingMaskIntoConstraints = false
        mainButtonsContainer.addSubview(declineButton)

        let acceptButton = createAnswerButton(isAudioOnlyCall: !isVideoCall)
        acceptButton.translatesAutoresizingMaskIntoConstraints = false
        mainButtonsContainer.addSubview(acceptButton)

        NSLayoutConstraint.activate([
            // We want round buttons to be always aligned.
            declineButton.topAnchor.constraint(equalTo: mainButtonsContainer.topAnchor),
            acceptButton.topAnchor.constraint(equalTo: mainButtonsContainer.topAnchor),

            // Horizontal margin 50% of button width.
            // Constrain using centerX so that text below the button shape could
            // grow wider than the button circle and the circle would not move.
            declineButton.centerXAnchor.constraint(
                equalTo: mainButtonsContainer.leadingAnchor,
                constant: 80,
            ),
            // at least one button width between buttons;
            // this should be fine even on the smallest screen with 320dp width
            acceptButton.leadingAnchor.constraint(
                greaterThanOrEqualTo: declineButton.trailingAnchor,
                constant: 80,
            ),
            acceptButton.centerXAnchor.constraint(
                equalTo: mainButtonsContainer.trailingAnchor,
                constant: -80,
            ),

            // We want both buttons to be aligned with the bottom of the container.
            // But at the same time if one button has multiple lines of text,
            // the other button should not stretch vertically (constraint will be broken).
            {
                let c = declineButton.bottomAnchor.constraint(equalTo: mainButtonsContainer.bottomAnchor)
                c.priority = .defaultLow
                return c
            }(),
            {
                let c = acceptButton.bottomAnchor.constraint(equalTo: mainButtonsContainer.bottomAnchor)
                c.priority = .defaultLow
                return c
            }(),

            // This would stretch the container vertically to accomodate both buttons no matter their height.
            declineButton.bottomAnchor.constraint(lessThanOrEqualTo: mainButtonsContainer.bottomAnchor),
            acceptButton.bottomAnchor.constraint(lessThanOrEqualTo: mainButtonsContainer.bottomAnchor),
        ])

        let vStack = UIStackView(arrangedSubviews: [mainButtonsContainer])
        if isVideoCall {
            vStack.insertArrangedSubview(createAnswerWithoutVideoButton(), at: 0)
        }
        vStack.axis = .vertical
        vStack.alignment = .fill
        vStack.spacing = 30
        vStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(vStack)

        NSLayoutConstraint.activate([
            vStack.topAnchor.constraint(equalTo: topAnchor),
            vStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            vStack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // Full-width.
        compactWidthConstraints = [
            vStack.leadingAnchor.constraint(equalTo: leadingAnchor),
        ]

        // Try to pin to superview edges but don't exceed certain width.
        regularWidthConstraints = [
            vStack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
            {
                let c = vStack.leadingAnchor.constraint(equalTo: leadingAnchor)
                c.priority = .defaultHigh
                return c
            }(),
            vStack.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ]

        updateWidthConstraints()
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Layout

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)

        if traitCollection.horizontalSizeClass != previousTraitCollection?.horizontalSizeClass {
            updateWidthConstraints()
        }
    }

    private var currentWidthConstraints: [NSLayoutConstraint]?

    private var regularWidthConstraints: [NSLayoutConstraint]?

    private var compactWidthConstraints: [NSLayoutConstraint]?

    private func updateWidthConstraints() {
        if let currentWidthConstraints {
            NSLayoutConstraint.deactivate(currentWidthConstraints)
        }
        if let widthConstraints: [NSLayoutConstraint] = switch traitCollection.horizontalSizeClass {
        case .compact, .unspecified:
            compactWidthConstraints
        case .regular:
            regularWidthConstraints
        @unknown default:
            compactWidthConstraints
        } {
            NSLayoutConstraint.activate(widthConstraints)
            currentWidthConstraints = widthConstraints
        }
    }
}

final class CallButtonWithTitle: UIView {
    private let button: CallButton
    private let titleLabel = UILabel()

    init(
        title: String,
        image: UIImage,
        backgroundColor: UIColor? = nil,
        primaryAction: UIAction? = nil,
    ) {
        button = CallButton(
            image: image,
            backgroundColor: backgroundColor,
            primaryAction: primaryAction,
        )
        super.init(frame: .zero)

        titleLabel.text = title
        titleLabel.textColor = .Signal.label
        titleLabel.font = .dynamicTypeSubheadlineClamped
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2
        if #unavailable(iOS 26) {
            titleLabel.layer.shadowOffset = .zero
            titleLabel.layer.shadowOpacity = 0.25
            titleLabel.layer.shadowRadius = 4
        }
        titleLabel.setContentHuggingLow()
        titleLabel.setCompressionResistanceHigh()

        let stackView = UIStackView(arrangedSubviews: [button, titleLabel])
        stackView.axis = .vertical
        stackView.spacing = 8
        stackView.alignment = .center
        stackView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stackView)
        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: topAnchor),
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        isAccessibilityElement = true
        showsLargeContentViewer = true
        scalesLargeContentImage = true
        addInteraction(UILargeContentViewerInteraction())

        self.accessibilityLabel = title
        self.largeContentTitle = title
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Accessibility

    override var accessibilityTraits: UIAccessibilityTraits {
        get {
            var traits = UIAccessibilityTraits.button
            if button.appearance != .normal { traits.insert(.notEnabled) }
            return traits
        }
        set {}
    }

    override var accessibilityValue: String? {
        get { button.accessibilityValue }
        set { button.accessibilityValue = newValue }
    }

    override var accessibilityHint: String? {
        get { button.accessibilityHint }
        set { button.accessibilityHint = newValue }
    }

    override func accessibilityActivate() -> Bool {
        guard button.appearance != .disabled else { return false }
        button.sendActions(for: .primaryActionTriggered)
        return true
    }

    override var largeContentImage: UIImage? {
        get { button.configuration?.image }
        set {}
    }
}
