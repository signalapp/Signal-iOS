//
// Copyright 2020 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

class CVComponentSticker: CVComponentBase, CVComponent, CVAccessibilityComponent {

    var componentKey: CVComponentKey { .sticker }

    private let sticker: CVComponentState.Sticker
    private var stickerMetadata: (any StickerMetadata)? {
        sticker.stickerMetadata
    }

    private var referencedAttachmentStream: ReferencedAttachmentStream? {
        sticker.referencedAttachmentStream
    }

    private var attachmentPointer: ReferencedAttachmentPointer? {
        sticker.attachmentPointer
    }

    init(itemModel: CVItemModel, sticker: CVComponentState.Sticker) {
        self.sticker = sticker

        super.init(itemModel: itemModel)
    }

    func buildComponentView(componentDelegate: CVComponentDelegate) -> CVComponentView {
        CVComponentViewSticker()
    }

    static let stickerSize: CGFloat = 175
    private static let progressViewSize = CGSize.square(44)

    func configureForRendering(
        componentView componentViewParam: CVComponentView,
        cellMeasurement: CVCellMeasurement,
        componentDelegate: CVComponentDelegate,
    ) {
        guard let componentView = componentViewParam as? CVComponentViewSticker else {
            owsFailDebug("Unexpected componentView.")
            componentViewParam.reset()
            return
        }

        let stackView = componentView.stackView

        switch sticker {
        case .available(_, let referencedAttachmentStream, let isUploading, let imageMetadata):
            let attachmentID = referencedAttachmentStream.attachment.id

            let cacheKey = CVMediaCache.CacheKey.attachment(attachmentID)
            let isAnimated = imageMetadata.isAnimated
            let reusableMediaView: ReusableMediaView
            if let cachedView = mediaCache.getMediaView(cacheKey, isAnimated: isAnimated) {
                reusableMediaView = cachedView
            } else {
                let mediaViewAdapter = MediaViewAdapterSticker(
                    attachmentStream: referencedAttachmentStream.attachmentStream,
                    isAnimated: isAnimated,
                    loopingMediaAutoplaySetting: componentState.loopingMediaAutoplaySetting,
                )
                reusableMediaView = ReusableMediaView(mediaViewAdapter: mediaViewAdapter, mediaCache: mediaCache, loopingPlaybackState: loopingPlaybackState)
                mediaCache.setMediaView(reusableMediaView, forKey: cacheKey, isAnimated: isAnimated)
            }

            reusableMediaView.owner = componentView
            componentView.reusableMediaView = reusableMediaView
            let mediaView = reusableMediaView.mediaView

            stackView.reset()
            stackView.configure(
                config: stackViewConfig,
                cellMeasurement: cellMeasurement,
                measurementKey: Self.measurementKey_stackView,
                subviews: [mediaView],
            )

            switch CVAttachmentProgressView.progressType(cvAttachment: .stream(
                referencedAttachmentStream,
                isUploading: isUploading,
                imageMetadata: imageMetadata,
            )) {
            case .none:
                break
            case .uploading:
                let progressView = CVAttachmentProgressView(
                    direction: .upload(attachmentID: attachmentID),
                    configuration: .forMediaOverlay(),
                )
                stackView.addSubview(progressView)
                stackView.centerSubviewOnSuperview(progressView, size: Self.progressViewSize)
            case .skipped:
                break
            case .downloading:
                break
            }
        case .invalidImage(attachmentId: _):
            configureForRenderingInvalidImage(
                stackView: stackView,
                cellMeasurement: cellMeasurement,
            )
        case .downloading(let referencedAttachmentPointer):
            configureForRenderingDownload(
                downloadState: .enqueuedOrDownloading,
                attachmentID: referencedAttachmentPointer.attachment.id,
                stackView: stackView,
                cellMeasurement: cellMeasurement,
            )
        case .skipped(let referencedAttachmentPointer, let downloadState):
            configureForRenderingDownload(
                downloadState: downloadState,
                attachmentID: referencedAttachmentPointer.attachmentPointer.id,
                stackView: stackView,
                cellMeasurement: cellMeasurement,
            )
        }
    }

