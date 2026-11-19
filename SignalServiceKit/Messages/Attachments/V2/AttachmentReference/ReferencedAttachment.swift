//
// Copyright 2024 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Just a simple structure holding an attachment and a reference to it,
/// since that's something we need to do very often.
public class ReferencedAttachment: CustomDebugStringConvertible {
    public let reference: AttachmentReference
    public let attachment: Attachment

    public init(reference: AttachmentReference, attachment: Attachment) {
        self.reference = reference
        self.attachment = attachment
    }

    public var asReferencedStream: ReferencedAttachmentStream? {
        guard let attachmentStream = attachment.asStream() else {
            return nil
        }
        return .init(reference: reference, attachmentStream: attachmentStream)
    }

    public var asReferencedTransitTierPointer: ReferencedAttachmentTransitTierPointer? {
        guard let attachmentPointer = AttachmentTransitTierPointer(attachment: attachment) else {
            return nil
        }
        return .init(reference: reference, attachmentPointer: attachmentPointer)
    }

    public var asReferencedMediaTierPointer: ReferencedAttachmentMediaTierPointer? {
        guard let attachmentPointer = AttachmentMediaTierPointer(attachment: attachment) else {
            return nil
        }
        return .init(reference: reference, attachmentPointer: attachmentPointer)
    }

    public var asReferencedAnyPointer: ReferencedAttachmentPointer? {
        guard let attachmentPointer = AttachmentPointer(attachment: attachment) else {
            return nil
        }
        return .init(reference: reference, attachmentPointer: attachmentPointer)
    }

    public var asReferencedBackupThumbnail: ReferencedAttachmentBackupThumbnail? {
        guard let attachmentBackupThumbnail = AttachmentBackupThumbnail(attachment: attachment) else {
            return nil
        }
        return .init(reference: reference, attachmentBackupThumbnail: attachmentBackupThumbnail)
    }

    public func getThumbnailImage(quality: AttachmentThumbnailQuality) async -> UIImage? {
        if let stream = asReferencedStream?.attachmentStream {
            return await stream.thumbnailImage(quality: quality)
        }
        return getPlaceholderImage()
    }

    public func getThumbnailImageSync(quality: AttachmentThumbnailQuality) -> UIImage? {
        if let stream = asReferencedStream?.attachmentStream {
            return stream.thumbnailImageSync(quality: quality)
        }
        return getPlaceholderImage()
    }

    public func getBestAvailableLocalImage() -> UIImage? {
        if let stream = asReferencedStream?.attachmentStream {
            return try? stream.decryptedImage()
        }
        return getPlaceholderImage()
    }

    private func getPlaceholderImage() -> UIImage? {
        if let backupThumbnail = AttachmentBackupThumbnail(attachment: attachment) {
            return backupThumbnail.image
        } else if
            let blurHash = attachment.blurHash?.nilIfEmpty,
            let blurHashImage = BlurHash.image(for: blurHash)
        {
            return blurHashImage
        }
        return nil
    }

    public func unencryptedByteCount() -> UInt64? {
        if let stream = asReferencedStream {
            return UInt64(safeCast: stream.attachmentStream.unencryptedByteCount)
        } else if let sourceByteCount = reference.sourceUnencryptedByteCount {
            return UInt64(safeCast: sourceByteCount)
        }
        return nil
    }

    public var debugDescription: String {
        let isStream = self as? ReferencedAttachmentStream != nil
        return "ReferencedAttachment(reference: \(reference.owner.id), attachment: \(attachment.id), downloaded: \(isStream))"
    }
}

public class ReferencedAttachmentStream: ReferencedAttachment {
    public let attachmentStream: AttachmentStream

    public init(reference: AttachmentReference, attachmentStream: AttachmentStream) {
        self.attachmentStream = attachmentStream
        super.init(reference: reference, attachment: attachmentStream.attachment)
    }
}

public class ReferencedAttachmentTransitTierPointer: ReferencedAttachment {
    public let attachmentPointer: AttachmentTransitTierPointer

