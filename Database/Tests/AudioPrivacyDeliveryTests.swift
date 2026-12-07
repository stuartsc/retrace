import Foundation
import Shared
import SQLCipher
import XCTest
@testable import Database

final class AudioPrivacyDeliveryTests: XCTestCase {
    private var remoteReceipt: AudioErasureRemoteReceipt {
        .init(commandSHA256:String(repeating:"a",count:64),replySHA256:String(repeating:"b",count:64),
              busy:0,log:0,checkpointed:0,walBytes:0)
    }

    func testConfirmationKeepsUnprovenLegacyTrackTextAndBindsRemotePeer() async throws {
        let database = DatabaseManager(databasePath: "file:erasure-\(UUID())?mode=memory&cache=shared")
        try await database.initialize()
        let connection = await database.getConnection()
        let db = try XCTUnwrap(connection)
        let query = AudioTranscriptionQueries(db: db)
        let click = Date(timeIntervalSince1970: 1_800_000_000)
        for (text, seconds, source) in [("beforeword", -318.0, AudioSource.system),
                                        ("secretvoicetoken", -173.0, .microphone), ("secretmactoken", -4.0, .system)] {
            _ = try await query.insertTranscription(sessionID: "disposable", text: text, startTime: click.addingTimeInterval(seconds),
                                                    endTime: click.addingTimeInterval(seconds + 1), source: source,
                                                    confidence: 0.9, words: [], audioPath: nil)
        }
        let id = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: id, clickedAt: click)
        _ = try await database.prepareAudioPrivacyMedia(id: id)
        XCTAssertEqual(try PipelineSQL.integers(db, "SELECT count(*) FROM audio_captures"), [3])
        _ = try await database.confirmAudioErasure(id: id, peer: "first-peer")
        _ = try await database.confirmAudioErasure(id: id, peer: "new-peer")
        do { try await database.noteRemoteErasure(id: id, peer: "new-peer", receipt: remoteReceipt); XCTFail("A new endpoint cannot acknowledge the old endpoint") } catch {}
        let cleaned = try await database.retireConfirmedAudioText(id: id)
        XCTAssertFalse(cleaned.transcriptPagesClean)
        XCTAssertFalse(cleaned.localCleanupComplete)
        XCTAssertFalse(cleaned.remoteReceived)
        XCTAssertEqual(try PipelineSQL.integers(db, "SELECT count(*) FROM audio_captures"), [3])
        XCTAssertEqual(try PipelineSQL.integers(db, "SELECT count(*) FROM audio_captures_fts WHERE audio_captures_fts MATCH 'secretvoicetoken OR secretmactoken'"), [2])
        XCTAssertEqual(try PipelineSQL.integers(db, "SELECT count(*) FROM audio_captures_fts WHERE audio_captures_fts MATCH 'beforeword'"), [1])
        try await database.noteRemoteErasure(id: id, peer: "first-peer", receipt: remoteReceipt)
        let done = try await database.audioPrivacyProgress(id: id)
        XCTAssertTrue(done.remoteReceived)
        do { _ = try await database.cancelAudioPrivacyHold(id: id); XCTFail("Permanent tombstones cannot be cancelled") } catch {}
        try await database.close()
    }

    func testStraddlingTextAndMediaStayPendingAndInaccessibleAcrossBothSurfaces() async throws {
        let database = DatabaseManager(databasePath: "file:overlap-\(UUID())?mode=memory&cache=shared")
        try await database.initialize()
        let connection = await database.getConnection()
        let db = try XCTUnwrap(connection)
        let query = AudioTranscriptionQueries(db: db)
        let click = Date(timeIntervalSince1970: 1_800_000_000)
        let row = try await query.insertTranscription(sessionID: "boundary", text: "word crossing the boundary",
            startTime: click.addingTimeInterval(-304), endTime: click.addingTimeInterval(-296), source: .microphone,
            confidence: 0.8, words: [], audioPath: "audio/boundary.m4a")
        let id = UUID()
        _ = try await database.holdFiveMinutesOfAudio(id: id, clickedAt: click)
        _ = try await database.prepareAudioPrivacyMedia(id: id)
        _ = try await database.confirmAudioErasure(id: id, peer: nil)
        let manifest = AudioMediaManifest(nativeStoreID: UUID(), relativePath: "audio/boundary.m4a", sha256: String(repeating: "a", count: 64),
            frameCount: 128_000, sourceRanges: [])
        do { try await database.requireAudioPrivacyAccess(to: manifest); XCTFail("A marker must not read a retained boundary file") } catch {}
        let cleaned = try await database.retireConfirmedAudioText(id: id)
        XCTAssertFalse(cleaned.transcriptPagesClean)
        XCTAssertEqual(cleaned.remainingMediaPaths, 1)
        XCTAssertEqual(try PipelineSQL.integers(db, "SELECT count(*) FROM audio_captures"), [1])
        let hidden = try await query.getContextEntry(id: row)
        XCTAssertNil(hidden)
        try await database.close()
    }
}

