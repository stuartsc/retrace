import CryptoKit
import Darwin
import Database
import Foundation
import Shared
import Storage

extension ServiceContainer {
    /// Each scope supplies its own positive receipt. A busy catalogue, old runtime file, unavailable
    /// capture map or held reader leaves that scope pending while independent stores continue.
    func reconcileAudioPrivacyStores(_ current: AudioPrivacyProgress, root: URL, clock: AudioPrivacyInstant?) async {
        let id=current.interval.id
        func note(_ part: AudioErasureLocalPart,_ result: String) async {
            try? await database.noteLocalErasurePart(part,id:id,check:result)
        }
        if !current.verifiedLocalParts.contains(.stagedAudio) {
            let writer = AudioSegmentWriter(storageRoot: root)
            var blankChecked = false
            do {
                try await writer.erasePendingBlankIntervals(from: current.interval.start,
                    to: current.interval.clickedAt, clock: clock, interval: id) { file in
                    guard let clock else { throw AudioPrivacyIntervalError.conflict }
                    let media = try await self.registeredAudioReader()
                    try await media.reconcileStagedBlank(file, interval: id, click: clock, database: self.database)
                }
                blankChecked = true
            } catch {}
            do {
                let pending = try await writer.stagedRecoveryRecordingsForErasurePage()
                var recoveryChecked = !pending.incomplete
                for recording in pending.ready {
                    try Task.checkCancellation()
                    do {
                        guard let clock else { throw AudioPrivacyIntervalError.conflict }
                        let media = try registeredAudioReader()
                        if try await media.reconcileStagedRecovery(recording, interval: id, click: clock, database: database) {
                            try await writer.finishRecoveryRecording(recording)
                        }
                    } catch is CancellationError { throw CancellationError() }
                    catch { recoveryChecked = false }
                }
                if blankChecked, recoveryChecked {
                    await note(.stagedAudio, "blank, AAC and recovery PCM staging checked after capture drained")
                }
            } catch {}
        }
        guard let clock else { return }
        guard let progress = try? await database.audioPrivacyProgress(id: id), progress.verifiedLocalParts.contains(.stagedAudio) else { return }
        let covered = progress.interval.mediaCoverageReady && progress.remainingMediaPaths == 0
        let ranges: [NativeAudioSampleRange]
        do {
            var collected: [NativeAudioSampleRange]=[], cursor: Int64=0
            while collected.count<4096 {
                let rows=try await database.erasedSourceSamples(id,after:cursor)
                collected += rows.map(\.1)
                guard let last=rows.last else { break }
                cursor=last.0
                if rows.count<128 { break }
            }
            guard collected.count<4096 else { return }
            ranges=collected
        } catch { return }
        guard let markers=try? timelineMarkers() else { return }
        if covered, !current.verifiedLocalParts.contains(.recordingFiles) {
            do {
                let receipt=try await AudioPrivacyFileAudit.recordings(root:root,click:clock,markers:markers)
                await note(.recordingFiles,receipt)
            } catch {}
        }
        if !current.verifiedLocalParts.contains(.context) {
            do {
                if try await markers.cleanConfirmedAudio(current.interval,ranges:ranges), covered {
                    await note(.context,"context.db source-checked spoken observations, proposals, range revisions, receipts, WAL")
                }
            } catch {}
        }
        if !current.verifiedLocalParts.contains(.speakerCatalogue) || !current.verifiedLocalParts.contains(.companionFiles) {
            do {
                let store=try await database.activityStoreID()
                let companion=root.appendingPathComponent("context/companion",isDirectory:true)
                let catalogue=companion.appendingPathComponent("delivery/delivery.db")
                let hasCatalog=try AudioPrivacyFileAudit.exists(catalogue,regular:true)
                if hasCatalog {
                    let index=CompanionDeliveryDatabase(databasePath:catalogue.path,nativeStoreID:store)
                    do {
                        try await index.initialize()
                        if !current.verifiedLocalParts.contains(.speakerCatalogue),
                           try await index.cleanConfirmedAudio(current.interval,ranges:ranges), covered {
                            await note(.speakerCatalogue,"delivery.db requests, results, exact wording, voice links, secure FTS and WAL verified")
                        }
                        if !current.verifiedLocalParts.contains(.companionFiles) {
                            let result=try await AudioPrivacyFileAudit.companion(root:companion,store:store,interval:current.interval,index:index)
                            if covered { await note(.companionFiles,result) }
                        }
                        try await index.close()
                    } catch { try? await index.close(); throw error }
                } else {
                    if covered { await note(.speakerCatalogue,"catalogue absent in bound native storage root") }
                    let result=try await AudioPrivacyFileAudit.companion(root:companion,store:store,interval:current.interval,index:nil)
                    if covered { await note(.companionFiles,result) }
                }
            } catch {}
        }
        if !current.localCleanupComplete { _ = try? await database.finishLocalAudioErasure(id:id) }
    }
}

private enum AudioPrivacyFileAudit {
    static func exists(_ path: URL, regular: Bool) throws -> Bool {
        var f=stat()
        guard lstat(path.path,&f)==0 else { if errno==ENOENT { return false }; throw CompanionError.unsafeStorage }
        guard f.st_uid==geteuid(), f.st_mode & S_IFMT == (regular ? S_IFREG : S_IFDIR), !regular || f.st_nlink==1 else {
            throw CompanionError.unsafeStorage
        }
        return true
    }

