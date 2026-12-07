//
//  RecordingDatabase.swift
//  efb-212
//
//  GRDB-backed recording database for high-frequency flight data.
//  Stores track points (1Hz GPS), transcript segments, and phase markers.
//  Separate from aviation.sqlite -- located at Application Support/efb-212/recording.sqlite.
//
//  Uses DatabasePool with WAL mode for concurrent reads during recording.
//  Marked @unchecked Sendable because DatabasePool is inherently thread-safe.
//

import Foundation
import GRDB

// MARK: - Track Point Record

struct TrackPointRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "track_points"

    let id: UUID
    let flightID: UUID
    let timestamp: Date
    let latitude: Double          // degrees
    let longitude: Double         // degrees
    let altitudeFeet: Double      // feet MSL
    let groundSpeedKnots: Double  // knots
    let verticalSpeedFPM: Double  // feet per minute
    let courseDegrees: Double     // degrees true

    nonisolated init(
        id: UUID = UUID(),
        flightID: UUID,
        timestamp: Date = Date(),
        latitude: Double,
        longitude: Double,
        altitudeFeet: Double,
        groundSpeedKnots: Double,
        verticalSpeedFPM: Double,
        courseDegrees: Double
    ) {
        self.id = id
        self.flightID = flightID
        self.timestamp = timestamp
        self.latitude = latitude
        self.longitude = longitude
        self.altitudeFeet = altitudeFeet
        self.groundSpeedKnots = groundSpeedKnots
        self.verticalSpeedFPM = verticalSpeedFPM
        self.courseDegrees = courseDegrees
    }
}

// MARK: - Transcript Segment Record

nonisolated struct TranscriptSegmentRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Equatable {
    static let databaseTableName = "transcript_segments"

    let id: UUID
    let flightID: UUID
    let timestamp: Date
    let text: String
    let confidence: Double         // 0.0-1.0
    let audioStartTime: TimeInterval
    let audioEndTime: TimeInterval
    let flightPhase: String        // FlightPhaseType raw value
    let speaker: String?           // SpeakerRole raw value ("pilot", "atc", etc.)

    nonisolated init(
        id: UUID = UUID(),
        flightID: UUID,
        timestamp: Date = Date(),
        text: String,
        confidence: Double,
        audioStartTime: TimeInterval,
        audioEndTime: TimeInterval,
        flightPhase: String,
        speaker: String? = nil
    ) {
        self.id = id
        self.flightID = flightID
        self.timestamp = timestamp
        self.text = text
        self.confidence = confidence
        self.audioStartTime = audioStartTime
        self.audioEndTime = audioEndTime
        self.flightPhase = flightPhase
        self.speaker = speaker
    }
}

// MARK: - Phase Marker Record

struct PhaseMarkerRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "phase_markers"

    let id: UUID
    let flightID: UUID
    let phase: String              // FlightPhaseType raw value
    let startTimestamp: Date
    var endTimestamp: Date?
    let latitude: Double           // degrees
    let longitude: Double          // degrees

    nonisolated init(
        id: UUID = UUID(),
        flightID: UUID,
        phase: String,
        startTimestamp: Date = Date(),
        endTimestamp: Date? = nil,
        latitude: Double,
        longitude: Double
    ) {
        self.id = id
        self.flightID = flightID
        self.phase = phase
        self.startTimestamp = startTimestamp
        self.endTimestamp = endTimestamp
        self.latitude = latitude
        self.longitude = longitude
    }
}

// MARK: - Bundle Event Record

nonisolated struct BundleEventDBRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Equatable {
    static let databaseTableName = "bundle_events"

    let id: UUID
    let flightID: UUID
    let timestamp: Date
    let eventType: String
    let detail: String

    init(
        id: UUID = UUID(),
        flightID: UUID,
        timestamp: Date = Date(),
        eventType: String,
        detail: String
    ) {
        self.id = id
        self.flightID = flightID
        self.timestamp = timestamp
        self.eventType = eventType
        self.detail = detail
    }
}

// MARK: - Radio Score Record

