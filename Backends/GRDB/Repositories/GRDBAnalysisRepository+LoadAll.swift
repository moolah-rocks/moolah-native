import Foundation

extension GRDBAnalysisRepository {
  func loadAll(
    historyAfter: Date?,
    forecastUntil: Date?,
    monthEnd: Int
  ) async throws -> AnalysisData {
    try await loadAll(
      historyAfter: historyAfter,
      forecastUntil: forecastUntil,
      monthEnd: monthEnd,
      onMonthlyBalanceChanges: { _ in })
  }

  func loadAll(
    historyAfter: Date?,
    forecastUntil: Date?,
    monthEnd: Int,
    onMonthlyBalanceChanges: @MainActor @Sendable (MonthlyCashFlow) -> Void
  ) async throws -> AnalysisData {
    let window = MonthlyClosingWindow(
      historyAfter: historyAfter, today: Date(), monthEnd: monthEnd)
    async let breakdown = fetchExpenseBreakdown(monthEnd: monthEnd, after: historyAfter)
    let input = try await monthlyBalanceInputs(window: window, forecastUntil: forecastUntil)
    async let monthly = assembleMonthlyFlowTotals(input.flows, monthEnd: monthEnd)
    async let history = assembleBalanceHistory(input.balances)
    async let closing = assembleMonthlyClosings(input.balances, window: window)

    let (monthlyFlows, monthClosings) = try await (monthly, closing)
    let postedFlows = monthlyFlows.posted
    let flows = Dictionary(uniqueKeysWithValues: postedFlows.map { ($0.month, $0) })
    var previous = monthClosings.opening
    var rows: [MonthlyBalanceChange] = []
    for close in monthClosings.months {
      rows.append(
        MonthlyBalanceChange(
          period: close.period,
          opening: previous,
          closing: close.balance,
          postedFlows: flows[close.period.month],
          investmentTransfers: monthlyFlows.investmentTransfers[close.period.month]))
      previous = close.balance
    }
    let cashFlow = MonthlyCashFlow(postedFlows: postedFlows, balanceChanges: rows.reversed())
    try Task.checkCancellation()
    await onMonthlyBalanceChanges(cashFlow)
    let (balances, categories) = try await (history, breakdown)
    return AnalysisData(
      dailyBalances: balances,
      expenseBreakdown: categories,
      incomeAndExpense: monthlyFlows.reserveAdjusted,
      monthlyCashFlow: cashFlow)
  }
}
