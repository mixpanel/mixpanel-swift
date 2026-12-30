//
//  MixpanelPersistence.swift
//  Mixpanel
//
//  Created by ZIHE JIA on 7/9/21.
//  Copyright © 2021 Mixpanel. All rights reserved.
//

import Foundation

enum LegacyArchiveType: String {
    case events
    case people
    case groups
    case properties
    case optOutStatus
}

enum PersistenceType: String, CaseIterable {
    case events
    case people
    case groups
}

struct PersistenceConstant {
    static let unIdentifiedFlag = true
}

struct StoredIdentity {
    let distinctID: String
    let peopleDistinctID: String?
    let anonymousId: String?
    let userId: String?
    let alias: String?
    let hadPersistedDistinctId: Bool?
    // Only set on a hierarchical groups project
    var companyId: String? = nil
}

struct MixpanelUserDefaultsKeys {
    static let suiteName = "Mixpanel"
    static let prefix = "mixpanel"
    static let optOutStatus = "OptOutStatus"
    static let optOutLastRowIds = "OptOutLastRowIds"
    static let timedEvents = "timedEvents"
    static let superProperties = "superProperties"
    static let distinctID = "MPDistinctID"
    static let peopleDistinctID = "MPPeopleDistinctID"
    static let anonymousId = "MPAnonymousId"
    static let userID = "MPUserId"
    static let companyID = "MPCompanyId"
    static let alias = "MPAlias"
    static let hadPersistedDistinctId = "MPHadPersistedDistinctId"
    static let flagsPersistence = "MPFlagsPersistence"
}

/// On-disk persistence blob for the most recent successful `/flags/` response.
///
/// Stores the **raw response JSON string** (not parsed variants) so that the network parser
/// stays the single source of truth. Pending first-time events ride along for free, and
/// shape changes self-heal — a parse failure on read just clears the blob and the next
/// successful fetch overwrites with the current shape.
struct FlagsPersistenceBlob {
    /// Time the blob was originally written.
    let persistedAt: Date
    /// The distinctId the variants in `response` were evaluated under. Validated on read so a
    /// freshly-identified user can't be served the prior user's variants.
    let distinctId: String
    /// Raw JSON string returned by the `/flags/` endpoint. Re-parsed on read.
    let response: String

    func toDictionary() -> [String: Any] {
        return [
            "persistedAt": Int64(persistedAt.timeIntervalSince1970 * 1000),
            "distinctId": distinctId,
            "response": response,
        ]
    }

    static func from(dictionary: [String: Any]) -> FlagsPersistenceBlob? {
        guard
            let persistedAtMillis = dictionary["persistedAt"] as? Int64
                ?? (dictionary["persistedAt"] as? NSNumber).map({ $0.int64Value }),
            let distinctId = dictionary["distinctId"] as? String,
            let response = dictionary["response"] as? String
        else { return nil }
        return FlagsPersistenceBlob(
            persistedAt: Date(timeIntervalSince1970: TimeInterval(persistedAtMillis) / 1000.0),
            distinctId: distinctId,
            response: response
        )
    }
}

class MixpanelPersistence {

    let instanceName: String
    let mpdb: MPDB
    private static let archivedClasses = [
        NSArray.self, NSDictionary.self, NSSet.self, NSString.self, NSDate.self, NSURL.self,
        NSNumber.self, NSNull.self,
    ]

    init(instanceName: String) {
        self.instanceName = instanceName
        mpdb = MPDB.init(token: instanceName)
    }

    deinit {
        mpdb.close()
    }

    func closeDB() {
        mpdb.close()
    }

    func saveEntity(_ entity: InternalProperties, type: PersistenceType, flag: Bool = false) {
        if let data = JSONHandler.serializeJSONObject(entity) {
            mpdb.insertRow(type, data: data, flag: flag)
        }
    }

