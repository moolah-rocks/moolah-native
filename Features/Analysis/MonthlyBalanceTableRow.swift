struct MonthlyBalanceTableRow {
  let month: MonthlyBalanceChange
  let runningAvailableFundsChange: InstrumentAmount?
  let runningNetWorthChange: InstrumentAmount?

  /// Accumulate each metric in display order, leaving it unknown after a missing change.
  static func withRunningTotals(_ months: [MonthlyBalanceChange]) -> [Self] {
    months.reduce(into: []) { rows, month in
      var availableFunds = month.availableFundsChange
      var netWorth = month.netWorthChange
      if let previous = rows.last {
        availableFunds = add(previous.runningAvailableFundsChange, availableFunds)
        netWorth = add(previous.runningNetWorthChange, netWorth)
      }
      rows.append(
        Self(
          month: month, runningAvailableFundsChange: availableFunds, runningNetWorthChange: netWorth
        ))
    }
  }

  private static func add(
    _ running: InstrumentAmount?, _ change: InstrumentAmount?
  ) -> InstrumentAmount? {
    guard let running, let change else { return nil }
    return running + change
  }
}

extension MonthlyBalanceTableRow: Identifiable {
  var id: String { month.id }
}
