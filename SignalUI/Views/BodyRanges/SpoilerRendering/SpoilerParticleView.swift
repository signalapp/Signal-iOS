//
// Copyright 2023 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import UIKit

final class SpoilerParticleView: UIView {

    static let regionSize = SpoilerParticleLoop.tileSize * 8
    // Non-zero value so Core Animation treats it as explicit
    static let animationStart: CFTimeInterval = 1

    private let playbackLayer = CALayer()
    private var spec: SpoilerRenderer.Spec?
    private var rasterScale = 0
    private var darkTheme = false

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.addSublayer(playbackLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setPlayback(startedAt: CFTimeInterval?, timeOffset: CFTimeInterval) {
        playbackLayer.speed = startedAt == nil ? 0 : 1
        playbackLayer.beginTime = startedAt.map { layer.convertTime($0, from: nil) } ?? 0
        playbackLayer.timeOffset = timeOffset
    }

    func refreshAppearance() {
        if let spec {
            configure(with: spec)
        }
    }

    func configure(with spec: SpoilerRenderer.Spec) {
        let scale = max(1, Int(traitCollection.displayScale.rounded()))
        let isDarkTheme = Theme.isDarkThemeEnabled
        guard spec != self.spec || scale != rasterScale || isDarkTheme != darkTheme else { return }
        self.spec = spec
        rasterScale = scale
        darkTheme = isDarkTheme
        frame = spec.boundingRect
        playbackLayer.frame = bounds
        playbackLayer.sublayers?.forEach { $0.removeFromSuperlayer() }

        var masks = OrderedDictionary<Appearance, ParticleMask>()
        for frame in spec.spoilerFrames {
            let appearance = Appearance(color: frame.color, style: frame.style)
            if let mask = masks[appearance] {
                mask.add(frame.frame)
            } else {
                let mask = ParticleMask()
                mask.add(frame.frame)
                masks.append(key: appearance, value: mask)
            }
        }
        for (appearance, mask) in masks {
            addParticles(for: appearance, mask: mask, regionOrigin: spec.boundingRect.origin)
        }
    }

    private struct Appearance: Hashable {
        let color: ThemedColor
        let style: SpoilerFrame.Style
    }

    struct TileCoordinate: Hashable {
        let column: Int
        let row: Int
    }

    private final class ParticleMask {
        let path = CGMutablePath()
        var tiles = Set<TileCoordinate>()

        func add(_ rect: CGRect) {
            path.addRect(rect)
            let tileSize = SpoilerParticleLoop.tileSize
            let columns = Int(floor(rect.minX / tileSize))..<Int(ceil(rect.maxX / tileSize))
            let rows = Int(floor(rect.minY / tileSize))..<Int(ceil(rect.maxY / tileSize))
            for row in rows {
                for column in columns {
                    tiles.insert(TileCoordinate(column: column, row: row))
                }
            }
        }
    }

    private func addParticles(for appearance: Appearance, mask: ParticleMask, regionOrigin: CGPoint) {
        let tileSize = SpoilerParticleLoop.tileSize
        let rect = mask.path.boundingBoxOfPath
        let x = floor(rect.minX / tileSize) * tileSize
        let y = floor(rect.minY / tileSize) * tileSize
        let columns = Int(ceil((rect.maxX - x) / tileSize))
        let rows = Int(ceil((rect.maxY - y) / tileSize))
        let shape = CAShapeLayer()
        shape.frame = CGRect(x: x, y: y, width: CGFloat(columns) * tileSize, height: CGFloat(rows) * tileSize)
        var shift = CGAffineTransform(translationX: -x, y: -y)
        shape.path = mask.path.copy(using: &shift)
        shape.fillColor = appearance.color.forCurrentTheme.withAlphaComponent(1).cgColor
        playbackLayer.addSublayer(shape)

        guard let atlas = SpoilerParticleLoop.atlas(style: appearance.style, scale: rasterScale) else { return }

        let maskLayer = CALayer()
        maskLayer.frame = shape.bounds
        shape.mask = maskLayer

        let animation = CAKeyframeAnimation(keyPath: "contentsRect")
        animation.values = SpoilerParticleLoop.frames.map(NSValue.init(cgRect:))
        animation.keyTimes = SpoilerParticleLoop.keyTimes
        animation.duration = Double(SpoilerParticleLoop.frameCount) * SpoilerParticleLoop.frameInterval
        animation.calculationMode = .discrete
        animation.repeatCount = .infinity
        // Allow resuming after backgrounding
        animation.isRemovedOnCompletion = false
        animation.beginTime = Self.animationStart

        // Choose tile variants based on their positions so they don't visually
        // repeat and stay consistent across reloads.
        let firstColumn = Int(regionOrigin.x / tileSize)
        let firstRow = Int(regionOrigin.y / tileSize)
        for tile in mask.tiles {
            let variant = Self.tileVariant(column: firstColumn + tile.column, row: firstRow + tile.row)
            let sprite = CALayer()
            sprite.frame = CGRect(
                x: CGFloat(tile.column) * tileSize - x,
                y: CGFloat(tile.row) * tileSize - y,
                width: tileSize,
                height: tileSize,
            )
            sprite.contents = atlas
            sprite.contentsRect = SpoilerParticleLoop.frames[0]
            sprite.magnificationFilter = .nearest
            sprite.minificationFilter = .nearest
            sprite.setAffineTransform(variant.orientation)
            maskLayer.addSublayer(sprite)

            animation.timeOffset = Double(variant.phase) * SpoilerParticleLoop.frameInterval
            sprite.add(animation, forKey: "spoilerParticles")
        }
    }

    /// Variants of tiles so it doesn't look like a repeating pattern
    private static func tileVariant(column: Int, row: Int) -> (orientation: CGAffineTransform, phase: Int) {
        var hasher = Hasher()
        hasher.combine(column)
        hasher.combine(row)
        let hash = UInt(bitPattern: hasher.finalize())
        return (
            orientation: tileOrientations[Int((hash >> 8) % UInt(tileOrientations.count))],
            phase: Int(hash % UInt(SpoilerParticleLoop.frameCount)),
        )
    }

    /// The eight ways to rotate and mirror a square tile.
    private static let tileOrientations = [
        CGAffineTransform(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0),
        CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0),
        CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 0, ty: 0),
        CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0),
        CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 0, ty: 0),
        CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0),
        CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 0),
        CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: 0, ty: 0),
    ]
}

