//
//  ChunkedWAVRecorder.swift
//  efb-212
//
//  Crash-safe sample-bounded chunked WAV writer for cockpit audio.
//  Resamples any incoming AVAudioPCMBuffer to 16 kHz mono Int16 PCM,
//  streams to chunk-%08d.wav.part, fsyncs, atomically renames to .wav,
//  and writes a SHA-256 .done.json receipt on every chunk boundary.
//

import AVFoundation
import Foundation
import os

actor ChunkedWAVRecorder {

    // MARK: - Constants & Properties

    static let targetSampleRate: Int = 16_000
    static let targetChannels: Int = 1
    static let bytesPerSample: Int = 2

    nonisolated let directoryURL: URL
    nonisolated let chunkDurationSeconds: Int
    nonisolated let framesPerChunk: Int64

    private var currentChunkIndex: Int = 0
    private var activePartURL: URL?
    private var activeFileHandle: FileHandle?
    private var activeFramesWritten: Int64 = 0
    private var activeChunkStartedAt: Date?

    private var converter: AVAudioConverter?
    private var lastInputFormat: AVAudioFormat?
    private let targetFormat: AVAudioFormat

    private(set) var completedChunkCount: Int = 0
    private(set) var completedReceipts: [ChunkReceiptV1] = []

    var onChunkCompleted: (@Sendable (Int, URL, ChunkReceiptV1) -> Void)?

    private let logger = Logger(subsystem: "quartermint.efb-212", category: "ChunkedWAVRecorder")

    // MARK: - Init

    init(directoryURL: URL, chunkDurationSeconds: Int = 60, startingChunkIndex: Int = 0) throws {
        self.directoryURL = directoryURL
        self.chunkDurationSeconds = max(1, chunkDurationSeconds)
        self.framesPerChunk = Int64(Self.targetSampleRate * self.chunkDurationSeconds)
        self.currentChunkIndex = max(0, startingChunkIndex)

        guard let fmt = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(Self.targetSampleRate),
            channels: AVAudioChannelCount(Self.targetChannels),
            interleaved: true
        ) else {
            throw FlightBundleError.invalidWAVHeader("Unable to construct 16kHz mono Int16 AVAudioFormat")
        }
        self.targetFormat = fmt

        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    func setOnChunkCompleted(_ callback: (@Sendable (Int, URL, ChunkReceiptV1) -> Void)?) {
        onChunkCompleted = callback
    }

    // MARK: - Append Audio

    /// Append an AVAudioPCMBuffer (any sample rate or channel count), resampling to 16 kHz mono Int16.
    func appendPCMBuffer(_ buffer: AVAudioPCMBuffer, at timestamp: Date = Date()) throws {
        guard buffer.frameLength > 0 else { return }

        let samples: [Int16]
        if Int(buffer.format.sampleRate) == Self.targetSampleRate,
           buffer.format.channelCount == 1,
           buffer.format.commonFormat == .pcmFormatInt16,
           let ptr = buffer.int16ChannelData?.pointee {
            samples = Array(UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength)))
        } else if let converted = convertToTargetInt16(buffer) {
            samples = converted
        } else {
            samples = fallbackResample(buffer: buffer)
        }

        try appendTargetInt16Samples(samples, timestamp: timestamp)
    }

    /// Append raw interleaved Int16 PCM samples from any sample rate / channel count, resampling to 16 kHz mono.
    func appendInt16Samples(
        _ samples: [Int16],
        sampleRate: Double,
        channels: Int = 1,
        timestamp: Date = Date()
    ) throws {
        guard !samples.isEmpty, sampleRate > 0, channels >= 1 else { return }

        let monoSamples: [Int16]
        if channels == 1 {
            monoSamples = samples
        } else {
            let frameCount = samples.count / channels
            var mixed = [Int16](repeating: 0, count: frameCount)
            for frame in 0..<frameCount {
                var sum: Int32 = 0
                for ch in 0..<channels {
                    sum += Int32(samples[frame * channels + ch])
                }
                mixed[frame] = Int16(clamping: sum / Int32(channels))
            }
            monoSamples = mixed
        }

        let targetSamples: [Int16]
        if Int(sampleRate.rounded()) == Self.targetSampleRate {
            targetSamples = monoSamples
        } else {
            targetSamples = Self.linearResampleInt16(
                monoSamples,
                fromRate: sampleRate,
                toRate: Double(Self.targetSampleRate)
            )
        }

        try appendTargetInt16Samples(targetSamples, timestamp: timestamp)
    }

    /// Force-finalize the active chunk immediately (e.g., on audio interruption/route change).
    func rotateChunkNow(at timestamp: Date = Date()) throws {
        try flushConverter(at: timestamp)
        if activeFileHandle != nil {
            try finalizeActiveChunk(endedAt: timestamp)
        }
    }

    /// Finalize any remaining buffered audio and close open file handles.
    @discardableResult
    func finish(at timestamp: Date = Date()) throws -> [ChunkReceiptV1] {
        try flushConverter(at: timestamp)
        if activeFileHandle != nil {
            try finalizeActiveChunk(endedAt: timestamp)
        }
        return completedReceipts
    }

    private func flushConverter(at timestamp: Date) throws {
        guard let converter else { return }
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 8192) else {
            converter.reset()
            return
        }
        var flushed: [Int16] = []
        while true {
            outBuffer.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
                outStatus.pointee = .endOfStream
                return nil
            }
            if status == .error || error != nil { break }
            if outBuffer.frameLength > 0, let ptr = outBuffer.int16ChannelData?.pointee {
                flushed.append(contentsOf: UnsafeBufferPointer(start: ptr, count: Int(outBuffer.frameLength)))
            }
            if status == .endOfStream || outBuffer.frameLength == 0 {
                break
            }
        }
        converter.reset()
        self.converter = nil
        self.lastInputFormat = nil
        if !flushed.isEmpty {
            try appendTargetInt16Samples(flushed, timestamp: timestamp)
        }
    }

    // MARK: - Crash Recovery

    /// Recover or clean up orphaned `.wav.part` files left behind by an abrupt crash.
    /// - Returns: Number of `.part` chunks salvaged into completed `.wav` + `.done.json` pairs.
    @discardableResult
    static func salvageOrphanedPartFiles(in directoryURL: URL) throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directoryURL.path) else { return 0 }

        let items = try fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )

        var salvagedCount = 0
        for partURL in items where partURL.lastPathComponent.hasSuffix(".wav.part") {
            let attrs = try fm.attributesOfItem(atPath: partURL.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let modDate = (attrs[.modificationDate] as? Date) ?? Date()

            // Remove empty or header-only .part files
            guard size > 44 else {
                try? fm.removeItem(at: partURL)
                continue
            }

            let rawPayloadBytes = size - 44
            // Truncate trailing odd byte if interrupted mid-sample
            let alignedPayloadBytes = rawPayloadBytes - (rawPayloadBytes % Int64(bytesPerSample))
            guard alignedPayloadBytes > 0 else {
                try? fm.removeItem(at: partURL)
                continue
            }

            let handle = try FileHandle(forUpdating: partURL)
            if alignedPayloadBytes != rawPayloadBytes {
                try handle.truncate(atOffset: UInt64(44 + alignedPayloadBytes))
            }
            let updatedHeader = FlightBundleReader.makeWAVHeader(
                dataByteCount: UInt32(alignedPayloadBytes),
                sampleRate: targetSampleRate,
                channels: targetChannels,
                bitsPerSample: bytesPerSample * 8
            )
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: updatedHeader)
            try handle.synchronize()
            try handle.close()

            let finalName = String(partURL.lastPathComponent.dropLast(".part".count))
            let finalURL = directoryURL.appendingPathComponent(finalName)
            if fm.fileExists(atPath: finalURL.path) {
                // Never overwrite an already-completed chunk
                try? fm.removeItem(at: partURL)
                continue
            }

            try fm.moveItem(at: partURL, to: finalURL)

            let finalSize = 44 + alignedPayloadBytes
            let frames = alignedPayloadBytes / Int64(bytesPerSample)
            let sha = try BundleFormatting.sha256Hex(fileURL: finalURL)
            let receipt = ChunkReceiptV1(
                bytes: finalSize,
                frames: frames,
                sha256: sha,
                startedUTC: BundleFormatting.utcString(from: modDate),
                endedUTC: BundleFormatting.utcString(from: modDate),
                salvaged: true
            )
            let receiptData = try JSONEncoder.prettySorted.encode(receipt)
            let receiptURL = directoryURL.appendingPathComponent("\(finalName).done.json")
            try BundleFormatting.atomicWrite(receiptData, to: receiptURL)
            salvagedCount += 1
        }

        return salvagedCount
    }

    // MARK: - Internal Chunking

    private func appendTargetInt16Samples(_ samples: [Int16], timestamp: Date) throws {
        var offset = 0
        while offset < samples.count {
            if activeFileHandle == nil {
                try openNextChunk(startedAt: timestamp)
            }

            let remainingInChunk = Int(framesPerChunk - activeFramesWritten)
            let take = min(remainingInChunk, samples.count - offset)
            if take > 0 {
                let slice = Array(samples[offset..<(offset + take)])
                let byteData = slice.withUnsafeBytes { rawBuffer in
                    // Write explicit little-endian Int16 bytes
                    Data(rawBuffer)
                }
                try activeFileHandle?.write(contentsOf: byteData)
                activeFramesWritten += Int64(take)
                offset += take
            }

            if activeFramesWritten >= framesPerChunk {
                try finalizeActiveChunk(endedAt: timestamp)
            }
        }
    }

    private func openNextChunk(startedAt: Date) throws {
        let baseName = String(format: "chunk-%08d.wav", currentChunkIndex)
        let partURL = directoryURL.appendingPathComponent("\(baseName).part")

        let header = FlightBundleReader.makeWAVHeader(
            dataByteCount: 0,
            sampleRate: Self.targetSampleRate,
            channels: Self.targetChannels,
            bitsPerSample: Self.bytesPerSample * 8
        )
        try header.write(to: partURL, options: .atomic)

        let handle = try FileHandle(forUpdating: partURL)
        try handle.seekToEnd()

        activePartURL = partURL
        activeFileHandle = handle
        activeFramesWritten = 0
        activeChunkStartedAt = startedAt
    }

    private func finalizeActiveChunk(endedAt: Date) throws {
        guard let partURL = activePartURL, let handle = activeFileHandle else { return }

        let frames = activeFramesWritten
        let startedAt = activeChunkStartedAt ?? endedAt

        activePartURL = nil
        activeFileHandle = nil
        activeFramesWritten = 0
        activeChunkStartedAt = nil

        if frames == 0 {
            try? handle.close()
            try? FileManager.default.removeItem(at: partURL)
            return
        }

        let payloadBytes = UInt32(frames * Int64(Self.bytesPerSample))
        let finalHeader = FlightBundleReader.makeWAVHeader(
            dataByteCount: payloadBytes,
            sampleRate: Self.targetSampleRate,
            channels: Self.targetChannels,
            bitsPerSample: Self.bytesPerSample * 8
        )
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: finalHeader)
        try handle.synchronize()
        try handle.close()

        let finalName = String(format: "chunk-%08d.wav", currentChunkIndex)
        let finalURL = directoryURL.appendingPathComponent(finalName)
        if FileManager.default.fileExists(atPath: finalURL.path) {
            _ = try FileManager.default.replaceItemAt(finalURL, withItemAt: partURL)
        } else {
            try FileManager.default.moveItem(at: partURL, to: finalURL)
        }

        let totalBytes = Int64(44) + Int64(payloadBytes)
        let sha256 = try BundleFormatting.sha256Hex(fileURL: finalURL)
        let receipt = ChunkReceiptV1(
            bytes: totalBytes,
            frames: frames,
            sha256: sha256,
            startedUTC: BundleFormatting.utcString(from: startedAt),
            endedUTC: BundleFormatting.utcString(from: endedAt),
            salvaged: nil
        )
        let receiptData = try JSONEncoder.prettySorted.encode(receipt)
        let receiptURL = directoryURL.appendingPathComponent("\(finalName).done.json")
        try BundleFormatting.atomicWrite(receiptData, to: receiptURL)

        completedReceipts.append(receipt)
        completedChunkCount += 1
        let completedCount = completedChunkCount
        currentChunkIndex += 1

        onChunkCompleted?(completedCount, finalURL, receipt)
        logger.debug("Finalized \(finalName) (\(frames) frames, sha256 prefix \(sha256.prefix(8)))")
    }

    // MARK: - Resampling

    private func convertToTargetInt16(_ buffer: AVAudioPCMBuffer) -> [Int16]? {
        let inFormat = buffer.format
        if converter == nil || lastInputFormat != inFormat {
            let conv = AVAudioConverter(from: inFormat, to: targetFormat)
            conv?.primeMethod = .none
            converter = conv
            lastInputFormat = inFormat
        }
        guard let converter else { return nil }

        let ratio = targetFormat.sampleRate / max(1.0, inFormat.sampleRate)
        let estimatedFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 128
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedFrames) else {
            return nil
        }

        var didSupplyInput = false
        var collected: [Int16] = []
        collected.reserveCapacity(Int(estimatedFrames))

        while true {
            outBuffer.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if didSupplyInput {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                didSupplyInput = true
                outStatus.pointee = .haveData
                return buffer
            }

            if status == .error || error != nil {
                return collected.isEmpty ? nil : collected
            }
            if outBuffer.frameLength > 0, let ptr = outBuffer.int16ChannelData?.pointee {
                collected.append(contentsOf: UnsafeBufferPointer(start: ptr, count: Int(outBuffer.frameLength)))
            }
            if status == .inputRanDry || status == .endOfStream || outBuffer.frameLength == 0 {
                break
            }
        }

        return collected.isEmpty ? nil : collected
    }

    private func fallbackResample(buffer: AVAudioPCMBuffer) -> [Int16] {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return [] }

        var monoInt16 = [Int16](repeating: 0, count: frameCount)
        if let floatChannels = buffer.floatChannelData {
            let chCount = Int(max(1, buffer.format.channelCount))
            for i in 0..<frameCount {
                var sum: Float = 0
                for ch in 0..<chCount {
                    sum += floatChannels[ch][i]
                }
                let scaled = max(-1.0, min(1.0, sum / Float(chCount))) * Float(Int16.max)
                monoInt16[i] = Int16(scaled)
            }
        } else if let int16Channels = buffer.int16ChannelData {
            let chCount = Int(max(1, buffer.format.channelCount))
            for i in 0..<frameCount {
                var sum: Int32 = 0
                for ch in 0..<chCount {
                    sum += Int32(int16Channels[ch][i])
                }
                monoInt16[i] = Int16(clamping: sum / Int32(chCount))
            }
        }

        return Self.linearResampleInt16(
            monoInt16,
            fromRate: buffer.format.sampleRate,
            toRate: Double(Self.targetSampleRate)
        )
    }

    static func linearResampleInt16(_ input: [Int16], fromRate: Double, toRate: Double) -> [Int16] {
        guard !input.isEmpty, fromRate > 0, toRate > 0 else { return [] }
        if Int(fromRate.rounded()) == Int(toRate.rounded()) { return input }

        let ratio = fromRate / toRate
        let outputCount = max(1, Int((Double(input.count) / ratio).rounded(.down)))
        var output = [Int16](repeating: 0, count: outputCount)

        for outIdx in 0..<outputCount {
            let srcPos = Double(outIdx) * ratio
            let idx0 = min(input.count - 1, Int(srcPos))
            let idx1 = min(input.count - 1, idx0 + 1)
            let frac = srcPos - Double(idx0)
            let interpolated = Double(input[idx0]) * (1.0 - frac) + Double(input[idx1]) * frac
            output[outIdx] = Int16(clamping: Int(interpolated.rounded()))
        }
        return output
    }
}

nonisolated private extension JSONEncoder {
    static let prettySorted: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
}