nonisolated struct RadioScoreRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Equatable {
    static let databaseTableName = "radio_scores"

    let id: UUID
    let flightID: UUID
    let pipelineID: String
    let overallScore: Double?
    let brevityScore: Double?
    let phraseologyScore: Double?
    let readbackScore: Double?
    let responseLatencyScore: Double?
    let segmentCount: Int
    let pilotSegmentCount: Int
    let atcSegmentCount: Int
    let diarizationProvider: String
    let createdAt: Date

    nonisolated init(
        id: UUID = UUID(),
        flightID: UUID,
        pipelineID: String = "on_device",
        overallScore: Double?,
        brevityScore: Double?,
        phraseologyScore: Double?,
        readbackScore: Double?,
        responseLatencyScore: Double?,
        segmentCount: Int,
        pilotSegmentCount: Int,
        atcSegmentCount: Int,
        diarizationProvider: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.flightID = flightID
        self.pipelineID = pipelineID
        self.overallScore = overallScore
        self.brevityScore = brevityScore
        self.phraseologyScore = phraseologyScore
        self.readbackScore = readbackScore
        self.responseLatencyScore = responseLatencyScore
        self.segmentCount = segmentCount
        self.pilotSegmentCount = pilotSegmentCount
        self.atcSegmentCount = atcSegmentCount
        self.diarizationProvider = diarizationProvider
        self.createdAt = createdAt
    }
}

// MARK: - A/B Comparison Run Record

nonisolated struct ABComparisonRunRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Equatable {
    static let databaseTableName = "ab_comparison_runs"

    let id: UUID
    let flightID: UUID
    let pipelineID: String          // "on_device" | "external_stt"
    let providerLabel: String
    let modelID: String
    let segmentsJSON: String
    let radioScoreJSON: String
    let processingSeconds: Double
    let usedDiarizationFallback: Bool
    let createdAt: Date

    nonisolated init(
        id: UUID = UUID(),
        flightID: UUID,
        pipelineID: String,
        providerLabel: String,
        modelID: String,
        segmentsJSON: String,
        radioScoreJSON: String,
        processingSeconds: Double,
        usedDiarizationFallback: Bool,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.flightID = flightID
        self.pipelineID = pipelineID
        self.providerLabel = providerLabel
        self.modelID = modelID
        self.segmentsJSON = segmentsJSON
        self.radioScoreJSON = radioScoreJSON
        self.processingSeconds = processingSeconds
        self.usedDiarizationFallback = usedDiarizationFallback
        self.createdAt = createdAt
    }

    nonisolated func decodedSegments() -> [TranscriptSegmentRecord] {
        guard let data = segmentsJSON.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([TranscriptSegmentRecord].self, from: data)) ?? []
    }

    nonisolated func decodedRadioScore() -> RadioScoreSummary? {
        guard let data = radioScoreJSON.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RadioScoreSummary.self, from: data)
    }
}

// MARK: - Recording Database

final class RecordingDatabase: @unchecked Sendable {

    let dbPool: DatabasePool

    // MARK: - Production Initialization

