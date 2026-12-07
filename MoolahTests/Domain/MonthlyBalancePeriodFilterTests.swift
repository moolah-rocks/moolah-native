import Foundation
import Testing

@testable import Moolah

struct MonthlyBalancePeriodFilterTests {
  @Test("Drilling into a balance change filters posted transactions by the financial month")
  func filtersPostedTransactionsForTheWholePeriod() {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let end = Date(timeIntervalSince1970: 1_702_000_000)
    let month = MonthlyBalancePeriod(month: "202311", interval: start..<end, isCurrent: false)
    let filter = month.transactionsFilter

    #expect(filter.dateInterval == start..<end)
    #expect(filter.scheduled == .nonScheduledOnly)
  }
}
