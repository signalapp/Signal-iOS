//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import UIKit

final class SpoilerRenderer {

    struct Spec: Equatable {
        var spoilerFrames: [SpoilerFrame]
        let boundingRect: CGRect
    }

    init() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didEnterForeground), name: .OWSApplicationWillEnterForeground, object: nil)
        center.addObserver(self, selector: #selector(didEnterBackground), name: .OWSApplicationDidEnterBackground, object: nil)
        center.addObserver(self, selector: #selector(updateClock), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(updateTheme), name: .themeDidChange, object: nil)
        updateClock()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func render(_ specs: [Spec], onto view: UIView) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let existing = view.subviews.compactMap { $0 as? SpoilerParticleView }
        for (index, spec) in specs.enumerated() {
            let particleView: SpoilerParticleView
            if let reused = existing[safe: index] {
                particleView = reused
            } else {
                particleView = SpoilerParticleView()
                view.addSubview(particleView)
                particleViews.append(Weak(value: particleView))
                applyClock(to: particleView)
            }
            particleView.configure(with: spec)
        }
        existing.dropFirst(specs.count).forEach { $0.removeFromSuperview() }
        particleViews.removeAll { $0.value == nil }
    }

    func removeSpoilerViews(from view: UIView) {
        view.subviews.compactMap { $0 as? SpoilerParticleView }.forEach { $0.removeFromSuperview() }
    }

    private var particleViews = [Weak<SpoilerParticleView>]()
    private var isAppInForeground = true
    private var startedAt: CFTimeInterval?
    private var timeOffset: CFTimeInterval = SpoilerParticleView.animationStart

    private func applyClock(to view: SpoilerParticleView) {
        view.setPlayback(startedAt: startedAt, timeOffset: timeOffset)
    }

    @objc
    private func updateClock() {
        let shouldAnimate = isAppInForeground && !UIAccessibility.isReduceMotionEnabled
        guard shouldAnimate != (startedAt != nil) else { return }
        let now = CACurrentMediaTime()
        if let startedAt {
            timeOffset += now - startedAt
            self.startedAt = nil
        } else {
            startedAt = now
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        particleViews.removeAll { $0.value == nil }
        for entry in particleViews {
            if let view = entry.value {
                applyClock(to: view)
            }
        }
        CATransaction.commit()
    }

    @objc
    private func updateTheme() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        particleViews.removeAll { $0.value == nil }
        for entry in particleViews {
            entry.value?.refreshAppearance()
        }
        CATransaction.commit()
    }

    @objc
    private func didEnterForeground() {
        isAppInForeground = true
        updateClock()
    }

    @objc
    private func didEnterBackground() {
        isAppInForeground = false
        updateClock()
    }
}
