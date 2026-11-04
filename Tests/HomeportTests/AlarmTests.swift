import EventKit
import XCTest
@testable import Homeport

final class AlarmTests: XCTestCase {
    func testTimeAlarmsRoundTrip() throws {
        let alarms = try Alarms.build(from: [["relativeOffset": -900], ["absoluteDate": "2030-01-02T09:00:00Z"]])
        XCTAssertEqual(alarms[0].relativeOffset, -900)
        XCTAssertNotNil(alarms[1].absoluteDate)
        XCTAssertEqual(try Alarms.build(from: Alarms.json(alarms)).map(AlarmEdits.signature),
                       alarms.map(AlarmEdits.signature))
    }

    func testInvalidNestedFieldsAreRejectedWithTheirIndex() {
        let invalid: [Any] = [
            ["location": "a place"], ["relativeOffset": -60, "proximity": "arrive"],
            ["offset": -60], ["relativeOffset": "soon"], ["absoluteDate": "invalid"],
            ["relativeOffset": -60, "absoluteDate": "2030-01-02"], [:], "invalid"
        ]
        for entry in invalid {
            XCTAssertThrowsError(try Alarms.build(from: [["relativeOffset": -60], entry])) { error in
                XCTAssertTrue(String(describing: error).contains("alarm[1]"))
            }
        }
    }

    func testTimedEditsPreserveExistingPlaceTriggersAndReplacementStillNeedsConfirmation() throws {
        let reminder = EKReminder(eventStore: EKEventStore())
        let place = EKAlarm()
        place.structuredLocation = EKStructuredLocation(title: "Existing place")
        place.proximity = .enter
        reminder.addAlarm(place)
        reminder.addAlarm(EKAlarm(relativeOffset: 0))
        XCTAssertTrue(AlarmEdits.signature(place).hasPrefix("loc:"))
        XCTAssertEqual(Alarms.json(reminder.alarms ?? []).count, 2)
        try AlarmEdits.apply(to: reminder, ["removeAlarms": [["relativeOffset": 0]],
                                          "addAlarms": [["relativeOffset": -60]]])
        XCTAssertEqual(reminder.alarms?.count, 2)
        XCTAssertTrue(reminder.alarms?.contains { $0.structuredLocation != nil } == true)
        XCTAssertThrowsError(try AlarmEdits.apply(to: reminder, ["setAlarms": []]))
        XCTAssertEqual(reminder.alarms?.count, 2)
        try AlarmEdits.apply(to: reminder, ["setAlarms": [], "confirmReplace": true])
        XCTAssertTrue(reminder.alarms?.isEmpty ?? true)
    }
}
