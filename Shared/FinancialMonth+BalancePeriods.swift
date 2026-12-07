import Foundation

extension FinancialMonth {
  /// The UTC financial months that intersect the loaded ledger, including an
  /// incomplete current month. A cutoff beyond a short month uses its last day.
  static func balancePeriods(
    from firstDate: Date, through today: Date, monthEnd: Int
  ) -> [MonthlyBalancePeriod] {
    let calendar = Calendar.utc
    let first = key(for: firstDate, monthEnd: monthEnd)
    let last = key(for: today, monthEnd: monthEnd)
    guard (1...31).contains(monthEnd), firstDate <= today,
      var month = date(forKey: first),
      let previousMonth = calendar.date(byAdding: .month, value: -1, to: month),
      var start = dayAfterCutoff(in: previousMonth, monthEnd: monthEnd),
      let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: today))
    else { return [] }
    var periods: [MonthlyBalancePeriod] = []
    while let boundary = dayAfterCutoff(in: month, monthEnd: monthEnd),
      let nextMonth = calendar.date(byAdding: .month, value: 1, to: month)
    {
      let label = key(for: month, monthEnd: monthEnd)
      let end = min(boundary, tomorrow)
      guard start < end else { break }
      periods.append(
        MonthlyBalancePeriod(month: label, interval: start..<end, isCurrent: label == last))
      start = boundary
      month = nextMonth
    }
    return periods
  }

  private static func dayAfterCutoff(in month: Date, monthEnd: Int) -> Date? {
    let calendar = Calendar.utc
    guard let monthRange = calendar.range(of: .day, in: .month, for: month) else { return nil }
    let day = min(monthEnd, monthRange.count)
    return calendar.date(byAdding: .day, value: day, to: calendar.startOfDay(for: month))
  }
}

extension FinancialMonth {
  static func displayLabel(from start: Date, through end: Date) -> String {
    let calendar = Calendar.utc
    let startMonth = calendar.component(.month, from: start)
    let startYear = calendar.component(.year, from: start)
    let endMonth = calendar.component(.month, from: end)
    let endYear = calendar.component(.year, from: end)

    if startYear == endYear, startMonth == endMonth {
      return "\(Self.monthName(start)) \(startYear)"
    }
    if startYear == endYear {
      return "\(Self.monthName(start)) – \(Self.monthName(end)) \(endYear)"
    }
    return "\(Self.monthName(start)) \(startYear) – \(Self.monthName(end)) \(endYear)"
  }

  /// Localized abbreviated month name for `date`, pinned to UTC so a
  /// midnight-UTC day token names the correct month in every zone.
  private static func monthName(_ date: Date) -> String {
    var style = Date.FormatStyle.dateTime.month(.abbreviated)
    style.timeZone = .gmt
    return date.formatted(style)
  }
}
