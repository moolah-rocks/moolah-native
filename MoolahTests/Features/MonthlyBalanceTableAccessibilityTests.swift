import Foundation
import Testing

@testable import Moolah

@MainActor
struct MonthlyBalanceTableAccessibilityTests {
  @Test("A closed month announces both changes and closing balances")
  func closedMonthAnnouncesChangesAndClosingBalances() {
    let row = balanceRow(isCurrent: false, closingWorth: 3_200)
    let label = MonthlyBalanceTableCard.accessibilityLabel(for: row)

    #expect(label.hasPrefix(row.period.label))
    #expect(label.contains("Available Funds change \(amount(-200).signedFormatted)."))
    #expect(label.contains("Closing \(amount(1_300).formatted)."))
    #expect(label.contains("Net Worth change \(amount(200).signedFormatted)."))
    #expect(label.contains("Closing \(amount(3_200).formatted)."))
  }

  @Test("A current month announces its as-of balance and missing Net Worth")
  func currentMonthAnnouncesAsOfBalanceAndMissingValue() {
    let row = balanceRow(isCurrent: true, closingWorth: nil)
    let label = MonthlyBalanceTableCard.accessibilityLabel(for: row)

    #expect(label.contains("As of "))
    #expect(label.contains(amount(1_300).formatted))
    #expect(label.contains("Net Worth change unavailable."))
    #expect(label.contains("Balance unavailable."))
  }

  private func balanceRow(isCurrent: Bool, closingWorth: Decimal?) -> MonthlyBalanceChange {
    let start = Date(timeIntervalSince1970: 1_704_067_200)
    let period = MonthlyBalancePeriod(
      month: "202401", interval: start..<start.addingTimeInterval(86_400), isCurrent: isCurrent)
    let opening = MonthlyBalanceClosing(
      currentFunds: amount(2_000), fundedEarmarks: amount(500), netWorth: amount(3_000))
    let closing = MonthlyBalanceClosing(
      currentFunds: amount(1_700), fundedEarmarks: amount(400), netWorth: closingWorth.map(amount))
    return MonthlyBalanceChange(
      period: period, opening: opening, closing: closing, postedFlows: nil,
      investmentTransfers: nil)
  }

  private func amount(_ quantity: Decimal) -> InstrumentAmount {
    InstrumentAmount(quantity: quantity, instrument: .defaultTestInstrument)
  }
}
