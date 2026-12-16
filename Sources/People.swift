//
//  People.swift
//  Mixpanel
//
//  Created by Yarden Eitan on 6/5/16.
//  Copyright © 2016 Mixpanel. All rights reserved.
//

import Foundation

/// Access to the Mixpanel People API, available as an accessible variable from
/// the main Mixpanel instance.
///
/// On a hierarchical groups project, enabled with `MixpanelOptions.hierarchicalGroups`, the user
/// profile is the `$user_id` group profile within the user's company, so updates are sent to
/// `/groups` for the user and company from `identify(identity:)`. Updates made before then are
/// queued and sent once a user and company are identified, or discarded by `reset()`. `/groups`
/// supports `$set`, `$set_once`, `$unset`, `$union`, `$remove` and `$delete`, so increment,
/// append, merge, trackCharge and clearCharges are dropped with an error log there.
open class People {

    /// controls the $ignore_time property in any subsequent MixpanelPeople operation.
    /// If the $ignore_time property is present and true in your request,
    /// Mixpanel will not automatically update the "Last Seen" property of the profile.
    /// Otherwise, Mixpanel will add a "Last Seen" property associated with the
    /// current time for all $set, $append, and $add operations
    open var ignoreTime = false

    let apiToken: String
    let serialQueue: DispatchQueue
    let lock: ReadWriteLock
    var distinctId: String?
    weak var delegate: FlushDelegate?
    let metadata: SessionMetadata
    let mixpanelPersistence: MixpanelPersistence
    let excludeProperties: Set<String>
    weak var mixpanelInstance: MixpanelInstance?

    init(
        apiToken: String,
        serialQueue: DispatchQueue,
        lock: ReadWriteLock,
        metadata: SessionMetadata,
        mixpanelPersistence: MixpanelPersistence,
        excludeProperties: Set<String> = []
    ) {
        self.apiToken = apiToken
        self.serialQueue = serialQueue
        self.lock = lock
        self.metadata = metadata
        self.mixpanelPersistence = mixpanelPersistence
        self.excludeProperties = excludeProperties
    }

    // /groups has no $add, $append or $merge
    static let hierarchicalGroupsOperations = [
        "$set", "$set_once", "$unset", "$union", "$remove", "$delete",
    ]

    /// Queues a people update. With `onSerialQueue`, the caller is already on `serialQueue` and the
    /// row is stored before this returns, under the current `distinctId`. That applies only when
    /// hierarchical groups are off: with them on, the row goes through
    /// `addHierarchicalGroupsRecord`, which stores it asynchronously.
    func addPeopleRecordToQueueWithAction(
        _ action: String, properties: InternalProperties, onSerialQueue: Bool = false
    ) {
        if mixpanelInstance?.hasOptedOutTracking() ?? false {
            return
        }
        if mixpanelInstance?.hierarchicalGroups ?? false {
            addHierarchicalGroupsRecord(action, properties: properties)
            return
        }
        let epochMilliseconds = round(Date().timeIntervalSince1970 * 1000)
        let ignoreTimeCopy = ignoreTime

        let saveRecord = { [weak self, action, properties] in
            guard let self = self else { return }

            var r = InternalProperties()
            var p = InternalProperties()
            r["$token"] = self.apiToken
            r["$time"] = epochMilliseconds
            if ignoreTimeCopy {
                r["$ignore_time"] = ignoreTimeCopy ? 1 : 0
            }
            if action == "$unset" {
                // $unset takes an array of property names which is supplied to this method
                // in the properties parameter under the key "$properties"
                r[action] = properties["$properties"]
            } else {
                if action == "$set" || action == "$set_once" {
                    AutomaticProperties.automaticPropertiesLock.read {
                        p += AutomaticProperties.peopleProperties
                    }
                }
                p += properties
                // Filter only the bag-style operators where the SDK merges peopleProperties
                // ($set and $set_once on Swift — note: Android only merges into $set, so the
                // Android port filters $set alone). The operand-style operators ($add,
                // $append, $union, $unset, $merge, $delete) treat property keys as inputs
                // rather than a bag to mutate, and filtering inside them would silently
                // change semantics.
                if action == "$set" || action == "$set_once" {
                    Track.applyExcludeProperties(&p, exclude: self.excludeProperties)
                }
                r[action] = p
            }
            self.metadata.toDict(isEvent: false).forEach { (k, v) in r[k] = v }

            if let anonymousId = self.mixpanelInstance?.anonymousId {
                r["$device_id"] = anonymousId
            }

            if let userId = self.mixpanelInstance?.userId {
                r[userIdKey] = userId
            }

            if let hadPersistedDistinctId = self.mixpanelInstance?.hadPersistedDistinctId {
                r["$had_persisted_distinct_id"] = hadPersistedDistinctId
            }

            if let distinctId = self.distinctId {
                r["$distinct_id"] = distinctId
                // identified
                self.mixpanelPersistence.saveEntity(
                    r, type: .people, flag: !PersistenceConstant.unIdentifiedFlag)
            } else {
                self.mixpanelPersistence.saveEntity(
                    r, type: .people, flag: PersistenceConstant.unIdentifiedFlag)
            }
        }
        if onSerialQueue {
            saveRecord()
        } else {
            serialQueue.async(execute: saveRecord)
        }

        if MixpanelInstance.isiOSAppExtension() {
            delegate?.flush(performFullFlush: false, completion: nil)
        }
    }

