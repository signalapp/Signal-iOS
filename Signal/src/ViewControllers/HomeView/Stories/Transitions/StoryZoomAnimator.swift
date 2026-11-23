//
// Copyright 2022 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

struct StoryTransitionContext {
    let isPresenting: Bool
    let thumbnailView: UIView
    let storyView: UIView
    let storyThumbnailSize: CGSize?
    let thumbnailRepresentsStoryView: Bool
    weak var pageViewController: StoryPageViewController!
    weak var coordinator: StoryInteractiveTransitionCoordinator!
}

class StoryZoomAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let context: StoryTransitionContext
    private let backgroundView = UIView()
    private let storyViewContainer = UIView()
    private var interactiveCompletion: (() -> Void)?
    private var storyCardLayout = StoryCardLayout.tallPhone

    init(storyTransitionContext: StoryTransitionContext) {
        self.context = storyTransitionContext
        super.init()
    }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval { totalDuration }

    var totalDuration: TimeInterval { presentationDelay + presentationDuration + crossFadeDuration }

    var crossFadeDuration: TimeInterval { 0.1 }

    var presentationDelay: TimeInterval {
        if context.isPresenting {
            return context.thumbnailRepresentsStoryView ? 0 : crossFadeDuration
        } else {
            return crossFadeDuration
        }
    }

    var presentationDuration: TimeInterval { 0.2 }

    @available(iOS 26, *)
    private static var storyThumbnailCornerConfiguration: UICornerConfiguration {
        .uniformCorners(radius: .fixed(storyThumbnailCornerRadius))
    }

    @available(iOS, deprecated: 26)
    private static var storyThumbnailCornerRadius: CGFloat { 12 }

    func animateTransition(using transitionContext: UIViewControllerContextTransitioning) {
        let containerView = transitionContext.containerView

        guard let toVC = transitionContext.viewController(forKey: .to) else {
            owsFailDebug("Missing toVC")
            transitionContext.completeTransition(false)
            return
        }

        // `containerView` comes configured with proper safe area insets
        // and traits so we can derive story card layout from it.
        storyCardLayout = .forView(containerView)

        let getCenterCroppedDismissedFrame = {
            return containerView.convert(
                self.context.thumbnailView.frame,
                from: self.context.thumbnailView.superview,
            )
        }

        func mediaFrame(
            in containerFrame: CGRect,
            containerView: UIView,
            storyCardLayout: StoryCardLayout,
        ) -> CGRect {
            var maxSize = containerFrame.size
            maxSize.width -= containerView.safeAreaInsets.totalWidth // leading and trailing are always respected

            switch storyCardLayout {
            case .pad, .padNarrow:
                maxSize.height -= containerView.safeAreaInsets.top // top inset is respected, bottom is not

            case .tallPhone, .phone:
                break
            }

            var mediaFrame = CGRect()
            if storyCardLayout == .phone {
                // Full-screen media card
                mediaFrame.size = maxSize
            } else {
                mediaFrame.size.height = min(maxSize.height, maxSize.width * (16 / 9))
                mediaFrame.size.width = mediaFrame.height * (9 / 16)
            }

            // Center horizontally in container view's safe area insets (important for folded Duo).
            mediaFrame.origin.x = containerView.safeAreaInsets.left + (maxSize.width - mediaFrame.width) / 2
            switch storyCardLayout {
            case .pad, .tallPhone:
                // pinned to top safe area inset
                mediaFrame.origin.y = containerView.safeAreaInsets.top
            case .padNarrow:
                // centered vertically
                mediaFrame.origin.y = containerView.safeAreaInsets.top + (maxSize.height - mediaFrame.height) / 2
            case .phone:
                // pinned to view top
                break
            }

            return mediaFrame
        }

        // The thumbnailView uses contentMode scaleAspectFill to center crop the thumbnail,
        // but the storyView uses contentMode scaleAspectFit to letter box the full screen
        // story. We need to cleanly animate between them, but UIKit doesn't support
        // animating between contentModes. Instead, calculate what the frame of the letter
        // boxed storyView would need to be to exactly line up with the center cropped image,
        // and then crop it ourselves within storyViewContainer.
        var storyViewDismissedSize = context.thumbnailView.frame.size
        if let storyThumbnailSize = context.storyThumbnailSize {
            if storyThumbnailSize.isPortrait {
                if storyThumbnailSize.aspectRatio > storyViewDismissedSize.aspectRatio {
                    storyViewDismissedSize.width = storyViewDismissedSize.height * storyThumbnailSize.aspectRatio
                }
                storyViewDismissedSize.height = storyViewDismissedSize.width / storyThumbnailSize.aspectRatio
            }
            storyViewDismissedSize.width = storyViewDismissedSize.height * storyThumbnailSize.aspectRatio
        }

        let presentedFrame = mediaFrame(
            in: transitionContext.finalFrame(for: toVC),
            containerView: containerView,
            storyCardLayout: storyCardLayout,
        )

        // Black background for the transition container view.
        backgroundView.backgroundColor = .black
        backgroundView.frame = containerView.bounds

        toVC.view.frame = transitionContext.finalFrame(for: toVC)

        storyViewContainer.clipsToBounds = true
        storyViewContainer.addSubview(context.storyView)

        if context.isPresenting {
            containerView.addSubview(backgroundView)
            containerView.addSubview(storyViewContainer)
            containerView.addSubview(toVC.view)

            storyViewContainer.frame = getCenterCroppedDismissedFrame()
            context.storyView.frame = storyViewContainer.bounds.centerCropping(fullSize: storyViewDismissedSize)
            context.storyView.layoutIfNeeded()

            backgroundView.alpha = 0
            toVC.view.alpha = 0

            if #available(iOS 26, *) {
                storyViewContainer.cornerConfiguration = Self.storyThumbnailCornerConfiguration
            } else {
                storyViewContainer.layer.cornerRadius = Self.storyThumbnailCornerRadius
            }
            storyViewContainer.alpha = 0

            UIView.animateKeyframes(withDuration: totalDuration, delay: 0) {
                animateThumbnailFade()
                animatePresentation(
                    delay: presentationDelay,
                    endFrame: presentedFrame,
                    storyViewEndSize: presentedFrame.size,
                    storyCardLayout: storyCardLayout,
                )
                animateChromeFade(delay: presentationDelay + presentationDuration)
            } completion: { _ in
                self.storyViewContainer.removeFromSuperview()
                self.context.storyView.removeFromSuperview()
                self.context.thumbnailView.alpha = 1
                self.backgroundView.removeFromSuperview()
                transitionContext.completeTransition(true)
            }
        } else {
            containerView.addSubview(toVC.view)
            containerView.addSubview(context.pageViewController.view)

            storyViewContainer.frame = presentedFrame
            if #available(iOS 26, *) {
                storyViewContainer.cornerConfiguration = storyCardLayout.cornerConfigurationBasedOn(view: containerView)
            } else {
                storyViewContainer.layer.cornerRadius = storyCardLayout.cornerRadius()
            }

            context.storyView.frame = context.storyView.convert(presentedFrame, from: containerView)
            if let storyView = context.storyView as? TextAttachmentThumbnailView {
                storyView.renderSize = presentedFrame.size
            }
            context.storyView.layoutIfNeeded()

            context.thumbnailView.alpha = 0

            if context.coordinator.interactionInProgress {
                containerView.addSubview(storyViewContainer)
                storyViewContainer.isHidden = true

                context.coordinator.updateHandler = { percentComplete in
                    self.storyViewContainer.frame = mediaFrame(
                        in: self.context.pageViewController.currentContextViewController.view.frame,
                        containerView: self.context.pageViewController.view,
                        storyCardLayout: self.storyCardLayout,
                    ).insetBy(
                        dx: presentedFrame.width * (0.1 * percentComplete),
                        dy: presentedFrame.height * (0.1 * percentComplete),
                    )
                    self.context.storyView.frame = self.storyViewContainer.bounds
                }

                context.coordinator.finishAnimations = {
                    self.storyViewContainer.isHidden = false
                    self.context.pageViewController.currentContextViewController.view.isHidden = true

                    if let storyView = self.context.storyView as? TextAttachmentThumbnailView {
                        storyView.renderSize = TextAttachmentThumbnailView.defaultRenderSize
                    }
                    if #available(iOS 26, *) {
                        self.storyViewContainer.cornerConfiguration = Self.storyThumbnailCornerConfiguration
                    } else {
                        self.storyViewContainer.layer.cornerRadius = Self.storyThumbnailCornerRadius
                    }
                    self.storyViewContainer.frame = getCenterCroppedDismissedFrame()
                    self.context.storyView.frame = self.storyViewContainer.bounds.centerCropping(fullSize: storyViewDismissedSize)
                    self.context.storyView.layoutIfNeeded()
                }

                context.coordinator.cancelAnimations = {
                    self.storyViewContainer.frame = mediaFrame(
                        in: self.context.pageViewController.view.frame,
                        containerView: self.context.pageViewController.view,
                        storyCardLayout: self.storyCardLayout,
                    )
                    self.context.storyView.frame = self.storyViewContainer.bounds
                }

                context.coordinator.completionHandler = {
                    if transitionContext.transitionWasCancelled {
                        self.storyViewContainer.removeFromSuperview()
                        self.context.storyView.removeFromSuperview()

                        toVC.view.removeFromSuperview()

                        self.context.thumbnailView.alpha = 1

                        transitionContext.completeTransition(false)
                    } else {
                        let duration = self.context.thumbnailRepresentsStoryView ? 0 : self.crossFadeDuration
                        UIView.animate(withDuration: duration) {
                            self.storyViewContainer.alpha = self.context.isPresenting ? 1 : 0
                            self.context.thumbnailView.alpha = self.context.isPresenting ? 0 : 1
                        } completion: { _ in
                            self.storyViewContainer.removeFromSuperview()
                            self.context.storyView.removeFromSuperview()
                            self.context.pageViewController.view.removeFromSuperview()

                            transitionContext.completeTransition(true)
                        }
                    }
                }
            } else {
                containerView.insertSubview(storyViewContainer, aboveSubview: toVC.view)
                containerView.insertSubview(backgroundView, aboveSubview: toVC.view)

                UIView.animateKeyframes(withDuration: totalDuration, delay: 0) {
                    animateChromeFade()
                    animatePresentation(
                        delay: presentationDelay,
                        endFrame: getCenterCroppedDismissedFrame(),
                        storyViewEndSize: storyViewDismissedSize,
                        storyCardLayout: storyCardLayout,
                    )
                    animateThumbnailFade(delay: presentationDuration + crossFadeDuration)
                } completion: { _ in
                    self.storyViewContainer.removeFromSuperview()
                    self.context.storyView.removeFromSuperview()
                    self.backgroundView.removeFromSuperview()

                    if transitionContext.transitionWasCancelled {
                        toVC.view.removeFromSuperview()
                        self.context.pageViewController.view.alpha = 1
                        self.context.thumbnailView.alpha = 1
                    } else {
                        self.context.pageViewController.view.removeFromSuperview()
                    }

                    transitionContext.completeTransition(!transitionContext.transitionWasCancelled)
                }
            }
        }
    }

    /// Cross-fade the thumbnail on the stories list if it doesn't match the presented story
    private func animateThumbnailFade(delay: TimeInterval = 0) {
        let duration = context.thumbnailRepresentsStoryView ? 0 : crossFadeDuration
        UIView.addKeyframe(
            withRelativeStartTime: delay / totalDuration,
            relativeDuration: duration / totalDuration,
        ) {
            storyViewContainer.alpha = context.isPresenting ? 1 : 0
            context.thumbnailView.alpha = context.isPresenting ? 0 : 1
        }
    }

    /// Move the story to its final location
    private func animatePresentation(
        delay: TimeInterval = 0,
        endFrame: CGRect,
        storyViewEndSize: CGSize,
        storyCardLayout: StoryCardLayout,
    ) {
        UIView.addKeyframe(
            withRelativeStartTime: delay / totalDuration,
            relativeDuration: presentationDuration / totalDuration,
        ) {
            if let storyView = context.storyView as? TextAttachmentThumbnailView {
                storyView.renderSize = context.isPresenting ? endFrame.size : TextAttachmentThumbnailView.defaultRenderSize
            }
            if context.isPresenting {
                if #available(iOS 26, *), let containerView = storyViewContainer.superview {
                    storyViewContainer.cornerConfiguration = storyCardLayout.cornerConfigurationBasedOn(view: containerView)
                } else {
                    storyViewContainer.layer.cornerRadius = storyCardLayout.cornerRadius()
                }
            } else {
                if #available(iOS 26, *) {
                    storyViewContainer.cornerConfiguration = Self.storyThumbnailCornerConfiguration
                } else {
                    storyViewContainer.layer.cornerRadius = Self.storyThumbnailCornerRadius
                }
            }
            storyViewContainer.frame = endFrame
            context.storyView.frame = storyViewContainer.bounds.centerCropping(fullSize: storyViewEndSize)
            context.storyView.layoutIfNeeded()
            backgroundView.alpha = context.isPresenting ? 1 : 0
        }
    }

    /// Fade the UI chrome
    private func animateChromeFade(delay: TimeInterval = 0) {
        UIView.addKeyframe(
            withRelativeStartTime: delay / totalDuration,
            relativeDuration: crossFadeDuration / totalDuration,
        ) {
            context.pageViewController.view.alpha = context.isPresenting ? 1 : 0
        }
    }
}

private extension CGRect {
    func centerCropping(fullSize: CGSize) -> CGRect {
        insetBy(
            dx: width - fullSize.width,
            dy: height - fullSize.height,
        )
    }
}
