//
//  ChunkedWAVRecorderTests.swift
//  efb-212Tests
//
//  Tests for ChunkedWAVRecorder: sample-bounded chunk rotation, 48 kHz -> 16 kHz resampling,
//  SHA-256 .done.json receipts, and crash recovery of orphaned .part files.
//

import AVFoundation
import Foundation
import Testing
@testable import efb_212

@Suite("ChunkedWAVRecorder Tests")
struct ChunkedWAVRecorderTests {

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("openefb-chunk-test-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func rotatesSampleBoundedChunksWithValidReceipts() async throws {
        let dir = try makeTempDir("rotate")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1-second chunks (16,000 frames per chunk)
        let recorder = try ChunkedWAVRecorder(directoryURL: dir, chunkDurationSeconds: 1)

        // Feed 2.5 seconds (40,000 frames) at 16 kHz mono
        let samples = (0..<40_000).map { Int16(($0 % 100) * 100) }
        try await recorder.appendInt16Samples(samples, sampleRate: 16_000, channels: 1)
        let receipts = try await recorder.finish()

        #expect(receipts.count == 3)
        #expect(receipts[0].frames == 16_000)
        #expect(receipts[1].frames == 16_000)
        #expect(receipts[2].frames == 8_000)

        #expect(receipts[0].bytes == 44 + 32_000)
        #expect(receipts[2].bytes == 44 + 16_000)

        // Verify files on disk and no leftover .part files
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(files.contains("chunk-00000000.wav"))
        #expect(files.contains("chunk-00000000.wav.done.json"))
        #expect(files.contains("chunk-00000001.wav"))
        #expect(files.contains("chunk-00000001.wav.done.json"))
        #expect(files.contains("chunk-00000002.wav"))
        #expect(files.contains("chunk-00000002.wav.done.json"))
        #expect(files.filter { $0.hasSuffix(".part") }.isEmpty)

        // Verify WAV header of chunk-00000000.wav
        let chunk0Data = try Data(contentsOf: dir.appendingPathComponent("chunk-00000000.wav"))
        #expect(chunk0Data.count == 32_044)
        #expect(String(data: chunk0Data.subdata(in: 0..<4), encoding: .ascii) == "RIFF")
        #expect(String(data: chunk0Data.subdata(in: 8..<12), encoding: .ascii) == "WAVE")
        let actualSHA = BundleFormatting.sha256Hex(data: chunk0Data)
        #expect(actualSHA == receipts[0].sha256)
    }

    @Test func resamples48kHzStereoPCMBufferTo16kHzMonoWAV() async throws {
        let dir = try makeTempDir("resample")
        defer { try? FileManager.default.removeItem(at: dir) }

        let recorder = try ChunkedWAVRecorder(directoryURL: dir, chunkDurationSeconds: 60)

        let inFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        )!
        let frameCount: AVAudioFrameCount = 24_000 // 0.5 seconds at 48 kHz
        let buffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frameCount)!
        buffer.frameLength = frameCount

        if let ch = buffer.floatChannelData {
            for i in 0..<Int(frameCount) {
                let sample = sinf(2.0 * .pi * 440.0 * Float(i) / 48_000.0) * 0.5
                ch[0][i] = sample
                ch[1][i] = sample
            }
        }

        try await recorder.appendPCMBuffer(buffer)
        let receipts = try await recorder.finish()

        #expect(receipts.count == 1)
        // 0.5s at 16 kHz = 8,000 frames (allow small converter priming tolerance)
        #expect(receipts[0].frames >= 7_800 && receipts[0].frames <= 8_200)
    }

    @Test func salvagesOrphanedPartAndPreservesCompletedChunks() async throws {
        let dir = try makeTempDir("salvage")
        defer { try? FileManager.default.removeItem(at: dir) }

        let recorder = try ChunkedWAVRecorder(directoryURL: dir, chunkDurationSeconds: 1)
        let oneSec = [Int16](repeating: 512, count: 16_000)
        try await recorder.appendInt16Samples(oneSec, sampleRate: 16_000, channels: 1)
        _ = try await recorder.finish()

        // Simulate crash leaving an incomplete chunk-00000001.wav.part with 1000 frames (2000 bytes) + 1 trailing odd byte
        let partURL = dir.appendingPathComponent("chunk-00000001.wav.part")
        var crashedData = FlightBundleReader.makeWAVHeader(dataByteCount: 0, sampleRate: 16_000, channels: 1, bitsPerSample: 16)
        crashedData.append(Data(repeating: 0x11, count: 2001))
        try crashedData.write(to: partURL)

        // Also leave an empty header-only .part file
        let emptyPartURL = dir.appendingPathComponent("chunk-00000002.wav.part")
        try FlightBundleReader.makeWAVHeader(dataByteCount: 0, sampleRate: 16_000, channels: 1, bitsPerSample: 16)
            .write(to: emptyPartURL)

        let salvaged = try ChunkedWAVRecorder.salvageOrphanedPartFiles(in: dir)
        #expect(salvaged == 1)
        #expect(!FileManager.default.fileExists(atPath: partURL.path))
        #expect(!FileManager.default.fileExists(atPath: emptyPartURL.path))

        let bundle = try FlightBundleReader.read(bundleURL: dir)
        #expect(bundle.chunks.count == 2)
        #expect(bundle.chunks[0].frames == 16_000)
        #expect(bundle.chunks[0].receiptVerified == true)
        #expect(bundle.chunks[1].frames == 1_000)
        #expect(bundle.chunks[1].receipt?.salvaged == true)
        #expect(bundle.chunks[1].receiptVerified == true)
    }
}
