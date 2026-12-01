import Foundation

/// How a time is written for a model: the person's own clock, offset included.
///
/// ## Why (P16, build 29)
///
/// The prompt used to give "now" in UTC (`2026-12-01T18:00:00Z`) and name the
/// time zone separately. Asked "remind me in 10 minutes" at 20:00 in Athens,
/// the cloud model read 18:00 as the local clock, added ten minutes and
/// labelled it +02:00 — a reminder two hours in the past, delivered at once.
/// Absolute times ("tomorrow at 9") never start from "now", which is why
/// only relative ones broke. Written in local time with the offset, the clock
/// reading and the instant agree, so there is nothing to convert.
public enum ModelTime {

    /// `2026-12-01T20:00:00+02:00`
    public static func iso(_ date: Date, in timeZone: TimeZone) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }

    /// `Tuesday 1 December 2026, 20:00`
    public static func spoken(_ date: Date, in timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "EEEE d MMMM yyyy, HH:mm"
        return formatter.string(from: date)
    }
}
