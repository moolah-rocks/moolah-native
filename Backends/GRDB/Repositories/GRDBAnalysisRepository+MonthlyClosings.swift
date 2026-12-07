import Foundation

extension GRDBAnalysisRepository {
  func assembleMonthlyClosings(
    _ aggregation: DailyBalancesAggregation, window: MonthlyClosingWindow
  ) async throws -> MonthlyClosings {
    let failures = AnalysisConversionFailureCollector()
    defer { logConversionFailures(failures, operation: "monthlyClosings") }
    return try await Self.monthlyClosings(
      aggregation: aggregation,
      window: window,
      instrument: instrument,
      conversionService: conversionService,
      handleConversionFailure: { error, request in
        failures.record(
          error,
          instrumentId: request.amount.instrument.id,
          context: "closingDate=\(request.date.ISO8601Format())")
      })
  }

  struct MonthlyClosings: Sendable {
    var opening: MonthlyBalanceClosing?
    var months: [(period: MonthlyBalancePeriod, balance: MonthlyBalanceClosing)] = []
  }

  private struct MonthlyClosingPlan {
    let period: MonthlyBalancePeriod
    let accumulation: PositionBook.DailyBalanceAccumulation
  }

  struct MonthlyClosingWindow: Sendable {
    let historyAfter: Date?
    let today: Date
    let monthEnd: Int
  }

  @concurrent
  static func monthlyClosings(
    aggregation: DailyBalancesAggregation,
    window: MonthlyClosingWindow,
    instrument: Instrument,
    conversionService: any InstrumentConversionService,
    handleConversionFailure: @Sendable (any Error, BatchConversionRequest) -> Void
  ) async throws -> MonthlyClosings {
    let context = DailyBalancesAssemblyContext(
      investmentAccountIds: aggregation.investmentAccountIds,
      instrumentMap: aggregation.instrumentMap,
      profileInstrument: instrument,
      conversionService: conversionService)
    let plans = Self.planMonthlyClosings(aggregation, window: window, context: context)
    let requests = plans.flatMap { $0.accumulation.tags.map(\.request) }
    let outcomes = try await conversionService.convertResultBatch(requests)
    var offset = 0
    let months = try plans.map { plan in
      let next = offset + plan.accumulation.tags.count
      let result = try Self.monthlyClosing(
        plan.accumulation,
        outcomes: outcomes[offset..<next],
        instrument: instrument,
        handleConversionFailure: handleConversionFailure)
      offset = next
      return (period: plan.period, balance: result)
    }
    let zero = InstrumentAmount.zero(instrument: instrument)
    let hasPriorActivity =
      !aggregation.priorAccountRows.isEmpty || !aggregation.priorEarmarkRows.isEmpty
    let opening =
      hasPriorActivity
      ? nil : MonthlyBalanceClosing(currentFunds: zero, fundedEarmarks: zero, netWorth: zero)
    return MonthlyClosings(opening: opening, months: months)
  }

  private static func planMonthlyClosings(
    _ aggregation: DailyBalancesAggregation,
    window: MonthlyClosingWindow,
    context: DailyBalancesAssemblyContext
  ) -> [MonthlyClosingPlan] {
    let accountDays = Dictionary(grouping: aggregation.accountRows, by: \.day)
    let earmarkDays = Dictionary(grouping: aggregation.earmarkRows, by: \.day)
    let days = Set(accountDays.keys).union(earmarkDays.keys).sorted().compactMap { key in
      Self.parseDayString(key).map { (key: key, date: $0) }
    }
    let hasPriorActivity =
      !aggregation.priorAccountRows.isEmpty || !aggregation.priorEarmarkRows.isEmpty
    guard let firstDay = (hasPriorActivity ? window.historyAfter : nil) ?? days.first?.date
    else { return [] }
    let periods = FinancialMonth.balancePeriods(
      from: firstDay, through: window.today, monthEnd: window.monthEnd)
    let balanceContext = PositionBook.BalanceContext(
      investmentAccountIds: context.investmentAccountIds,
      profileInstrument: context.profileInstrument,
      rule: .allLegs,
      conversionService: context.conversionService)
    var book = Self.seedPriorBook(
      accountRows: aggregation.priorAccountRows,
      earmarkRows: aggregation.priorEarmarkRows,
      context: context)
    var cursor = 0
    return periods.map { period in
      while cursor < days.count, days[cursor].date < period.interval.upperBound {
        let key = days[cursor].key
        Self.applyDailyDeltas(
          accountRows: accountDays[key] ?? [],
          earmarkRows: earmarkDays[key] ?? [],
          context: context,
          into: &book)
        cursor += 1
      }
      let closingDay = Calendar.utc.startOfDay(for: period.lastDay)
      var accumulation = book.dailyBalanceRequests(on: closingDay, context: balanceContext)
      accumulation.tags.removeAll { $0.request.amount.quantity == 0 }
      return MonthlyClosingPlan(period: period, accumulation: accumulation)
    }
  }

  /// A missing investment quote affects net worth. A missing earmark price
  /// affects available funds. Both share the current account subtotal.
  private static func monthlyClosing(
    _ accumulation: PositionBook.DailyBalanceAccumulation,
    outcomes: ArraySlice<BatchConversionOutcome>,
    instrument: Instrument,
    handleConversionFailure: (any Error, BatchConversionRequest) -> Void
  ) throws -> MonthlyBalanceClosing {
    var current: Decimal? = accumulation.bankFastPath
    var investments: Decimal? = accumulation.investmentsFastPath
    var earmarks = accumulation.earmarkFastPath
    var hasUnpricedEarmark = false
    for (tag, outcome) in zip(accumulation.tags, outcomes) {
      let quantity: Decimal?
      switch outcome {
      case .value(let amount): quantity = amount.quantity
      case .knownZero: quantity = 0
      case .failure(let error):
        if error is CancellationError { throw error }
        handleConversionFailure(error, tag.request)
        guard ConversionFailureClassifier.canRepresentAsUnavailableData(error) else { throw error }
        quantity = nil
      }
      switch tag.bucket {
      case .bank: current = add(current, quantity)
      case .investments: investments = add(investments, quantity)
      case .earmark(let id):
        if let quantity {
          earmarks[id, default: 0] += quantity
        } else {
          hasUnpricedEarmark = true
        }
      }
    }
    let funded = earmarks.values.reduce(Decimal.zero) { $0 + max($1, 0) }
    return MonthlyBalanceClosing(
      currentFunds: current.map { InstrumentAmount(quantity: $0, instrument: instrument) },
      fundedEarmarks: hasUnpricedEarmark
        ? nil : InstrumentAmount(quantity: funded, instrument: instrument),
      netWorth: add(current, investments).map {
        InstrumentAmount(quantity: $0, instrument: instrument)
      })
  }

  private static func add(_ lhs: Decimal?, _ rhs: Decimal?) -> Decimal? {
    guard let lhs, let rhs else { return nil }
    return lhs + rhs
  }
}
