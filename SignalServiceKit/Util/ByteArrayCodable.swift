//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
public import LibSignalClient

public protocol ByteArrayInitializable: ByteArray {
    init(contents: Data) throws
}

extension ProfileKey: ByteArrayInitializable {}
extension ReceiptCredentialRequestContext: ByteArrayInitializable {}
extension ReceiptCredentialPresentation: ByteArrayInitializable {}
extension ReceiptCredential: ByteArrayInitializable {}

public struct ByteArrayCodable<T: ByteArrayInitializable>: Codable {
    public let wrappedValue: T

    public init(_ wrappedValue: T) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(try T(contents: container.decode(Data.self)))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(self.wrappedValue.serialize())
    }
}

public struct SignedPreKeyRecordCodable: Codable {
    public let wrappedValue: LibSignalClient.SignedPreKeyRecord

    public init(_ wrappedValue: LibSignalClient.SignedPreKeyRecord) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(try LibSignalClient.SignedPreKeyRecord(bytes: container.decode(Data.self)))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(self.wrappedValue.serialize())
    }
}

public struct KyberPreKeyRecordCodable: Codable {
    public let wrappedValue: LibSignalClient.KyberPreKeyRecord

    public init(_ wrappedValue: LibSignalClient.KyberPreKeyRecord) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(try LibSignalClient.KyberPreKeyRecord(bytes: container.decode(Data.self)))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(self.wrappedValue.serialize())
    }
}

public struct IdentityKeyPairCodable: Codable {
    public let wrappedValue: LibSignalClient.IdentityKeyPair

    public init(_ wrappedValue: LibSignalClient.IdentityKeyPair) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(try LibSignalClient.IdentityKeyPair(bytes: container.decode(Data.self)))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(self.wrappedValue.serialize())
    }
}
