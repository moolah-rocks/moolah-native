import Foundation
import Testing

@testable import Moolah

struct GRDBAnalysisMonthlyClosingTests {
  @Test("A missing investment rate leaves Available Funds priced")
  func unavailableInvestmentRateLeavesAvailableFundsPriced() async throws {
    let conversion = FakeConversionService.perCall { _ in
      .failure(ConversionError.unsupportedConversion(from: "USD", to: "AUD"))
    }
    let failures = AnalysisConversionFailureCollector()
    let closing = try await closeMonth(using: conversion, failures: failures)

    #expect(closing.availableFunds?.quantity == 100)
    #expect(closing.netWorth == nil)
    #expect(failures.summaries().first?.instrumentId == "USD")
  }

  @Test("Unexpected conversion errors escape the closing calculation")
  func unexpectedConversionErrorPropagates() async throws {
    let conversion = FakeConversionService.perCall { _ in .failure(FakeConversionError.invoked) }
    await #expect(throws: FakeConversionError.invoked) {
      _ = try await closeMonth(using: conversion, failures: AnalysisConversionFailureCollector())
    }
  }

  private func closeMonth(
    using conversion: FakeConversionService, failures: AnalysisConversionFailureCollector
  ) async throws -> MonthlyBalanceClosing {
    let date = try #require(GRDBAnalysisRepository.parseDayString("2025-01-07"))
    let aud = Instrument.defaultTestInstrument
    let usd = Instrument.fiat(code: "USD")
    let investment = accountRow(id: UUID(), instrument: usd, date: date)
    let cash = accountRow(id: UUID(), instrument: aud, date: date)
    let aggregation = GRDBAnalysisRepository.DailyBalancesAggregation(
      priorAccountRows: [],
      priorEarmarkRows: [],
      accountRows: [cash, investment],
      earmarkRows: [],
      investmentAccountIds: [investment.accountId],
      priorInvestmentAccountRows: [],
      investmentAccountRows: [investment],
      scheduled: [],
      instrumentMap: [aud.id: aud, usd.id: usd],
      forecastUntil: nil)
    let result = try await GRDBAnalysisRepository.monthlyClosings(
      aggregation: aggregation,
      window: .init(historyAfter: nil, today: date, monthEnd: 7),
      instrument: aud,
      conversionService: conversion,
      handleConversionFailure: { error, request in
        failures.record(error, instrumentId: request.amount.instrument.id, context: "month close")
      })
    return try #require(result.months.first?.balance)
  }

  private func accountRow(id: UUID, instrument: Instrument, date: Date)
    -> GRDBAnalysisRepository.DailyBalanceAccountRow
  {
    GRDBAnalysisRepository.DailyBalanceAccountRow(
      day: "2025-01-07", sampleDate: date, accountId: id, instrumentId: instrument.id,
      type: "openingBalance", qty: 10_000_000_000)
  }
}
