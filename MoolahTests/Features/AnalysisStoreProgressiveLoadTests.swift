import Foundation
import Testing

@testable import Moolah

@MainActor
struct AnalysisStoreProgressiveLoadTests {
  @Test("Monthly balances appear before the graph finishes loading")
  func publishesMonthlyBalancesFirst() async throws {
    let repository = ProgressiveAnalysisRepository()
    let store = try makeStore(repository)
    let task = Task { await store.loadAll() }
    await repository.allowMonthlyBalances.open()
    await repository.publishedMonthlyBalances.wait()

    #expect(store.monthlyCashFlow.balanceChanges.first?.closing.netWorth?.quantity == 100)
    #expect(store.dailyBalances.isEmpty)
    #expect(store.isLoadingInitialHistory)

    await repository.allowHistory.open()
    await task.value
    #expect(store.monthlyCashFlow.balanceChanges.first?.closing.netWorth?.quantity == 200)
    #expect(store.dailyBalances.first?.balance.quantity == 200)
    #expect(!store.isLoadingInitialHistory)
  }

  @Test("Monthly balances arriving after cancellation are discarded")
  func discardsMonthlyBalancesAfterCancellation() async throws {
    let repository = ProgressiveAnalysisRepository()
    let store = try makeStore(repository)
    let task = Task { await store.loadAll() }
    await repository.started.wait()
    task.cancel()
    await repository.allowMonthlyBalances.open()
    await repository.allowHistory.open()
    await task.value

    #expect(store.monthlyCashFlow.balanceChanges.isEmpty)
    #expect(store.dailyBalances.isEmpty)
    #expect(store.error == nil)
  }

  private func makeStore(_ repository: ProgressiveAnalysisRepository) throws -> AnalysisStore {
    let defaults = try #require(UserDefaults(suiteName: "com.moolah.test.\(UUID())"))
    return AnalysisStore(
      repository: repository, conversionService: FakeConversionService.passthrough,
      defaults: defaults)
  }
}

private actor ProgressiveAnalysisRepository: AnalysisRepository {
  let started = AsyncGate()
  let allowMonthlyBalances = AsyncGate()
  let publishedMonthlyBalances = AsyncGate()
  let allowHistory = AsyncGate()

  func loadAll(
    historyAfter: Date?,
    forecastUntil: Date?,
    monthEnd: Int,
    onMonthlyBalanceChanges: @MainActor @Sendable (MonthlyCashFlow) -> Void
  ) async throws -> AnalysisData {
    await started.open()
    await allowMonthlyBalances.wait()
    await onMonthlyBalanceChanges(cashFlow(worth: 100))
    await publishedMonthlyBalances.open()
    await allowHistory.wait()
    return AnalysisData(
      dailyBalances: [DailyBalance(date: Date(), balance: amount(200))],
      expenseBreakdown: [],
      incomeAndExpense: [],
      monthlyCashFlow: cashFlow(worth: 200))
  }

  func fetchDailyBalances(after: Date?, forecastUntil: Date?) async throws -> [DailyBalance] { [] }

  func fetchExpenseBreakdown(monthEnd: Int, after: Date?) async throws -> [ExpenseBreakdown] { [] }

  func fetchIncomeAndExpense(monthEnd: Int, after: Date?) async throws -> [MonthlyIncomeExpense] {
    []
  }

  func fetchCategoryBalances(
    dateRange: ClosedRange<Date>,
    transactionType: TransactionType,
    filters: TransactionFilter?,
    targetInstrument: Instrument
  ) async throws -> CategoryBalances {
    CategoryBalances(byCategory: [:], uncategorised: nil)
  }

  private func cashFlow(worth: Decimal) -> MonthlyCashFlow {
    let start = Date(timeIntervalSince1970: 1_704_067_200)
    let period = MonthlyBalancePeriod(
      month: "202401", interval: start..<start.addingTimeInterval(86_400), isCurrent: false)
    let closing = MonthlyBalanceClosing(
      currentFunds: amount(worth), fundedEarmarks: amount(0), netWorth: amount(worth))
    let row = MonthlyBalanceChange(
      period: period, opening: nil, closing: closing, postedFlows: nil,
      investmentTransfers: nil)
    return MonthlyCashFlow(balanceChanges: [row])
  }

  private func amount(_ quantity: Decimal) -> InstrumentAmount {
    InstrumentAmount(quantity: quantity, instrument: .defaultTestInstrument)
  }
}
