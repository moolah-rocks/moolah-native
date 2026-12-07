import Foundation

/// Aggregated flows for one financial month. The producer decides whether
/// the flows are posted income and expenses or adjusted for reserves and
/// investment transfers. Both use the same split by account type.
struct MonthlyIncomeExpense: Sendable, Identifiable, Hashable {
  var id: String { month }

  /// Financial month in YYYYMM format (e.g., "202604")
  let month: String

  /// First transaction date in this financial month (for display)
  let start: Date

  /// Last transaction date in this financial month (for display)
  let end: Date

  /// Signed income and expenses excluding the investment account layer.
  let income: InstrumentAmount
  let expense: InstrumentAmount

  /// Sum of signed income and expenses before the investment layer.
  let profit: InstrumentAmount

  /// Signed flows attributed to investment, crypto and exchange accounts.
  let investmentIncome: InstrumentAmount
  let investmentExpense: InstrumentAmount

  /// Sum of signed investment income and expenses.
  let investmentProfit: InstrumentAmount

  /// True when one or more inputs to this month could not be converted. The
  /// failure may be transient or permanent; callers must treat the month's
  /// dependent totals as unavailable rather than displaying their values.
  let hasUnavailableData: Bool

  // A memberwise init is retained (not redundant): `hasUnavailableData` has no
  // inline default — the default lives here — so the property stays a `let`
  // that `init(from:)` can still decode (an inline default would suppress
  // decoding). The default keeps every existing call site compiling.
  init(
    month: String,
    start: Date,
    end: Date,
    income: InstrumentAmount,
    expense: InstrumentAmount,
    profit: InstrumentAmount,
    investmentIncome: InstrumentAmount,
    investmentExpense: InstrumentAmount,
    investmentProfit: InstrumentAmount,
    hasUnavailableData: Bool = false
  ) {
    self.month = month
    self.start = start
    self.end = end
    self.income = income
    self.expense = expense
    self.profit = profit
    self.investmentIncome = investmentIncome
    self.investmentExpense = investmentExpense
    self.investmentProfit = investmentProfit
    self.hasUnavailableData = hasUnavailableData
  }
}

extension MonthlyIncomeExpense: Codable {
  private enum CodingKeys: String, CodingKey {
    case month
    case start
    case end
    case income
    case expense
    case profit
    case investmentIncome
    case investmentExpense
    case investmentProfit
    case hasUnavailableData
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    month = try container.decode(String.self, forKey: .month)
    start = try container.decode(Date.self, forKey: .start)
    end = try container.decode(Date.self, forKey: .end)
    income = try container.decode(InstrumentAmount.self, forKey: .income)
    expense = try container.decode(InstrumentAmount.self, forKey: .expense)
    profit = try container.decode(InstrumentAmount.self, forKey: .profit)
    investmentIncome = try container.decode(InstrumentAmount.self, forKey: .investmentIncome)
    investmentExpense = try container.decode(InstrumentAmount.self, forKey: .investmentExpense)
    investmentProfit = try container.decode(InstrumentAmount.self, forKey: .investmentProfit)
    hasUnavailableData =
      (try container.decodeIfPresent(Bool.self, forKey: .hasUnavailableData)) ?? false
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(month, forKey: .month)
    try container.encode(start, forKey: .start)
    try container.encode(end, forKey: .end)
    try container.encode(income, forKey: .income)
    try container.encode(expense, forKey: .expense)
    try container.encode(profit, forKey: .profit)
    try container.encode(investmentIncome, forKey: .investmentIncome)
    try container.encode(investmentExpense, forKey: .investmentExpense)
    try container.encode(investmentProfit, forKey: .investmentProfit)
    try container.encode(hasUnavailableData, forKey: .hasUnavailableData)
  }
}

extension MonthlyIncomeExpense {
  /// Total income including the investment layer (cash + investments).
  var totalIncome: InstrumentAmount {
    income + investmentIncome
  }

  /// Total expenses including the investment layer.
  var totalExpense: InstrumentAmount {
    expense + investmentExpense
  }

  /// Total profit including the investment layer.
  var totalProfit: InstrumentAmount {
    profit + investmentProfit
  }
}