    static func recordings(root: URL,click: AudioPrivacyInstant,markers:TimelineMarkerService) async throws -> String {
        let audio=root.appendingPathComponent("audio",isDirectory:true)
        guard try exists(audio,regular:false) else { return "no managed audio directory" }
        var seen=0, hash=SHA256(), folders=[audio]
        while let directory=folders.popLast() {
            try Task.checkCancellation()
            guard folders.count<8192 else { throw CompanionError.capacityExceeded }
            for name in try FileManager.default.contentsOfDirectory(atPath:directory.path).sorted() {
                seen+=1
                guard seen<=32_768 else { throw CompanionError.capacityExceeded }
                let item=directory.appendingPathComponent(name)
                var info=stat()
                guard lstat(item.path,&info)==0, info.st_uid==geteuid() else { throw CompanionError.unsafeStorage }
                if info.st_mode & S_IFMT == S_IFDIR {
                    // The staged-audio owner has a separate durable component and validates its own journal.
                    if [".retrace-blank-staging", ".retrace-pcm-staging"].contains(name), directory==audio { continue }
                    guard !name.hasPrefix("."), item.pathComponents.count-audio.pathComponents.count<=3 else { throw CompanionError.unsafeStorage }
                    folders.append(item); continue
                }
                let relative=String(item.path.dropFirst(root.path.count+1))
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink==1,
                      item.pathExtension=="m4a" || AudioRecoveryPath.isRecording(relative) else {
                    throw CompanionError.unsafeStorage
                }
                guard let manifest=try await markers.audioManifest(relativePath:relative),
                      let map=manifest.privacySampleMap,
                      let cut=map.frames(in:(click.nanos-300_000_000_000)..<click.nanos,boot:click.boot,frameCount:manifest.frameCount),
                      cut.isEmpty, try MarkerAudioMediaService.digest(relativePath:relative,root:root)==manifest.sha256 else {
                    throw CompanionDeliveryDatabaseError.cleanupPending
                }
                hash.update(data:Data((relative+"|"+manifest.sha256+"\n").utf8))
            }
        }
        return hash.finalize().map { String(format:"%02x",$0) }.joined()
    }

    static func companion(root:URL,store:UUID,interval:AudioPrivacyInterval,index:CompanionDeliveryDatabase?) async throws -> String {
        guard try exists(root,regular:false) else { return "no managed companion directory" }
        var seen=0, hash=SHA256()
        for area in try FileManager.default.contentsOfDirectory(atPath:root.path).sorted() {
            let location=root.appendingPathComponent(area)
            guard ["delivery","execution-routing","speaker-corrections"].contains(area),try exists(location,regular:false) else { throw CompanionError.unsafeStorage }
            let spool=CompanionSpool(root:location,nativeStoreID:store)
            let lock=try spool.acquire(); defer { Darwin.close(lock) }
            for folder in try FileManager.default.contentsOfDirectory(atPath:location.path).sorted() {
                let entry=location.appendingPathComponent(folder)
                if folder=="owner.lock" { continue }
                if folder=="native-store" {
                    guard try spool.read(entry,limit:64)==Data(store.uuidString.utf8) else { throw CompanionError.nativeStoreMismatch }
                    continue
                }
                if area=="delivery",["delivery.db","delivery.db-wal","delivery.db-shm"].contains(folder) {
                    guard index != nil else { throw CompanionError.unsafeStorage }
                    continue
                }
                let known=["requests","objects","results","receipts","request-archive","execution-results","routing-receipts",
                           "assignments","audio-jobs","audio-results"]
                guard known.contains(folder),try exists(entry,regular:false) else { throw CompanionError.unsafeStorage }
                for name in try FileManager.default.contentsOfDirectory(atPath:entry.path).sorted() {
                    try Task.checkCancellation(); seen+=1
                    guard seen<=8192 else { throw CompanionError.capacityExceeded }
                    let item=entry.appendingPathComponent(name)
                    guard try exists(item,regular:true), name.hasSuffix(".json") else { throw CompanionDeliveryDatabaseError.cleanupPending }
                    let job=String(name.dropLast(5));try CompanionBounds.digest(job)
                    guard let index, ["requests","results","request-archive","execution-results"].contains(folder), area != "speaker-corrections" else {
                        throw CompanionDeliveryDatabaseError.cleanupPending
                    }
                    let data=try spool.read(item,limit:2*1024*1024)
                    if try await index.erasureRetiredJob(job) {
                        if folder=="requests" || folder=="request-archive" {
                            guard CompanionWire.digest(data)==job else { throw CompanionError.conflictingPublication }
                        } else {
                            let result=try CompanionWire.decode(CompanionResult.self,data:data,limit:2*1024*1024)
                            guard result.jobID==job,result.sourceStoreID==store else { throw CompanionError.conflictingPublication }
                        }
                        guard Darwin.unlink(item.path)==0 else { throw CompanionError.unsafeStorage }
                        let descriptor=Darwin.open(entry.path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                        guard descriptor>=0 else { throw CompanionError.unsafeStorage }
                        let ok=fsync(descriptor); Darwin.close(descriptor)
                        guard ok==0 else { throw CompanionError.unsafeStorage }
                    } else {
                        guard let record=try await index.record(jobID:job,includeResult:true) else { throw CompanionDeliveryDatabaseError.cleanupPending }
                        let req=try CompanionWire.decode(CompanionJobRequest.self,data:record.requestPayload,limit:768*1024)
                        guard !req.touchesErasure(from:interval.start,to:interval.clickedAt),
                              data==record.requestPayload || data==record.resultPayload else { throw CompanionDeliveryDatabaseError.cleanupPending }
                        hash.update(data:Data((area+"/"+folder+"/"+job+"\n").utf8))
                    }
                }
            }
        }
        return hash.finalize().map { String(format:"%02x",$0) }.joined()
    }
}