    func saveEntities(_ entities: Queue, type: PersistenceType, flag: Bool = false) {
        for entity in entities {
            // Keep the flag so migrated anonymous people rows stay unidentified; `reset()` and
            // `identifyPeople` tell rows apart by it.
            saveEntity(entity, type: type, flag: flag)
        }
    }

    func loadEntitiesInBatch(
        type: PersistenceType, batchSize: Int = Int.max, flag: Bool = false
    ) -> [InternalProperties] {
        let entities = mpdb.readRows(type, numRows: batchSize, flag: flag)
        // Only identified people rows are backfilled, and only when `$distinct_id` is missing.
        // Unidentified rows have no owner yet; `identifyPeople` stamps them when one is known.
        if type == PersistenceType.people && flag != PersistenceConstant.unIdentifiedFlag {
            let distinctId = MixpanelPersistence.loadIdentity(instanceName: instanceName).distinctID
            return entities.map { entityWithDistinctId($0, distinctId: distinctId) }
        }
        return entities
    }

    /// Identified rows get `$distinct_id` when they become identified: at enqueue, or in
    /// `identifyPeople` for rows queued before identify. Only fill it in when missing, for rows
    /// written by older SDK versions or migrated from legacy archives. An existing id is never
    /// overwritten, so an identity change before the flush can't misattribute a row.
    private func entityWithDistinctId(_ entity: InternalProperties, distinctId: String)
        -> InternalProperties
    {
        guard entity["$distinct_id"] == nil else {
            return entity
        }
        var result = entity
        result["$distinct_id"] = distinctId
        return result
    }

    func removeEntitiesInBatch(type: PersistenceType, ids: [Int32]) {
        mpdb.deleteRows(type, ids: ids)
    }

    /// Writes `distinctId` into every people row queued before identify and marks the rows as
    /// identified, so they stay attributed to this user even if the identity changes again
    /// before the next flush. Works in pages so a large anonymous queue is never fully in memory.
    func identifyPeople(distinctId: String) {
        let pageSize = APIConstants.maxBatchSize
        while true {
            let rows = mpdb.readRows(.people, numRows: pageSize, flag: PersistenceConstant.unIdentifiedFlag)
            if rows.isEmpty {
                return
            }
            var updated = 0
            // Without a transaction the updates would autocommit and the commit below would fail,
            // so stop here and leave the rows unidentified.
            guard mpdb.beginTransaction() else {
                return
            }
            for row in rows {
                var entity = row
                guard let id = entity.removeValue(forKey: "id") as? Int32 else {
                    continue
                }
                entity["$distinct_id"] = distinctId
                guard let data = JSONHandler.serializeJSONObject(entity) else {
                    MixpanelLogger.warn(message: "Could not re-serialize people row \(id); leaving it unidentified")
                    continue
                }
                if mpdb.updateRow(.people, id: id, data: data, flag: !PersistenceConstant.unIdentifiedFlag) {
                    updated += 1
                }
            }
            // Continue only after a committed page that made real progress. Otherwise the same rows
            // would be read again, looping forever on a persistent write failure.
            guard mpdb.commitTransaction(), updated > 0 else {
                return
            }
        }
    }

