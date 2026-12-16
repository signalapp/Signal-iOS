//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import SignalServiceKit
import Testing

@testable import Signal

struct DeviceTransferManifestFileIndexTest {
    private func buildFile(identifier: String, relativePath: String) -> DeviceTransferProtoFile {
        return DeviceTransferProtoFile.builder(
            identifier: identifier,
            relativePath: relativePath,
            estimatedSize: 1,
        ).buildInfallibly()
    }

    private func buildManifest(
        files: [DeviceTransferProtoFile],
        includeDatabase: Bool = true,
    ) -> DeviceTransferProtoManifest {
        var manifestBuilder = DeviceTransferProtoManifest.builder(grdbSchemaVersion: 1)
        manifestBuilder.setFiles(files)
        if includeDatabase {
            manifestBuilder.setDatabase(DeviceTransferProtoDatabase.builder(
                key: Data([1]),
                database: buildFile(identifier: DeviceTransfer.Constants.databaseIdentifier, relativePath: "db"),
                wal: buildFile(identifier: DeviceTransfer.Constants.databaseWALIdentifier, relativePath: "wal"),
            ).buildInfallibly())
        }
        return manifestBuilder.buildInfallibly()
    }

    @Test
    func testFindsFiles() {
        let files = (0..<100).map { buildFile(identifier: "id\($0)", relativePath: "path\($0)") }
        let index = DeviceTransferManifestFileIndex(manifest: buildManifest(files: files))

        for (offset, file) in files.enumerated() {
            #expect(index.file(withIdentifier: file.identifier)?.relativePath == "path\(offset)")
        }
        #expect(index.file(withIdentifier: "unknown") == nil)
    }

    @Test
    func testFindsDatabaseFiles() {
        let index = DeviceTransferManifestFileIndex(manifest: buildManifest(files: []))

        #expect(index.file(withIdentifier: DeviceTransfer.Constants.databaseIdentifier)?.relativePath == "db")
        #expect(index.file(withIdentifier: DeviceTransfer.Constants.databaseWALIdentifier)?.relativePath == "wal")
    }

    @Test(arguments: [true, false])
    func testDatabaseIdentifiersAreReserved(includeDatabase: Bool) {
        let index = DeviceTransferManifestFileIndex(manifest: buildManifest(
            files: [
                buildFile(identifier: DeviceTransfer.Constants.databaseIdentifier, relativePath: "not-db"),
                buildFile(identifier: DeviceTransfer.Constants.databaseWALIdentifier, relativePath: "not-wal"),
            ],
            includeDatabase: includeDatabase,
        ))

        #expect(index.file(withIdentifier: DeviceTransfer.Constants.databaseIdentifier)?.relativePath == (includeDatabase ? "db" : nil))
        #expect(index.file(withIdentifier: DeviceTransfer.Constants.databaseWALIdentifier)?.relativePath == (includeDatabase ? "wal" : nil))
    }

    @Test
    func testUsesFirstFileForDuplicateIdentifiers() {
        let index = DeviceTransferManifestFileIndex(manifest: buildManifest(files: [
            buildFile(identifier: "id", relativePath: "first"),
            buildFile(identifier: "id", relativePath: "second"),
        ]))

        #expect(index.file(withIdentifier: "id")?.relativePath == "first")
    }
}