extension AudioPrivacyDeliveryTests {
    func testOlderRemoteWorkRemainsReachableDuringAndAfterNextHold() async throws {
        let db=DatabaseManager(databasePath:"file:multiple-\(UUID())?mode=memory&cache=shared")
        try await db.initialize()
        let old=UUID(), next=UUID(), day=Date(timeIntervalSince1970:1_800_000_000)
        _=try await db.holdFiveMinutesOfAudio(id:old,clickedAt:day)
        _=try await db.prepareAudioPrivacyMedia(id:old)
        _=try await db.confirmAudioErasure(id:old,peer:"offline")
        _=try await db.holdFiveMinutesOfAudio(id:next,clickedAt:day.addingTimeInterval(30.75))
        _=try await db.prepareAudioPrivacyMedia(id:next)
        let displayed=try await db.audioPrivacyProgress(),work=try await db.nextAudioPrivacyWork(after:nil)
        XCTAssertEqual(displayed?.interval.id,next)
        XCTAssertEqual(work?.interval.id,old)
        _=try await db.confirmAudioErasure(id:next,peer:"second")
        let first=try await db.nextAudioPrivacyWork(after:nil)
        let second=try await db.nextAudioPrivacyWork(after:first?.interval.id)
        XCTAssertEqual(Set([first?.interval.id,second?.interval.id].compactMap{$0}),Set([old,next]))
        let busy=AudioErasureRemoteReceipt(commandSHA256:String(repeating:"c",count:64),replySHA256:String(repeating:"b",count:64),
                                           busy:1,log:4,checkpointed:4,walBytes:32768)
        do { try await db.noteRemoteErasure(id:old,peer:"offline",receipt:busy); XCTFail("busy WAL must remain pending") } catch {}
        try await db.noteRemoteErasure(id:old,peer:"offline",receipt:remoteReceipt)
        let done=try await db.audioPrivacyProgress(id:old), fresh=try await db.audioPrivacyProgress(id:next)
        XCTAssertTrue(done.remoteReceived)
        XCTAssertFalse(fresh.remoteReceived)
        try await db.close()
    }
    func testPhysicalCutoffDoesNotRoundOutwardsOrAcceptUnsourcedPoint() async throws {
        let db=DatabaseManager(databasePath:"file:clock-\(UUID())?mode=memory&cache=shared")
        try await db.initialize()
        let handle=await db.getConnection(), ptr=try XCTUnwrap(handle)
        let query=AudioTranscriptionQueries(db:ptr)
        let click=Date(timeIntervalSince1970:1300.00075)
        for milliseconds in [1_000_000,1_000_001,1_299_999,1_300_000,1_300_001] {
            let t=Date(timeIntervalSince1970:Double(milliseconds)/1000)
            _=try await query.insertTranscription(sessionID:nil,text:"neighbour",startTime:t,endTime:t,source:.microphone,confidence:nil,words:[])
        }
        let id=UUID()
        _=try await db.holdFiveMinutesOfAudio(id:id,clickedAt:click)
        _=try await db.prepareAudioPrivacyMedia(id:id)
        _=try await db.confirmAudioErasure(id:id,peer:nil)
        _=try await db.retireConfirmedAudioText(id:id)
        XCTAssertEqual(try PipelineSQL.integers(ptr,"SELECT count(*) FROM audio_captures"),[5])
        try await db.close()
    }
}

