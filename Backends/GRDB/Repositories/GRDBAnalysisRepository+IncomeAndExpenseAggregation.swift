import Foundation
import GRDB

/// SQL-side helpers for the `fetchIncomeAndExpense` aggregation. Holds
/// the query string, the row decoder, and the `database.read` entry
/// point. The Swift assembly path (the per-row conversion +
/// month-bucket fold) lives in `+IncomeAndExpense.swift`.
extension GRDBAnalysisRepository {
  /// Account types that contribute to investment balances rather than current funds.
  static let investmentAccountTypes = AccountType.allCases.filter(\.isInvestmentLike).map(
    \.rawValue)

  /// Aggregates posted or reserve-adjusted flows per (day, instrument).
  /// The posted query follows Reports and splits actual income and expenses
  /// by account type. The reserve-adjusted query uses the rules below and is pinned by
  /// `AnalysisAggregationPlanPinningTests.fetchIncomeAndExpenseUsesTypeAccountIndex`.
  ///
  /// **LEFT JOIN account.** Every branch reads `account.type` to split
  /// legs by where the money lives (`a.type` is NULL for
  /// nil-`account_id` legs).
  ///
  /// **Column assignment by leg type.** `income` and `trade` legs land in
  /// the Income column; `expense` and `transfer` legs land in the Expense
  /// column; `openingBalance` is excluded. Putting *both* legs of a
  /// transfer (or trade) in the same column means their opposite signs
  /// cancel, so a transfer between two accounts never inflates a column —
  /// it nets to zero (plain transfer) or to the realised gain (a trade /
  /// FX conversion priced at each leg's own day-rate). Trades are treated
  /// as income (you expect to gain), transfers as expense.
  ///
  /// - `income_qty` / `expense_qty` are the **available-funds base** (the
  ///   figure shown with the investments toggle off). Per leg this is
  ///   `(current-account amount) − (earmark amount)`: a current-account
  ///   leg counts (`+`), and every earmark leg subtracts its amount
  ///   (`−`) — so earmark reserve movements are *always* applied. A leg
  ///   on both a current account and an earmark nets to zero (cash
  ///   arrived but is reserved), and an account-less earmark leg flips
  ///   sign (setting money aside reads as a reduction, releasing it as a
  ///   gain). Investment-account legs are excluded here.
  /// - `investment_income_qty` / `investment_expense_qty` are the
  ///   **investment layer** added by the "Include Investments" toggle:
  ///   all legs on investment-like accounts (dividends, staking, token
  ///   unlocks, fees, plus the investment side of contributions /
  ///   withdrawals / trades).
  ///
  /// The investment-like set comes from `AccountType.isInvestmentLike`
  /// via `investmentAccountTypes`, so every investment-like account
  /// type is treated the same way.
  ///
  /// **Why four aggregates in one query.** A single pass over the leg
  /// index keeps all four sums consistent with one MVCC snapshot —
  /// separate queries could surface inconsistent totals if a writer
  /// commits between them.
  static func readIncomeAndExpenseAggregation(
    database: Database,
    instruments: [String: Instrument],
    after: Date?,
    postedThrough: Date?
  ) throws -> MonthlyFlowAggregation {
    let literal = incomeAndExpenseAggregationSQL(after: after, includePosted: postedThrough != nil)
    let rows = try SQLRequest<Row>(literal: literal).fetchAll(database)
    let reserveAdjusted = IncomeAndExpenseAggregation(
      rows: rows.compactMap { Self.mapAggregationRow($0, prefix: "") },
      instrumentMap: instruments)
    let posted = postedThrough.map { end in
      let lastDay = Calendar.utc.startOfDay(for: end)
      return IncomeAndExpenseAggregation(
        rows: rows.compactMap { row in
          guard let flow = Self.mapAggregationRow(row, prefix: "posted_"),
            let day = Self.parseDayString(flow.day), day <= lastDay
          else { return nil }
          return flow
        },
        instrumentMap: instruments)
    }
    return MonthlyFlowAggregation(reserveAdjusted: reserveAdjusted, posted: posted)
  }

  /// Decode one `EXPLAIN`-pinned aggregation row, returning `nil` for
  /// malformed rows (e.g. NULL `day` / `instrument_id`) so the loop
  /// skips them without breaking the rest of the snapshot.
  private static func mapAggregationRow(_ row: Row, prefix: String) -> IncomeAndExpenseRow? {
    guard let day: String = row["day"] else { return nil }
    guard let instrumentId: String = row["instrument_id"] else { return nil }
    return IncomeAndExpenseRow(
      day: day,
      instrumentId: instrumentId,
      incomeQty: row[prefix + "income_qty"] ?? 0,
      expenseQty: row[prefix + "expense_qty"] ?? 0,
      investmentIncomeQty: row[prefix + "investment_income_qty"] ?? 0,
      investmentExpenseQty: row[prefix + "investment_expense_qty"] ?? 0,
      investmentTransferQty: prefix.isEmpty ? 0 : row["posted_investment_transfer_qty"] ?? 0)
  }

