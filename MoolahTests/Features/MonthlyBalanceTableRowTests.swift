import Foundation
import Testing

@testable import Moolah

struct MonthlyBalanceTableRowTests {
  @Test("Running totals add each month from the top of the table")
  func accumulatesInDisplayedOrder() {
    let rows = MonthlyBalanceTableRow.withRunningTotals([
      month("202606", availableFunds: 10, netWorth: 30),
      month("202605", availableFunds: -5, netWorth: 2),
      month("202604", availableFunds: 50, netWorth: -8),
    ])

    #expect(rows.map(\.id) == ["202606", "202605", "202604"])
    #expect(rows.map { $0.runningAvailableFundsChange?.quantity } == [10, 5, 55])
    #expect(rows.map { $0.runningNetWorthChange?.quantity } == [30, 32, 24])
  }

  @Test("A missing change affects only its own running total")
  func keepsIndependentRunningTotalAvailable() {
    let rows = MonthlyBalanceTableRow.withRunningTotals([
      month("202606", availableFunds: 10, netWorth: 30),
      month("202605", availableFunds: -5, netWorth: nil),
      month("202604", availableFunds: 50, netWorth: -8),
    ])

    #expect(rows.map { $0.runningAvailableFundsChange?.quantity } == [10, 5, 55])
    #expect(rows.map { $0.runningNetWorthChange?.quantity } == [30, nil, nil])
  }

  private func month(
    _ key: String, availableFunds: Decimal, netWorth: Decimal?
  ) -> MonthlyBalanceChange {
    let date = Date(timeIntervalSince1970: 0)
    let period = MonthlyBalancePeriod(month: key, interval: date..<date, isCurrent: false)
    let zero = amount(0)
    let opening = MonthlyBalanceClosing(currentFunds: zero, fundedEarmarks: zero, netWorth: zero)
    let closing = MonthlyBalanceClosing(
      currentFunds: amount(availableFunds), fundedEarmarks: zero, netWorth: netWorth.map(amount))
    return MonthlyBalanceChange(
      period: period, opening: opening, closing: closing, postedFlows: nil, investmentTransfers: nil
    )
  }

  private func amount(_ quantity: Decimal) -> InstrumentAmount {
    InstrumentAmount(quantity: quantity, instrument: .defaultTestInstrument)
  }
}
