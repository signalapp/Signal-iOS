//
// Copyright 2021 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SDWebImage
import SignalServiceKit
import SignalUI

// MARK: -

// The loadState property allows us to:
//
// * Make sure we only have one load attempt
//   enqueued at a time for a given piece of media.
// * We never retry media that can't be loaded.
// * We skip media loads which are no longer
//   necessary by the time they reach the front
//   of the queue.

private enum LoadState {
    case unloaded
    case loading
    case loaded
    case failed
}

// MARK: -

protocol MediaViewAdapter {
    var mediaView: UIView { get }
    var isLoaded: Bool { get }
    var cacheKey: CVMediaCache.CacheKey { get }
    var shouldBeRenderedByYY: Bool { get }
    var showsPlayButton: Bool { get }

    func applyMedia(_ media: AnyObject)
    func loadMedia() async throws -> AnyObject
    func unloadMedia()
}

protocol LoopingPlaybackAdapter: AnyObject {
    var onLoopingPlaybackDidComplete: (() -> Void)? { get set }
    var hasCompletedLoopingPlayback: Bool { get }
    var attachmentId: Attachment.IDType { get }
}

// MARK: -

enum ReusableMediaError: Error {
    case redundantLoad
}

// MARK: -

class ReusableMediaView {

    private let mediaViewAdapter: MediaViewAdapter
    private let mediaCache: CVMediaCache
    private let loopingPlaybackState: CVLoopingPlaybackState

    var onLoopingPlaybackDidComplete: (() -> Void)?

    var mediaView: UIView {
        mediaViewAdapter.mediaView
    }

    var showsPlayButton: Bool {
        return mediaViewAdapter.showsPlayButton
    }

    // MARK: - LoadState

    // Thread-safe access to load state.
    //
    // We use a "box" class so that we can capture a reference
    // to this box (rather than self) and a) safely access
    // if off the main thread b) not prevent deallocation of
    // self.
    private let _loadState = AtomicValue(LoadState.unloaded, lock: .sharedGlobal)
    private var loadState: LoadState {
        get {
            return _loadState.get()
        }
        set {
            _loadState.set(newValue)
        }
    }

    // MARK: - Ownership

    weak var owner: AnyObject?

    // MARK: - Initializers

    init(
        mediaViewAdapter: MediaViewAdapter,
        mediaCache: CVMediaCache,
        loopingPlaybackState: CVLoopingPlaybackState,
    ) {
        self.mediaViewAdapter = mediaViewAdapter
        self.mediaCache = mediaCache
        self.loopingPlaybackState = loopingPlaybackState

        if let loopingAdapter = mediaViewAdapter as? LoopingPlaybackAdapter {
            loopingAdapter.onLoopingPlaybackDidComplete = { [weak self, weak loopingAdapter] in
                guard let self, let loopingAdapter else { return }
                self.loopingPlaybackState.setHasCompletedLoopingPlayback(loopingAdapter.attachmentId)
                self.onLoopingPlaybackDidComplete?()
            }
        }
    }

    deinit {
        loadState = .unloaded
    }

    // MARK: - Initializers

    func load() {
        AssertIsOnMainThread()

        switch loadState {
        case .unloaded:
            loadState = .loading

            tryToLoadMedia()
        case .loading, .loaded, .failed:
            break
        }
    }

    func unload() {
        AssertIsOnMainThread()

        loadState = .unloaded

        mediaViewAdapter.unloadMedia()
    }

    private static let serialQueue = SerialTaskQueue()

