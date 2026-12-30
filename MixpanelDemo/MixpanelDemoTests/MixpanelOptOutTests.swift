//
//  MixpanelOptOutTests.swift
//  MixpanelDemoTests
//
//  Created by Zihe Jia on 3/27/18.
//  Copyright © 2018 Mixpanel. All rights reserved.
//

import XCTest

@testable import Mixpanel

/// Records the body of every request sent to `host` and answers it with a success response.
private class OptOutRecordingURLProtocol: URLProtocol {
    static let host = "optout-recorder.mixpanel.test"
    private static let lock = NSLock()
    private static var recorded: [(path: String, body: String)] = []
    /// When true, requests are still recorded, but fail as they do offline.
    static var isOffline = false

    static func reset() {
        lock.lock()
        recorded = []
        isOffline = false
        lock.unlock()
    }

    /// Waits up to `timeout` seconds for a request to `path` whose body contains every string.
    static func waitForBody(path: String, containing parts: [String], timeout: TimeInterval = 10)
        -> Bool
    {
        let deadline = Date(timeIntervalSinceNow: timeout)
        repeat {
            if bodies(path: path).contains(where: { body in parts.allSatisfy { body.contains($0) } }) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < deadline
        return false
    }

    static func bodies(path: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded.filter { $0.path == path }.map { $0.body }
    }

    /// The people records sent for `distinctId`, in the order they were sent.
    static func peopleRecords(distinctId: String) -> [[String: Any]] {
        return bodies(path: "/engage").flatMap { body -> [[String: Any]] in
            guard let data = body.data(using: .utf8),
                let records = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else { return [] }
            return records.filter { $0["$distinct_id"] as? String == distinctId }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        return request.url?.host == host
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            stream.close()
        }
        OptOutRecordingURLProtocol.lock.lock()
        OptOutRecordingURLProtocol.recorded.append(
            (path: request.url?.path ?? "", body: String(data: data, encoding: .utf8) ?? ""))
        OptOutRecordingURLProtocol.lock.unlock()

        if OptOutRecordingURLProtocol.isOffline {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("1".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

class MixpanelOptOutTests: MixpanelBaseTests {

    /// Asserts that a `$delete` was sent for `distinctId` and that it was the last people record
    /// sent for that user, so no later `$set` creates the profile again.
    private func assertDeleteIsLastPeopleRecord(
        distinctId: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        let records = OptOutRecordingURLProtocol.peopleRecords(distinctId: distinctId)
        guard let deleteIndex = records.lastIndex(where: { $0["$delete"] != nil }) else {
            XCTFail("No $delete was sent for \(distinctId)", file: file, line: line)
            return
        }
        let after = records[records.index(after: deleteIndex)...]
        XCTAssertTrue(
            after.isEmpty,
            "$delete must be the last people record for \(distinctId); sent after it: \(Array(after))",
            file: file, line: line)
        XCTAssertFalse(
            after.contains { $0["$set"] != nil }, "No $set may follow $delete for \(distinctId)",
            file: file, line: line)
    }

    func testHasOptOutTrackingFlagBeingSetProperlyAfterInitializedWithOptedOutYES() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: true, optOutTrackingByDefault: true)
        waitForTrackingQueue(testMixpanel)
        XCTAssertTrue(
            testMixpanel.hasOptedOutTracking(),
            "When initialize with opted out flag set to YES, the current user should have opted out tracking"
        )
        testMixpanel.reset()
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptInWillAddOptInEvent() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: false, optOutTrackingByDefault: true)
        testMixpanel.optInTracking()
        waitForTrackingQueue(testMixpanel)
        XCTAssertFalse(
            testMixpanel.hasOptedOutTracking(), "The current user should have opted in tracking")
        XCTAssertTrue(
            eventQueue(token: testMixpanel.apiToken).count == 1,
            "When opted in, event queue should have one even(opt in) being queued")

        if eventQueue(token: testMixpanel.apiToken).count > 0 {
            let event = eventQueue(token: testMixpanel.apiToken).first
            XCTAssertEqual(
                (event!["event"] as? String), "$opt_in",
                "When opted in, a track '$opt_in' should have been queued")
        } else {
            XCTAssertTrue(
                eventQueue(token: testMixpanel.apiToken).count == 1,
                "When opted in, event queue should have one even(opt in) being queued")
        }
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptInTrackingForDistinctId() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: false, optOutTrackingByDefault: true)
        testMixpanel.optInTracking(distinctId: "testDistinctId")
        waitForTrackingQueue(testMixpanel)
        XCTAssertFalse(
            testMixpanel.hasOptedOutTracking(), "The current user should have opted in tracking")
        waitForTrackingQueue(testMixpanel)
        let event1 = eventQueue(token: testMixpanel.apiToken).first
        let event2 = eventQueue(token: testMixpanel.apiToken).last
        XCTAssertTrue(
            (event1!["event"] as? String) == "$opt_in" || (event2!["event"] as? String) == "$opt_in",
            "When opted in, a track '$opt_in' should have been queued")
        XCTAssertEqual(
            testMixpanel.distinctId, "testDistinctId", "mixpanel identify failed to set distinct id")
        XCTAssertEqual(
            testMixpanel.people.distinctId, "testDistinctId",
            "mixpanel identify failed to set people distinct id")
        XCTAssertTrue(
            unIdentifiedPeopleQueue(token: testMixpanel.apiToken).count == 0,
            "identify: should move records from unidentified queue")
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptInTrackingForDistinctIdAndWithEventProperties() {
        let now = Date()
        let testProperties: Properties = [
            "string": "yello",
            "number": 3,
            "date": now,
            "$app_version": "override",
        ]
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: true, optOutTrackingByDefault: true)
        testMixpanel.optInTracking(distinctId: "testDistinctId", properties: testProperties)
        waitForTrackingQueue(testMixpanel)
        waitForTrackingQueue(testMixpanel)
        let eventQueueValue = eventQueue(token: testMixpanel.apiToken)
        let props = eventQueueValue[0]["properties"] as? InternalProperties
        XCTAssertEqual(props!["string"] as? String, "yello")
        XCTAssertEqual(props!["number"] as? NSNumber, 3)
        compareDate(dateString: props!["date"] as! String, dateDate: now)
        XCTAssertEqual(
            props!["$app_version"] as? String, "override", "reserved property override failed")

        if eventQueueValue.count > 0 {
            let event = eventQueueValue[0]
            XCTAssertEqual(
                (event["event"] as? String), "$opt_in",
                "When opted in, a track '$opt_in' should have been queued")
        } else {
            XCTAssertTrue(
                eventQueueValue.count == 1,
                "When opted in, event queue should have one even(opt in) being queued")
        }

        XCTAssertEqual(
            testMixpanel.distinctId, "testDistinctId", "mixpanel identify failed to set distinct id")
        XCTAssertEqual(
            testMixpanel.people.distinctId, "testDistinctId",
            "mixpanel identify failed to set people distinct id")
        XCTAssertTrue(
            unIdentifiedPeopleQueue(token: testMixpanel.apiToken).count == 0,
            "identify: should move records from unidentified queue")
        removeDBfile(testMixpanel.apiToken)
    }

    func testHasOptOutTrackingFlagBeingSetProperlyForMultipleInstances() {
        let mixpanel1 = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: true, optOutTrackingByDefault: true)
        waitForTrackingQueue(mixpanel1)
        XCTAssertTrue(
            mixpanel1.hasOptedOutTracking(),
            "When initialize with opted out flag set to YES, the current user should have opted out tracking"
        )
        removeDBfile(mixpanel1.apiToken)

        let mixpanel2 = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: true, optOutTrackingByDefault: false)
        XCTAssertFalse(
            mixpanel2.hasOptedOutTracking(),
            "When initialize with opted out flag set to NO, the current user should have opted in tracking"
        )
        removeDBfile(mixpanel2.apiToken)
    }

    func testHasOptOutTrackingFlagBeingSetProperlyAfterInitializedWithOptedOutNO() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: true, optOutTrackingByDefault: false)
        XCTAssertFalse(
            testMixpanel.hasOptedOutTracking(),
            "When initialize with opted out flag set to NO, the current user should have opted out tracking"
        )
        removeDBfile(testMixpanel.apiToken)
    }

    func testHasOptOutTrackingFlagBeingSetProperlyByDefault() {
        let testMixpanel = Mixpanel.initialize(token: randomId(), trackAutomaticEvents: true)
        XCTAssertFalse(
            testMixpanel.hasOptedOutTracking(),
            "By default, the current user should not opted out tracking")
        removeDBfile(testMixpanel.apiToken)
    }

    func testHasOptOutTrackingFlagBeingSetProperlyForOptOut() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: true, optOutTrackingByDefault: true)
        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)
        XCTAssertTrue(
            testMixpanel.hasOptedOutTracking(),
            "When optOutTracking is called, the current user should have opted out tracking")
        removeDBfile(testMixpanel.apiToken)
    }

    func testHasOptOutTrackingFlagBeingSetProperlyForOptIn() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: true, optOutTrackingByDefault: true)
        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)
        XCTAssertTrue(
            testMixpanel.hasOptedOutTracking(),
            "When optOutTracking is called, the current user should have opted out tracking")
        testMixpanel.optInTracking()
        waitForTrackingQueue(testMixpanel)
        XCTAssertFalse(
            testMixpanel.hasOptedOutTracking(),
            "When optOutTracking is called, the current user should have opted in tracking")
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptOutTrackingWillNotGenerateEventQueue() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: false, optOutTrackingByDefault: true)
        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)
        for i in 0..<50 {
            testMixpanel.track(event: "event \(i)")
        }
        waitForTrackingQueue(testMixpanel)
        XCTAssertTrue(
            eventQueue(token: testMixpanel.apiToken).count == 0,
            "When opted out, events should not be queued")
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptOutTrackingWillNotGeneratePeopleQueue() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: true, optOutTrackingByDefault: true)
        testMixpanel.optOutTracking()
        for i in 0..<50 {
            testMixpanel.people.set(property: "p1", to: "\(i)")
        }
        waitForTrackingQueue(testMixpanel)
        XCTAssertTrue(
            peopleQueue(token: testMixpanel.apiToken).count == 0,
            "When opted out, events should not be queued")
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptOutTrackingWillSkipAlias() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: true, optOutTrackingByDefault: true)
        testMixpanel.optOutTracking()
        testMixpanel.createAlias("testAlias", distinctId: "aDistinctId")
        XCTAssertNotEqual(testMixpanel.alias, "testAlias", "When opted out, alias should not be set")
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptOutWithoutFlushDeletesUnsentEvents() {
        let testMixpanel = Mixpanel.initialize(token: randomId(), trackAutomaticEvents: true)
        waitForAsyncTasks()
        testMixpanel.track(event: "a normal event")
        waitForTrackingQueue(testMixpanel)
        XCTAssertTrue(eventQueue(token: testMixpanel.apiToken).count == 2, "events should be queued")
        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)
        XCTAssertTrue(
            eventQueue(token: testMixpanel.apiToken).isEmpty,
            "Events that were not flushed before opting out should be deleted")
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptOutTrackingRegisterSuperProperties() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: true, optOutTrackingByDefault: true)
        let properties: Properties = ["p1": "a", "p2": 3, "p3": Date()]
        testMixpanel.optOutTracking()
        testMixpanel.registerSuperProperties(properties)
        waitForTrackingQueue(testMixpanel)
        XCTAssertNotEqual(
            NSDictionary(dictionary: testMixpanel.currentSuperProperties()),
            NSDictionary(dictionary: properties),
            "When opted out, register super properties should not be successful")
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptOutTrackingRegisterSuperPropertiesOnce() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: true, optOutTrackingByDefault: true)
        let properties: Properties = ["p1": "a", "p2": 3, "p3": Date()]
        testMixpanel.optOutTracking()
        testMixpanel.registerSuperPropertiesOnce(properties)
        waitForTrackingQueue(testMixpanel)
        XCTAssertNotEqual(
            NSDictionary(dictionary: testMixpanel.currentSuperProperties()),
            NSDictionary(dictionary: properties),
            "When opted out, register super properties once should not be successful")
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptOutWilSkipTimeEvent() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: false, optOutTrackingByDefault: true)
        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)
        testMixpanel.time(event: "400 Meters")
        testMixpanel.track(event: "400 Meters")
        waitForTrackingQueue(testMixpanel)
        XCTAssertNil(
            eventQueue(token: testMixpanel.apiToken).last,
            "When opted out, this event should not be timed.")
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptOutWillSkipFlushPeople() {
        OptOutRecordingURLProtocol.reset()
        URLProtocol.registerClass(OptOutRecordingURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(OptOutRecordingURLProtocol.self)
            OptOutRecordingURLProtocol.reset()
        }
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: false, flushInterval: 0,
            optOutTrackingByDefault: true, serverURL: "https://\(OptOutRecordingURLProtocol.host)")
        testMixpanel.optInTracking()
        waitForTrackingQueue(testMixpanel)
        testMixpanel.identify(distinctId: "d1")
        waitForTrackingQueue(testMixpanel)
        for i in 0..<1 {
            testMixpanel.people.set(property: "p1", to: "\(i)")
        }
        waitForTrackingQueue(testMixpanel)
        XCTAssertTrue(
            peopleQueue(token: testMixpanel.apiToken).count == 1,
            "When opted in, people queue should have been queued")

        // Opting out drops the pending update and sends only the $delete for d1.
        testMixpanel.optOutTracking()
        XCTAssertTrue(
            OptOutRecordingURLProtocol.waitForBody(path: "/engage", containing: ["\"$delete\"", "\"d1\""]))
        waitForTrackingQueue(testMixpanel)
        let sentBeforeFlush = OptOutRecordingURLProtocol.bodies(path: "/engage")
        XCTAssertTrue(sentBeforeFlush.contains { $0.contains("\"$delete\"") })
        XCTAssertFalse(
            sentBeforeFlush.contains { $0.contains("\"p1\"") },
            "The update queued before opt-out is dropped, as on Android")
        assertDeleteIsLastPeopleRecord(distinctId: "d1")

        testMixpanel.people.set(property: "p2", to: "after opt-out")
        testMixpanel.flush()
        waitForTrackingQueue(testMixpanel)
        XCTAssertEqual(
            OptOutRecordingURLProtocol.bodies(path: "/engage"), sentBeforeFlush,
            "When opted out, flush should not send people updates")
        XCTAssertTrue(
            peopleQueue(token: testMixpanel.apiToken).isEmpty,
            "When opted out, people updates should not be queued")
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptOutByDefaultTrueSkipsFirstAppOpen() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: true, optOutTrackingByDefault: true)
        waitForTrackingQueue(testMixpanel)
        XCTAssertTrue(
            eventQueue(token: testMixpanel.apiToken).count == 0,
            "When opted out, first app open should not be tracked")
        removeDBfile(testMixpanel.apiToken)
    }

    // MARK: - Autocapture Opt-Out Tests

    func testAutocaptureNotStartedWhenOptedOutByDefault() {
        let token = randomId()
        let options = MixpanelOptions(
            token: token,
            flushInterval: 60,
            instanceName: token,
            trackAutomaticEvents: false,
            optOutTrackingByDefault: true,
            serverURL: kFakeServerUrl,
            autocaptureOptions: AutocaptureOptions()
        )
        let testMixpanel = Mixpanel.initialize(options: options)
        waitForTrackingQueue(testMixpanel)
        waitForAsyncTasks()

        XCTAssertTrue(testMixpanel.hasOptedOutTracking())
        XCTAssertNil(
            testMixpanel.autocaptureManager,
            "AutocaptureManager should not be created when opted out by default")

        removeDBfile(token)
    }

    func testAutocaptureStopsOnOptOut() {
        let token = randomId()
        let options = MixpanelOptions(
            token: token,
            flushInterval: 60,
            instanceName: token,
            trackAutomaticEvents: false,
            optOutTrackingByDefault: false,
            serverURL: kFakeServerUrl,
            autocaptureOptions: AutocaptureOptions()
        )
        let testMixpanel = Mixpanel.initialize(options: options)
        waitForTrackingQueue(testMixpanel)
        waitForAsyncTasks()

        XCTAssertNotNil(
            testMixpanel.autocaptureManager,
            "AutocaptureManager should be created when not opted out")
        XCTAssertTrue(
            testMixpanel.autocaptureManager!.isStarted,
            "AutocaptureManager should be started")

        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)
        waitForAsyncTasks()

        XCTAssertFalse(
            testMixpanel.autocaptureManager!.isStarted,
            "AutocaptureManager should be stopped after opt-out")

        removeDBfile(token)
    }

    func testAutocaptureRestartsOnOptIn() {
        let token = randomId()
        let options = MixpanelOptions(
            token: token,
            flushInterval: 60,
            instanceName: token,
            trackAutomaticEvents: false,
            optOutTrackingByDefault: false,
            serverURL: kFakeServerUrl,
            autocaptureOptions: AutocaptureOptions()
        )
        let testMixpanel = Mixpanel.initialize(options: options)
        waitForTrackingQueue(testMixpanel)
        waitForAsyncTasks()

        // Opt out — autocapture stops
        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)
        waitForAsyncTasks()
        XCTAssertFalse(
            testMixpanel.autocaptureManager!.isStarted,
            "AutocaptureManager should be stopped after opt-out")

        // Opt in — autocapture restarts
        testMixpanel.optInTracking()
        waitForTrackingQueue(testMixpanel)
        waitForAsyncTasks()
        XCTAssertNotNil(
            testMixpanel.autocaptureManager,
            "AutocaptureManager should exist after opt-in")
        XCTAssertTrue(
            testMixpanel.autocaptureManager!.isStarted,
            "AutocaptureManager should be started after opt-in")

        removeDBfile(token)
    }

    func testAutocaptureStartsOnOptInAfterOptOutByDefault() {
        let token = randomId()
        let options = MixpanelOptions(
            token: token,
            flushInterval: 60,
            instanceName: token,
            trackAutomaticEvents: false,
            optOutTrackingByDefault: true,
            serverURL: kFakeServerUrl,
            autocaptureOptions: AutocaptureOptions()
        )
        let testMixpanel = Mixpanel.initialize(options: options)
        waitForTrackingQueue(testMixpanel)
        waitForAsyncTasks()

        XCTAssertNil(
            testMixpanel.autocaptureManager,
            "AutocaptureManager should not be created when opted out by default")

        // Opt in — autocapture should be created and started
        testMixpanel.optInTracking()
        waitForTrackingQueue(testMixpanel)
        waitForAsyncTasks()

        XCTAssertNotNil(
            testMixpanel.autocaptureManager,
            "AutocaptureManager should be created after opt-in")
        XCTAssertTrue(
            testMixpanel.autocaptureManager!.isStarted,
            "AutocaptureManager should be started after opt-in")

        removeDBfile(token)
    }

    // MARK: - SDK-306: opt-out must delete the identified user's profile

    func testOptOutSendsDeleteForIdentifiedUser() {
        OptOutRecordingURLProtocol.reset()
        URLProtocol.registerClass(OptOutRecordingURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(OptOutRecordingURLProtocol.self)
            OptOutRecordingURLProtocol.reset()
        }
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: false, flushInterval: 0,
            serverURL: "https://\(OptOutRecordingURLProtocol.host)")
        testMixpanel.identify(distinctId: "user-306")
        testMixpanel.people.set(property: "plan", to: "pro")
        flushAndWaitForTrackingQueue(testMixpanel)
        XCTAssertTrue(
            OptOutRecordingURLProtocol.waitForBody(path: "/engage", containing: ["\"$set\""]),
            "The recorder should see the profile update sent before opting out")

        testMixpanel.optOutTracking()
        _ = OptOutRecordingURLProtocol.waitForBody(
            path: "/engage", containing: ["\"$delete\"", "\"user-306\""])
        waitForTrackingQueue(testMixpanel)

        let deletes = OptOutRecordingURLProtocol.bodies(path: "/engage").filter {
            $0.contains("\"$delete\"") && $0.contains("\"user-306\"")
        }
        XCTAssertEqual(deletes.count, 1, "optOutTracking should send $delete for the identified user")
        assertDeleteIsLastPeopleRecord(distinctId: "user-306")
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptOutDeleteIsNotReattributedToNextUser() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: false, flushInterval: 0)
        // Keep every row in the queue so it can be inspected.
        testMixpanel.delegate = self
        testMixpanel.identify(distinctId: "user-a")
        waitForTrackingQueue(testMixpanel)
        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)

        testMixpanel.optInTracking(distinctId: "user-b")
        waitForTrackingQueue(testMixpanel)

        let deletesForUserB = peopleQueue(token: testMixpanel.apiToken).filter {
            $0["$delete"] != nil && $0["$distinct_id"] as? String == "user-b"
        }
        XCTAssertTrue(
            deletesForUserB.isEmpty,
            "The $delete queued by opting out user-a must never target user-b")
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptOutRightAfterFlushStillSendsDelete() {
        OptOutRecordingURLProtocol.reset()
        URLProtocol.registerClass(OptOutRecordingURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(OptOutRecordingURLProtocol.self)
            OptOutRecordingURLProtocol.reset()
        }
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: false, flushInterval: 0,
            serverURL: "https://\(OptOutRecordingURLProtocol.host)")
        testMixpanel.identify(distinctId: "user-flushing")
        testMixpanel.track(event: "before opt-out")
        testMixpanel.people.set(property: "plan", to: "pro")
        // The flush pass is usually still running when the opt-out block runs.
        testMixpanel.flush()
        testMixpanel.optOutTracking()
        _ = OptOutRecordingURLProtocol.waitForBody(
            path: "/engage", containing: ["\"$delete\"", "\"user-flushing\""])
        waitForTrackingQueue(testMixpanel)

        let deletes = OptOutRecordingURLProtocol.bodies(path: "/engage").filter {
            $0.contains("\"$delete\"") && $0.contains("\"user-flushing\"")
        }
        XCTAssertEqual(deletes.count, 1, "optOutTracking during a flush should still send $delete")
        assertDeleteIsLastPeopleRecord(distinctId: "user-flushing")
        removeDBfile(testMixpanel.apiToken)
    }

    func testOptInDropsUnidentifiedDeleteFromOlderVersions() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: false, flushInterval: 0,
            optOutTrackingByDefault: true)
        testMixpanel.delegate = self
        waitForTrackingQueue(testMixpanel)
        // Older SDK versions left the opt-out $delete queued without a distinct id.
        testMixpanel.mixpanelPersistence.saveEntity(
            ["$delete": [:] as InternalProperties, "$token": testMixpanel.apiToken],
            type: .people, flag: PersistenceConstant.unIdentifiedFlag)
        XCTAssertEqual(unIdentifiedPeopleQueue(token: testMixpanel.apiToken).count, 1)

        testMixpanel.optInTracking(distinctId: "user-b")
        waitForTrackingQueue(testMixpanel)

        XCTAssertTrue(unIdentifiedPeopleQueue(token: testMixpanel.apiToken).isEmpty)
        XCTAssertFalse(
            peopleQueue(token: testMixpanel.apiToken).contains { $0["$delete"] != nil },
            "A stale $delete must not be attached to the user who opts in")
        removeDBfile(testMixpanel.apiToken)
    }

    // MARK: - SDK-288: reset() must keep the opt-in/opt-out status across relaunch

    func testResetKeepsOptInStatusAcrossRelaunch() {
        let token = randomId()
        var testMixpanel = Mixpanel.initialize(
            token: token, trackAutomaticEvents: false, optOutTrackingByDefault: true)
        testMixpanel.optInTracking()
        testMixpanel.reset()
        waitForTrackingQueue(testMixpanel)
        XCTAssertFalse(testMixpanel.hasOptedOutTracking())
        XCTAssertEqual(MixpanelPersistence.loadOptOutStatusFlag(instanceName: token), false)

        // Simulate an app relaunch.
        Mixpanel.removeInstance(name: token)
        testMixpanel = Mixpanel.initialize(
            token: token, trackAutomaticEvents: false, optOutTrackingByDefault: true)
        waitForTrackingQueue(testMixpanel)
        XCTAssertFalse(
            testMixpanel.hasOptedOutTracking(),
            "A user who opted in must stay opted in after reset() and a relaunch")
        removeDBfile(token)
    }

    func testResetKeepsOptOutStatusAcrossRelaunch() {
        let token = randomId()
        var testMixpanel = Mixpanel.initialize(token: token, trackAutomaticEvents: false)
        testMixpanel.optOutTracking()
        testMixpanel.reset()
        waitForTrackingQueue(testMixpanel)
        XCTAssertTrue(testMixpanel.hasOptedOutTracking())
        XCTAssertEqual(MixpanelPersistence.loadOptOutStatusFlag(instanceName: token), true)

        // Simulate an app relaunch.
        Mixpanel.removeInstance(name: token)
        testMixpanel = Mixpanel.initialize(token: token, trackAutomaticEvents: false)
        waitForTrackingQueue(testMixpanel)
        XCTAssertTrue(
            testMixpanel.hasOptedOutTracking(),
            "A user who opted out must stay opted out after reset() and a relaunch")
        removeDBfile(token)
    }

    // MARK: - Existing Tests

    func testOptOutWillSkipFlushEvent() {
        let testMixpanel = Mixpanel.initialize(
            token: randomId(), trackAutomaticEvents: true, optOutTrackingByDefault: true)
        waitForTrackingQueue(testMixpanel)
        testMixpanel.optInTracking()
        testMixpanel.identify(distinctId: "d1")
        waitForTrackingQueue(testMixpanel)
        for i in 0..<1 {
            testMixpanel.track(event: "event \(i)")
        }
        waitForTrackingQueue(testMixpanel)
        XCTAssertTrue(
            eventQueue(token: testMixpanel.apiToken).count == 2,
            "When opted in, events should have been queued")

        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)

        testMixpanel.track(event: "after opt-out")
        testMixpanel.flush()
        waitForTrackingQueue(testMixpanel)

        XCTAssertTrue(
            eventQueue(token: testMixpanel.apiToken).isEmpty,
            "Unsent events are deleted, and new ones are not queued")
        removeDBfile(testMixpanel.apiToken)
    }

    // MARK: - Flush, then opt out

    private func recordedInstance(_ token: String, hierarchicalGroups: Bool = false) -> MixpanelInstance {
        OptOutRecordingURLProtocol.reset()
        URLProtocol.registerClass(OptOutRecordingURLProtocol.self)
        addTeardownBlock {
            URLProtocol.unregisterClass(OptOutRecordingURLProtocol.self)
            OptOutRecordingURLProtocol.reset()
        }
        return Mixpanel.initialize(
            options: MixpanelOptions(
                token: token, flushInterval: 0,
                serverURL: "https://\(OptOutRecordingURLProtocol.host)", useGzipCompression: false,
                hierarchicalGroups: hierarchicalGroups))
    }

    private func flushAndWait(_ mixpanel: MixpanelInstance) {
        let flushed = expectation(description: "flush completed")
        mixpanel.flush { flushed.fulfill() }
        wait(for: [flushed], timeout: 20)
    }

    private func sentEventCount(_ name: String) -> Int {
        return OptOutRecordingURLProtocol.bodies(path: "/track").reduce(0) {
            $0 + $1.components(separatedBy: "\"event\":\"\(name)\"").count - 1
        }
    }

    func testFlushBeforeOptOutSendsEverythingThenDelete() {
        let token = randomId()
        let testMixpanel = recordedInstance(token)
        testMixpanel.identify(distinctId: "user-a")
        for _ in 0..<120 {  // more than two batches of 50
            testMixpanel.track(event: "queued event")
        }
        testMixpanel.people.set(property: "plan", to: "pro")
        testMixpanel.getGroup(groupKey: "team", groupID: "sdk").set(property: "tier", to: "gold")

        testMixpanel.flush()
        testMixpanel.optOutTracking()
        testMixpanel.track(event: "after opt-out")
        flushAndWait(testMixpanel)

        XCTAssertEqual(sentEventCount("queued event"), 120)
        XCTAssertEqual(sentEventCount("after opt-out"), 0)
        XCTAssertTrue(
            OptOutRecordingURLProtocol.peopleRecords(distinctId: "user-a").contains { $0["$set"] != nil })
        XCTAssertEqual(OptOutRecordingURLProtocol.bodies(path: "/groups").count, 1)
        assertDeleteIsLastPeopleRecord(distinctId: "user-a")
        XCTAssertTrue(eventQueue(token: token).isEmpty)
        XCTAssertTrue(peopleQueue(token: token).isEmpty)
        removeDBfile(token)
    }

    /// The `/groups` records sent, in order, as "<group key> <operation>".
    private func sentGroupRecords() -> [String] {
        return OptOutRecordingURLProtocol.bodies(path: "/groups").flatMap { body -> [String] in
            let records = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [[String: Any]]
            return (records ?? []).map { record in
                let operation = ["$set", "$delete"].first { record[$0] != nil } ?? ""
                return "\(record["$group_key"] ?? "") \(operation)"
            }
        }
    }

    private func queueHierarchicalGroupsUpdates(_ mixpanel: MixpanelInstance) {
        mixpanel.identify(identity: MixpanelIdentity(userId: "user-a", companyId: "acme"))
        waitForTrackingQueue(mixpanel)
        mixpanel.people.set(property: "plan", to: "pro")
        mixpanel.getCompany()?.set(property: "tier", to: "gold")
        mixpanel.getCompany()?.deleteGroup()
    }

    func testOptOutOnHierarchicalGroupsSendsOnlyTheUserDelete() {
        let token = randomId()
        let testMixpanel = recordedInstance(token, hierarchicalGroups: true)
        queueHierarchicalGroupsUpdates(testMixpanel)

        testMixpanel.optOutTracking()
        flushAndWait(testMixpanel)

        XCTAssertEqual(sentGroupRecords(), ["$user_id $delete"])
        XCTAssertTrue(groupQueue(token: token).isEmpty)
        removeDBfile(token)
    }

    func testFlushBeforeOptOutOnHierarchicalGroupsSendsTheUserDeleteLast() {
        let token = randomId()
        let testMixpanel = recordedInstance(token, hierarchicalGroups: true)
        queueHierarchicalGroupsUpdates(testMixpanel)

        testMixpanel.flush()
        testMixpanel.optOutTracking()
        flushAndWait(testMixpanel)

        XCTAssertEqual(
            sentGroupRecords(),
            ["$user_id $set", "$company_id $set", "$company_id $delete", "$user_id $delete"])
        XCTAssertTrue(groupQueue(token: token).isEmpty)
        removeDBfile(token)
    }

    func testFlushRequestedDuringAnotherFlushAlsoFinishesBeforeOptOut() {
        let token = randomId()
        let testMixpanel = recordedInstance(token)
        testMixpanel.identify(distinctId: "user-a")
        testMixpanel.people.set(property: "plan", to: "pro")
        // Hold the network, so the first flush has read the people update but not finished.
        testMixpanel.networkQueue.async { Thread.sleep(forTimeInterval: 0.5) }
        testMixpanel.flush()
        testMixpanel.track(event: "queued event")

        testMixpanel.flush()
        testMixpanel.optOutTracking()
        flushAndWait(testMixpanel)

        XCTAssertEqual(sentEventCount("queued event"), 1)
        assertDeleteIsLastPeopleRecord(distinctId: "user-a")
        removeDBfile(token)
    }

    func testOptOutAfterOfflineFlushKeepsOnlyTheDelete() {
        let token = randomId()
        let testMixpanel = recordedInstance(token)
        OptOutRecordingURLProtocol.isOffline = true
        testMixpanel.identify(distinctId: "user-a")
        testMixpanel.track(event: "queued event")
        testMixpanel.people.set(property: "plan", to: "pro")

        testMixpanel.flush()
        testMixpanel.optOutTracking()
        flushAndWait(testMixpanel)

        XCTAssertTrue(eventQueue(token: token).isEmpty, "what the flush could not send is deleted")
        XCTAssertEqual(peopleQueue(token: token).count, 1)
        XCTAssertEqual(queuedDeletes(token).first?["$distinct_id"] as? String, "user-a")
        removeDBfile(token)
    }

    func testOptInWhileTheFlushFinishesKeepsNewEvents() {
        let token = randomId()
        let testMixpanel = recordedInstance(token)
        OptOutRecordingURLProtocol.isOffline = true
        testMixpanel.identify(distinctId: "user-a")
        testMixpanel.track(event: "before opt-out")
        // Hold the network, so the user opts in again before the flush has finished.
        testMixpanel.networkQueue.async { Thread.sleep(forTimeInterval: 0.5) }
        testMixpanel.flush()
        testMixpanel.optOutTracking()
        testMixpanel.optInTracking()
        testMixpanel.track(event: "after opt-in")
        flushAndWait(testMixpanel)

        let events = eventQueue(token: token).compactMap { $0["event"] as? String }
        XCTAssertFalse(events.contains("before opt-out"))
        XCTAssertTrue(events.contains("after opt-in"))
        XCTAssertTrue(events.contains("$opt_in"))
        removeDBfile(token)
    }

    func testOptOutInterruptedByAppKillIsFinishedAtNextLaunch() {
        let token = randomId()
        var testMixpanel = recordedInstance(token)
        testMixpanel.track(event: "queued event")
        waitForTrackingQueue(testMixpanel)
        // The app is killed while the flush requested before the opt-out is still running.
        testMixpanel.mixpanelPersistence.markQueuedDataAtOptOut()
        MixpanelPersistence.saveOptOutStatusFlag(value: true, instanceName: token)
        Mixpanel.removeInstance(name: token)

        testMixpanel = recordedInstance(token)
        waitForTrackingQueue(testMixpanel)

        XCTAssertTrue(testMixpanel.hasOptedOutTracking())
        XCTAssertTrue(eventQueue(token: token).isEmpty)
        removeDBfile(token)
    }

    // MARK: - A $delete that could not be sent

    private func queuedDeletes(_ token: String) -> Queue {
        return peopleQueue(token: token).filter { $0["$delete"] != nil }
    }

    func testRepeatedOptOutKeepsUnsentDelete() {
        let token = randomId()
        let testMixpanel = Mixpanel.initialize(
            token: token, trackAutomaticEvents: false, flushInterval: 0,
            serverURL: "https://\(OptOutRecordingURLProtocol.host)")
        testMixpanel.delegate = self  // mixpanelWillFlush is false: the $delete can't be sent
        testMixpanel.identify(distinctId: "user-a")
        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)
        XCTAssertEqual(queuedDeletes(token).count, 1)

        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)

        let deletes = queuedDeletes(token)
        XCTAssertEqual(deletes.count, 1, "A repeat opt-out must keep the unsent $delete")
        XCTAssertEqual(deletes.first?["$distinct_id"] as? String, "user-a")
        removeDBfile(token)
    }

    func testSecondOptOutKeepsUnsentDeleteOfEarlierUser() {
        let token = randomId()
        let testMixpanel = Mixpanel.initialize(
            token: token, trackAutomaticEvents: false, flushInterval: 0,
            serverURL: "https://\(OptOutRecordingURLProtocol.host)")
        testMixpanel.delegate = self  // mixpanelWillFlush is false: the $delete can't be sent
        testMixpanel.identify(distinctId: "user-a")
        testMixpanel.optOutTracking()
        testMixpanel.optInTracking()
        waitForTrackingQueue(testMixpanel)
        testMixpanel.identify(distinctId: "user-b")
        for i in 0..<60 {  // more than one page of 50
            testMixpanel.people.set(property: "count", to: i)
        }
        waitForTrackingQueue(testMixpanel)
        XCTAssertEqual(peopleQueue(token: token).filter { $0["$set"] != nil }.count, 60)

        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)

        XCTAssertEqual(
            queuedDeletes(token).map { $0["$distinct_id"] as? String }, ["user-a", "user-b"])
        XCTAssertEqual(peopleQueue(token: token).count, 2, "the unsent $set updates are dropped")
        removeDBfile(token)
    }

    func testFlushWhileOptedOutSendsUnsentDelete() {
        OptOutRecordingURLProtocol.reset()
        URLProtocol.registerClass(OptOutRecordingURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(OptOutRecordingURLProtocol.self)
            OptOutRecordingURLProtocol.reset()
        }
        let token = randomId()
        let testMixpanel = Mixpanel.initialize(
            token: token, trackAutomaticEvents: false, flushInterval: 0,
            serverURL: "https://\(OptOutRecordingURLProtocol.host)")
        testMixpanel.delegate = self  // the first send is blocked
        testMixpanel.identify(distinctId: "user-a")
        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)
        XCTAssertEqual(queuedDeletes(token).count, 1, "the $delete is still queued")

        // Later, while the user is still opted out, a flush sends it.
        mixpanelWillFlush = true
        testMixpanel.flush()
        XCTAssertTrue(
            OptOutRecordingURLProtocol.waitForBody(
                path: "/engage", containing: ["\"$delete\"", "\"user-a\""]))
        waitForTrackingQueue(testMixpanel)
        XCTAssertTrue(queuedDeletes(token).isEmpty)
        XCTAssertTrue(OptOutRecordingURLProtocol.bodies(path: "/track").isEmpty, "only the $delete is sent")
        removeDBfile(token)
    }

    func testFlushWhileOptedOutKeepsProfileUpdatesFromOlderVersions() {
        OptOutRecordingURLProtocol.reset()
        URLProtocol.registerClass(OptOutRecordingURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(OptOutRecordingURLProtocol.self)
            OptOutRecordingURLProtocol.reset()
        }
        let token = randomId()
        let testMixpanel = Mixpanel.initialize(
            token: token, trackAutomaticEvents: false, flushInterval: 0, optOutTrackingByDefault: true,
            serverURL: "https://\(OptOutRecordingURLProtocol.host)")
        waitForTrackingQueue(testMixpanel)
        // Older SDK versions kept identified profile updates queued on opt-out.
        testMixpanel.mixpanelPersistence.saveEntity(
            ["$set": ["plan": "pro"] as InternalProperties, "$token": token, "$distinct_id": "user-a"],
            type: .people)

        testMixpanel.flush()
        waitForTrackingQueue(testMixpanel)
        waitForTrackingQueue(testMixpanel)

        XCTAssertTrue(
            OptOutRecordingURLProtocol.bodies(path: "/engage").filter { $0.contains(token) }.isEmpty,
            "nothing but a $delete is sent while opted out")
        XCTAssertEqual(peopleQueue(token: token).count, 1, "the update stays queued, as before")
        removeDBfile(token)
    }

    func testFlushWhileOptedOutCompletesAfterTheDeleteIsSent() {
        OptOutRecordingURLProtocol.reset()
        URLProtocol.registerClass(OptOutRecordingURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(OptOutRecordingURLProtocol.self)
            OptOutRecordingURLProtocol.reset()
        }
        let token = randomId()
        let testMixpanel = Mixpanel.initialize(
            token: token, trackAutomaticEvents: false, flushInterval: 0,
            serverURL: "https://\(OptOutRecordingURLProtocol.host)")
        testMixpanel.delegate = self  // the first send is blocked
        testMixpanel.identify(distinctId: "user-a")
        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)

        mixpanelWillFlush = true
        let flushed = expectation(description: "flush completed")
        // Hold the queue, so a completion that doesn't wait for the send runs first.
        testMixpanel.trackingQueue.async { Thread.sleep(forTimeInterval: 0.3) }
        testMixpanel.flush {
            XCTAssertEqual(OptOutRecordingURLProtocol.peopleRecords(distinctId: "user-a").count, 1)
            flushed.fulfill()
        }
        wait(for: [flushed], timeout: 10)
        removeDBfile(token)
    }

    func testFlushWhileOptedOutStopsAtUpdatesInLaterBatches() {
        OptOutRecordingURLProtocol.reset()
        URLProtocol.registerClass(OptOutRecordingURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(OptOutRecordingURLProtocol.self)
            OptOutRecordingURLProtocol.reset()
        }
        let token = randomId()
        let testMixpanel = Mixpanel.initialize(
            token: token, trackAutomaticEvents: false, flushInterval: 0, optOutTrackingByDefault: true,
            serverURL: "https://\(OptOutRecordingURLProtocol.host)")
        testMixpanel.flushBatchSize = 1
        waitForTrackingQueue(testMixpanel)
        for action in ["$delete", "$set"] {
            testMixpanel.mixpanelPersistence.saveEntity(
                [action: InternalProperties(), "$token": token, "$distinct_id": "user-a"], type: .people)
        }

        let flushed = expectation(description: "flush completed")
        testMixpanel.flush { flushed.fulfill() }
        wait(for: [flushed], timeout: 10)

        let sent = OptOutRecordingURLProtocol.peopleRecords(distinctId: "user-a")
        XCTAssertEqual(sent.count, 1)
        XCTAssertNotNil(sent.first?["$delete"])
        XCTAssertEqual(peopleQueue(token: token).count, 1, "the $set stays queued")
        removeDBfile(token)
    }

    func testRelaunchWithDefaultOptOutSendsOnlyTheOriginalDelete() {
        OptOutRecordingURLProtocol.reset()
        URLProtocol.registerClass(OptOutRecordingURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(OptOutRecordingURLProtocol.self)
            OptOutRecordingURLProtocol.reset()
        }
        let token = randomId()
        var testMixpanel = Mixpanel.initialize(
            token: token, trackAutomaticEvents: false, flushInterval: 0,
            serverURL: "https://\(OptOutRecordingURLProtocol.host)")
        testMixpanel.delegate = self  // the first send is blocked
        testMixpanel.identify(distinctId: "user-a")
        testMixpanel.optOutTracking()
        waitForTrackingQueue(testMixpanel)

        // Simulate an app relaunch with optOutTrackingByDefault.
        Mixpanel.removeInstance(name: token)
        mixpanelWillFlush = true
        testMixpanel = Mixpanel.initialize(
            token: token, trackAutomaticEvents: false, flushInterval: 0, optOutTrackingByDefault: true,
            serverURL: "https://\(OptOutRecordingURLProtocol.host)")
        testMixpanel.delegate = self
        waitForTrackingQueue(testMixpanel)
        let deletes = queuedDeletes(token)
        XCTAssertEqual(deletes.count, 1, "no second $delete for the new anonymous identity")
        XCTAssertEqual(deletes.first?["$distinct_id"] as? String, "user-a")

        testMixpanel.flush()
        XCTAssertTrue(
            OptOutRecordingURLProtocol.waitForBody(
                path: "/engage", containing: ["\"$delete\"", "\"user-a\""]))
        waitForTrackingQueue(testMixpanel)
        let sentDeletes = OptOutRecordingURLProtocol.bodies(path: "/engage").filter {
            $0.contains("\"$delete\"")
        }
        XCTAssertEqual(sentDeletes.count, 1)
        XCTAssertTrue(queuedDeletes(token).isEmpty)
        removeDBfile(token)
    }

    func testDefaultOptOutAtLaunchDoesNotDeleteIdentifiedUser() {
        // Upgrade from 7.2.0: reset() there wiped the stored opt-in, so the user is identified
        // but has no opt-out status, and optOutTrackingByDefault opts them out at launch.
        OptOutRecordingURLProtocol.reset()
        URLProtocol.registerClass(OptOutRecordingURLProtocol.self)
        defer {
            URLProtocol.unregisterClass(OptOutRecordingURLProtocol.self)
            OptOutRecordingURLProtocol.reset()
        }
        let token = randomId()
        var testMixpanel = Mixpanel.initialize(
            token: token, trackAutomaticEvents: false, flushInterval: 0,
            serverURL: "https://\(OptOutRecordingURLProtocol.host)")
        testMixpanel.identify(distinctId: "user-b")
        testMixpanel.track(event: "queued event")
        testMixpanel.people.set(property: "plan", to: "pro")
        waitForTrackingQueue(testMixpanel)
        XCTAssertNil(MixpanelPersistence.loadOptOutStatusFlag(instanceName: token))

        Mixpanel.removeInstance(name: token)
        testMixpanel = Mixpanel.initialize(
            token: token, trackAutomaticEvents: false, flushInterval: 0, optOutTrackingByDefault: true,
            serverURL: "https://\(OptOutRecordingURLProtocol.host)")
        waitForTrackingQueue(testMixpanel)

        XCTAssertTrue(testMixpanel.hasOptedOutTracking())
        XCTAssertTrue(queuedDeletes(token).isEmpty, "the default opt-out must not queue a $delete")
        XCTAssertFalse(
            OptOutRecordingURLProtocol.bodies(path: "/engage").contains { $0.contains("\"$delete\"") },
            "the default opt-out must not send a $delete")
        XCTAssertTrue(
            eventQueue(token: token).contains { $0["event"] as? String == "queued event" },
            "the default opt-out must keep queued events")
        XCTAssertTrue(
            peopleQueue(token: token).contains { $0["$set"] != nil },
            "the default opt-out must keep queued people updates")
        removeDBfile(token)
    }
}
