import SwiftUI

struct MonthlyBalanceTableCard: View {
  let rows: [MonthlyBalanceChange]
  var onSelectTransactions: (MonthlyBalanceChange) -> Void = { _ in }

  @State private var expandedMonth: String?
  @State private var visibleCount = 12

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Monthly Balance Changes")
        .font(.title2)
        .fontWeight(.semibold)
        .accessibilityAddTraits(.isHeader)

      if rows.isEmpty {
        Text("No monthly balance data")
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity)
          .padding(.vertical, 32)
      } else {
        header
        Divider()
        LazyVStack(spacing: 0) {
          ForEach(rows.prefix(visibleCount)) { row in
            month(row)
              .onAppear {
                if row.id == rows.prefix(visibleCount).last?.id, visibleCount < rows.count {
                  visibleCount += 12
                }
              }
          }
        }
      }
    }
    .padding()
    .background(.background)
    .clipShape(.rect(cornerRadius: 12))
  }

  private var header: some View {
    HStack(spacing: 8) {
      Text("Month").frame(maxWidth: .infinity, alignment: .leading)
      Text("Available Funds").frame(maxWidth: .infinity, alignment: .trailing)
      Text("Net Worth").frame(maxWidth: .infinity, alignment: .trailing)
    }
    .font(.caption)
    .foregroundStyle(.secondary)
    .accessibilityAddTraits(.isHeader)
  }

  private func month(_ row: MonthlyBalanceChange) -> some View {
    let isExpanded = expandedMonth == row.id
    return VStack(spacing: 0) {
      Button {
        expandedMonth = isExpanded ? nil : row.id
      } label: {
        HStack(spacing: 8) {
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
              .font(.caption)
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
            Text(row.period.label)
              .font(.callout)
              .fontWeight(.medium)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          balanceCell(
            change: row.availableFundsChange, closing: row.closing.availableFunds, row: row)
          balanceCell(change: row.netWorthChange, closing: row.closing.netWorth, row: row)
        }
        .padding(.vertical, 9)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Self.accessibilityLabel(for: row))
      .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
      .accessibilityHint(isExpanded ? "Hides the breakdown" : "Shows the breakdown")

      if isExpanded {
        explanation(for: row)
      }
      Divider()
    }
  }

  private func balanceCell(
    change: InstrumentAmount?, closing: InstrumentAmount?, row: MonthlyBalanceChange
  ) -> some View {
    VStack(alignment: .trailing, spacing: 2) {
      changeAmount(change, font: .body)
      if let closing {
        HStack(spacing: 3) {
          Text(Self.closingCaption(for: row.period))
            .font(.caption)
            .foregroundStyle(.secondary)
          InstrumentAmountView(amount: closing, font: .caption, colorOverride: .secondary)
        }
      } else {
        Text("Balance unavailable")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .monospacedDigit()
    .lineLimit(2)
    .minimumScaleFactor(0.8)
    .multilineTextAlignment(.trailing)
    .frame(maxWidth: .infinity, alignment: .trailing)
  }

  private func explanation(for row: MonthlyBalanceChange) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if row.breakdown.isEmpty {
        Text("Breakdown unavailable for this month")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        ForEach(row.breakdown) { detail in
          HStack(spacing: 8) {
            Text(Self.detailLabel(detail)).frame(maxWidth: .infinity, alignment: .leading)
            changeAmount(detail.availableFunds, font: .caption)
              .frame(maxWidth: .infinity, alignment: .trailing)
            changeAmount(detail.netWorth, font: .caption)
              .frame(maxWidth: .infinity, alignment: .trailing)
          }
          .font(.caption)
          .monospacedDigit()
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(
            "\(Self.detailLabel(detail)). Available Funds \(Self.accessibleAmount(detail.availableFunds)). Net Worth \(Self.accessibleAmount(detail.netWorth))."
          )
        }
      }
      viewTransactionsButton(for: row)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, 10)
    .background(.quaternary.opacity(0.35))
  }

  private func viewTransactionsButton(for row: MonthlyBalanceChange) -> some View {
    Button {
      onSelectTransactions(row)
    } label: {
      Text("View Transactions")
        .font(.caption)
        #if os(iOS)
          .frame(minHeight: 44)
          .contentShape(Rectangle())
        #endif
    }
    #if os(macOS)
      .buttonStyle(.link)
    #else
      .buttonStyle(.borderless)
    #endif
  }

  @ViewBuilder
  private func changeAmount(_ amount: InstrumentAmount?, font: Font) -> some View {
    if let amount {
      InstrumentAmountView(amount: amount, font: font, showsPositiveSign: true)
    } else {
      Text("—").font(font).foregroundStyle(.secondary)
    }
  }

  private static func detailLabel(_ detail: MonthlyBalanceExplanation) -> String {
    switch detail.kind {
    case .income: "Income"
    case .expenses: "Expenses"
    case .investmentTransfers:
      if let amount = detail.availableFunds {
        amount.quantity < 0 ? "Transferred to investments" : "Transferred from investments"
      } else {
        "Investment transfers"
      }
    case .earmarks: "Earmarks"
    case .valuation: "Market, currency and other changes"
    }
  }

  static func accessibilityLabel(for row: MonthlyBalanceChange) -> String {
    """
    \(row.period.label). Available Funds change \(accessibleAmount(row.availableFundsChange)).
    \(closingLabel(row.closing.availableFunds, period: row.period)).
    Net Worth change \(accessibleAmount(row.netWorthChange)).
    \(closingLabel(row.closing.netWorth, period: row.period)).
    """
  }

  private static func accessibleAmount(_ amount: InstrumentAmount?) -> String {
    amount?.signedFormatted ?? "unavailable"
  }

  private static func closingLabel(
    _ amount: InstrumentAmount?, period: MonthlyBalancePeriod
  ) -> String {
    guard let amount else { return "Balance unavailable" }
    return "\(closingCaption(for: period)) \(amount.formatted)"
  }

  private static func closingCaption(for period: MonthlyBalancePeriod) -> String {
    guard period.isCurrent else { return "Closing" }
    var format = Date.FormatStyle.dateTime.day().month(.abbreviated)
    format.timeZone = .gmt
    return "As of \(period.lastDay.formatted(format))"
  }
}

#Preview {
  let start = Date(timeIntervalSince1970: 1_792_784_000)
  let periods = FinancialMonth.balancePeriods(
    from: start, through: start.addingTimeInterval(86_400 * 62), monthEnd: 7)
  let closing = MonthlyBalanceClosing(
    currentFunds: InstrumentAmount(quantity: 34_000, instrument: .AUD),
    fundedEarmarks: InstrumentAmount(quantity: 5_000, instrument: .AUD),
    netWorth: InstrumentAmount(quantity: 516_000, instrument: .AUD))
  let opening = MonthlyBalanceClosing(
    currentFunds: InstrumentAmount(quantity: 47_000, instrument: .AUD),
    fundedEarmarks: InstrumentAmount(quantity: 10_000, instrument: .AUD),
    netWorth: InstrumentAmount(quantity: 510_000, instrument: .AUD))
  MonthlyBalanceTableCard(
    rows: periods.reversed().map {
      MonthlyBalanceChange(
        period: $0,
        opening: opening,
        closing: closing,
        postedFlows: nil,
        investmentTransfers: .total(InstrumentAmount(quantity: -10_000, instrument: .AUD)))
    }
  )
  .frame(width: 440)
  .padding()
}