    private func tryToLoadMedia() {
        AssertIsOnMainThread()

        guard !mediaViewAdapter.isLoaded else {
            // Already loaded.
            return
        }
        guard let loadOwner = self.owner else {
            owsFailDebug("Missing owner for load.")
            return
        }

        // It's critical that we update loadState once
        // our load attempt is complete.
        let loadCompletion: (AnyObject?) -> Void = { [weak self] possibleMedia in
            AssertIsOnMainThread()

            guard let self else {
                return
            }
            guard loadOwner === self.owner else {
                // Owner has changed; ignore.
                return
            }
            guard self.loadState == .loading else {
                return
            }
            guard let media = possibleMedia else {
                self.loadState = .failed
                return
            }

            self.mediaViewAdapter.applyMedia(media)

            self.loadState = .loaded
        }

        guard loadState == .loading else {
            owsFailDebug("Unexpected load state: \(loadState)")
            return
        }

        let mediaViewAdapter = self.mediaViewAdapter
        let cacheKey = mediaViewAdapter.cacheKey
        let mediaCache = self.mediaCache
        if let media = mediaCache.getMedia(cacheKey, isAnimated: mediaViewAdapter.shouldBeRenderedByYY) {
            loadCompletion(media)
            return
        }

        let loadState = self._loadState

        Self.serialQueue.enqueue {
            do {
                guard loadState.get() == .loading else {
                    throw ReusableMediaError.redundantLoad
                }
                let media = try await mediaViewAdapter.loadMedia()
                mediaCache.setMedia(
                    media,
                    forKey: cacheKey,
                    isAnimated: mediaViewAdapter.shouldBeRenderedByYY,
                )
                await MainActor.run {
                    loadCompletion(media)
                }
            } catch {
                switch error {
                case ReusableMediaError.redundantLoad:
                    Logger.warn("Error: \(error)")
                default:
                    owsFailDebug("Error: \(error)")
                }
                await MainActor.run {
                    loadCompletion(nil)
                }
            }
        }
    }
}

// MARK: -

class MediaViewAdapterBlurHash: MediaViewAdapter {

    let shouldBeRenderedByYY = false
    let blurHash: String
    let imageView = CVImageView()

    init(blurHash: String) {
        self.blurHash = blurHash
    }

    var mediaView: UIView {
        imageView
    }

    var isLoaded: Bool {
        imageView.image != nil
    }

    var cacheKey: CVMediaCache.CacheKey {
        // NOTE: in the blurhash case, we use the blurHash itself as the
        // cachekey to avoid conflicts with the actual attachment contents.
        .blurHash(blurHash)
    }

    var showsPlayButton: Bool { return false }

    func loadMedia() async throws -> AnyObject {
        guard let image = BlurHash.image(for: blurHash) else {
            throw OWSAssertionError("Missing image for blurHash.")
        }
        return image
    }

    func applyMedia(_ media: AnyObject) {
        AssertIsOnMainThread()

        guard let image = media as? UIImage else {
            owsFailDebug("Media has unexpected type: \(type(of: media))")
            return
        }
        imageView.image = image
    }

    func unloadMedia() {
        AssertIsOnMainThread()

        imageView.image = nil
    }
}

// MARK: - MediaViewAdapterLoopingVideo

class MediaViewAdapterLoopingVideo: MediaViewAdapter, LoopingPlaybackAdapter {
    let attachmentStream: AttachmentStream
    let videoView: LoopingVideoView
    let loopingMediaAutoplaySetting: LoopingMediaAutoplay
    var onLoopingPlaybackDidComplete: (() -> Void)?
    var hasCompletedLoopingPlayback: Bool

    var attachmentId: Attachment.IDType {
        attachmentStream.id
    }

    init(
        attachmentStream: AttachmentStream,
        loopingMediaAutoplaySetting: LoopingMediaAutoplay,
        hasCompletedLoopingPlayback: Bool,
    ) {
        self.attachmentStream = attachmentStream
        self.videoView = LoopingVideoView(
            shouldAutoplay: loopingMediaAutoplaySetting.shouldAutoplay && !hasCompletedLoopingPlayback,
            loopingTimeLimit: loopingMediaAutoplaySetting.timeLimit,
        )
        self.loopingMediaAutoplaySetting = loopingMediaAutoplaySetting
        self.hasCompletedLoopingPlayback = hasCompletedLoopingPlayback

        videoView.onLoopingPlaybackDidComplete = { [weak self] in
            self?.hasCompletedLoopingPlayback = true
            self?.videoView.shouldAutoplay = false
            self?.onLoopingPlaybackDidComplete?()
        }
    }

    let shouldBeRenderedByYY = false
    var mediaView: UIView { videoView }
    var isLoaded: Bool { videoView.video != nil }
    var cacheKey: CVMediaCache.CacheKey { .attachment(attachmentStream.id) }

    var showsPlayButton: Bool { return !loopingMediaAutoplaySetting.shouldAutoplay || hasCompletedLoopingPlayback }

    func loadMedia() async throws -> AnyObject {
        guard let video = LoopingVideo(attachmentStream) else {
            throw OWSAssertionError("Invalid looping video")
        }
        return video
    }

    func applyMedia(_ media: AnyObject) {
        AssertIsOnMainThread()

        guard let video = media as? LoopingVideo else {
            owsFailDebug("Media has unexpected type: \(type(of: media))")
            return
        }
        videoView.video = video
    }

    func unloadMedia() {
        AssertIsOnMainThread()

        videoView.video = nil
    }
}

