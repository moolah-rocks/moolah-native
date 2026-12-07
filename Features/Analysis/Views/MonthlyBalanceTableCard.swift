import SwiftUI

struct MonthlyBalanceTableCard: View {
  let rows: [MonthlyBalanceTableRow]
  var onSelectTransactions: (MonthlyBalanceChange) -> Void = { _ in }

  @ScaledMetric(relativeTo: .body) private var minimumTableWidth: CGFloat = 608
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
        table
        if visibleCount < rows.count {
          nextPageSentinel
        }
      }
    }
    .padding()
    .background(.background)
    .clipShape(.rect(cornerRadius: 12))
  }

  private var table: some View {
    ScrollView(.horizontal) {
      VStack(spacing: 8) {
        header
        Divider()
        LazyVStack(spacing: 0) {
          ForEach(rows.prefix(visibleCount), content: month)
        }
      }
      .containerRelativeFrame(.horizontal) { width, _ in max(width, minimumTableWidth) }
    }
  }

  private var nextPageSentinel: some View {
    let currentCount = visibleCount
    // Follow Analysis's vertical viewport, outside the horizontal table scroller.
    return Color.clear
      .frame(height: 1)
      .accessibilityHidden(true)
      .onScrollVisibilityChange { isVisible in
        if isVisible, visibleCount == currentCount {
          visibleCount += 12
        }
      }
      .id(currentCount)
  }

  private var header: some View {
    HStack(alignment: .bottom, spacing: 8) {
      Text("Month").frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
      Text("Available Funds\nChange").frame(
        minWidth: 0, maxWidth: .infinity, alignment: .trailing)
      Text("Net Worth\nChange").frame(
        minWidth: 0, maxWidth: .infinity, alignment: .trailing)
      Text("Available Funds").frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
      Text("Net Worth").frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
    }
    .font(.caption)
    .foregroundStyle(.secondary)
    .multilineTextAlignment(.trailing)
    .accessibilityAddTraits(.isHeader)
  }

  private func month(_ row: MonthlyBalanceTableRow) -> some View {
    let month = row.month
    let isExpanded = expandedMonth == row.id
    return VStack(spacing: 0) {
      Button {
        expandedMonth = isExpanded ? nil : row.id
      } label: {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          monthLabel(month.period, isExpanded: isExpanded)
          changeCell(month.availableFundsChange, cumulative: row.runningAvailableFundsChange)
          changeCell(month.netWorthChange, cumulative: row.runningNetWorthChange)
          balanceCell(month.closing.availableFunds)
          balanceCell(month.closing.netWorth)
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
        explanation(for: month)
      }
      Divider()
    }
  }

  private func monthLabel(_ period: MonthlyBalancePeriod, isExpanded: Bool) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
        .font(.caption)
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      Text(period.label)
        .font(.callout)
        .fontWeight(.medium)
    }
    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
  }

  private func changeCell(_ change: InstrumentAmount?, cumulative: InstrumentAmount?) -> some View {
    VStack(alignment: .trailing, spacing: 2) {
      changeAmount(change, font: .body)
      changeAmount(cumulative, font: .caption, colorOverride: .secondary)
    }
    .lineLimit(1)
    .minimumScaleFactor(0.8)
    .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
  }

  private func balanceCell(_ amount: InstrumentAmount?) -> some View {
    Group {
      if let amount {
        InstrumentAmountView(amount: amount, font: .body, colorOverride: .primary)
      } else {
        Text("—").font(.body).foregroundStyle(.secondary)
      }
    }
    .lineLimit(1)
    .minimumScaleFactor(0.8)
    .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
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
            Text(Self.detailLabel(detail)).frame(
              minWidth: 0, maxWidth: .infinity, alignment: .leading)
            changeAmount(detail.availableFunds, font: .caption)
              .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
            changeAmount(detail.netWorth, font: .caption)
              .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
            emptyDetailCell
            emptyDetailCell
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

  private var emptyDetailCell: some View {
    Color.clear
      .frame(height: 0)
      .frame(minWidth: 0, maxWidth: .infinity)
      .accessibilityHidden(true)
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
  private func changeAmount(
    _ amount: InstrumentAmount?, font: Font, colorOverride: Color? = nil
  ) -> some View {
    if let amount {
      InstrumentAmountView(
        amount: amount, font: font, colorOverride: colorOverride, showsPositiveSign: true)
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

  static func accessibilityLabel(for row: MonthlyBalanceTableRow) -> String {
    let month = row.month
    return """
      \(month.period.label). Available Funds change \(accessibleAmount(month.availableFundsChange)).
      Available Funds cumulative change \(accessibleAmount(row.runningAvailableFundsChange)).
      Net Worth change \(accessibleAmount(month.netWorthChange)).
      Net Worth cumulative change \(accessibleAmount(row.runningNetWorthChange)).
      Available Funds balance \(month.closing.availableFunds?.formatted ?? "unavailable").
      Net Worth balance \(month.closing.netWorth?.formatted ?? "unavailable").
      """
  }

  private static func accessibleAmount(_ amount: InstrumentAmount?) -> String {
    amount?.signedFormatted ?? "unavailable"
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
    rows: MonthlyBalanceTableRow.withRunningTotals(
      periods.reversed().map {
        MonthlyBalanceChange(
          period: $0,
          opening: opening,
          closing: closing,
          postedFlows: nil,
          investmentTransfers: .total(InstrumentAmount(quantity: -10_000, instrument: .AUD)))
      })
  )
  .frame(width: 672)
  .padding()
}