    public init(reference: AttachmentReference, attachmentPointer: AttachmentTransitTierPointer) {
        self.attachmentPointer = attachmentPointer
        super.init(reference: reference, attachment: attachmentPointer.attachment)
    }
}

public class ReferencedAttachmentMediaTierPointer: ReferencedAttachment {
    public let attachmentPointer: AttachmentMediaTierPointer

    public init(reference: AttachmentReference, attachmentPointer: AttachmentMediaTierPointer) {
        self.attachmentPointer = attachmentPointer
        super.init(reference: reference, attachment: attachmentPointer.attachment)
    }
}

public class ReferencedAttachmentPointer: ReferencedAttachment {
    public let attachmentPointer: AttachmentPointer

    public init(reference: AttachmentReference, attachmentPointer: AttachmentPointer) {
        self.attachmentPointer = attachmentPointer
        super.init(reference: reference, attachment: attachmentPointer.attachment)
    }
}

public class ReferencedAttachmentBackupThumbnail: ReferencedAttachment {
    public let attachmentBackupThumbnail: AttachmentBackupThumbnail

    public init(reference: AttachmentReference, attachmentBackupThumbnail: AttachmentBackupThumbnail) {
        self.attachmentBackupThumbnail = attachmentBackupThumbnail
        super.init(reference: reference, attachment: attachmentBackupThumbnail.attachment)
    }
}

// MARK: -

extension ReferencedAttachment {

    public func previewText(
        includeFileName: Bool = false,
        includeEmoji: Bool = true,
    ) -> String {
        let mimeType = attachment.mimeType

        let attachmentString: String
        if MimeTypeUtil.isSupportedMaybeAnimatedMimeType(mimeType) || reference.renderingFlag == .shouldLoop {
            let isGIF = mimeType.caseInsensitiveCompare(MimeType.imageGif.rawValue) == .orderedSame
            let isLoopingVideo = reference.renderingFlag == .shouldLoop
                && MimeTypeUtil.isSupportedVideoMimeType(mimeType)

            if isGIF || isLoopingVideo {
                attachmentString = OWSLocalizedString(
                    "ATTACHMENT_TYPE_GIF",
                    comment: "Short text label for a gif attachment, used for thread preview and on the lock screen",
                )
            } else {
                attachmentString = OWSLocalizedString(
                    "ATTACHMENT_TYPE_PHOTO",
                    comment: "Short text label for a photo attachment, used for thread preview and on the lock screen",
                )
            }
        } else if MimeTypeUtil.isSupportedImageMimeType(mimeType) {
            attachmentString = OWSLocalizedString(
                "ATTACHMENT_TYPE_PHOTO",
                comment: "Short text label for a photo attachment, used for thread preview and on the lock screen",
            )
        } else if MimeTypeUtil.isSupportedVideoMimeType(mimeType) {
            attachmentString = OWSLocalizedString(
                "ATTACHMENT_TYPE_VIDEO",
                comment: "Short text label for a video attachment, used for thread preview and on the lock screen",
            )
        } else if MimeTypeUtil.isSupportedAudioMimeType(mimeType) {
            if reference.renderingFlag == .voiceMessage {
                attachmentString = OWSLocalizedString(
                    "ATTACHMENT_TYPE_VOICE_MESSAGE",
                    comment: "Short text label for a voice message attachment, used for thread preview and on the lock screen",
                )
            } else {
                attachmentString = OWSLocalizedString(
                    "ATTACHMENT_TYPE_AUDIO",
                    comment: "Short text label for a audio attachment, used for thread preview and on the lock screen",
                )
            }
        } else {
            if includeFileName, let filename = reference.sourceFilename {
                attachmentString = filename.ows_stripped()
            } else {
                attachmentString = OWSLocalizedString(
                    "ATTACHMENT_TYPE_FILE",
                    comment: "Short text label for a file attachment, used for thread preview and on the lock screen",
                )
            }
        }

        if includeEmoji {
            let emoji = self.previewEmoji()
            return emoji + " " + attachmentString
        }
        return attachmentString
    }

