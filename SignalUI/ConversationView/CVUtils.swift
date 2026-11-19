//
// Copyright 2021 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public import SDWebImage
import SignalServiceKit
import UIKit

public class CVUtils {

    @available(*, unavailable, message: "use other init() instead.")
    private init() {}

    private static let workQueue_userInitiated: DispatchQueue = {
        DispatchQueue(
            label: "org.signal.conversation-view.user-initiated",
            qos: .userInitiated,
            autoreleaseFrequency: .workItem,
        )
    }()

    private static let workQueue_userInteractive: DispatchQueue = {
        DispatchQueue(
            label: "org.signal.conversation-view.user-interactive",
            qos: .userInteractive,
            autoreleaseFrequency: .workItem,
        )
    }()

    public static func workQueue(isInitialLoad: Bool) -> DispatchQueue {
        isInitialLoad ? workQueue_userInteractive : workQueue_userInitiated
    }
}

// MARK: -

public protocol CVView: UIView {
    func reset()
}

// MARK: -

open class CVLabel: UILabel, CVView {
    override public func updateConstraints() {
        super.updateConstraints()

        deactivateAllConstraints()
    }

    public func reset() {
        // NOTE: we have to reset the attributed text and then the text;
        // this is the magic incantation that prevents properties from
        // a previously-set attributed string from applying to subsequent
        // attributed strings.
        self.attributedText = nil
        self.text = nil
    }
}

open class CVButton: UIButton, CVView {

    public func reset() {
        configuration = Self.emptyConfiguration()
    }

    public static func emptyConfiguration() -> UIButton.Configuration {
        // `plain` doesn't come with zero content insets and square corners.
        var buttonConfiguration = UIButton.Configuration.plain()
        buttonConfiguration.contentInsets = .zero
        buttonConfiguration.cornerStyle = .fixed
        buttonConfiguration.background = .clear()
        buttonConfiguration.background.cornerRadius = 0
        return buttonConfiguration
    }
}

// MARK: -

open class CVImageView: UIImageView, CVView {

    // MARK: - Properties

    public typealias LayoutBlock = (UIView) -> Void

    private var layoutBlocks = [LayoutBlock]()

    private var spinningAnimation: UIViewPropertyAnimator?

    // MARK: -

    override public func updateConstraints() {
        super.updateConstraints()

        deactivateAllConstraints()
    }

    public func reset() {
        self.image = nil
        stopSpinning()
    }

    // MARK: - Layout

    public func addLayoutBlock(_ layoutBlock: @escaping LayoutBlock) {
        layoutBlocks.append(layoutBlock)
    }

    override public var bounds: CGRect {
        didSet {
            if oldValue.size != bounds.size {
                viewSizeDidChange()
            }
        }
    }

    override public var frame: CGRect {
        didSet {
            if oldValue.size != frame.size {
                viewSizeDidChange()
            }
        }
    }

    func viewSizeDidChange() {
        layoutSubviews()
    }

    override open func layoutSubviews() {
        layoutSubviews(skipLayoutBlocks: false)
    }

    public func layoutSubviews(skipLayoutBlocks: Bool = false) {
        AssertIsOnMainThread()

        super.layoutSubviews()

        if !skipLayoutBlocks {
            applyLayoutBlocks()
        }
    }

    public func applyLayoutBlocks() {
        AssertIsOnMainThread()

        for layoutBlock in layoutBlocks {
            layoutBlock(self)
        }
    }

    // MARK: - Circles

    public static func circleView() -> CVImageView {
        let result = CVImageView()
        result.addLayoutBlock { view in
            view.layer.cornerRadius = min(view.width, view.height) * 0.5
        }
        return result
    }

    // MARK: - Animation

    public func startSpinning() {
        if spinningAnimation != nil {
            stopSpinning()
        }
        spinningAnimation = UIViewPropertyAnimator(duration: 1, curve: .linear) { [weak self] in
            self?.transform = .init(rotationAngle: .pi)
        }
        // UIViewPropertyAnimator aggressively drops animations it thinks aren't needed;
        // if we animate to 2pi it won't spin because 2pi == 0, we have to do half
        // and half in two parts to get it to animate at all.
        spinningAnimation?.addAnimations { [weak self] in
            self?.transform = .init(rotationAngle: .pi * 2)
        }
        spinningAnimation?.addCompletion { [weak self] _ in
            self?.transform = .identity
            self?.startSpinning()
        }
        spinningAnimation?.startAnimation()
    }

    public func stopSpinning() {
        guard let animation = spinningAnimation else {
            return
        }
        self.spinningAnimation = nil
        animation.stopAnimation(true)
        self.transform = .identity
    }
}

// MARK: -

public class CVAnimatedImageView: SDAnimatedImageView, CVView {
    override public func updateConstraints() {
        super.updateConstraints()

        deactivateAllConstraints()
    }

    public func reset() {
        self.image = nil
    }
}

extension SDAnimatedImage {
    /// Calculates how many loops can fit into a given time limit.
    /// If a loop starts within the time limit, it is included.
    public func loopCount(timeLimit: TimeInterval) -> Int? {
        var loopDuration: TimeInterval = 0
        for frameIndex in 0..<animatedImageFrameCount {
            loopDuration += animatedImageDuration(at: frameIndex)
        }

        guard loopDuration > 0 else {
            return nil
        }

        return Int((timeLimit / loopDuration).rounded(.up))
    }
}