    private func configureForRenderingInvalidImage(
        stackView: ManualStackView,
        cellMeasurement: CVCellMeasurement,
    ) {
        let placeholderView = UIView()
        placeholderView.backgroundColor = Theme.washColor
        placeholderView.layer.cornerRadius = 18

        stackView.reset()
        stackView.configure(
            config: stackViewConfig,
            cellMeasurement: cellMeasurement,
            measurementKey: Self.measurementKey_stackView,
            subviews: [placeholderView],
        )
    }

    private func configureForRenderingDownload(
        downloadState: AttachmentDownloadState,
        attachmentID: Attachment.IDType,
        stackView: ManualStackView,
        cellMeasurement: CVCellMeasurement,
    ) {
        let placeholderView = UIView()
        placeholderView.backgroundColor = Theme.washColor
        placeholderView.layer.cornerRadius = 18

        stackView.reset()
        stackView.configure(
            config: stackViewConfig,
            cellMeasurement: cellMeasurement,
            measurementKey: Self.measurementKey_stackView,
            subviews: [placeholderView],
        )

        let progressView = CVAttachmentProgressView(
            direction: .download(
                attachmentID: attachmentID,
                downloadState: downloadState,
            ),
            configuration: .forMediaOverlay(),
        )
        stackView.addSubview(progressView)
        stackView.centerSubviewOnSuperview(progressView, size: Self.progressViewSize)
    }

    private var stackViewConfig: CVStackViewConfig {
        CVStackViewConfig(
            axis: .vertical,
            alignment: isOutgoing ? .trailing : .leading,
            spacing: 0,
            layoutMargins: .zero,
        )
    }

    private static let measurementKey_stackView = "CVComponentSticker.measurementKey_stackView"

    func measure(maxWidth: CGFloat, measurementBuilder: CVCellMeasurement.Builder) -> CGSize {
        owsAssertDebug(maxWidth > 0)

        let size: CGFloat = ceil(min(maxWidth, Self.stickerSize))
        let stickerSize = CGSize.square(size)
        let stickerInfo = stickerSize.asManualSubviewInfo(hasFixedSize: true)
        let stackMeasurement = ManualStackView.measure(
            config: stackViewConfig,
            measurementBuilder: measurementBuilder,
            measurementKey: Self.measurementKey_stackView,
            subviewInfos: [stickerInfo],
            maxWidth: maxWidth,
        )
        return stackMeasurement.measuredSize
    }

    // MARK: - Events

    override func handleTap(
        sender: UIGestureRecognizer,
        componentDelegate: CVComponentDelegate,
        componentView: CVComponentView,
        renderItem: CVRenderItem,
    ) -> Bool {

        guard
            let stickerMetadata,
            referencedAttachmentStream != nil
        else {
            // Not yet downloaded.
            return false
        }
        componentDelegate.didTapSticker(stickerMetadata)
        return true
    }

    // MARK: -

    // Used for rendering some portion of an Conversation View item.
    // It could be the entire item or some part thereof.
    class CVComponentViewSticker: CVComponentView {

        fileprivate let stackView = ManualStackView(name: "sticker.container")

        fileprivate var reusableMediaView: ReusableMediaView?

        var isDedicatedCellView = false

        var rootView: UIView {
            stackView
        }

        func setIsCellVisible(_ isCellVisible: Bool) {
            if isCellVisible {
                if
                    let reusableMediaView,
                    reusableMediaView.owner === self
                {
                    reusableMediaView.load()
                }
            } else {
                if
                    let reusableMediaView,
                    reusableMediaView.owner === self
                {
                    reusableMediaView.unload()
                }
            }
        }

        func reset() {
            stackView.reset()

            if
                let reusableMediaView,
                reusableMediaView.owner === self
            {
                reusableMediaView.unload()
            }
        }
    }

    // MARK: - CVAccessibilityComponent

    var accessibilityDescription: String {
        if let approximateEmoji = stickerMetadata?.firstEmoji {
            return String.nonPluralLocalizedStringWithFormat(
                OWSLocalizedString(
                    "ACCESSIBILITY_LABEL_STICKER_FORMAT",
                    comment: "Accessibility label for stickers. Embeds {{ name of top emoji the sticker resembles }}",
                ),
                approximateEmoji,
            )
        } else {
            return OWSLocalizedString(
                "ACCESSIBILITY_LABEL_STICKER",
                comment: "Accessibility label for stickers.",
            )
        }
    }
}
