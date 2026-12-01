import AssistantDomain
import XCTest
@testable import AssistantCore

/// P16 (build 29): "remind me in 10 minutes" at 20:00 in Athens became a
/// reminder at 18:10 Athens time — two hours in the past — because the prompt
/// gave "now" in UTC and the model treated 18:00 as the local clock.
final class ModelTimeTests: XCTestCase {
    /// Tuesday 1 December 2026, 18:00 UTC = 20:00 in Athens.
    private let now = Date(timeIntervalSince1970: 1_796_148_000)
    private let athens = TimeZone(identifier: "Europe/Athens")!

    func testTimesAreWrittenOnTheLocalClockWithTheOffset() {
        XCTAssertEqual(ModelTime.iso(now, in: athens), "2026-12-01T20:00:00+02:00")
        XCTAssertEqual(ModelTime.spoken(now, in: athens), "Tuesday 1 December 2026, 20:00")
    }

    func testThePromptGivesNowAndEventsInLocalTimeNotUTC() {
        let event = CalendarItem(
            title: "Barber",
            start: now.addingTimeInterval(TimeSpan.hours(16)),
            end: now.addingTimeInterval(TimeSpan.hours(17))
        )
        let context = AssistantContext(
            conversation: Conversation(createdAt: now),
            profile: UserProfile(timeZoneIdentifier: "Europe/Athens"),
            settings: AssistantSettings(),
            relevantMemories: [],
            outstandingTasks: [],
            upcomingEvents: [event],
            now: now,
            calendar: Calendar(identifier: .gregorian)
        )

        let prompt = SystemPromptBuilder().systemPrompt(for: context)

        XCTAssertTrue(prompt.contains("Tuesday 1 December 2026, 20:00"), prompt)
        XCTAssertTrue(prompt.contains("2026-12-01T20:00:00+02:00"))
        XCTAssertTrue(prompt.contains("Barber — 2026-12-02T12:00:00+02:00"))
        XCTAssertFalse(prompt.contains("18:00:00Z"), "the UTC clock reading is what misled the model")
    }
}
