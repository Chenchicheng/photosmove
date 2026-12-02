import Foundation

struct JournalEntry: Sendable {
    let id: String
    let date: Date?
}

struct JournalDay: Identifiable, Sendable {
    let date: Date
    let ids: [String]
    var id: Date { date }
}

/// A chronological index independent of the randomized cleanup queue and marks.
struct TimeJournalIndex: Sendable {
    let years: [Int]
    let unknownIDs: [String]
    private let yearIDs: [Int: [String]]
    private let monthDays: [Int: [Int: [JournalDay]]]

    init(entries: [JournalEntry], calendar: Calendar) {
        let dated = entries.filter { $0.date != nil }.sorted {
            if $0.date != $1.date { return $0.date! < $1.date! }
            return $0.id < $1.id
        }
        unknownIDs = entries.filter { $0.date == nil }.map(\.id).sorted()
        var byYear: [Int: [String]] = [:]
        var byMonth: [Int: [Int: [Date: [String]]]] = [:]
        for entry in dated {
            guard let date = entry.date else { continue }
            let year = calendar.component(.year, from: date)
            let month = calendar.component(.month, from: date)
            let day = calendar.startOfDay(for: date)
            byYear[year, default: []].append(entry.id)
            byMonth[year, default: [:]][month, default: [:]][day, default: []].append(entry.id)
        }
        years = byYear.keys.sorted(by: >)
        yearIDs = byYear
        monthDays = byMonth.mapValues { months in
            months.mapValues { days in
                days.keys.sorted().map { JournalDay(date: $0, ids: days[$0]!) }
            }
        }
    }

    func ids(year: Int, month: Int? = nil) -> [String] {
        if let month { return days(year: year, month: month).flatMap(\.ids) }
        return yearIDs[year] ?? []
    }

    func days(year: Int, month: Int) -> [JournalDay] {
        monthDays[year]?[month] ?? []
    }
}
