import Foundation
import Testing

@testable import Moolah

@Suite("Analysis monthly spending and available funds")
struct AnalysisPostedSpendingTests {
  @Test("Earmark-funded investment transfers contribute zero spending")
  func investmentTransferContributesZeroSpending() async throws {
    let data = try await loadMonth(earmarkFunding: -10_000, moveToInvestment: true)
    let month = try #require(data.monthlyCashFlow.postedFlows.first)
    #expect(month.totalExpense.quantity == 0)
  }

  @Test("Earmarked bills count in full as spending")
  func earmarkedBillCountsInFull() async throws {
    let data = try await loadMonth(earmarkFunding: 10_000, moveToInvestment: false)
    let month = try #require(data.monthlyCashFlow.postedFlows.first)
    #expect(month.totalExpense.quantity == -30_000)
  }

  @Test("Only the funded part of an earmark offsets the change in available funds")
  func availableFundsDeltaUsesFundedPortion() async throws {
    let data = try await loadMonth(earmarkFunding: 10_000, moveToInvestment: false)
    #expect(
      data.monthlyCashFlow.balanceChanges.first { $0.id == "202511" }?.availableFundsChange?
        .quantity == -20_000)
  }

  @Test("An overdrawn earmark cannot offset cash transferred to investments")
  func overdrawnEarmarkCannotOffsetCashTransfer() async throws {
    let data = try await loadMonth(earmarkFunding: -10_000, moveToInvestment: true)
    #expect(
      data.monthlyCashFlow.balanceChanges.first { $0.id == "202511" }?.availableFundsChange?
        .quantity == -30_000)
  }

  @Test("An internal transfer leaves net worth unchanged")
  func internalTransferLeavesNetWorthUnchanged() async throws {
    let data = try await loadMonth(earmarkFunding: 10_000, moveToInvestment: true)
    let month = try #require(data.monthlyCashFlow.balanceChanges.first { $0.id == "202511" })
    #expect(month.netWorthChange?.quantity == 0)
  }

  @Test("Investment transfers are separate from opening balances and cash trades")
  func separatesInvestmentTransfersFromOtherChanges() async throws {
    let data = try await loadMonth(
      earmarkFunding: 0, moveToInvestment: true, addOtherMovements: true)
    let month = try #require(data.monthlyCashFlow.balanceChanges.first { $0.id == "202511" })
    let transfers = try #require(month.breakdown.first { $0.kind == .investmentTransfers })
    let other = try #require(month.breakdown.first { $0.kind == .valuation })
    #expect(transfers.availableFunds?.quantity == -25_000)
    #expect(transfers.netWorth == nil)
    #expect(other.availableFunds?.quantity == 1_240)
    #expect(other.netWorth?.quantity == 1_240)
  }

  @Test("The breakdown reconciles both balance changes")
  func breakdownReconcilesBothChanges() async throws {
    let data = try await loadMonth(earmarkFunding: 10_000, moveToInvestment: true)
    let month = try #require(data.monthlyCashFlow.balanceChanges.first { $0.id == "202511" })
    let available = month.breakdown.compactMap(\.availableFunds).map(\.quantity).reduce(0, +)
    let netWorth = month.breakdown.compactMap(\.netWorth).map(\.quantity).reduce(0, +)
    #expect(available == month.availableFundsChange?.quantity)
    #expect(netWorth == month.netWorthChange?.quantity)
  }

  @Test("A bounded history with no prior activity opens at zero")
  func firstMonthHasKnownZeroOpening() async throws {
    let start = try #require(Calendar.utc.date(from: DateComponents(year: 2025, month: 10, day: 1)))
    let data = try await loadMonth(
      earmarkFunding: 10_000, moveToInvestment: false, historyAfter: start)
    let month = try #require(data.monthlyCashFlow.balanceChanges.first { $0.id == "202510" })
    #expect(month.availableFundsChange?.quantity == 40_000)
    #expect(month.netWorthChange?.quantity == 50_000)
  }

  private func loadMonth(
    earmarkFunding: Decimal,
    moveToInvestment: Bool,
    historyAfter: Date? = nil,
    addOtherMovements: Bool = false
  ) async throws -> AnalysisData {
    let backend = try CloudKitAnalysisTestBackend(
      conversionService: FakeConversionService.passthrough)
    let instrument = Instrument.defaultTestInstrument
    let bank = Account(id: UUID(), name: "Checking", type: .bank, instrument: instrument)
    let investment = Account(
      id: UUID(), name: "Portfolio", type: .investment, instrument: instrument)
    let earmark = Earmark(id: UUID(), name: "Reserve", instrument: instrument)
    _ = try await backend.accounts.create(bank)
    _ = try await backend.accounts.create(investment)
    _ = try await backend.earmarks.create(earmark)

    let cutoff = try #require(
      Calendar.utc.date(
        from: DateComponents(
          year: 2025, month: 10, day: 7, hour: 12)))
    let nextMonth = try #require(Calendar.utc.date(byAdding: .day, value: 1, to: cutoff))
    _ = try await backend.transactions.create(
      Transaction(
        date: cutoff, payee: "Starting funds",
        legs: [
          TransactionLeg(
            accountId: bank.id, instrument: instrument, quantity: 50_000, type: .income),
          TransactionLeg(
            accountId: nil, instrument: instrument, quantity: earmarkFunding, type: .income,
            earmarkId: earmark.id),
        ]))

    var legs = [
      TransactionLeg(
        accountId: bank.id, instrument: instrument, quantity: -30_000,
        type: moveToInvestment ? .transfer : .expense, earmarkId: earmark.id)
    ]
    if moveToInvestment {
      legs.append(
        TransactionLeg(
          accountId: investment.id, instrument: instrument, quantity: 30_000, type: .transfer))
    }
    _ = try await backend.transactions.create(
      Transaction(date: nextMonth, payee: "Draw from reserve", legs: legs))

    if addOtherMovements {
      try await addMovements(bank: bank, investment: investment, on: nextMonth, backend: backend)
    }

    return try await backend.analysis.loadAll(
      historyAfter: historyAfter, forecastUntil: nil, monthEnd: 7)
  }

  private func addMovements(
    bank: Account, investment: Account, on day: Date, backend: CloudKitAnalysisTestBackend
  ) async throws {
    let savings = Account(id: UUID(), name: "Savings", type: .bank, instrument: bank.instrument)
    _ = try await backend.accounts.create(savings)
    let movements: [[TransactionLeg]] = [
      [
        TransactionLeg(
          accountId: investment.id, instrument: bank.instrument, quantity: -5_000, type: .transfer),
        TransactionLeg(
          accountId: bank.id, instrument: bank.instrument, quantity: 5_000, type: .transfer),
      ],
      [
        TransactionLeg(
          accountId: bank.id, instrument: bank.instrument, quantity: -400, type: .transfer),
        TransactionLeg(
          accountId: savings.id, instrument: bank.instrument, quantity: 400, type: .transfer),
      ],
      [
        TransactionLeg(
          accountId: savings.id, instrument: bank.instrument, quantity: 1_250, type: .openingBalance
        )
      ],
      [
        TransactionLeg(
          accountId: bank.id, instrument: bank.instrument, quantity: -500, type: .trade),
        TransactionLeg(
          accountId: bank.id, instrument: .fiat(code: "USD"), quantity: 490, type: .trade),
      ],
    ]
    for legs in movements {
      _ = try await backend.transactions.create(Transaction(date: day, legs: legs))
    }
  }
}