extension AudioPrivacyDeliveryTests {
    func testClockStepUsesBootIndexAndKeepsUnprovableCivilText() async throws {
        let db=DatabaseManager()
        try await db.initialize()
        let pointer=await db.getConnection(),handle=try XCTUnwrap(pointer)
        let query=AudioTranscriptionQueries(db:handle)
        let click=AudioPrivacyInstant(boot:UUID(),nanos:900_000_000_000,date:Date(timeIntervalSince1970:1_800_000_000))
        let old=click.date.addingTimeInterval(-86_400)
        let path="audio/shifted.m4a"
        let row=try await query.insertTranscription(sessionID:nil,text:"clockshift",startTime:old,endTime:old.addingTimeInterval(1),
            source:.microphone,confidence:nil,words:[],audioPath:path)
        let source=LiveAudioSampleIdentity(recordingGeneration:UUID(),continuityID:UUID(),startSample:0,sampleCount:16_000,sampleRate:16_000,approximateOrigin:old)
        let manifest=AudioMediaManifest(nativeStoreID:UUID(),relativePath:path,sha256:String(repeating:"c",count:64),frameCount:16_000,
            sourceRanges:[.init(source:source,batchStartSample:0)],privacySampleMap:.init(boot:click.boot,
                packets:[.init(frame:0,count:16_000,nanos:799_000_000_000,uncertainty:0)]))
        try await db.registerAudioPrivacyClock(manifest)
        let id=UUID()
        _=try await db.holdFiveMinutesOfAudio(id:id,clickedAt:click.date,clock:click)
        _=try await db.prepareAudioPrivacyMedia(id:id)
        _=try await db.confirmAudioErasure(id:id,peer:nil)
        let pending=try await db.pendingPrivacyMedia(id,after:nil)
        XCTAssertEqual(pending.map(\.original),[path])
        let hidden=try await query.getContextEntry(id:row)
        XCTAssertNil(hidden)
        do { try await db.requireAudioPrivacyAccess(to:manifest); XCTFail("Clock-stepped file leaked") } catch {}
        _=try await db.retireConfirmedAudioText(id:id)
        XCTAssertEqual(try PipelineSQL.integers(handle,"SELECT count(*) FROM audio_captures WHERE id=?",[.integer(row)]),[1])
        try await db.close()
    }

    func testLocalCompletionNeedsEachIndependentReceiptAndCheckedCheckpoint() async throws {
        let db=DatabaseManager()
        try await db.initialize()
        let id=UUID()
        _=try await db.holdFiveMinutesOfAudio(id:id,clickedAt:Date(timeIntervalSince1970:1_800_000_000))
        _=try await db.prepareAudioPrivacyMedia(id:id)
        _=try await db.confirmAudioErasure(id:id,peer:"offline")
        _=try await db.retireConfirmedAudioText(id:id)
        for part in AudioErasureLocalPart.allCases where part != .stagedAudio {
            try await db.noteLocalErasurePart(part,id:id,check:"private fixture owner receipt")
        }
        do { _=try await db.finishLocalAudioErasure(id:id);XCTFail("Unverified staged media must block completion") } catch {}
        try await db.noteLocalErasurePart(.stagedAudio,id:id,check:"empty private staging fixture")
        let complete=try await db.finishLocalAudioErasure(id:id)
        XCTAssertTrue(complete.localCleanupComplete)
        XCTAssertFalse(complete.remoteReceived)
        try await db.close()
    }
}
