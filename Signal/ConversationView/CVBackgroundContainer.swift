//
// Copyright 2021 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

protocol CVBackgroundContainerDelegate: AnyObject {
    func updateScrollingContent()
}

class CVBackgroundContainer: ManualLayoutViewWithLayer, WallpaperBlurProvider {

    fileprivate var wallpaperView: WallpaperView?

    weak var delegate: CVBackgroundContainerDelegate?

    init() {
        super.init(name: "CVBackgroundContainer")

        shouldDeactivateConstraints = false
        isUserInteractionEnabled = false

        // Wallpaper blocks voiceover's ability to focus on the
        // correct message when a user opens a conversation since it
        // appears later in the subview array than the message collection view.
        // Hide it from the accessibility tree so voiceover users can read messages properly.
        accessibilityElementsHidden = true
    }

    func set(wallpaperView: WallpaperView?) {
        if let previousWallpaperView = self.wallpaperView {
            previousWallpaperView.contentView?.removeFromSuperview()
            previousWallpaperView.dimmingView?.removeFromSuperview()
        }

        self.wallpaperView = wallpaperView

        if let wallpaperView {
            backgroundColor = .clear

            if let contentView = wallpaperView.contentView {
                addSubview(contentView)
            }
            if let dimmingView = wallpaperView.dimmingView {
                addSubview(dimmingView)
            }

            setNeedsLayout()
        } else {
            backgroundColor = .Signal.background
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        wallpaperView?.contentView?.frame = bounds
        wallpaperView?.dimmingView?.frame = bounds

        delegate?.updateScrollingContent()
    }

    // MARK: - WallpaperBlurProvider

    var wallpaperBlurState: WallpaperBlurState? {
        wallpaperView?.blurProvider?.wallpaperBlurState
    }
}

// MARK: -

extension ConversationViewController: CVBackgroundContainerDelegate {

    func updateScrollingContent() {
        UIView.performWithoutAnimation {
            for cell in collectionView.visibleCells {
                guard let cell = cell as? CVCell else {
                    owsFailDebug("Invalid cell.")
                    continue
                }
                cell.updateScrollingContent()
            }
        }
    }
}
