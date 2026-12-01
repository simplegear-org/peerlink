// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import AVFoundation
import Cocoa
import FlutterMacOS
import XCTest
@testable import peerlink

class RunnerTests: XCTestCase {

  func testVideoThumbnailSkipsBlackOpeningFrame() async throws {
    try await checkVideoThumbnail(duration: 2, startsBlack: true)
  }

  func testVideoThumbnailForClipShorterThanFirstSample() async throws {
    try await checkVideoThumbnail(duration: 0.1, startsBlack: false)
  }

  func testInvalidVideoDoesNotCreateThumbnail() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("invalid.mp4")
    let destination = root.appendingPathComponent("preview.stage")
    try Data([0, 1, 2]).write(to: source)
    XCTAssertFalse(MediaThumbnailChannel.shared.generateVideoThumbnail(arguments: [
      "sourcePath": source.path, "destinationPath": destination.path,
    ]))
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
  }

  private func checkVideoThumbnail(duration: Double, startsBlack: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("video.mov")
    let destination = root.appendingPathComponent("nested/preview.stage")
    let writer = try AVAssetWriter(outputURL: source, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264,
      AVVideoWidthKey: 64, AVVideoHeightKey: 48,
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: input,
      sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
        kCVPixelBufferWidthKey as String: 64,
        kCVPixelBufferHeightKey as String: 48,
      ]
    )
    writer.add(input)
    XCTAssertTrue(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    let frames = startsBlack ? [(0.0, false), (0.6, true), (1.9, true)] : [(0.0, true)]
    for (seconds, visible) in frames {
      let deadline = Date().addingTimeInterval(5)
      while !input.isReadyForMoreMediaData && Date() < deadline {
        try await Task.sleep(nanoseconds: 10_000_000)
      }
      XCTAssertTrue(input.isReadyForMoreMediaData)
      var pixelBuffer: CVPixelBuffer?
      XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(
        nil, try XCTUnwrap(adaptor.pixelBufferPool), &pixelBuffer
      ), kCVReturnSuccess)
      let buffer = try XCTUnwrap(pixelBuffer)
      CVPixelBufferLockBaseAddress(buffer, [])
      let address = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
      // Opaque white or black in ARGB; JPEG brightness verifies frame selection.
      memset(address, visible ? 255 : 0, CVPixelBufferGetDataSize(buffer))
      CVPixelBufferUnlockBaseAddress(buffer, [])
      XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(
        seconds: seconds, preferredTimescale: 600
      )))
    }
    writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 600))
    input.markAsFinished()
    await writer.finishWriting()
    XCTAssertEqual(writer.status, .completed)
    XCTAssertTrue(MediaThumbnailChannel.shared.generateVideoThumbnail(arguments: [
      "sourcePath": source.path, "destinationPath": destination.path,
      "maxWidth": 32, "maxHeight": 24,
    ]))
    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: destination)))
    XCTAssertLessThanOrEqual(bitmap.pixelsWide, 32)
    XCTAssertLessThanOrEqual(bitmap.pixelsHigh, 24)
    let color = try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
    XCTAssertGreaterThan(color.redComponent, 0.8)
  }
}
