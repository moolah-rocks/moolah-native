import Foundation

/// One financial month's position at the beginning and end of its posted activity.
struct MonthlyBalanceChange: Identifiable, Hashable, Sendable {
  let period: MonthlyBalancePeriod
  let opening: MonthlyBalanceClosing?
  let closing: MonthlyBalanceClosing
  let postedFlows: MonthlyIncomeExpense?
  let investmentTransfers: InvestmentTransfers?

  enum InvestmentTransfers: Hashable, Sendable {
    case total(InstrumentAmount)
    case unavailable
  }

  var id: String { period.month }

  var availableFundsChange: InstrumentAmount? {
    difference(closing.availableFunds, from: opening?.availableFunds)
  }

  var netWorthChange: InstrumentAmount? {
    difference(closing.netWorth, from: opening?.netWorth)
  }

  var breakdown: [MonthlyBalanceExplanation] {
    guard postedFlows?.hasUnavailableData != true,
      let instrument = closing.availableFunds?.instrument ?? closing.netWorth?.instrument
    else { return [] }
    let zero = InstrumentAmount.zero(instrument: instrument)
    let income = postedFlows?.income ?? zero
    let expense = postedFlows?.expense ?? zero
    let totalIncome = postedFlows?.totalIncome ?? zero
    let totalExpense = postedFlows?.totalExpense ?? zero
    let availableChange = availableFundsChange
    let worthChange = netWorthChange
    let reserveChange = difference(opening?.fundedEarmarks, from: closing.fundedEarmarks)
    let transfers: InstrumentAmount?
    switch investmentTransfers {
    case .total(let amount): transfers = amount
    case .unavailable: transfers = nil
    case nil: transfers = zero
    }
    let otherCash = transfers.flatMap { transfer in
      difference(closing.currentFunds, from: opening?.currentFunds).map {
        $0 - income - expense - transfer
      }
    }

    return [
      MonthlyBalanceExplanation(
        kind: .income,
        availableFunds: availableChange.map { _ in income },
        netWorth: worthChange.map { _ in totalIncome }),
      MonthlyBalanceExplanation(
        kind: .expenses,
        availableFunds: availableChange.map { _ in expense },
        netWorth: worthChange.map { _ in totalExpense }),
      MonthlyBalanceExplanation(
        kind: .investmentTransfers,
        availableFunds: availableChange.flatMap { _ in transfers },
        netWorth: nil),
      MonthlyBalanceExplanation(
        kind: .earmarks,
        availableFunds: availableChange.flatMap { _ in reserveChange },
        netWorth: nil),
      MonthlyBalanceExplanation(
        kind: .valuation,
        availableFunds: availableChange.flatMap { _ in otherCash },
        netWorth: worthChange.map { $0 - totalIncome - totalExpense }),
    ].filter { detail in
      if detail.kind == .investmentTransfers {
        return availableChange != nil && transfers?.quantity != .some(0)
      }
      return detail.availableFunds != nil || detail.netWorth != nil
    }
  }

  private func difference(
    _ value: InstrumentAmount?, from earlier: InstrumentAmount?
  ) -> InstrumentAmount? {
    guard let value, let earlier else { return nil }
    return value - earlier
  }
}

struct MonthlyBalancePeriod: Hashable, Sendable {
  let month: String
  let interval: Range<Date>
  let isCurrent: Bool

  var lastDay: Date { interval.upperBound.addingTimeInterval(-1) }

  var label: String {
    FinancialMonth.displayLabel(from: interval.lowerBound, through: lastDay)
  }

  var transactionsFilter: TransactionFilter {
    TransactionFilter(
      scheduled: .nonScheduledOnly,
      dateInterval: interval)
  }
}

struct MonthlyBalanceClosing: Hashable, Sendable {
  let currentFunds: InstrumentAmount?
  let fundedEarmarks: InstrumentAmount?
  let netWorth: InstrumentAmount?

  var availableFunds: InstrumentAmount? {
    guard let currentFunds, let fundedEarmarks else { return nil }
    return currentFunds - fundedEarmarks
  }
}

struct MonthlyBalanceExplanation: Identifiable, Sendable {
  enum Kind: Hashable, Sendable {
    case income, expenses, investmentTransfers, earmarks, valuation
  }

  let kind: Kind
  let availableFunds: InstrumentAmount?
  let netWorth: InstrumentAmount?

  var id: Kind { kind }
}