  /// SQL for both read paths, also used by the plan-pinning tests.
  static func incomeAndExpenseAggregationSQL(after: Date?, includePosted: Bool) -> SQL {
    let postedColumns: SQL = includePosted ? postedIncomeAndExpenseColumns : ""
    return """
      SELECT
          DATE(t.date)         AS day,
          leg.instrument_id    AS instrument_id,
          SUM(
              (CASE WHEN leg.type IN ('income', 'trade')
                     AND a.type IS NOT NULL
                     AND a.type NOT IN \(GRDBAnalysisRepository.investmentAccountTypes)
                    THEN leg.quantity ELSE 0 END)
            - (CASE WHEN leg.type IN ('income', 'trade')
                     AND leg.earmark_id IS NOT NULL
                    THEN leg.quantity ELSE 0 END)
          )                                              AS income_qty,
          SUM(
              (CASE WHEN leg.type IN ('expense', 'transfer')
                     AND a.type IS NOT NULL
                     AND a.type NOT IN \(GRDBAnalysisRepository.investmentAccountTypes)
                    THEN leg.quantity ELSE 0 END)
            - (CASE WHEN leg.type IN ('expense', 'transfer')
                     AND leg.earmark_id IS NOT NULL
                    THEN leg.quantity ELSE 0 END)
          )                                              AS expense_qty,
          SUM(CASE WHEN leg.type IN ('income', 'trade')
                    AND a.type IN \(GRDBAnalysisRepository.investmentAccountTypes)
                   THEN leg.quantity ELSE 0 END)        AS investment_income_qty,
          SUM(CASE WHEN leg.type IN ('expense', 'transfer')
                    AND a.type IN \(GRDBAnalysisRepository.investmentAccountTypes)
                   THEN leg.quantity ELSE 0 END)        AS investment_expense_qty\(postedColumns)
      FROM transaction_leg leg
      JOIN "transaction"    t ON leg.transaction_id = t.id
      LEFT JOIN account     a ON leg.account_id = a.id
      WHERE t.recur_period IS NULL
        AND (\(after) IS NULL OR t.date >= \(after))
      GROUP BY day, leg.instrument_id
      ORDER BY day ASC, leg.instrument_id ASC
      """
  }
}

/// Only posted income and expenses on accounts can explain changes in their balances.
/// Keep zero rows for days with transfers and other balance-only activity so
/// their financial months can still show a change in available funds.
/// The correlated lookup seeks the legs of one transaction. Without the index
/// constraint, SQLite can scan every transfer leg for each current-account leg.
private let postedIncomeAndExpenseColumns: SQL = """
  , SUM(CASE WHEN leg.type = 'income'
                AND leg.account_id IS NOT NULL
                AND COALESCE(a.type, '') NOT IN \(GRDBAnalysisRepository.investmentAccountTypes)
               THEN leg.quantity ELSE 0 END) AS posted_income_qty,
      SUM(CASE WHEN leg.type = 'expense'
                AND leg.account_id IS NOT NULL
                AND COALESCE(a.type, '') NOT IN \(GRDBAnalysisRepository.investmentAccountTypes)
               THEN leg.quantity ELSE 0 END) AS posted_expense_qty,
      SUM(CASE WHEN leg.type = 'income' AND a.type IN \(GRDBAnalysisRepository.investmentAccountTypes)
               THEN leg.quantity ELSE 0 END) AS posted_investment_income_qty,
      SUM(CASE WHEN leg.type = 'expense' AND a.type IN \(GRDBAnalysisRepository.investmentAccountTypes)
               THEN leg.quantity ELSE 0 END) AS posted_investment_expense_qty,
      SUM(CASE WHEN leg.type = 'transfer'
                AND a.type NOT IN \(GRDBAnalysisRepository.investmentAccountTypes)
                AND EXISTS (
                  SELECT 1 FROM transaction_leg counterpart INDEXED BY leg_by_transaction
                  JOIN account investment ON investment.id = counterpart.account_id
                  WHERE counterpart.transaction_id = leg.transaction_id
                    AND counterpart.type = 'transfer'
                    AND counterpart.quantity != 0
                    AND investment.type IN \(GRDBAnalysisRepository.investmentAccountTypes)
                )
               THEN leg.quantity ELSE 0 END) AS posted_investment_transfer_qty
  """
