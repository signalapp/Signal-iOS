//
// Copyright 2018 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import PureLayout
import SignalServiceKit
public import UIKit

public struct Toast {

    public struct Button {
        let title: String
        let onPrimaryAction: () -> Void

        public init(title: String, onPrimaryAction: @escaping () -> Void) {
            self.title = title
            self.onPrimaryAction = onPrimaryAction
        }
    }

    public enum Edge {
        case top
        case bottom
    }

    let text: String
    let image: UIImage?
    let button: Button?
    let duration: DispatchTimeInterval
    private(set) var edge: Edge
    private(set) var inset: CGFloat

    public init(
        text: String,
        image: UIImage? = nil,
        button: Button? = nil,
        duration: DispatchTimeInterval? = nil,
        edge: Edge = .bottom,
        inset: CGFloat = 0,
    ) {
        self.text = text
        self.image = image
        self.button = button
        self.duration = duration ?? .seconds(4)
        self.edge = edge
        self.inset = inset
    }

    @MainActor
    public func present() {
        guard let presenter = SUIEnvironment.shared.toastPresenter else {
            owsFailDebug("Nowhere to present toast.")
            return
        }
        presenter.presentToast(self)
    }

    /// Most callers can use ``present()`` directly.
    @MainActor
    public func presentToastView(from edge: Edge, of view: UIView, inset: CGFloat) {
        var toast = self
        toast.edge = edge
        toast.inset = inset
        // Convert the caller's view-relative inset to window coordinates.
        if let window = view.window {
            let frame = view.convert(view.bounds, to: window)
            toast.inset += edge == .top ? frame.minY : window.bounds.maxY - frame.maxY
        }
        toast.present()
    }
}

// MARK: - Legacy toast presentation

/// For existing callers. New code should use ``Toast`` directly.
public typealias ToastController = Toast

// MARK: - ToastPresenter

public protocol ToastPresenter: AnyObject {
    @MainActor
    func presentToast(_ toast: Toast)
}

// MARK: - ToastViewController

public final class ToastViewController: UIViewController, ToastViewDelegate {

    /// Called when the last toast finishes animating out.
    public var didDismissLastToast: (() -> Void)?

    private let avoidsKeyboard: Bool

    private weak var currentToastView: ToastView?

    public init(avoidsKeyboard: Bool = true) {
        self.avoidsKeyboard = avoidsKeyboard
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func loadView() {
        view = PassthroughView()
        if #available(iOS 17, *) {
            view.keyboardLayoutGuide.usesBottomSafeArea = false
        }
    }

    // MARK: Presenting

    /// For the share extension and sticker keyboard, which host toasts in their own views.
    public func presentToast(_ toast: Toast, in container: UIView) {
        view.frame = container.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(view)
        didDismissLastToast = { [weak self] in
            self?.view.removeFromSuperview()
        }
        presentToast(toast)
    }

    public func presentToast(_ toast: Toast) {
        if let currentToastView {
            dismissToastView(currentToastView)
        }

        let keyboardHeight = (toast.edge == .bottom && avoidsKeyboard) ? self.keyboardHeight : nil

        let toastView = ToastView()
        toastView.text = toast.text
        toastView.image = toast.image
        toastView.button = toast.button
        toastView.delegate = self
        currentToastView = toastView

        if
            let frontmost = keyWindowRootViewController?.findFrontmostViewController(ignoringAlerts: true),
            frontmost.traitCollection.userInterfaceStyle != view.traitCollection.userInterfaceStyle
        {
            toastView.overrideUserInterfaceStyle = frontmost.traitCollection.userInterfaceStyle
        }

        view.addSubview(toastView)
        toastView.setCompressionResistanceHigh()

        switch toast.edge {
        case .bottom:
            // Some callers include the keyboard in their inset. Keep the
            // remaining spacing as the keyboard moves or dismisses.
            let spacing = keyboardHeight.map { max(8, toast.inset - $0) } ?? 8
            let bottom = toastView.bottomAnchor
            let insetConstraint = bottom.constraint(equalTo: view.bottomAnchor, constant: keyboardHeight == nil ? -toast.inset : 0)
            insetConstraint.priority = .defaultHigh
            NSLayoutConstraint.activate([
                insetConstraint,
                bottom.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -spacing),
            ])
            if avoidsKeyboard {
                bottom.constraint(lessThanOrEqualTo: view.keyboardLayoutGuide.topAnchor, constant: -spacing).isActive = true
            }
        case .top:
            let insetConstraint = toastView.topAnchor.constraint(equalTo: view.topAnchor, constant: toast.inset)
            insetConstraint.priority = .defaultHigh
            NSLayoutConstraint.activate([
                insetConstraint,
                toastView.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            ])
        }

