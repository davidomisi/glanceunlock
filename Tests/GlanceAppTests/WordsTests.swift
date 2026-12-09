import XCTest
import GlanceCore
@testable import GlanceApp

final class WordsTests: XCTestCase {
  func testStatusLinePerBlock() {
    let lines: [GlanceBlock: String] = [
      .none: "Ready. Tap a key and look at the camera.",
      .disabled: "Off. The lock screen asks for your password.",
      .noFace: "Add your face above to turn this on.",
      .noPassword: "No login password stored. Update it below.",
      .stalePassword: "Stored password no longer works. Update it below.",
      .notArmed: "Password needed once: the Mac restarted.",
      .tooManyFailures: "Password needed once: your face was not recognised 5 times.",
      .passwordAge: "Password needed once: 48 hours since you last typed it.",
      .cameraChanged: "The Brio was unplugged while locked: type your password once. Or it is not the enrolled camera and port.",
      .lidOpen: "Not at your desk: the lid is open.",
      .displayMissing: "Not at your desk: a monitor is missing.",
      .cameraMissing: "Not at your desk: the Brio is not connected.",
    ]
    for (block, text) in lines {
      let line = Words.statusLine(block)
      XCTAssertEqual(line.text, text)
      // Orange is for the one state the owner has to act on.
      XCTAssertEqual(line.needsAction, block == .stalePassword, "\(block)")
    }
  }

  func testResultText() {
    let at = Date(timeIntervalSince1970: 0)
    XCTAssertEqual(Words.result(UnlockEvent(at: at, result: .unlocked, milliseconds: 1840)), "Unlocked in 1.8 s")
    XCTAssertEqual(Words.result(UnlockEvent(at: at, result: .noMatch, milliseconds: 900)), "Face not recognised")
    XCTAssertEqual(Words.result(UnlockEvent(at: at, result: .notLive, milliseconds: 900)), "Face not recognised")
    XCTAssertEqual(Words.result(UnlockEvent(at: at, result: .noFace, milliseconds: 10_000)), "No face seen")
    XCTAssertEqual(Words.result(UnlockEvent(at: at, result: .stalePassword, milliseconds: 2500)), "Stored password refused")
    XCTAssertEqual(Words.result(UnlockEvent(at: at, result: .aborted, milliseconds: 300)), "Scan stopped")
  }

  func testDuration() {
    XCTAssertEqual(Words.duration(milliseconds: 1840), "1.8 s")
    XCTAssertEqual(Words.duration(milliseconds: 0), "0.0 s")
    XCTAssertEqual(Words.duration(milliseconds: 10_000), "10.0 s")
  }

  func testTime() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Europe/Amsterdam")!
    func date(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int) -> Date {
      calendar.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
    }
    let now = date(2026, 12, 1, 20, 30)
    XCTAssertEqual(Words.time(date(2026, 12, 1, 9, 14), now: now, calendar: calendar), "Today 09:14")
    XCTAssertEqual(Words.time(date(2026, 11, 30, 23, 59), now: now, calendar: calendar), "Yesterday 23:59")
    XCTAssertEqual(Words.time(date(2026, 11, 28, 7, 5), now: now, calendar: calendar), "28 Nov 07:05")
    XCTAssertEqual(Words.time(date(2025, 11, 28, 7, 5), now: now, calendar: calendar), "28 Nov 2025 07:05")
    XCTAssertEqual(Words.rateLimited(until: date(2026, 12, 1, 14, 32), calendar: calendar), "Too many attempts. Try again at 14:32.")
  }

  func testMarksLightByDirection() {
    XCTAssertEqual(Setup().shownMarks, 0)
    let setup = Setup(step: .scan, marks: 1 << 15 | 1)
    XCTAssertTrue(setup.lit(0))
    XCTAssertTrue(setup.lit(15))
    XCTAssertFalse(setup.lit(1))
    // A failed scan shows nothing lit, a finished one every mark.
    XCTAssertEqual(Setup(step: .scan, marks: 3, failure: .cameraMissing).shownMarks, 0)
    XCTAssertEqual(Setup(step: .done).shownMarks, EnrolmentRing.full)
  }

  func testCircleWords() {
    XCTAssertEqual(Words.hint(.holdStill), "Look straight at the camera")
    XCTAssertEqual(Words.hint(.turnHead, pass: 1), "Move your head slowly to complete the circle.")
    XCTAssertEqual(Words.hint(.turnHead, pass: 2), "Move your head slowly to complete the circle a second time.")
    XCTAssertEqual(Words.hint(.passDone, pass: 1), "First scan complete.")
  }

  func testProgressBounds() {
    let frame = Data(count: 4)
    XCTAssertNotNil(Wire.progress(preview: frame, width: 2, height: 2, marks: EnrolmentRing.full, pass: 2, passes: 2, hint: 6))
    XCTAssertNil(Wire.progress(preview: frame, width: 2, height: 2, marks: 1 << 60, pass: 1, passes: 2, hint: 5))
    XCTAssertNil(Wire.progress(preview: frame, width: 2, height: 2, marks: 0, pass: 3, passes: 2, hint: 5))
    XCTAssertNil(Wire.progress(preview: frame, width: 2, height: 2, marks: 0, pass: 0, passes: 2, hint: 5))
    XCTAssertNil(Wire.progress(preview: frame, width: 2, height: 2, marks: 0, pass: 1, passes: 0, hint: 5))
    XCTAssertNil(Wire.progress(preview: frame, width: 2, height: 2, marks: 0, pass: 1, passes: 2, hint: 99))
  }

  func testServerCheck() {
    XCTAssertTrue(Wire.mayTalk(peerUID: 0, replied: true))
    XCTAssertFalse(Wire.mayTalk(peerUID: 501, replied: true))
    // Before the first reply the uid is not the peer's: a fresh connection can read 0.
    XCTAssertFalse(Wire.mayTalk(peerUID: 0, replied: false))
    XCTAssertFalse(Wire.mayTalk(peerUID: uid_t.max, replied: true))
  }

  func testPreviewSize() {
    XCTAssertNotNil(Wire.preview(Data(count: 340 * 340), width: 340, height: 340))
    XCTAssertNotNil(Wire.preview(Data(count: 6), width: 3, height: 2))
    XCTAssertNil(Wire.preview(Data(count: 341 * 340), width: 341, height: 340))
    XCTAssertNil(Wire.preview(Data(count: 340 * 341), width: 340, height: 341))
    XCTAssertNil(Wire.preview(Data(count: 5), width: 3, height: 2))
    XCTAssertNil(Wire.preview(Data(), width: 0, height: 0))
    XCTAssertNil(Wire.preview(Data(count: 4), width: -2, height: -2))
    XCTAssertNil(Wire.preview(Data(), width: Int.max, height: Int.max))
  }
}