    /// Moves hierarchical groups user profile updates queued before identify to the groups queue,
    /// as updates to `userId`'s `$user_id` group profile in `companyId`, in the order they were
    /// made. Other people rows queued before identify are left to `identifyPeople`. Works in pages,
    /// like `identifyPeople`, so a large queue is never fully in memory.
    func identifyHierarchicalGroupsPeople(userId: String, companyId: String) {
        let pageSize = APIConstants.maxBatchSize
        // Rows left in place stay ahead of the unread ones, so skip past them on the next read
        var skipped = 0
        while true {
            let rows = mpdb.readRows(
                .people, numRows: pageSize, flag: PersistenceConstant.unIdentifiedFlag, offset: skipped)
            if rows.isEmpty {
                return
            }
            var ids: [Int32] = []
            var updates: [InternalProperties] = []
            for row in rows {
                var entity = row
                guard let id = entity.removeValue(forKey: "id") as? Int32,
                    entity["$group_key"] as? String == userIdKey,
                    entity["$group_id"] == nil
                else {
                    skipped += 1
                    continue
                }
                entity["$group_id"] = userId
                entity[companyIdKey] = companyId
                ids.append(id)
                updates.append(entity)
            }
            if ids.isEmpty {
                continue
            }
            // Move each page in one transaction so an update is never sent twice or lost. Continue
            // only after a committed page, so a persistent failure can't loop forever.
            guard mpdb.beginTransaction() else {
                return
            }
            saveEntities(updates, type: .groups)
            mpdb.deleteRows(.people, ids: ids)
            guard mpdb.commitTransaction() else {
                return
            }
        }
    }

    /// Drops people rows queued before identify. Their target identity was never known, so they
    /// can't be attributed after a reset.
    func removeUnidentifiedPeople() {
        mpdb.deleteRows(.people, flag: PersistenceConstant.unIdentifiedFlag)
    }

    private var optOutLastRowIdsKey: String {
        return "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-\(MixpanelUserDefaultsKeys.optOutLastRowIds)"
    }