        // As wide as possible, not exceeding 512 pt, and not exceeding superview width
        toastView.autoSetDimension(.width, toSize: 512, relation: .lessThanOrEqual)
        toastView.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor).isActive = true

        toastView.autoPinEdge(toSuperviewSafeArea: .leading, withInset: 8, relation: .greaterThanOrEqual)
        toastView.autoPinEdge(toSuperviewSafeArea: .trailing, withInset: 8, relation: .greaterThanOrEqual)
        toastView.autoPinEdge(toSuperviewSafeArea: .leading, withInset: 8).priority = .defaultHigh
        toastView.autoPinEdge(toSuperviewSafeArea: .trailing, withInset: 8).priority = .defaultHigh

        toastView.animateIn()

        DispatchQueue.main.asyncAfter(deadline: .now() + toast.duration) { [weak self, weak toastView] in
            guard let self, let toastView else { return }
            self.dismissToastView(toastView)
        }
    }

    private var keyboardHeight: CGFloat? {
        view.layoutIfNeeded()
        let keyboardFrame = view.keyboardLayoutGuide.layoutFrame
        // Before iOS 17, the hidden keyboard guide covers the bottom safe area.
        guard keyboardFrame.height > view.safeAreaInsets.bottom else {
            return nil
        }
        return view.bounds.maxY - keyboardFrame.minY
    }

    private func dismissToastView(_ toastView: ToastView) {
        guard currentToastView === toastView else {
            return
        }
        currentToastView = nil

        toastView.animateOut {
            toastView.removeFromSuperview()
            if self.view.subviews.isEmpty {
                self.didDismissLastToast?()
            }
        }
    }

    // MARK: ToastViewDelegate

    fileprivate func didTapToastView(_ toastView: ToastView) {
        toastView.button?.onPrimaryAction()
        dismissToastView(toastView)
    }

    fileprivate func didSwipeToastView(_ toastView: ToastView) {
        dismissToastView(toastView)
    }

    // MARK: Underlying view controllers

    private var keyWindowRootViewController: UIViewController? {
        guard
            let keyWindow = view.window?.windowScene?.keyWindow,
            keyWindow !== view.window
        else {
            return nil
        }
        return keyWindow.rootViewController
    }

    /// What decides rotation and the status bar, if this weren't in front.
    private var underlyingViewController: UIViewController? {
        guard var viewController = keyWindowRootViewController else {
            return nil
        }
        while
            let presentedViewController = viewController.presentedViewController,
            !presentedViewController.isBeingDismissed,
            presentedViewController.presentationController?.shouldPresentInFullscreen == true
        {
            viewController = presentedViewController
        }
        return viewController
    }

    override public var childForStatusBarStyle: UIViewController? { underlyingViewController }

    override public var childForStatusBarHidden: UIViewController? { underlyingViewController }

    override public var childForHomeIndicatorAutoHidden: UIViewController? { underlyingViewController }
}

// MARK: - PassthroughView

private class PassthroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hitView = super.hitTest(point, with: event)
        return hitView === self ? nil : hitView
    }
}

// MARK: -

private protocol ToastViewDelegate: AnyObject {
    func didTapToastView(_ toastView: ToastView)
    func didSwipeToastView(_ toastView: ToastView)
}

private class ToastView: UIView, UIGestureRecognizerDelegate {

    var text: String? {
        get {
            return label.text
        }
        set {
            label.text = newValue
        }
    }

    var image: UIImage? {
        didSet {
            imageView.image = image
            imageView.isHiddenInStackView = (image == nil)
        }
    }

    var button: Toast.Button? {
        didSet {
            buttonView.configuration?.title = button?.title
            buttonView.isHiddenInStackView = (button == nil)
        }
    }

    weak var delegate: ToastViewDelegate?