    /// Initialize with the default recording database location.
    /// Database file: Application Support/efb-212/recording.sqlite
    nonisolated init() throws {
        let fileManager = FileManager.default
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dbDir = appSupport.appendingPathComponent("efb-212", isDirectory: true)
        let dbPath = dbDir.appendingPathComponent("recording.sqlite")

        if !fileManager.fileExists(atPath: dbDir.path) {
            try fileManager.createDirectory(at: dbDir, withIntermediateDirectories: true)
        }

        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
        }
        let pool = try DatabasePool(path: dbPath.path, configuration: config)
        self.dbPool = pool
        try Self.migrate(dbPool: pool)
    }

    /// Initialize with a specific database pool (for testing).
    nonisolated init(dbPool: DatabasePool) throws {
        self.dbPool = dbPool
        try Self.migrate(dbPool: dbPool)
    }

    // MARK: - Migration

    private nonisolated static func migrate(dbPool: DatabasePool) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS track_points (
                    id TEXT PRIMARY KEY,
                    flightID TEXT NOT NULL,
                    timestamp REAL NOT NULL,
                    latitude REAL NOT NULL,
                    longitude REAL NOT NULL,
                    altitudeFeet REAL NOT NULL,
                    groundSpeedKnots REAL NOT NULL,
                    verticalSpeedFPM REAL NOT NULL,
                    courseDegrees REAL NOT NULL
                )
                """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_track_points_flight ON track_points(flightID)")

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS transcript_segments (
                    id TEXT PRIMARY KEY,
                    flightID TEXT NOT NULL,
                    timestamp REAL NOT NULL,
                    text TEXT NOT NULL,
                    confidence REAL NOT NULL,
                    audioStartTime REAL NOT NULL,
                    audioEndTime REAL NOT NULL,
                    flightPhase TEXT NOT NULL
                )
                """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_transcript_segments_flight ON transcript_segments(flightID)")

            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS phase_markers (
                    id TEXT PRIMARY KEY,
                    flightID TEXT NOT NULL,
                    phase TEXT NOT NULL,
                    startTimestamp REAL NOT NULL,
                    endTimestamp REAL,
                    latitude REAL NOT NULL,
                    longitude REAL NOT NULL
                )
                """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_phase_markers_flight ON phase_markers(flightID)")
        }
        // v2: Add debrief_results table for AI-generated flight debriefs
        migrator.registerMigration("v2_debrief") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS debrief_results (
                    id TEXT PRIMARY KEY,
                    flightID TEXT NOT NULL,
                    narrativeSummary TEXT NOT NULL,
                    phaseObservationsJSON TEXT NOT NULL,
                    improvementsJSON TEXT NOT NULL,
                    overallRating INTEGER NOT NULL,
                    generatedAt REAL NOT NULL,
                    promptTokensEstimate INTEGER,
                    responseTokensEstimate INTEGER
                )
                """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_debrief_results_flight ON debrief_results(flightID)")
        }
        // v3: Add bundle_events table for imported bundle audit telemetry (power, routes, interruptions)
        migrator.registerMigration("v3_bundle_events") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS bundle_events (
                    id TEXT PRIMARY KEY,
                    flightID TEXT NOT NULL,
                    timestamp REAL NOT NULL,
                    eventType TEXT NOT NULL,
                    detail TEXT NOT NULL
                )
                """)
            try db.execute(sql: "CREATE INDEX IF NOT EXISTS idx_bundle_events_flight ON bundle_events(flightID)")
        }
        // v4: Add speaker attribution column to transcript_segments and radio_scores table
        migrator.registerMigration("v4_speaker_and_radio_scores") { db in
            try db.execute(sql: "ALTER TABLE transcript_segments ADD COLUMN speaker TEXT")
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS radio_scores (
                    id TEXT PRIMARY KEY,
                    flightID TEXT NOT NULL,
                    pipelineID TEXT NOT NULL,
                    overallScore REAL,
                    brevityScore REAL,
                    phraseologyScore REAL,
                    readbackScore REAL,
                    responseLatencyScore REAL,
                    segmentCount INTEGER NOT NULL,
                    pilotSegmentCount INTEGER NOT NULL,
                    atcSegmentCount INTEGER NOT NULL,
                    diarizationProvider TEXT NOT NULL,
                    createdAt REAL NOT NULL
                )
                """)
            try db.execute(sql: "CREATE UNIQUE INDEX IF NOT EXISTS idx_radio_scores_flight_pipeline ON radio_scores(flightID, pipelineID)")
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS flight_transcript_revisions (
                    flightID TEXT PRIMARY KEY,
                    revision INTEGER NOT NULL DEFAULT 0
                )
                """)
        }

        migrator.registerMigration("v5_ab_comparison_runs") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS ab_comparison_runs (
                    id TEXT PRIMARY KEY,
                    flightID TEXT NOT NULL,
                    pipelineID TEXT NOT NULL,
                    providerLabel TEXT NOT NULL,
                    modelID TEXT NOT NULL,
                    segmentsJSON TEXT NOT NULL,
                    radioScoreJSON TEXT NOT NULL,
                    processingSeconds REAL NOT NULL,
                    usedDiarizationFallback INTEGER NOT NULL DEFAULT 0,
                    createdAt REAL NOT NULL
                )
                """)
            try db.execute(
                sql: "CREATE UNIQUE INDEX IF NOT EXISTS idx_ab_runs_flight_pipeline ON ab_comparison_runs(flightID, pipelineID)"
            )
        }
        try migrator.migrate(dbPool)
    }

    // MARK: - Track Point CRUD

    /// Insert a single track point (1Hz GPS data).
    nonisolated func insertTrackPoint(_ point: TrackPointRecord) throws {
        try dbPool.write { db in
            try point.insert(db)
        }
    }

    /// Retrieve all track points for a flight, ordered by timestamp.
    nonisolated func trackPoints(forFlight flightID: UUID) throws -> [TrackPointRecord] {
        try dbPool.read { db in
            try TrackPointRecord
                .filter(Column("flightID") == flightID)
                .order(Column("timestamp"))
                .fetchAll(db)
        }
    }

    // MARK: - Transcript Segment CRUD

    private nonisolated static func currentTranscriptRevision(in db: Database, flightID: UUID) throws -> Int64 {
        try Int64.fetchOne(
            db,
            sql: "SELECT revision FROM flight_transcript_revisions WHERE flightID = ?",
            arguments: [flightID]
        ) ?? 0
    }

    private nonisolated static func bumpTranscriptRevision(in db: Database, flightID: UUID) throws {
        try db.execute(
            sql: """
                INSERT INTO flight_transcript_revisions (flightID, revision) VALUES (?, 1)
                ON CONFLICT(flightID) DO UPDATE SET revision = revision + 1
                """,
            arguments: [flightID]
        )
    }

    /// Current monotonic speech transcript revision for optimistic concurrency checks across post-flight runs.
    nonisolated func transcriptRevision(forFlight flightID: UUID) throws -> Int64 {
        try dbPool.read { db in
            try Self.currentTranscriptRevision(in: db, flightID: flightID)
        }
    }

    /// Insert a single transcript segment (only isFinal segments) and invalidate derived radio scores
    /// whenever speech content changes (recorded interruption markers are excluded from scoring).
    nonisolated func insertTranscript(_ segment: TranscriptSegmentRecord) throws {
        try dbPool.write { db in
            try segment.insert(db)
            if !segment.text.hasPrefix("[INTERRUPTION:") {
                try db.execute(
                    sql: "DELETE FROM radio_scores WHERE flightID = ?",
                    arguments: [segment.flightID]
                )
                try Self.bumpTranscriptRevision(in: db, flightID: segment.flightID)
            }
        }
    }

    /// Retrieve all transcript segments for a flight, ordered by timestamp.
    nonisolated func transcriptSegments(forFlight flightID: UUID) throws -> [TranscriptSegmentRecord] {
        try dbPool.read { db in
            try TranscriptSegmentRecord
                .filter(Column("flightID") == flightID)
                .order(Column("timestamp"))
                .fetchAll(db)
        }
    }

    /// Atomically replace all transcript segments for a flight and invalidate derived radio scores
    /// so stale scores can never pair with a newly written transcript.
    nonisolated func replaceTranscriptSegments(
        forFlight flightID: UUID,
        segments: [TranscriptSegmentRecord],
        expectedTranscriptRevision: Int64? = nil
    ) throws {
        for seg in segments where seg.flightID != flightID {
            throw RecordingDatabaseError.flightIDMismatch(expected: flightID, actual: seg.flightID, table: "transcript_segments")
        }
        try dbPool.write { db in
            try Task.checkCancellation()
            if let expectedTranscriptRevision {
                let actual = try Self.currentTranscriptRevision(in: db, flightID: flightID)
                guard actual == expectedTranscriptRevision else {
                    throw RecordingDatabaseError.staleTranscriptRevision(
                        flightID: flightID,
                        expected: expectedTranscriptRevision,
                        actual: actual
                    )
                }
            }
            try db.execute(
                sql: "DELETE FROM transcript_segments WHERE flightID = ? AND substr(text, 1, 14) != '[INTERRUPTION:'",
                arguments: [flightID]
            )
            try db.execute(sql: "DELETE FROM radio_scores WHERE flightID = ?", arguments: [flightID])
            for seg in segments where !seg.text.hasPrefix("[INTERRUPTION:") {
                try seg.insert(db)
            }
            try Self.bumpTranscriptRevision(in: db, flightID: flightID)
        }
    }

    // MARK: - Radio Score CRUD

    /// Atomically replace speaker-labeled transcript segments and save the matching radio score
    /// in a single SQLite write transaction so failed/cancelled runs cannot leave mismatched state.
    @discardableResult
    nonisolated func savePostFlightAnalysis(
        flightID: UUID,
        segments: [TranscriptSegmentRecord],
        radioScore: RadioScoreRecord,
        expectedTranscriptRevision: Int64? = nil
    ) throws -> Int {
        for seg in segments where seg.flightID != flightID {
            throw RecordingDatabaseError.flightIDMismatch(
                expected: flightID,
                actual: seg.flightID,
                table: "transcript_segments"
            )
        }
        guard radioScore.flightID == flightID else {
            throw RecordingDatabaseError.flightIDMismatch(
                expected: flightID,
                actual: radioScore.flightID,
                table: "radio_scores"
            )
        }
        return try dbPool.write { db in
            try Task.checkCancellation()
            if let expectedTranscriptRevision {
                let actual = try Self.currentTranscriptRevision(in: db, flightID: flightID)
                guard actual == expectedTranscriptRevision else {
                    throw RecordingDatabaseError.staleTranscriptRevision(
                        flightID: flightID,
                        expected: expectedTranscriptRevision,
                        actual: actual
                    )
                }
            }
            try db.execute(
                sql: "DELETE FROM transcript_segments WHERE flightID = ? AND substr(text, 1, 14) != '[INTERRUPTION:'",
                arguments: [flightID]
            )
            for seg in segments where !seg.text.hasPrefix("[INTERRUPTION:") {
                try seg.insert(db)
            }
            try db.execute(
                sql: "DELETE FROM radio_scores WHERE flightID = ?",
                arguments: [flightID]
            )
            try radioScore.insert(db)
            try Self.bumpTranscriptRevision(in: db, flightID: flightID)
            return try TranscriptSegmentRecord
                .filter(Column("flightID") == flightID)
                .fetchCount(db)
        }
    }

    nonisolated func radioScore(forFlight flightID: UUID, pipelineID: String = "on_device") throws -> RadioScoreRecord? {
        try dbPool.read { db in
            try RadioScoreRecord
                .filter(Column("flightID") == flightID && Column("pipelineID") == pipelineID)
                .fetchOne(db)
        }
    }

    nonisolated func radioScores(forFlight flightID: UUID) throws -> [RadioScoreRecord] {
        try dbPool.read { db in
            try RadioScoreRecord
                .filter(Column("flightID") == flightID)
                .order(Column("createdAt").desc)
                .fetchAll(db)
        }
    }

    // MARK: - A/B Comparison Run CRUD (Non-Destructive)

    nonisolated func saveABComparisonRun(
        _ record: ABComparisonRunRecord,
        expectedTranscriptRevision: Int64? = nil
    ) throws {
        try dbPool.write { db in
            try Task.checkCancellation()
            if let expectedTranscriptRevision {
                let actual = try Self.currentTranscriptRevision(in: db, flightID: record.flightID)
                guard actual == expectedTranscriptRevision else {
                    throw RecordingDatabaseError.staleTranscriptRevision(
                        flightID: record.flightID,
                        expected: expectedTranscriptRevision,
                        actual: actual
                    )
                }
            }
            try db.execute(
                sql: "DELETE FROM ab_comparison_runs WHERE flightID = ? AND pipelineID = ?",
                arguments: [record.flightID, record.pipelineID]
            )
            try record.insert(db)
        }
    }

    nonisolated func abComparisonRuns(forFlight flightID: UUID) throws -> [ABComparisonRunRecord] {
        try dbPool.read { db in
            try ABComparisonRunRecord
                .filter(Column("flightID") == flightID)
                .order(Column("pipelineID"))
                .fetchAll(db)
        }
    }

    nonisolated func abComparisonRun(forFlight flightID: UUID, pipelineID: String) throws -> ABComparisonRunRecord? {
        try dbPool.read { db in
            try ABComparisonRunRecord
                .filter(Column("flightID") == flightID && Column("pipelineID") == pipelineID)
                .fetchOne(db)
        }
    }

    /// Read transcript segment count and latest radio score within one consistent GRDB read snapshot.
    nonisolated func flightMetadataSnapshot(
        forFlight flightID: UUID
    ) throws -> (transcriptSegmentCount: Int, latestRadioScore: RadioScoreRecord?) {
        try dbPool.read { db in
            let segmentCount = try TranscriptSegmentRecord
                .filter(Column("flightID") == flightID)
                .fetchCount(db)
            let latestScore = try RadioScoreRecord
                .filter(Column("flightID") == flightID)
                .order(Column("createdAt").desc)
                .fetchOne(db)
            return (segmentCount, latestScore)
        }
    }

    nonisolated struct FlightSummarySnapshot: Sendable {
        let trackPoints: [TrackPointRecord]
        let transcriptSegments: [TranscriptSegmentRecord]
        let phaseMarkers: [PhaseMarkerRecord]
        let radioScore: RadioScoreRecord?
    }

    /// Fetch track points, transcripts, phase markers, and latest radio score within a single
    /// GRDB read snapshot so concurrent analysis runs cannot produce mixed transcript/score prompts.
    nonisolated func flightSummarySnapshot(
        forFlight flightID: UUID,
        afterTranscriptRead: (@Sendable () throws -> Void)? = nil
    ) throws -> FlightSummarySnapshot {
        try dbPool.read { db in
            let trackPoints = try TrackPointRecord
                .filter(Column("flightID") == flightID)
                .order(Column("timestamp"))
                .fetchAll(db)
            let transcriptSegments = try TranscriptSegmentRecord
                .filter(Column("flightID") == flightID)
                .order(Column("timestamp"))
                .fetchAll(db)
            try afterTranscriptRead?()
            let phaseMarkers = try PhaseMarkerRecord
                .filter(Column("flightID") == flightID)
                .order(Column("startTimestamp"))
                .fetchAll(db)
            let radioScore = try RadioScoreRecord
                .filter(Column("flightID") == flightID)
                .order(Column("createdAt").desc)
                .fetchOne(db)
            return FlightSummarySnapshot(
                trackPoints: trackPoints,
                transcriptSegments: transcriptSegments,
                phaseMarkers: phaseMarkers,
                radioScore: radioScore
            )
        }
    }

    // MARK: - Phase Marker CRUD

    /// Insert a new phase marker when a flight phase transition occurs.
    nonisolated func insertPhaseMarker(_ marker: PhaseMarkerRecord) throws {
        try dbPool.write { db in
            try marker.insert(db)
        }
    }

    /// Close the current phase marker by setting its end timestamp.
    nonisolated func updatePhaseMarkerEnd(id: UUID, endTimestamp: Date) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "UPDATE phase_markers SET endTimestamp = ? WHERE id = ?",
                arguments: [endTimestamp.timeIntervalSinceReferenceDate, id]
            )
        }
    }

    /// Retrieve all phase markers for a flight, ordered by start timestamp.
    nonisolated func phaseMarkers(forFlight flightID: UUID) throws -> [PhaseMarkerRecord] {
        try dbPool.read { db in
            try PhaseMarkerRecord
                .filter(Column("flightID") == flightID)
                .order(Column("startTimestamp"))
                .fetchAll(db)
        }
    }

    // MARK: - Debrief CRUD

    /// Insert or replace a debrief record.
    /// Deletes any existing debrief for the same flight (one debrief per flight),
    /// then inserts the new record. Supports regeneration overwrite.
    nonisolated func insertDebrief(_ record: DebriefRecord) throws {
        try dbPool.write { db in
            // Delete existing debrief for this flight (regeneration overwrite)
            try db.execute(
                sql: "DELETE FROM debrief_results WHERE flightID = ?",
                arguments: [record.flightID]
            )
            try db.execute(
                sql: """
                    INSERT INTO debrief_results
                    (id, flightID, narrativeSummary, phaseObservationsJSON, improvementsJSON,
                     overallRating, generatedAt, promptTokensEstimate, responseTokensEstimate)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    record.id,
                    record.flightID,
                    record.narrativeSummary,
                    record.phaseObservationsJSON,
                    record.improvementsJSON,
                    record.overallRating,
                    record.generatedAt.timeIntervalSinceReferenceDate,
                    record.promptTokensEstimate,
                    record.responseTokensEstimate
                ]
            )
        }
    }

    /// Retrieve the debrief for a specific flight (single debrief per flight).
    nonisolated func debrief(forFlight flightID: UUID) throws -> DebriefRecord? {
        try dbPool.read { db in
            try DebriefRecord
                .filter(Column("flightID") == flightID)
                .fetchOne(db)
        }
    }

    /// Delete the debrief for a specific flight.
    nonisolated func deleteDebrief(forFlight flightID: UUID) throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM debrief_results WHERE flightID = ?", arguments: [flightID])
        }
    }

    // MARK: - Deletion

    // MARK: - Bundle Event & Idempotent Import CRUD

    nonisolated func bundleEvents(forFlight flightID: UUID) throws -> [BundleEventDBRecord] {
        try dbPool.read { db in
            try BundleEventDBRecord
                .filter(Column("flightID") == flightID)
                .order(Column("timestamp"))
                .fetchAll(db)
        }
    }

    nonisolated enum RecordingDatabaseError: LocalizedError, Sendable, Equatable {
        case flightIDMismatch(expected: UUID, actual: UUID, table: String)
        case staleTranscriptRevision(flightID: UUID, expected: Int64, actual: Int64)

        var errorDescription: String? {
            switch self {
            case .flightIDMismatch(let expected, let actual, let table):
                return "Refused to write \(table) row for flight \(actual) into flight \(expected)."
            case .staleTranscriptRevision(let flightID, let expected, let actual):
                return "Refused stale post-flight analysis commit for flight \(flightID): expected transcript revision \(expected), actual \(actual)."
            }
        }
    }

    /// Atomically replace imported bundle telemetry rows for a flight (idempotent re-import).
    nonisolated func replaceFlightBundleData(
        flightID: UUID,
        trackPoints: [TrackPointRecord],
        phaseMarkers: [PhaseMarkerRecord],
        events: [BundleEventDBRecord]
    ) throws {
        for point in trackPoints where point.flightID != flightID {
            throw RecordingDatabaseError.flightIDMismatch(expected: flightID, actual: point.flightID, table: "track_points")
        }
        for marker in phaseMarkers where marker.flightID != flightID {
            throw RecordingDatabaseError.flightIDMismatch(expected: flightID, actual: marker.flightID, table: "phase_markers")
        }
        for event in events where event.flightID != flightID {
            throw RecordingDatabaseError.flightIDMismatch(expected: flightID, actual: event.flightID, table: "bundle_events")
        }

        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM track_points WHERE flightID = ?", arguments: [flightID])
            try db.execute(sql: "DELETE FROM phase_markers WHERE flightID = ?", arguments: [flightID])
            try db.execute(sql: "DELETE FROM bundle_events WHERE flightID = ?", arguments: [flightID])

            for point in trackPoints {
                try point.insert(db)
            }
            for marker in phaseMarkers {
                try marker.insert(db)
            }
            for event in events {
                try event.insert(db)
            }
        }
    }

    // MARK: - Deletion

    /// Delete all recording data for a specific flight (track points, transcripts, phase markers, bundle events).
    nonisolated func deleteFlightData(flightID: UUID) throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM track_points WHERE flightID = ?", arguments: [flightID])
            try db.execute(sql: "DELETE FROM transcript_segments WHERE flightID = ?", arguments: [flightID])
            try db.execute(sql: "DELETE FROM phase_markers WHERE flightID = ?", arguments: [flightID])
            try db.execute(sql: "DELETE FROM bundle_events WHERE flightID = ?", arguments: [flightID])
            try db.execute(sql: "DELETE FROM radio_scores WHERE flightID = ?", arguments: [flightID])
            try db.execute(sql: "DELETE FROM ab_comparison_runs WHERE flightID = ?", arguments: [flightID])
            // Retain and bump the revision counter so pre-deletion stale jobs cannot recreate deleted flight data.
            try Self.bumpTranscriptRevision(in: db, flightID: flightID)
        }
    }
}