/// Lazily generated particle loops per style (regular or highlighted) and display scale.
private enum SpoilerParticleLoop {
    static let tileSize: CGFloat = 64
    private static let framesPerSecond = 16
    static let frameInterval = 1 / Double(framesPerSecond)
    private static let columns = 8
    private static let rows = 4
    static let frameCount = columns * rows
    static let frames = (0..<frameCount).map { index in
        CGRect(
            x: CGFloat(index % columns) / CGFloat(columns),
            y: CGFloat(index / columns) / CGFloat(rows),
            width: 1 / CGFloat(columns),
            height: 1 / CGFloat(rows),
        )
    }

    static let keyTimes = (0...frameCount).map { NSNumber(value: Double($0) / Double(frameCount)) }

    private struct Format: Hashable {
        let style: SpoilerFrame.Style
        let scale: Int
    }

    private static var atlases = [Format: CGImage]()

    static func atlas(style: SpoilerFrame.Style, scale: Int) -> CGImage? {
        let format = Format(style: style, scale: scale)
        if let image = atlases[format] {
            return image
        }
        let image = makeAtlas(format)
        atlases[format] = image
        return image
    }

    private static func makeAtlas(_ format: Format) -> CGImage? {
        let tilePixels = Int(tileSize) * format.scale
        let width = tilePixels * columns
        let height = tilePixels * rows
        let particleSize = format.style == .highlight ? 4 : (format.scale > 2 ? 3 : 2)
        let alphas: [UInt8] = format.style == .highlight ? [230, 217, 204, 191] : [230, 179, 128, 77]

        // The init requires a color space, but the atlas only stores alpha
        guard
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue,
            ),
            let data = context.data
        else {
            return nil
        }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        let bytesPerRow = context.bytesPerRow
        let pixels = data.bindMemory(to: UInt8.self, capacity: bytesPerRow * height)

        var random = ParticleRandom()
        // Keep each particle whole inside its tile.
        let positions = tilePixels - particleSize + 1
        for index in 0..<420 {
            let x = random.next(below: positions)
            let y = random.next(below: positions)
            let phase = random.next(below: frameCount)
            let dx = random.next(below: 21) - 10
            let dy = random.next(below: 21) - 10
            let alpha = alphas[index % alphas.count]

            for frame in 0..<frameCount {
                let age = (frame + phase) % frameCount
                let px = (x + dx * age / framesPerSecond + positions) % positions
                let py = (y + dy * age / framesPerSecond + positions) % positions
                let left = (frame % columns) * tilePixels
                let top = (frame / columns) * tilePixels
                for dy in 0..<particleSize {
                    let row = top + py + dy
                    for dx in 0..<particleSize {
                        let column = left + px + dx
                        pixels[row * bytesPerRow + column] = alpha
                    }
                }
            }
        }

        return context.makeImage()
    }

    private struct ParticleRandom {
        private var state: UInt32 = 142

        mutating func next(below limit: Int) -> Int {
            state = state &* 1_664_525 &+ 1_013_904_223
            return Int((UInt64(state) * UInt64(limit)) >> 32)
        }
    }
}