    public func previewEmoji() -> String {
        let mimeType = attachment.mimeType
        if MimeTypeUtil.isSupportedAudioMimeType(mimeType) {
            if reference.renderingFlag == .voiceMessage {
                return "🎤"
            }
        }

        if MimeTypeUtil.isSupportedDefinitelyAnimatedMimeType(mimeType) || reference.renderingFlag == .shouldLoop {
            return "🎡"
        } else if MimeTypeUtil.isSupportedImageMimeType(mimeType) {
            return "📷"
        } else if MimeTypeUtil.isSupportedVideoMimeType(mimeType) {
            return "🎥"
        } else if MimeTypeUtil.isSupportedAudioMimeType(mimeType) {
            return "🎧"
        } else {
            return "📎"
        }
    }

    // MARK: -

    /// Builds a `SSKProtoAttachmentPointer` representing this reference to an
    /// attachment, suitable for sending with a message.
    ///
    /// - Parameter includeIncrementalMac
    /// Whether to include the attachment's incremental MAC, if it has one.
    func asProtoForSending(
        includeIncrementalMac: Bool = true,
    ) -> SSKProtoAttachmentPointer? {
        guard let pointer = AttachmentTransitTierPointer(attachment: attachment) else {
            return nil
        }

        let ciphertextDigest: Data
        switch pointer.info.integrityCheck {
        case .ciphertextDigest(let data):
            ciphertextDigest = data
        case .plaintextHash:
            return nil
        }

        let builder = SSKProtoAttachmentPointer.builder()
        builder.setCdnNumber(pointer.cdnNumber)
        builder.setCdnKey(pointer.cdnKey)
        builder.setContentType(pointer.attachment.mimeType)

        reference.sourceFilename.map(builder.setFileName(_:))

        var flags: SSKProtoAttachmentPointerFlags?
        switch reference.owner {
        case .message(.bodyAttachment(let metadata)):
            if let caption = metadata.caption {
                builder.setCaption(caption)
            }
            if let idInOwner = metadata.idInOwner {
                builder.setClientUuid(idInOwner.data)
            }
            flags = metadata.renderingFlag.toProto()
        case .message(.quotedReply(let metadata)):
            flags = metadata.renderingFlag.toProto()
        case .storyMessage(.media(let metadata)):
            (metadata.caption?.text).map(builder.setCaption(_:))
            flags = metadata.shouldLoop ? .gif : nil
        default:
            break
        }

        if let flags {
            builder.setFlags(UInt32(flags.rawValue))
        } else {
            builder.setFlags(0)
        }

        let pixelSize: CGSize?
        if let streamInfo = pointer.attachment.streamInfo {
            pixelSize = streamInfo.mediaSizePixels
        } else {
            pixelSize = reference.sourceMediaSizePixels
        }
        if let pixelSize {
            builder.setWidth(UInt32(pixelSize.width.rounded()))
            builder.setHeight(UInt32(pixelSize.height.rounded()))
        }

        builder.setKey(pointer.info.encryptionKey)
        builder.setSize(pointer.info.unencryptedByteCount)
        builder.setDigest(ciphertextDigest)
        builder.setUploadTimestamp(pointer.uploadTimestamp)

        if
            includeIncrementalMac,
            let incrementalMacInfo = pointer.info.incrementalMacInfo
        {
            builder.setIncrementalMac(incrementalMacInfo.mac)
            builder.setChunkSize(incrementalMacInfo.chunkSize)
        }

        if let blurHash = pointer.attachment.blurHash {
            builder.setBlurHash(blurHash)
        }

        if let audioDetails = pointer.attachment.audioDetails {
            builder.setAudioDurationSeconds(Float(audioDetails.duration))

            // Nil for Attachments we haven't yet migrated the waveforms of.
            if let waveform = audioDetails.waveform {
                builder.setAudioWaveform(waveform.waveformData)
            }
        }

        return builder.buildInfallibly()
    }
}