// MARK: -

class MediaViewAdapterAnimated: MediaViewAdapter, LoopingPlaybackAdapter {

    let shouldBeRenderedByYY = true
    let attachmentStream: AttachmentStream
    let imageView = CVAnimatedImageView()
    let loopingMediaAutoplaySetting: LoopingMediaAutoplay
    var onLoopingPlaybackDidComplete: (() -> Void)?
    var hasCompletedLoopingPlayback: Bool

    private var loopCountObservation: NSKeyValueObservation?

    var attachmentId: Attachment.IDType {
        attachmentStream.id
    }

    init(
        attachmentStream: AttachmentStream,
        loopingMediaAutoplaySetting: LoopingMediaAutoplay,
        hasCompletedLoopingPlayback: Bool,
    ) {
        self.attachmentStream = attachmentStream
        self.loopingMediaAutoplaySetting = loopingMediaAutoplaySetting
        self.hasCompletedLoopingPlayback = hasCompletedLoopingPlayback

        imageView.autoPlayAnimatedImage = loopingMediaAutoplaySetting.shouldAutoplay && !hasCompletedLoopingPlayback
    }

    var mediaView: UIView {
        imageView
    }

    var isLoaded: Bool {
        imageView.image != nil
    }

    var cacheKey: CVMediaCache.CacheKey {
        .attachment(attachmentStream.id)
    }

    var showsPlayButton: Bool { return !loopingMediaAutoplaySetting.shouldAutoplay || hasCompletedLoopingPlayback }

    func loadMedia() async throws -> AnyObject {
        guard let animatedImage = try? attachmentStream.decryptedSDAnimatedImage() else {
            throw OWSAssertionError("Invalid animated image.")
        }
        return animatedImage
    }

    func applyMedia(_ media: AnyObject) {
        AssertIsOnMainThread()

        guard let image = media as? SDAnimatedImage else {
            owsFailDebug("Media has unexpected type: \(type(of: media))")
            return
        }

        if
            let timeLimit = loopingMediaAutoplaySetting.timeLimit,
            let loopCount = image.loopCount(timeLimit: timeLimit)
        {
            imageView.shouldCustomLoopCount = true
            imageView.animationRepeatCount = loopCount

            loopCountObservation = imageView.observe(\.currentLoopCount) { [weak self] imageView, _ in
                guard
                    imageView.animationRepeatCount > 0,
                    imageView.currentLoopCount >= imageView.animationRepeatCount
                else {
                    return
                }
                self?.imageView.autoPlayAnimatedImage = false
                self?.hasCompletedLoopingPlayback = true
                self?.onLoopingPlaybackDidComplete?()
            }
        }
        imageView.image = image
    }

    func unloadMedia() {
        AssertIsOnMainThread()

        imageView.image = nil
    }
}

// MARK: -

class MediaViewAdapterStill: MediaViewAdapter {

    let shouldBeRenderedByYY = false
    let attachmentStream: AttachmentStream
    let imageView = CVImageView()
    let thumbnailQuality: AttachmentThumbnailQuality

    init(
        attachmentStream: AttachmentStream,
        thumbnailQuality: AttachmentThumbnailQuality,
    ) {
        self.attachmentStream = attachmentStream
        self.thumbnailQuality = thumbnailQuality
    }

    var mediaView: UIView {
        imageView
    }

    var isLoaded: Bool {
        imageView.image != nil
    }

    var cacheKey: CVMediaCache.CacheKey {
        .attachmentThumbnail(attachmentStream.id, quality: thumbnailQuality)
    }

    var showsPlayButton: Bool { return false }

    func loadMedia() async throws -> AnyObject {
        let image = await self.attachmentStream.thumbnailImage(quality: self.thumbnailQuality)
        guard let image else {
            throw OWSAssertionError("Could not load thumbnail")
        }
        return image
    }

    func applyMedia(_ media: AnyObject) {
        AssertIsOnMainThread()

        guard let image = media as? UIImage else {
            owsFailDebug("Media has unexpected type: \(type(of: media))")
            return
        }
        imageView.image = image
    }

    func unloadMedia() {
        AssertIsOnMainThread()

        imageView.image = nil
    }
}

class MediaViewAdapterBackupThumbnail: MediaViewAdapter {

    let shouldBeRenderedByYY = false
    let attachmentBackupThumbnail: AttachmentBackupThumbnail
    let imageView = CVImageView()

