//
// Copyright 2025 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

/// Some attachment whose full-sized contents can be downloaded from a remote CDN.
public class AttachmentPointer {

    // Required to have at least one but both download sources could be present.
    private enum Source {
        case transitTier(AttachmentTransitTierPointer)
        case mediaTier(AttachmentMediaTierPointer)
    }

    public let attachment: Attachment

    private let source: Source

    public var id: Attachment.IDType { attachment.id }

    private init(
        attachment: Attachment,
        source: Source,
    ) {
        self.attachment = attachment
        self.source = source
    }

    public convenience init?(attachment: Attachment) {
        // It doesn't matter which we pick first if we have both
        // transit and media tier, as we can always recover
        if let mediaTier = AttachmentMediaTierPointer(attachment: attachment) {
            self.init(attachment: attachment, source: .mediaTier(mediaTier))
            return
        }
        if let transitTier = AttachmentTransitTierPointer(attachment: attachment) {
            self.init(attachment: attachment, source: .transitTier(transitTier))
            return
        }
        return nil
    }

    // MARK: - Convenience

    public var unencryptedByteCount: UInt32 {
        switch source {
        case .mediaTier(let mediaTier):
            return mediaTier.unencryptedByteCount
        case .transitTier(let transitTier):
            return transitTier.unencryptedByteCount
        }
    }

    // MARK: - Download state

    public func downloadState(tx: DBReadTransaction) -> AttachmentDownloadState {
        if attachment.asStream() != nil {
            owsFailDebug("Checking download state of stream")
            return .enqueuedOrDownloading
        }

        if
            let record = DependenciesBridge.shared.attachmentDownloadStore.enqueuedDownload(
                for: attachment.id,
                tx: tx,
            ),
            record.minRetryTimestamp ?? 0 <= Date().ows_millisecondsSince1970
        {
            return .enqueuedOrDownloading
        }

        if attachment.latestTransitTierInfo?.lastDownloadAttemptTimestamp != nil {
            return .failed
        } else if attachment.mediaTierInfo?.lastDownloadAttemptTimestamp != nil {
            return .failed
        }

        return .none
    }
}
