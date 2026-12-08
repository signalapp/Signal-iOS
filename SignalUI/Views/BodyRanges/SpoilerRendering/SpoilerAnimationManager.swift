//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import SignalServiceKit

/// A single rectangle in which to render spoilers.
public struct SpoilerFrame: Equatable {

    public enum Style: Int {
        /// Fade effect, small particles
        case standard
        /// More solid, larger particles.
        case highlight
    }

    public let frame: CGRect
    public let color: ThemedColor
    public let style: Style

    public init(frame: CGRect, color: ThemedColor, style: Style) {
        self.frame = frame
        self.color = color
        self.style = style
    }
}

/// Conform to this to provide spoiler information (the view to apply spoilers to,
/// the frames of the spoilers, etc) to a `SpoilerableViewAnimator`.
///
/// The UIView itself can conform to `SpoilerableViewAnimator`, but this is
/// not necessarily the case. This flexibility allows using any UIView class for
/// spoiler application, and defining a separate animator, without having to subclass
/// the UIView class in question.
public protocol SpoilerableViewAnimator {

    /// Nullable to enable holding a weak reference; it is assumed the view
    /// is deallocated when returning nil, and observation will be stopped.
    var spoilerableView: UIView? { get }

    /// When the value of this key changes, the spoiler frames are recomputed.
    /// If it is unchanged, frames are assumed to also be unchanged and are reused.
    /// It is assumed computing frames is expensive, and computing the cache key is not.
    var spoilerFramesCacheKey: Int { get }

    func spoilerFrames() -> [SpoilerFrame]

    func equals(_ other: SpoilerableViewAnimator) -> Bool
}

extension SpoilerableViewAnimator {

    public func equals(_ other: SpoilerableViewAnimator) -> Bool {
        guard let view = self.spoilerableView, let otherView = other.spoilerableView else {
            return false
        }
        return view == otherView
    }
}

/// Manages the animations of spoilers on views provided by `SpoilerableViewAnimator`.
/// As long as there is a spoiler to render, renders spoiler particles produced by `SpoilerRenderer`.
/// Stops consuming resources if there are no spoilers to render.
///
/// Sharing an animation manager as much as possible is recommended. This reduces resources by
/// reusing the same state across all views on the same animation manager.
public class SpoilerAnimationManager {

    /// We want to limit how many ranges we render, to put a bound on computational
    /// complexity. A single spoiler range might render across multiple lines and therefore
    /// be broken up into multiple rectangles, so we give a lot of leeway compared to
    /// how many ranges we allow in a body.
    public static let maxSpoilerFrameCount = MessageBodyRanges.maxRangesPerMessage * 4

    private lazy var renderer = SpoilerRenderer()

    public init() {}

    /// Add a view animator. Handles duplicates, so adding is idempotent.
    public func addViewAnimator(_ animator: SpoilerableViewAnimator) {
        if animators.contains(where: { $0.equals(animator) }) {
            return
        }
        animators.append(animator)
        redraw(animator: animator)
    }

    /// Redraw once, forcing a recomputation of all spoiler frames, typically in response to
    /// a frame change or other configuration change on a source view.
    public func didUpdateAnimationState(for animator: SpoilerableViewAnimator) {
        redraw(animator: animator, forceRecomputeFrames: true)
    }

    public func removeViewAnimator(_ animator: SpoilerableViewAnimator) {
        if let view = animator.spoilerableView {
            renderer.removeSpoilerViews(from: view)
        }
        animators.removeAll(where: {
            // Clear out nil view ones as well.
            $0.equals(animator) || $0.spoilerableView == nil
        })
    }

    // MARK: - Observers

    private var animators: [SpoilerableViewAnimator] = []

    private func redraw(animator: SpoilerableViewAnimator, forceRecomputeFrames: Bool = false) {
        guard let view = animator.spoilerableView else {
            return
        }

        let result = getOrLoadSpoilerSpecs(
            animator: animator,
            forceRecomputeFrames: forceRecomputeFrames,
            viewBounds: view.bounds.size,
        )
        renderer.render(result, onto: view)
    }

    // MARK: - Caches

    typealias Spec = SpoilerRenderer.Spec

    /// The spoiler region specs for each `spoilerFramesCacheKey`
    private var specCache = [Int: [Spec]]()

    private func getOrLoadSpoilerSpecs(
        animator: SpoilerableViewAnimator,
        forceRecomputeFrames: Bool,
        viewBounds: CGSize,
    ) -> [Spec] {
        let cacheKey = animator.spoilerFramesCacheKey
        if !forceRecomputeFrames, let cachedFrames = specCache[cacheKey] {
            return cachedFrames
        }
        let computedFrames = animator.spoilerFrames()
        let result = specs(
            forComputedFrames: computedFrames,
            viewBounds: viewBounds,
        )
        specCache[cacheKey] = result
        return result
    }

    // MARK: - View subdivision

    private func specs(
        forComputedFrames computedFrames: [SpoilerFrame],
        viewBounds: CGSize,
    ) -> [Spec] {
        // Split large text views to keep the size of each mask reasonable
        let tileSize = SpoilerParticleView.regionSize
        let viewRect = CGRect(origin: .zero, size: viewBounds)
        var specs = [Spec]()
        var specIndices = [SpoilerParticleView.TileCoordinate: Int]()

        for frame in computedFrames.prefix(Self.maxSpoilerFrameCount) {
            let clipped = frame.frame.intersection(viewRect)
            guard !clipped.isNull, !clipped.isEmpty else { continue }
            let columns = Int(floor(clipped.minX / tileSize))..<Int(ceil(clipped.maxX / tileSize))
            let rows = Int(floor(clipped.minY / tileSize))..<Int(ceil(clipped.maxY / tileSize))

            for column in columns {
                for row in rows {
                    let origin = CGPoint(x: CGFloat(column) * tileSize, y: CGFloat(row) * tileSize)
                    let region = CGRect(x: origin.x, y: origin.y, width: tileSize, height: tileSize)
                    let fragment = clipped.intersection(region)
                    let localFrame = SpoilerFrame(
                        frame: fragment.offsetBy(dx: -origin.x, dy: -origin.y),
                        color: frame.color,
                        style: frame.style,
                    )
                    let key = SpoilerParticleView.TileCoordinate(column: column, row: row)
                    if let index = specIndices[key] {
                        specs[index].spoilerFrames.append(localFrame)
                    } else {
                        specIndices[key] = specs.count
                        specs.append(Spec(spoilerFrames: [localFrame], boundingRect: region.intersection(viewRect)))
                    }
                }
            }
        }
        return specs
    }
}
