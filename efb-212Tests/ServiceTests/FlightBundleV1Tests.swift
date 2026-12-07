//
//  FlightBundleV1Tests.swift
//  efb-212Tests
//
//  Tests for FlightBundleV1 writer/reader, SHA-256 verification, WAV stitching,
//  sfr-pi golden fixture compatibility, and AudioInputRouteInfo priority selection.
//

import Foundation
import Testing
@testable import efb_212

@Suite("FlightBundleV1 Tests")
struct FlightBundleV1Tests {

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("openefb-bundle-test-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func writeAndReadFullIPhoneBundleAndStitchWAV() async throws {
        let root = try makeTempDir("iphone")
        defer { try? FileManager.default.removeItem(at: root) }

        let flightID = UUID()
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let writer = try FlightBundleWriter(
            rootDirectory: root,
            flightID: flightID,
            sessionID: "20261206T120000Z-test1234",
            source: .iphone,
            startedAt: start,
            aircraftTail: "N12345"
        )

        let recorder = try ChunkedWAVRecorder(directoryURL: writer.bundleURL, chunkDurationSeconds: 1)
        let samples = [Int16](repeating: 300, count: 24_000) // 1.5s -> 2 chunks
        try await recorder.appendInt16Samples(samples, sampleRate: 16_000, channels: 1, timestamp: start)
        _ = try await recorder.finish(at: start.addingTimeInterval(1.5))

        try await writer.appendTrackPoint(
            TrackPointRecord(
                flightID: flightID,
                timestamp: start,
                latitude: 37.7213,
                longitude: -122.2207,
                altitudeFeet: 15,
                groundSpeedKnots: 12,
                verticalSpeedFPM: 0,
                courseDegrees: 280
            )
        )
        try await writer.appendPhaseMarker(
            PhaseMarkerRecord(
                flightID: flightID,
                phase: FlightPhaseType.taxi.rawValue,
                startTimestamp: start,
                latitude: 37.7213,
                longitude: -122.2207
            )
        )
        try await writer.appendEvent(type: "usb_route_change", detail: "USB Audio Codec", at: start)
        try await writer.seal(endedAt: start.addingTimeInterval(1.5))

        let loaded = try FlightBundleReader.read(bundleURL: writer.bundleURL)
        #expect(loaded.manifest.schemaVersion == 1)
        #expect(loaded.manifest.flightID == flightID)
        #expect(loaded.manifest.source == .iphone)
        #expect(loaded.manifest.hasGPS == true)
        #expect(loaded.manifest.sealed == true)
        #expect(loaded.manifest.aircraftTail == "N12345")
        #expect(loaded.chunks.count == 2)
        #expect(loaded.chunks.allSatisfy { $0.receiptVerified })
        #expect(loaded.trackPoints.count == 1)
        #expect(loaded.phaseMarkers.count == 1)
        #expect(loaded.events.count == 1)
        #expect(abs(loaded.totalAudioDurationSeconds - 1.5) < 0.01)

        // Stitch chunks into single playable WAV
        let stitchedURL = root.appendingPathComponent("stitched.wav")
        let duration = try FlightBundleReader.stitchChunksToWAV(bundleURL: writer.bundleURL, destinationURL: stitchedURL)
        #expect(abs(duration - 1.5) < 0.01)

        let stitchedData = try Data(contentsOf: stitchedURL)
        #expect(stitchedData.count == 44 + (24_000 * 2))
    }

    @Test func goldenSfrPiFixtureImportsWithoutManifestOrTrack() throws {
        let root = try makeTempDir("sfr-pi-golden")
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionDir = root.appendingPathComponent("20260924T180500Z-boota1b2c3d4", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)

        // protocol.json matching sfr-pi layout
        let protoJSON = """
        {
          "rate": 16000,
          "channels": 1,
          "sampwidth": 2,
          "chunk_s": 60
        }
        """
        try protoJSON.data(using: .utf8)!.write(to: sessionDir.appendingPathComponent("protocol.json"))

        // chunk-00000000.wav + .done.json (no manifest.json, no track.jsonl)
        let pcmPayload = Data(repeating: 0x22, count: 16_000 * 2) // 1s
        var wavData = FlightBundleReader.makeWAVHeader(
            dataByteCount: UInt32(pcmPayload.count),
            sampleRate: 16_000,
            channels: 1,
            bitsPerSample: 16
        )
        wavData.append(pcmPayload)
        let wavURL = sessionDir.appendingPathComponent("chunk-00000000.wav")
        try wavData.write(to: wavURL)

        let sha = BundleFormatting.sha256Hex(data: wavData)
        let receipt = ChunkReceiptV1(
            bytes: Int64(wavData.count),
            frames: 16_000,
            sha256: sha,
            startedUTC: "2026-09-24T18:05:00Z",
            endedUTC: "2026-09-24T18:06:00Z",
            salvaged: nil
        )
        try JSONEncoder().encode(receipt)
            .write(to: sessionDir.appendingPathComponent("chunk-00000000.wav.done.json"))

        // Orphaned .part file should be ignored cleanly by reader
        try Data("partial".utf8).write(to: sessionDir.appendingPathComponent("chunk-00000001.wav.part"))

        let loaded = try FlightBundleReader.read(bundleURL: sessionDir)
        #expect(loaded.manifest.source == .pi)
        #expect(loaded.manifest.hasGPS == false)
        #expect(loaded.manifest.timeTrusted == false)
        #expect(loaded.manifest.sealed == true)
        #expect(loaded.trackPoints.isEmpty)
        #expect(loaded.chunks.count == 1)
        #expect(loaded.chunks[0].receiptVerified == true)
        #expect(loaded.files.contains { $0.name == "chunk-00000000.wav" })
        #expect(!loaded.files.contains { $0.name.hasSuffix(".part") })
    }

    @Test func detectsSHA256CorruptionInChunk() throws {
        let root = try makeTempDir("corrupt")
        defer { try? FileManager.default.removeItem(at: root) }

        let wavURL = root.appendingPathComponent("chunk-00000000.wav")
        var wavData = FlightBundleReader.makeWAVHeader(dataByteCount: 100, sampleRate: 16_000, channels: 1, bitsPerSample: 16)
        wavData.append(Data(repeating: 0x05, count: 100))
        try wavData.write(to: wavURL)

        let badReceipt = ChunkReceiptV1(
            bytes: Int64(wavData.count),
            frames: 50,
            sha256: String(repeating: "0", count: 64),
            startedUTC: "2026-12-06T00:00:00Z",
            endedUTC: "2026-12-06T00:00:01Z",
            salvaged: nil
        )
        try JSONEncoder().encode(badReceipt)
            .write(to: root.appendingPathComponent("chunk-00000000.wav.done.json"))

        #expect(throws: FlightBundleError.self) {
            _ = try FlightBundleReader.read(bundleURL: root, verifyChecksums: true)
        }
    }

    @Test func inputRoutePriorityPrefersUSBOverBuiltInMic() {
        let builtIn = AudioInputRouteInfo(portName: "iPhone Microphone", portType: "MicrophoneBuiltIn", isExternal: false)
        let bluetooth = AudioInputRouteInfo(portName: "AirPods", portType: "BluetoothHFP", isExternal: true)
        let usb = AudioInputRouteInfo(portName: "USB-C Headset Adapter", portType: "USBAudio", isExternal: true)

        let selected = AudioInputRouteInfo.selectBestCandidate(from: [builtIn, bluetooth, usb])
        #expect(selected == usb)
        #expect(selected?.isExternal == true)
    }
}
