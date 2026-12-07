import Foundation

@testable import Moolah

/// Test double for `AnalysisRepository` that records how `AnalysisStore` drives
/// it — the number of loads and the most recent `after` window — and returns a
/// configurable set of daily balances.
/// Verifies `loadAll`'s cache gate (narrowing must not refetch; widening or a
/// forecast change must).
actor RecordingAnalysisRepository: AnalysisRepository {
  private(set) var loadCount = 0
  private(set) var lastAfter: Date?
  private let breakdown: [ExpenseBreakdown]
  private let balances: [DailyBalance]
  private let postedFlows: [MonthlyIncomeExpense]

  init(
    breakdown: [ExpenseBreakdown] = [],
    balances: [DailyBalance] = [
      DailyBalance(
        date: Date(),
        balance: InstrumentAmount(quantity: 100, instrument: .defaultTestInstrument))
    ],
    postedFlows: [MonthlyIncomeExpense] = []
  ) {
    self.breakdown = breakdown
    self.balances = balances
    self.postedFlows = postedFlows
  }

  func loadAll(
    historyAfter: Date?, forecastUntil: Date?, monthEnd: Int
  ) async throws -> AnalysisData {
    let daily = try await fetchDailyBalances(after: historyAfter, forecastUntil: forecastUntil)
    return AnalysisData(
      dailyBalances: daily, expenseBreakdown: breakdown, incomeAndExpense: [],
      monthlyCashFlow: MonthlyCashFlow(postedFlows: postedFlows))
  }

  func fetchDailyBalances(after: Date?, forecastUntil: Date?) async throws -> [DailyBalance] {
    loadCount += 1
    lastAfter = after
    return balances
  }

  func fetchExpenseBreakdown(
    monthEnd: Int, after: Date?
  ) async throws -> [ExpenseBreakdown] { breakdown }

  func fetchIncomeAndExpense(
    monthEnd: Int, after: Date?
  ) async throws -> [MonthlyIncomeExpense] { [] }

  func fetchCategoryBalances(
    dateRange: ClosedRange<Date>,
    transactionType: TransactionType,
    filters: TransactionFilter?,
    targetInstrument: Instrument
  ) async throws -> CategoryBalances { CategoryBalances(byCategory: [:], uncategorised: nil) }
}