    // A hierarchical groups user profile is a group profile keyed by $user_id, so it supports only
    // what /groups supports.
    private func addHierarchicalGroupsRecord(_ action: String, properties: InternalProperties) {
        guard People.hierarchicalGroupsOperations.contains(action) else {
            MixpanelLogger.error(
                message:
                    "\(action) is not supported for hierarchical groups projects, whose user profiles are "
                    + "group profiles keyed by $user_id. Supported operations are "
                    + "[\(People.hierarchicalGroupsOperations.joined(separator: ", "))], so increment, append, "
                    + "merge and trackCharge have no hierarchical groups equivalent. The update was dropped.")
            return
        }
        let epochMilliseconds = round(Date().timeIntervalSince1970 * 1000)
        let ignoreTimeCopy = ignoreTime

        // Read the identity on the queue, after any identify called before this update
        serialQueue.async { [weak self, action, properties] in
            guard let self = self, let identity = self.mixpanelInstance?.identity else { return }
            self.saveHierarchicalGroupsRecord(
                action, properties: properties, userId: identity.userId, companyId: identity.companyId,
                epochMilliseconds: epochMilliseconds, ignoreTime: ignoreTimeCopy)
        }

        if MixpanelInstance.isiOSAppExtension() {
            delegate?.flush(performFullFlush: false, completion: nil)
        }
    }

    /// Queues a user profile update for a hierarchical groups project as a `/groups` update to
    /// the user's `$user_id` group profile within their company. Call on the serial queue.
    ///
    /// Before a user and company are identified the update is kept with the people updates queued
    /// before identify, and `identify(identity:)` sends it to the identified user's profile;
    /// `reset()` discards it.
    func saveHierarchicalGroupsRecord(
        _ action: String, properties: InternalProperties, userId: String?, companyId: String?,
        epochMilliseconds: Double = round(Date().timeIntervalSince1970 * 1000), ignoreTime: Bool = false
    ) {
        var r = InternalProperties()
        r["$token"] = apiToken
        r["$time"] = epochMilliseconds
        // /groups honors $ignore_time, as /engage does
        if ignoreTime {
            r["$ignore_time"] = 1
        }
        if action == "$unset" {
            r[action] = properties["$properties"]
        } else {
            var p = InternalProperties()
            if action == "$set" || action == "$set_once" {
                AutomaticProperties.automaticPropertiesLock.read {
                    p += AutomaticProperties.peopleProperties
                }
            }
            p += properties
            if action == "$set" || action == "$set_once" {
                Track.applyExcludeProperties(&p, exclude: excludeProperties)
            }
            r[action] = p
        }
        metadata.toDict(isEvent: false).forEach { (k, v) in r[k] = v }
        r["$group_key"] = userIdKey
        guard let userId = userId, let companyId = companyId else {
            mixpanelPersistence.saveEntity(r, type: .people, flag: PersistenceConstant.unIdentifiedFlag)
            return
        }
        r["$group_id"] = userId
        r[companyIdKey] = companyId
        mixpanelPersistence.saveEntity(r, type: .groups)
    }

    func merge(properties: InternalProperties) {
        addPeopleRecordToQueueWithAction("$merge", properties: properties)
    }

    // MARK: - People

    /**
       Set properties on the current user in Mixpanel People.

       The properties will be set on the current user.
       Property keys must be String objects and the supported value types need to conform to MixpanelType.
       MixpanelType can be either String, Int, UInt, Double, Float, Bool, [MixpanelType], [String: MixpanelType], Date, URL, or NSNull.
       You can override the current project token and distinct Id by
       including the special properties: $token and $distinct_id. If the existing
       user record on the server already has a value for a given property, the old
       value is overwritten. Other existing properties will not be affected.

       - precondition: You must identify for the set information to be linked to that user

       - parameter properties: properties dictionary
       */
    open func set(properties: Properties) {
        assertPropertyTypes(properties)
        addPeopleRecordToQueueWithAction("$set", properties: properties)
    }