    /// Marks everything queued now to be deleted by `removeDataMarkedAtOptOut`. The mark is
    /// persisted, so the data is still deleted if the app is killed before that.
    func markQueuedDataAtOptOut() {
        var lastRowIds: [String: Int] = [:]
        for type in PersistenceType.allCases {
            lastRowIds[type.rawValue] = Int(mpdb.lastRowId(type))
        }
        UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName)?
            .set(lastRowIds, forKey: optOutLastRowIdsKey)
    }

    /// On a hierarchical groups project, a user profile is a group profile keyed by `$user_id`.
    private func isUserProfileDelete(_ row: InternalProperties) -> Bool {
        let groupKey = row["$group_key"] as? String
        return row["$delete"] != nil && (groupKey == nil || groupKey == userIdKey)
    }

    /// Deletes the marked data that is still unsent, except the `$delete` of a user profile, which
    /// later flushes retry. Data queued after the mark, once the user has opted in again, is
    /// kept.
    func removeDataMarkedAtOptOut() {
        let defaults = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName)
        guard let lastRowIds = defaults?.dictionary(forKey: optOutLastRowIdsKey) as? [String: Int] else {
            return
        }
        for type in PersistenceType.allCases {
            let lastRowId = lastRowIds[type.rawValue] ?? 0
            // Works in pages, like `identifyPeople`. Kept rows stay ahead of the unread ones.
            var kept = 0
            while true {
                let rows = mpdb.readRows(type, numRows: APIConstants.maxBatchSize, offset: kept)
                if rows.isEmpty {
                    break
                }
                let ids = rows.filter { !isUserProfileDelete($0) }
                    .compactMap { $0["id"] as? Int32 }
                    .filter { $0 <= lastRowId }
                if !ids.isEmpty {
                    mpdb.deleteRows(type, ids: ids)
                }
                kept += rows.count - ids.count
            }
        }
        defaults?.removeObject(forKey: optOutLastRowIdsKey)
    }

    static func saveOptOutStatusFlag(value: Bool, instanceName: String) {
        guard let defaults = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName) else {
            return
        }
        let prefix = "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-"
        defaults.setValue(value, forKey: "\(prefix)\(MixpanelUserDefaultsKeys.optOutStatus)")
        defaults.synchronize()
    }

    static func loadOptOutStatusFlag(instanceName: String) -> Bool? {
        guard let defaults = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName) else {
            return nil
        }
        let prefix = "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-"
        return defaults.object(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.optOutStatus)") as? Bool
    }

    static func saveTimedEvents(timedEvents: InternalProperties, instanceName: String) {
        guard let defaults = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName) else {
            return
        }
        let prefix = "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-"
        do {
            let timedEventsData = try NSKeyedArchiver.archivedData(
                withRootObject: timedEvents, requiringSecureCoding: false)
            defaults.set(timedEventsData, forKey: "\(prefix)\(MixpanelUserDefaultsKeys.timedEvents)")
            defaults.synchronize()
        } catch {
            MixpanelLogger.warn(message: "Failed to archive timed events")
        }
    }

    static func loadTimedEvents(instanceName: String) -> InternalProperties {
        guard let defaults = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName) else {
            return InternalProperties()
        }
        let prefix = "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-"
        guard
            let timedEventsData = defaults.data(
                forKey: "\(prefix)\(MixpanelUserDefaultsKeys.timedEvents)")
        else {
            return InternalProperties()
        }
        do {
            return try NSKeyedUnarchiver.unarchivedObject(
                ofClasses: archivedClasses, from: timedEventsData) as? InternalProperties
                ?? InternalProperties()
        } catch {
            MixpanelLogger.warn(message: "Failed to unarchive timed events")
            return InternalProperties()
        }
    }

    static func saveSuperProperties(superProperties: InternalProperties, instanceName: String) {
        guard let defaults = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName) else {
            return
        }
        let prefix = "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-"
        do {
            let superPropertiesData = try NSKeyedArchiver.archivedData(
                withRootObject: superProperties, requiringSecureCoding: false)
            defaults.set(
                superPropertiesData, forKey: "\(prefix)\(MixpanelUserDefaultsKeys.superProperties)")
            defaults.synchronize()
        } catch {
            MixpanelLogger.warn(message: "Failed to archive super properties")
        }
    }

    static func loadSuperProperties(instanceName: String) -> InternalProperties {
        guard let defaults = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName) else {
            return InternalProperties()
        }
        let prefix = "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-"
        guard
            let superPropertiesData = defaults.data(
                forKey: "\(prefix)\(MixpanelUserDefaultsKeys.superProperties)")
        else {
            return InternalProperties()
        }
        do {
            return try NSKeyedUnarchiver.unarchivedObject(
                ofClasses: archivedClasses, from: superPropertiesData) as? InternalProperties
                ?? InternalProperties()
        } catch {
            MixpanelLogger.warn(message: "Failed to unarchive super properties")
            return InternalProperties()
        }
    }

    // -- Feature Flag Variant Persistence --
    // Wire format: a JSON-serialized dictionary stored under a single per-instance key in the
    // shared "Mixpanel" UserDefaults suite. See `FlagsPersistenceBlob` for layout.

    static func saveFlagsPersistence(_ blob: FlagsPersistenceBlob, instanceName: String) {
        guard let defaults = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName) else {
            return
        }
        let prefix = "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-"
        do {
            let data = try JSONSerialization.data(withJSONObject: blob.toDictionary(), options: [])
            defaults.set(data, forKey: "\(prefix)\(MixpanelUserDefaultsKeys.flagsPersistence)")
        } catch {
            MixpanelLogger.warn(message: "Failed to serialize flags persistence blob: \(error)")
        }
    }

    /// Reads and validates the persisted flags blob.
    ///
    /// Returns `nil` when nothing is persisted or the blob is unparseable. **Self-healing:**
    /// malformed blobs are deleted as a side effect so the next successful fetch overwrites
    /// with the current shape — no version field needed.
    ///
    /// distinctId and TTL validation are intentionally left to the caller (the manager) so
    /// the persistence layer stays format-only and the manager can apply its own policy.
    static func loadFlagsPersistence(instanceName: String) -> FlagsPersistenceBlob? {
        guard let defaults = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName) else {
            return nil
        }
        let prefix = "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-"
        let key = "\(prefix)\(MixpanelUserDefaultsKeys.flagsPersistence)"
        guard let data = defaults.data(forKey: key) else {
            return nil
        }
        do {
            let parsed = try JSONSerialization.jsonObject(with: data, options: [])
            guard let dict = parsed as? [String: Any],
                let blob = FlagsPersistenceBlob.from(dictionary: dict)
            else {
                MixpanelLogger.warn(message: "Persisted flags blob has unexpected shape; clearing.")
                defaults.removeObject(forKey: key)
                return nil
            }
            return blob
        } catch {
            MixpanelLogger.warn(message: "Failed to parse persisted flags blob; clearing. \(error)")
            defaults.removeObject(forKey: key)
            return nil
        }
    }

    static func deleteFlagsPersistence(instanceName: String) {
        guard let defaults = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName) else {
            return
        }
        let prefix = "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-"
        defaults.removeObject(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.flagsPersistence)")
    }

    static func saveIdentity(_ storedIdentity: StoredIdentity, instanceName: String) {
        guard let defaults = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName) else {
            return
        }
        let prefix = "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-"
        defaults.set(
            storedIdentity.distinctID, forKey: "\(prefix)\(MixpanelUserDefaultsKeys.distinctID)")
        defaults.set(
            storedIdentity.peopleDistinctID,
            forKey: "\(prefix)\(MixpanelUserDefaultsKeys.peopleDistinctID)")
        defaults.set(
            storedIdentity.anonymousId, forKey: "\(prefix)\(MixpanelUserDefaultsKeys.anonymousId)")
        defaults.set(storedIdentity.userId, forKey: "\(prefix)\(MixpanelUserDefaultsKeys.userID)")
        defaults.set(storedIdentity.companyId, forKey: "\(prefix)\(MixpanelUserDefaultsKeys.companyID)")
        defaults.set(storedIdentity.alias, forKey: "\(prefix)\(MixpanelUserDefaultsKeys.alias)")
        defaults.set(
            storedIdentity.hadPersistedDistinctId,
            forKey: "\(prefix)\(MixpanelUserDefaultsKeys.hadPersistedDistinctId)")
        defaults.synchronize()
    }

    static func loadIdentity(instanceName: String) -> StoredIdentity {
        guard let defaults = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName) else {
            return StoredIdentity.init(
                distinctID: "",
                peopleDistinctID: nil,
                anonymousId: nil,
                userId: nil,
                alias: nil,
                hadPersistedDistinctId: nil)
        }
        let prefix = "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-"
        return StoredIdentity.init(
            distinctID: defaults.string(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.distinctID)") ?? "",
            peopleDistinctID: defaults.string(
                forKey: "\(prefix)\(MixpanelUserDefaultsKeys.peopleDistinctID)"),
            anonymousId: defaults.string(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.anonymousId)"),
            userId: defaults.string(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.userID)"),
            alias: defaults.string(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.alias)"),
            hadPersistedDistinctId: defaults.bool(
                forKey: "\(prefix)\(MixpanelUserDefaultsKeys.hadPersistedDistinctId)"),
            companyId: defaults.string(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.companyID)"))
    }

    /// Clears the identity, super properties, timed events and flag cache stored by `reset()`.
    /// The opt-out status is not cleared.
    static func deleteMPUserDefaultsData(instanceName: String) {
        guard let defaults = UserDefaults(suiteName: MixpanelUserDefaultsKeys.suiteName) else {
            return
        }
        let prefix = "\(MixpanelUserDefaultsKeys.prefix)-\(instanceName)-"
        defaults.removeObject(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.distinctID)")
        defaults.removeObject(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.peopleDistinctID)")
        defaults.removeObject(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.anonymousId)")
        defaults.removeObject(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.userID)")
        defaults.removeObject(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.companyID)")
        defaults.removeObject(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.alias)")
        defaults.removeObject(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.hadPersistedDistinctId)")
        defaults.removeObject(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.timedEvents)")
        defaults.removeObject(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.superProperties)")
        defaults.removeObject(forKey: "\(prefix)\(MixpanelUserDefaultsKeys.flagsPersistence)")
        defaults.synchronize()
    }

    // code for unarchiving from legacy archive files and migrating to SQLite / NSUserDefaults persistence
    func migrate() {
        if !needMigration() {
            return
        }
        let (
            eventsQueue,
            peopleQueue,
            groupsQueue,
            superProperties,
            timedEvents,
            distinctId,
            anonymousId,
            userId,
            alias,
            hadPersistedDistinctId,
            peopleDistinctId,
            peopleUnidentifiedQueue,
            optOutStatus
        ) = unarchiveFromLegacy()
        saveEntities(eventsQueue, type: PersistenceType.events)
        saveEntities(
            peopleUnidentifiedQueue, type: PersistenceType.people,
            flag: PersistenceConstant.unIdentifiedFlag)
        saveEntities(peopleQueue, type: PersistenceType.people)
        saveEntities(groupsQueue, type: PersistenceType.groups)
        MixpanelPersistence.saveSuperProperties(
            superProperties: superProperties, instanceName: instanceName)
        MixpanelPersistence.saveTimedEvents(timedEvents: timedEvents, instanceName: instanceName)
        MixpanelPersistence.saveIdentity(
            StoredIdentity.init(
                distinctID: distinctId,
                peopleDistinctID: peopleDistinctId,
                anonymousId: anonymousId,
                userId: userId,
                alias: alias,
                hadPersistedDistinctId: hadPersistedDistinctId), instanceName: instanceName)
        if let optOutFlag = optOutStatus {
            MixpanelPersistence.saveOptOutStatusFlag(value: optOutFlag, instanceName: instanceName)
        }
        return
    }

    private func filePathWithType(_ type: String) -> String? {
        let filename = "mixpanel-\(instanceName)-\(type)"
        let manager = FileManager.default

        #if os(iOS)
        let url = manager.urls(for: .libraryDirectory, in: .userDomainMask).last
        #else
        let url = manager.urls(for: .cachesDirectory, in: .userDomainMask).last
        #endif  // os(iOS)
        guard let urlUnwrapped = url?.appendingPathComponent(filename).path else {
            return nil
        }

        return urlUnwrapped
    }

    private func unarchiveFromLegacy() -> (
        eventsQueue: Queue,
        peopleQueue: Queue,
        groupsQueue: Queue,
        superProperties: InternalProperties,
        timedEvents: InternalProperties,
        distinctId: String,
        anonymousId: String?,
        userId: String?,
        alias: String?,
        hadPersistedDistinctId: Bool?,
        peopleDistinctId: String?,
        peopleUnidentifiedQueue: Queue,
        optOutStatus: Bool?
    ) {
        let eventsQueue = unarchiveEvents()
        let peopleQueue = unarchivePeople()
        let groupsQueue = unarchiveGroups()
        let optOutStatus = unarchiveOptOutStatus()

        let (
            superProperties,
            timedEvents,
            distinctId,
            anonymousId,
            userId,
            alias,
            hadPersistedDistinctId,
            peopleDistinctId,
            peopleUnidentifiedQueue
        ) = unarchiveProperties()

        if let eventsFile = filePathWithType(PersistenceType.events.rawValue) {
            removeArchivedFile(atPath: eventsFile)
        }
        if let peopleFile = filePathWithType(PersistenceType.people.rawValue) {
            removeArchivedFile(atPath: peopleFile)
        }
        if let groupsFile = filePathWithType(PersistenceType.groups.rawValue) {
            removeArchivedFile(atPath: groupsFile)
        }
        if let propsFile = filePathWithType("properties") {
            removeArchivedFile(atPath: propsFile)
        }
        if let optOutFile = filePathWithType("optOutStatus") {
            removeArchivedFile(atPath: optOutFile)
        }

        return (
            eventsQueue,
            peopleQueue,
            groupsQueue,
            superProperties,
            timedEvents,
            distinctId,
            anonymousId,
            userId,
            alias,
            hadPersistedDistinctId,
            peopleDistinctId,
            peopleUnidentifiedQueue,
            optOutStatus
        )
    }

    private func unarchiveWithFilePath(_ filePath: String) -> Any? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)),
            let unarchivedData = try? NSKeyedUnarchiver.unarchivedObject(
                ofClasses: MixpanelPersistence.archivedClasses, from: data)
        else {
            MixpanelLogger.info(message: "Unable to read file at path: \(filePath)")
            removeArchivedFile(atPath: filePath)
            return nil
        }
        return unarchivedData
    }

    private func removeArchivedFile(atPath filePath: String) {
        do {
            try FileManager.default.removeItem(atPath: filePath)
        } catch let err {
            MixpanelLogger.info(message: "Unable to remove file at path: \(filePath), error: \(err)")
        }
    }

    private func unarchiveEvents() -> Queue {
        let data = unarchiveWithType(PersistenceType.events.rawValue)
        return data as? Queue ?? []
    }

    private func unarchivePeople() -> Queue {
        let data = unarchiveWithType(PersistenceType.people.rawValue)
        return data as? Queue ?? []
    }

    private func unarchiveGroups() -> Queue {
        let data = unarchiveWithType(PersistenceType.groups.rawValue)
        return data as? Queue ?? []
    }

    private func unarchiveOptOutStatus() -> Bool? {
        return unarchiveWithType("optOutStatus") as? Bool
    }

    private func unarchiveProperties() -> (
        InternalProperties,
        InternalProperties,
        String,
        String?,
        String?,
        String?,
        Bool?,
        String?,
        Queue
    ) {
        let properties = unarchiveWithType("properties") as? InternalProperties
        let superProperties =
            properties?["superProperties"] as? InternalProperties ?? InternalProperties()
        let timedEvents =
            properties?["timedEvents"] as? InternalProperties ?? InternalProperties()
        let distinctId =
            properties?["distinctId"] as? String ?? ""
        let anonymousId =
            properties?["anonymousId"] as? String ?? nil
        let userId =
            properties?["userId"] as? String ?? nil
        let alias =
            properties?["alias"] as? String ?? nil
        let hadPersistedDistinctId =
            properties?["hadPersistedDistinctId"] as? Bool ?? nil
        let peopleDistinctId =
            properties?["peopleDistinctId"] as? String ?? nil
        let peopleUnidentifiedQueue =
            properties?["peopleUnidentifiedQueue"] as? Queue ?? Queue()

        return (
            superProperties,
            timedEvents,
            distinctId,
            anonymousId,
            userId,
            alias,
            hadPersistedDistinctId,
            peopleDistinctId,
            peopleUnidentifiedQueue
        )
    }

    private func unarchiveWithType(_ type: String) -> Any? {
        let filePath = filePathWithType(type)
        guard let path = filePath else {
            MixpanelLogger.info(message: "bad file path, cant fetch file")
            return nil
        }

        guard let unarchivedData = unarchiveWithFilePath(path) else {
            MixpanelLogger.info(message: "can't unarchive file")
            return nil
        }

        return unarchivedData
    }

    private func needMigration() -> Bool {
        return fileExists(type: LegacyArchiveType.events.rawValue)
            || fileExists(type: LegacyArchiveType.people.rawValue)
            || fileExists(type: LegacyArchiveType.people.rawValue)
            || fileExists(type: LegacyArchiveType.groups.rawValue)
            || fileExists(type: LegacyArchiveType.properties.rawValue)
            || fileExists(type: LegacyArchiveType.optOutStatus.rawValue)
    }

    private func fileExists(type: String) -> Bool {
        return FileManager.default.fileExists(atPath: filePathWithType(type) ?? "")
    }

}