    init(attachmentBackupThumbnail: AttachmentBackupThumbnail) {
        self.attachmentBackupThumbnail = attachmentBackupThumbnail
    }

    var mediaView: UIView {
        imageView
    }

    var isVideo: Bool {
        attachmentBackupThumbnail.attachment.contentType.isVideo
    }

    var isLoaded: Bool {
        imageView.image != nil
    }

    var cacheKey: CVMediaCache.CacheKey {
        .backupThumbnail(attachmentBackupThumbnail.id)
    }

    var showsPlayButton: Bool { return isVideo }

    func loadMedia() async throws -> AnyObject {
        guard let image = self.attachmentBackupThumbnail.image else {
            throw OWSAssertionError("Could not load thumbnail")
        }
        return image
    }

    func applyMedia(_ media: AnyObject) {
        AssertIsOnMainThread()

        guard let image = media as? UIImage else {
            owsFailDebug("Media has unexpected type: \(type(of: media))")
            return
        }
        imageView.image = image
    }

    func unloadMedia() {
        AssertIsOnMainThread()

        imageView.image = nil
    }
}

// MARK: -

class MediaViewAdapterVideo: MediaViewAdapter {

    let shouldBeRenderedByYY = false
    let attachmentStream: AttachmentStream
    let imageView = CVImageView()
    let thumbnailQuality: AttachmentThumbnailQuality

    init(
        attachmentStream: AttachmentStream,
        thumbnailQuality: AttachmentThumbnailQuality,
    ) {
        self.attachmentStream = attachmentStream
        self.thumbnailQuality = thumbnailQuality
    }

    var mediaView: UIView {
        imageView
    }

    var isLoaded: Bool {
        imageView.image != nil
    }

    var cacheKey: CVMediaCache.CacheKey {
        .attachmentThumbnail(attachmentStream.id, quality: thumbnailQuality)
    }

    var showsPlayButton: Bool { return true }

    func loadMedia() async throws -> AnyObject {
        let image = await self.attachmentStream.thumbnailImage(quality: self.thumbnailQuality)
        guard let image else {
            throw OWSAssertionError("Could not load thumbnail")
        }
        return image
    }

    func applyMedia(_ media: AnyObject) {
        AssertIsOnMainThread()

        guard let image = media as? UIImage else {
            owsFailDebug("Media has unexpected type: \(type(of: media))")
            return
        }
        imageView.image = image
    }

    func unloadMedia() {
        AssertIsOnMainThread()

        imageView.image = nil
    }
}

// MARK: -

class MediaViewAdapterSticker: MediaViewAdapter {

    private let attachmentStream: AttachmentStream
    private let isAnimated: Bool
    private let imageView: UIImageView

    init(attachmentStream: AttachmentStream, isAnimated: Bool, loopingMediaAutoplaySetting: LoopingMediaAutoplay) {
        self.attachmentStream = attachmentStream
        self.isAnimated = isAnimated

        if isAnimated {
            let animatedImageView = CVAnimatedImageView()
            animatedImageView.autoPlayAnimatedImage = loopingMediaAutoplaySetting.shouldAutoplay
            imageView = animatedImageView
        } else {
            imageView = CVImageView()
        }

        imageView.contentMode = .scaleAspectFit
    }

    var shouldBeRenderedByYY: Bool {
        isAnimated
    }

    var mediaView: UIView {
        imageView
    }

    var isLoaded: Bool {
        imageView.image != nil
    }

    var cacheKey: CVMediaCache.CacheKey {
        .attachment(attachmentStream.id)
    }

    var showsPlayButton: Bool { return false }

    func loadMedia() async throws -> AnyObject {
        if isAnimated {
            guard let animatedImage = try? attachmentStream.decryptedSDAnimatedImage() else {
                throw OWSAssertionError("Invalid animated image.")
            }
            return animatedImage
        } else {
            guard let image = try? attachmentStream.decryptedImage() else {
                throw OWSAssertionError("Invalid image.")
            }
            return image
        }
    }

    func applyMedia(_ media: AnyObject) {
        AssertIsOnMainThread()

        if isAnimated {
            guard let image = media as? SDAnimatedImage else {
                owsFailDebug("Media has unexpected type: \(type(of: media))")
                return
            }
            imageView.image = image
        } else {
            guard let image = media as? UIImage else {
                owsFailDebug("Media has unexpected type: \(type(of: media))")
                return
            }
            imageView.image = image
        }
    }

    func unloadMedia() {
        AssertIsOnMainThread()

        imageView.image = nil
    }
}