    /**
       Convenience method for setting a single property in Mixpanel People.

       Property keys must be String objects and the supported value types need to conform to MixpanelType.
       MixpanelType can be either String, Int, UInt, Double, Float, Bool, [MixpanelType], [String: MixpanelType], Date, URL, or NSNull.

       - parameter property: property name
       - parameter to:       property value
       */
    open func set(property: String, to: MixpanelType) {
        set(properties: [property: to])
    }

    /**
       Set properties on the current user in Mixpanel People, but doesn't overwrite if
       there is an existing value.

       This method is identical to `set:` except it will only set
       properties that are not already set. It is particularly useful for collecting
       data about the user's initial experience and source, as well as dates
       representing the first time something happened.

       - parameter properties: properties dictionary
       */
    open func setOnce(properties: Properties) {
        assertPropertyTypes(properties)
        addPeopleRecordToQueueWithAction("$set_once", properties: properties)
    }

    /**
       Remove a list of properties and their values from the current user's profile
       in Mixpanel People.

       The properties array must ony contain String names of properties. For properties
       that don't exist there will be no effect.

       - parameter properties: properties array
       */
    open func unset(properties: [String]) {
        addPeopleRecordToQueueWithAction("$unset", properties: ["$properties": properties])
    }

    /**
       Increment the given numeric properties by the given values.

       Property keys must be String names of numeric properties. A property is
       numeric if its current value is a number. If a property does not exist, it
       will be set to the increment amount. Property values must be number objects.

       - parameter properties: properties array
       */
    open func increment(properties: Properties) {
        let filtered = properties.values.filter {
            !($0 is Int || $0 is UInt || $0 is Double || $0 is Float)
        }
        if !filtered.isEmpty {
            MPAssert(false, "increment property values should be numbers")
        }
        addPeopleRecordToQueueWithAction("$add", properties: properties)
    }

    /**
       Convenience method for incrementing a single numeric property by the specified
       amount.

       - parameter property: property name
       - parameter by:       amount to increment by
       */
    open func increment(property: String, by: Double) {
        increment(properties: [property: by])
    }

    /**
       Append values to list properties.

       Property keys must be String objects and the supported value types need to conform to MixpanelType.
       MixpanelType can be either String, Int, UInt, Double, Float, Bool, [MixpanelType], [String: MixpanelType], Date, URL, or NSNull.

       - parameter properties: mapping of list property names to values to append
       */
    open func append(properties: Properties) {
        assertPropertyTypes(properties)
        addPeopleRecordToQueueWithAction("$append", properties: properties)
    }

    /**
       Removes list properties.

       Property keys must be String objects and the supported value types need to conform to MixpanelType.
       MixpanelType can be either String, Int, UInt, Double, Float, Bool, [MixpanelType], [String: MixpanelType], Date, URL, or NSNull.

       - parameter properties: mapping of list property names to values to remove
       */
    open func remove(properties: Properties) {
        assertPropertyTypes(properties)
        addPeopleRecordToQueueWithAction("$remove", properties: properties)
    }

    /**
       Union list properties.

       Property values must be array objects.

       - parameter properties: mapping of list property names to lists to union
       */
    open func union(properties: Properties) {
        let filtered = properties.values.filter {
            !($0 is [MixpanelType])
        }
        if !filtered.isEmpty {
            MPAssert(false, "union property values should be an array")
        }
        addPeopleRecordToQueueWithAction("$union", properties: properties)
    }

    /**
       Track money spent by the current user for revenue analytics and associate
       properties with the charge. Properties is optional.

       Charge properties allow you to segment on types of revenue. For instance, you
       could record a product ID with each charge so that you could segement on it in
       revenue analytics to see which products are generating the most revenue.

       - parameter amount:     amount of revenue received
       - parameter properties: Optional. properties dictionary
       */
    open func trackCharge(amount: Double, properties: Properties? = nil) {
        var transaction: InternalProperties = ["$amount": amount, "$time": Date()]
        if let properties = properties {
            transaction += properties
        }
        append(properties: ["$transactions": transaction])
    }

    /**
       Delete current user's revenue history.

       A hierarchical groups project can't trackCharge, so there are no charges to clear and this
       is dropped with an error log there.
       */
    open func clearCharges() {
        if mixpanelInstance?.hierarchicalGroups ?? false {
            MixpanelLogger.error(
                message:
                    "clearCharges is not supported for hierarchical groups projects, which can't "
                    + "trackCharge. The update was dropped.")
            return
        }
        set(properties: ["$transactions": [] as [Any]])
    }

    /**
       Delete current user's record from Mixpanel People.
       */
    open func deleteUser() {
        addPeopleRecordToQueueWithAction("$delete", properties: [:])
    }
}
