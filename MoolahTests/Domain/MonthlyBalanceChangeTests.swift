import Foundation
import Testing

@testable import Moolah

struct MonthlyBalanceChangeTests {
  @Test("Short months close on their final day and the current month stops today")
  func financialPeriodsUseUTCClosingDays() throws {
    let from = try date(2025, 2, 12)
    let today = try date(2025, 3, 8)
    let periods = FinancialMonth.balancePeriods(from: from, through: today, monthEnd: 30)
    #expect(periods.map(\.month) == ["202502", "202503"])
    #expect(
      periods.map(\.interval) == [
        try date(2025, 1, 31)..<date(2025, 3, 1),
        try date(2025, 3, 1)..<date(2025, 3, 9),
      ])
    #expect(periods.map(\.isCurrent) == [false, true])
  }

  @Test("Missing net worth does not suppress available funds or its explanation")
  func unavailableNetWorthLeavesAvailableFundsVisible() throws {
    let month = MonthlyBalancePeriod(
      month: "202510",
      interval: try date(2025, 9, 8)..<date(2025, 10, 8),
      isCurrent: false)
    let opening = MonthlyBalanceClosing(
      currentFunds: amount(2_000), fundedEarmarks: amount(1_000), netWorth: nil)
    let closing = MonthlyBalanceClosing(
      currentFunds: amount(1_600), fundedEarmarks: amount(500), netWorth: nil)
    let row = MonthlyBalanceChange(
      period: month, opening: opening, closing: closing, postedFlows: nil,
      investmentTransfers: nil)

    #expect(row.availableFundsChange?.quantity == 100)
    #expect(row.netWorthChange == nil)
    #expect(row.breakdown.first { $0.kind == .earmarks }?.availableFunds?.quantity == 500)
  }

  @Test("An unavailable investment transfer leaves the Net Worth breakdown intact")
  func unavailableInvestmentTransferLeavesNetWorthExplanationVisible() throws {
    let month = MonthlyBalancePeriod(
      month: "202510",
      interval: try date(2025, 9, 8)..<date(2025, 10, 8),
      isCurrent: false)
    let opening = MonthlyBalanceClosing(
      currentFunds: amount(2_000), fundedEarmarks: amount(1_000), netWorth: amount(3_000))
    let closing = MonthlyBalanceClosing(
      currentFunds: amount(1_600), fundedEarmarks: amount(500), netWorth: amount(3_050))
    let row = MonthlyBalanceChange(
      period: month, opening: opening, closing: closing, postedFlows: nil,
      investmentTransfers: .unavailable)
    let transfer = try #require(row.breakdown.first { $0.kind == .investmentTransfers })
    let valuation = try #require(row.breakdown.first { $0.kind == .valuation })

    #expect(transfer.availableFunds == nil)
    #expect(valuation.availableFunds == nil)
    #expect(valuation.netWorth == amount(50))
  }

  private func date(_ year: Int, _ month: Int, _ day: Int) throws -> Date {
    try #require(Calendar.utc.date(from: DateComponents(year: year, month: month, day: day)))
  }

  private func amount(_ quantity: Decimal) -> InstrumentAmount {
    InstrumentAmount(quantity: quantity, instrument: .AUD)
  }
}