    private let backgroundView = UIVisualEffectView(effect: nil)
    private let stackView: UIStackView
    private let label: UILabel
    private let imageView = UIImageView()

    private lazy var buttonView: UIButton = {
        var configuration = UIButton.Configuration.borderless()
        configuration.titleTextAttributesTransformer = .defaultFont(.dynamicTypeBody.bold())
        configuration.baseForegroundColor = .white
        configuration.contentInsets = .zero
        let button = UIButton(configuration: configuration)
        button.addAction(
            UIAction { [weak self] _ in
                guard let self else { return }
                self.delegate?.didTapToastView(self)
            },
            for: .primaryActionTriggered,
        )
        return button
    }()

    @available(iOS 26.3, *)
    private var glassEffect: UIGlassEffect {
        let glassEffect = UIGlassEffect(style: .regular)
        glassEffect.tintColor = UIColor(
            light: UIColor(rgbHex: 0x3C3C43, alpha: 0.64),
            dark: UIColor(rgbHex: 0xEBEBF5, alpha: 0.24),
        )
        return glassEffect
    }

    // MARK: Initializers

    override init(frame: CGRect) {
        label = UILabel()
        stackView = UIStackView(arrangedSubviews: [label])
        super.init(frame: frame)

        addSubview(backgroundView)

        // iOS 26.0 through 26.2 have a bug where the glass effect tint color
        // would not be present during animations. This was fixed in 26.3.
        if #available(iOS 26.3, *) {
            stackView.insertArrangedSubview(imageView, at: 0)
            imageView.autoSetDimensions(to: .square(24))

            backgroundView.effect = glassEffect
            backgroundView.contentView.layoutMargins = .init(hMargin: 20, vMargin: 14)
            backgroundView.cornerConfiguration = .capsule(maximumRadius: 26)

            backgroundView.autoPinHeightToSuperview()
            backgroundView.autoPinWidthToSuperview(relation: .lessThanOrEqual)
            backgroundView.autoHCenterInSuperview()

            label.font = .dynamicTypeBody
        } else {
            backgroundView.effect = UIBlurEffect(style: .dark)
            backgroundView.contentView.layoutMargins = .init(margin: 12)

            backgroundView.autoPinEdgesToSuperviewEdges()

            self.layer.cornerRadius = 12
            self.clipsToBounds = true

            label.font = UIFont.dynamicTypeSubheadline
        }

        if #unavailable(iOS 26.3) {
            let darkThemeBackgroundOverlay = UIView()
            // Pass taps through
            darkThemeBackgroundOverlay.isUserInteractionEnabled = false
            addSubview(darkThemeBackgroundOverlay)
            darkThemeBackgroundOverlay.autoPinEdgesToSuperviewEdges()
            darkThemeBackgroundOverlay.backgroundColor = UIColor(
                light: .clear,
                dark: UIColor.white.withAlphaComponent(0.10),
            )
        }

        imageView.tintColor = .white

        label.textColor = .white
        label.numberOfLines = 0
        label.setCompressionResistanceHorizontalHigh()

        stackView.addArrangedSubview(buttonView)
        buttonView.isHiddenInStackView = true
        buttonView.setCompressionResistanceHorizontalHigh()
        buttonView.setContentHuggingHorizontalHigh()

        stackView.axis = .horizontal
        stackView.spacing = 12
        stackView.alignment = .center
        backgroundView.contentView.addSubview(stackView)
        stackView.autoPinEdgesToSuperviewMargins()

        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(didTap(gesture:)))
        tapGesture.delegate = self
        self.addGestureRecognizer(tapGesture)

        let swipeGesture = UISwipeGestureRecognizer(target: self, action: #selector(didSwipe(gesture:)))
        self.addGestureRecognizer(swipeGesture)
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: Gestures

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        // Allow taps beside a glass toast pass through.
        return backgroundView.frame.contains(point)
    }

    @objc
    private func didTap(gesture: UITapGestureRecognizer) {
        self.delegate?.didTapToastView(self)
    }

    @objc
    private func didSwipe(gesture: UISwipeGestureRecognizer) {
        self.delegate?.didSwipeToastView(self)
    }

    // MARK: - UIGestureRecognizerDelegate

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch,
    ) -> Bool {
        // The button reports its own taps to the delegate.
        return !buttonView.bounds.contains(touch.location(in: buttonView))
    }

    // MARK: Animations

    fileprivate func animateIn() {
        let animator = UIViewPropertyAnimator(duration: 0.35, springDamping: 1, springResponse: 0.35)

        if #available(iOS 26.3, *) {
            UIView.performWithoutAnimation {
                self.stackView.alpha = 0
                self.transform = .scale(0.9)
                self.backgroundView.effect = nil
            }

            animator.addAnimations {
                self.stackView.alpha = 1
                self.transform = .identity
                self.backgroundView.effect = self.glassEffect
            }
        } else {
            self.alpha = 0
            animator.addAnimations {
                self.alpha = 1
            }
        }

        animator.startAnimation()
    }

    fileprivate func animateOut(completion: @escaping () -> Void) {
        let animator = UIViewPropertyAnimator(duration: 0.35, springDamping: 1, springResponse: 0.35)
        animator.addCompletion { _ in
            completion()
        }

        if #available(iOS 26.3, *) {
            animator.addAnimations {
                self.stackView.alpha = 0
                self.transform = .scale(0.9)
                self.backgroundView.effect = nil
            }
        } else {
            animator.addAnimations {
                self.alpha = 0
            }
        }
        animator.startAnimation()
    }
}

