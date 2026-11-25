//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import Testing

@testable import SignalServiceKit

/// Tests `TextAttachment` as built from an incoming `TextAttachment` proto.
struct TextAttachmentFromProtoTest {

    @Test(arguments: [0, 180, 360] as [UInt32])
    func acceptsValidGradientAngles(angle: UInt32) throws {
        _ = try textAttachment(angle: angle, positions: [0, 1])
    }

    @Test
    func rejectsInvalidGradientAngle() {
        #expect(throws: (any Error).self) {
            try textAttachment(angle: 361, positions: [0, 1])
        }
    }

    @Test(arguments: [.infinity, -.infinity, .nan] as [Float])
    func rejectsNonFiniteGradientPositions(position: Float) {
        #expect(throws: (any Error).self) {
            try textAttachment(angle: 180, positions: [0, position])
        }
    }

    // MARK: -

    private func textAttachment(angle: UInt32, positions: [Float]) throws -> TextAttachment {
        let gradientBuilder = SSKProtoTextAttachmentGradient.builder()
        gradientBuilder.setAngle(angle)
        gradientBuilder.setColors([0xFF000000, 0xFFFFFFFF])
        gradientBuilder.setPositions(positions)

        let builder = SSKProtoTextAttachment.builder()
        builder.setTextStyle(.regular)
        builder.setGradient(gradientBuilder.buildInfallibly())

        return try TextAttachment(
            from: try builder.build(),
            bodyRanges: [],
            linkPreview: nil,
        )
    }
}
