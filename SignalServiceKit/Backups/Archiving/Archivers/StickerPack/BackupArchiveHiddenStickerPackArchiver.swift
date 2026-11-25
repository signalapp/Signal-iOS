//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import GRDB

// MARK: -

class BackupArchiveHiddenStickerPackArchiver {
    typealias StickerPackId = BackupArchive.StickerPackId
    typealias ArchiveMultiFrameResult = BackupArchive.ArchiveMultiFrameResult
    typealias ArchiveFrameError = BackupArchive.ArchiveFrameError
    typealias RestoreFrameResult = BackupArchive.RestoreFrameResult

    private let stickerManager: StickerManager

    init(
        stickerManager: StickerManager,
    ) {
        self.stickerManager = stickerManager
    }

    // MARK: -

    /// Archive all hidden ``StickerPack``s (they map to ``BackupProto_StickerPack``).
    ///
    /// - Returns: ``ArchiveMultiFrameResult.success`` if all frames were written without error, or either
    /// partial or complete failure otherwise.
    /// How to handle ``ArchiveMultiFrameResult.partialSuccess`` is up to the caller,
    /// but typically an error will be shown to the user, but the backup will be allowed to proceed.
    /// ``ArchiveMultiFrameResult.completeFailure``, on the other hand, will stop the entire backup,
    /// and should be used if some critical or category-wide failure occurs.
    func archiveStickerPacks(
        stream: BackupArchiveOutputStream,
        context: BackupArchive.ArchivingContext,
    ) throws(CancellationError) -> ArchiveMultiFrameResult {
        var errors = [ArchiveFrameError]()

        // Iterate over hidden sticker packs...
        try context.wrapEnumeration(
            enumerationBlock: { tx, block throws(CancellationError) in
                var cursor = FailIfThrowsRecordCursor {
                    try StickerPackRecord
                        .filter(Column(StickerPackRecord.CodingKeys.isHidden) == true)
                        .fetchCursor(tx.database)
                }

                while let stickerPack = cursor.next(), try block(stickerPack) {}
            },
            perEnumerantBlock: { hiddenStickerPack, frameBencher -> Bool in
                let maybeError: ArchiveFrameError? = context.writeFrame(
                    toStream: stream,
                    flush: nil,
                    frameBencher: frameBencher,
                ) {
                    var stickerPack = BackupProto_StickerPack()
                    stickerPack.packID = hiddenStickerPack.packId
                    stickerPack.packKey = hiddenStickerPack.packKey

                    var frame = BackupProto_Frame()
                    frame.item = .hiddenStickerPack(stickerPack)

                    return frame
                }

                if let maybeError {
                    errors.append(maybeError)
                }

                return true
            },
        )

        if errors.count > 0 {
            return .partialSuccess(errors)
        } else {
            return .success
        }
    }

    // MARK: -

    /// Restore a single ``BackupProto_StickerPack`` frame.
    ///
    /// - Returns: ``RestoreFrameResult.success`` if the frame was restored without error.
    /// How to handle ``RestoreFrameResult.failure`` is up to the caller,
    /// but typically an error will be shown to the user, but the restore will be allowed to proceed.
    func restore(
        _ stickerPack: BackupProto_StickerPack,
        context: BackupArchive.RestoringContext,
    ) -> RestoreFrameResult {

        guard !stickerPack.packID.isEmpty, !stickerPack.packKey.isEmpty else {
            return .partialRestore([
                .restoreFrameError(
                    .invalidProtoData(
                        .invalidHiddenStickerPackInfo,
                    ),
                ),
            ])
        }

        stickerManager.addHiddenPack(packInfo: StickerPackInfo(packId: stickerPack.packID, packKey: stickerPack.packKey), tx: context.tx)
        return .success
    }
}