// MARK: -

extension UIViewController {
    public func presentToast(
        text: String,
        image: UIImage? = nil,
        button: Toast.Button? = nil,
        extraVInset: CGFloat = 0,
        duration: DispatchTimeInterval? = nil,
    ) {
        let toast = Toast(
            text: text,
            image: image,
            button: button,
            duration: duration,
        )
        let bottomInset = view.safeAreaInsets.bottom + 8 + extraVInset
        toast.presentToastView(from: .bottom, of: view, inset: bottomInset)
    }
}

// MARK: -

#if DEBUG

private class ToastPreviewViewController: UIViewController {

    private let toastViewController = ToastViewController()

    private lazy var buttonStack: UIStackView = {
        let stackView = UIStackView(arrangedSubviews: [
            button(title: "Text only") {
                $0.presentToast(Toast(text: "Message sent"))
            },
            button(title: "Text and image") {
                $0.presentToast(Toast(
                    text: CommonStrings.copiedToClipboardToast,
                    image: Theme.iconImage(.buttonCopy),
                ))
            },
            button(title: "Long text") {
                $0.presentToast(Toast(
                    text: "Lorem ipsum dolor sit amet, consectetur adipiscing elit. Aenean id magna sed mauris eleifend pellentesque ut consequat neque. Vestibulum ac neque a diam varius fringilla lacinia et odio. Aenean non lectus eget augue tristique dictum.",
                    image: Theme.iconImage(.checkmark),
                ))
            },
            button(title: "Text and button") {
                $0.presentToast(Toast(
                    text: "Message deleted",
                    button: Toast.Button(title: "Undo", onPrimaryAction: {
                        print("Undoing!")
                    }),
                ))
            },
            button(title: "Text, image, and button") {
                $0.presentToast(Toast(
                    text: CommonStrings.copiedToClipboardToast,
                    image: Theme.iconImage(.buttonCopy),
                    button: Toast.Button(title: "Undo", onPrimaryAction: {
                        print("Undoing!")
                    }),
                ))
            },
        ])
        stackView.axis = .vertical
        stackView.alignment = .center
        stackView.spacing = 16
        return stackView
    }()

    private func button(
        title: String,
        handler: @escaping (ToastViewController) -> Void,
    ) -> UIButton {
        let button = UIButton(configuration: .mediumSecondary(title: title))
        button.addAction(
            UIAction { [weak self] _ in
                guard let self else { return }
                handler(toastViewController)
            },
            for: .primaryActionTriggered,
        )
        return button
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .Signal.background

        view.addSubview(buttonStack)
        buttonStack.autoPinWidthToSuperviewMargins()
        buttonStack.autoVCenterInSuperview()

        addChild(toastViewController)
        view.addSubview(toastViewController.view)
        toastViewController.view.autoPinEdgesToSuperviewEdges()
        toastViewController.didMove(toParent: self)
    }
}

@available(iOS 17, *)
#Preview("Toast") {
    ToastPreviewViewController(nibName: nil, bundle: nil)
}

#endif
