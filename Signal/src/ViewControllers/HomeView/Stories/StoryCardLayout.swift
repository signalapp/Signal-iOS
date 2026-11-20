//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import UIKit

enum StoryCardLayout {
    case pad // Any device having `regular` width and height.
    case padNarrow // iPad device when height is `regular` and width is `compact`.
    case tallPhone // Modern phones with a 9:19.5 screen.
    case phone // Older phones with a 9:16 screen, iPhone Duo's outer screen.

    static func forView(_ view: UIView) -> Self {
        guard view.bounds.isEmpty == false else { return .tallPhone }
        let viewAspectRatio = view.bounds.size.aspectRatio

        if
            (view.traitCollection.horizontalSizeClass == .regular && view.traitCollection.verticalSizeClass == .regular) ||
            (view.traitCollection.userInterfaceIdiom == .pad)
        {
            return viewAspectRatio > 9 / 16 ? .pad : .padNarrow
        }

        // Up until iPhone X aspect ratio was 9:16. Modern iPhones are 9:19.5.
        if viewAspectRatio > 9 / 18 {
            return .phone
        }
        return .tallPhone
    }

    /// - returns: Uniform larger radius corners for all but `phone` layouts. For `phone` layout will
    /// return `uniformRightRadius` if view's right safe area inset is non-zero (iPhone Duo's outer screen).
    @available(iOS 26, *)
    func cornerConfigurationBasedOn(view: UIView) -> UICornerConfiguration {
        let cornerRadius: CGFloat = 40
        if self == .phone {
            // On iPhone Duo's outer screen only right edge gets rounded corners.
            if view.safeAreaInsets.right > 0 {
                return .uniformRightRadius(.fixed(cornerRadius))
            } else {
                return .uniformCorners(radius: 0)
            }
        }
        return .uniformCorners(radius: .fixed(cornerRadius))
    }

    /// - returns: non-zero radius for all but `phone` layouts to be used on iOS 15-18.
    @available(iOS, deprecated: 26)
    func cornerRadius() -> CGFloat {
        self == .phone ? 0 : 18
    }
}
