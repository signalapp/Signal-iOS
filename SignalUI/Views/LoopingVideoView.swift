//
// Copyright 2021 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

public import AVKit
public import SignalServiceKit

/// Model object for a looping video asset
/// Any LoopingVideoViews playing this instance will all be kept in sync
public class LoopingVideo {
    fileprivate var asset: AVAsset

    public convenience init(_ attachment: PreviewableAttachment) {
        self.init(decryptedLocalFileUrl: attachment.rawValue.dataSource.fileUrl)
    }

    public convenience init?(_ attachment: AttachmentStream) {
        guard let asset = try? attachment.decryptedAVAsset() else {
            return nil
        }
        self.init(asset: asset)
    }

    public convenience init(decryptedLocalFileUrl url: URL) {
        self.init(asset: AVAsset(url: url))
    }

    public init(asset: AVAsset) {
        self.asset = asset
    }
}

private class LoopingVideoPlayer: AVPlayer {
    var loopingTimeLimit: TimeInterval?
    private var completedLoopCount = 0
    var onLoopingPlaybackDidComplete: (() -> Void)?

    init(loopingTimeLimit: TimeInterval?) {
        self.loopingTimeLimit = loopingTimeLimit
        super.init()
        sharedInit()
    }

    override init() {
        super.init()
        sharedInit()
    }

    override init(url: URL) {
        super.init(url: url)
        sharedInit()

    }

    override init(playerItem item: AVPlayerItem?) {
        super.init(playerItem: item)
        sharedInit()
    }

    private func sharedInit() {
        if let item = currentItem {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(self.playerItemDidPlayToCompletion(_:)),
                name: .AVPlayerItemDidPlayToEndTime,
                object: item,
            )
        }

        isMuted = true
        allowsExternalPlayback = true
        preventsDisplaySleepDuringVideoPlayback = false
    }

    override func replaceCurrentItem(with newItem: AVPlayerItem?) {
        readyStatusObserver = nil
        completedLoopCount = 0

        if let oldItem = currentItem {
            NotificationCenter.default.removeObserver(
                self,
                name: .AVPlayerItemDidPlayToEndTime,
                object: oldItem,
            )
            oldItem.cancelPendingSeeks()
        }

        super.replaceCurrentItem(with: newItem)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(self.playerItemDidPlayToCompletion(_:)),
            name: .AVPlayerItemDidPlayToEndTime,
            object: newItem,
        )
    }

    @objc
    private func playerItemDidPlayToCompletion(_ notification: NSNotification) {
        guard
            (notification.object as AnyObject) === currentItem,
            rate == 0
        else {
            return
        }

        completedLoopCount += 1

        if
            let loopingTimeLimit,
            let item = currentItem
        {
            let elapsedTime = Double(completedLoopCount) * item.duration.seconds
            guard elapsedTime < loopingTimeLimit else {
                onLoopingPlaybackDidComplete?()
                return
            }
        }

        seek(to: .zero)
        play()
    }

    private var readyStatusObserver: NSKeyValueObservation?

    override func play() {
        // Don't bother if we're already playing, or we don't have an item
        guard let item = currentItem, rate == 0 else { return }

        if item.status == .readyToPlay {
            readyStatusObserver = nil
            super.play()
        } else if readyStatusObserver == nil {
            // We're not ready to play, set up an observer to play when ready
            readyStatusObserver = item.observe(\.status) { [weak self] _, _ in
                guard let self, item === self.currentItem else { return }
                if item.status == .readyToPlay {
                    self.play()
                }
            }
        }
    }

    func restart() {
        self.completedLoopCount = 0
        seek(to: .zero)
        play()
    }
}

// MARK: -

public protocol LoopingVideoViewDelegate: AnyObject {
    func loopingVideoViewChangedPlayerItem()
}

// MARK: -

public class LoopingVideoView: UIView {

    public weak var delegate: LoopingVideoViewDelegate?

    public var onLoopingPlaybackDidComplete: (() -> Void)?
    private let player: LoopingVideoPlayer
    public var shouldAutoplay: Bool

    public init(
        shouldAutoplay: Bool,
        loopingTimeLimit: TimeInterval?,
    ) {
        self.shouldAutoplay = shouldAutoplay
        self.player = LoopingVideoPlayer(
            loopingTimeLimit: loopingTimeLimit,
        )
        super.init(frame: .zero)
        playerLayer.player = player
        player.onLoopingPlaybackDidComplete = { [weak self] in
            DispatchQueue.main.async {
                self?.onLoopingPlaybackDidComplete?()
            }
        }
    }

    public var video: LoopingVideo? {
        didSet {
            guard video !== oldValue else { return }
            player.replaceCurrentItem(with: nil)
            invalidateIntrinsicContentSize()

            if let asset = video?.asset {
                let playerItem = AVPlayerItem(asset: asset, automaticallyLoadedAssetKeys: ["tracks"])
                self.player.replaceCurrentItem(with: playerItem)

                if shouldAutoplay {
                    self.player.play()
                }

                self.invalidateIntrinsicContentSize()
                self.delegate?.loopingVideoViewChangedPlayerItem()
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public static var layerClass: AnyClass { AVPlayerLayer.self }

    private var playerLayer: AVPlayerLayer {
        layer as? AVPlayerLayer ?? {
            owsFailDebug("Unexpected player type")
            return AVPlayerLayer()
        }()
    }

    override public var contentMode: UIView.ContentMode {
        didSet {
            switch contentMode {
            case .scaleAspectFill: playerLayer.videoGravity = .resizeAspectFill
            case .scaleToFill: playerLayer.videoGravity = .resize
            case .scaleAspectFit: playerLayer.videoGravity = .resizeAspect
            default: playerLayer.videoGravity = .resizeAspect
            }
        }
    }

    override public var intrinsicContentSize: CGSize {
        guard let asset = video?.asset else {
            return CGSize(square: UIView.noIntrinsicMetric)
        }

        // Tracks will always be loaded by LoopingVideo
        return asset.tracks(withMediaType: .video)
            .map { (assetTrack: AVAssetTrack) -> CGSize in
                assetTrack.naturalSize.applying(assetTrack.preferredTransform).abs
            }.reduce(.zero) {
                CGSize.max($0, $1)
            }
    }

    public func restart() {
        self.player.restart()
    }
}
