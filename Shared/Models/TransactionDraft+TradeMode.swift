import Foundation

// MARK: - Computed Accessors (Trade Mode)

extension TransactionDraft {
  /// Index of the first `.trade` leg (the "Paid" side). `nil` when the
  /// draft is not in trade shape.
  var paidLegIndex: Int? {
    legDrafts.firstIndex { $0.type == .trade }
  }

  /// Index of the second `.trade` leg (the "Received" side). `nil` when
  /// the draft does not have *exactly* two `.trade` legs — three or more
  /// indicates a malformed or custom-mode draft, not a trade shape, so the
  /// trade UI should not bind to it.
  var receivedLegIndex: Int? {
    var first: Int?
    var second: Int?
    for (offset, leg) in legDrafts.enumerated() where leg.type == .trade {
      if first == nil {
        first = offset
      } else if second == nil {
        second = offset
      } else {
        return nil
      }
    }
    return second
  }

  /// Indices of all `.expense` fee legs, in storage order.
  var feeIndices: [Int] {
    legDrafts.enumerated().compactMap { $0.element.type == .expense ? $0.offset : nil }
  }
}

// MARK: - Editing Methods (Trade Mode)

extension TransactionDraft {
  /// Append a new fee leg defaulting to amount `0` in the supplied
  /// instrument and the current trade account.
  mutating func appendFee(defaultInstrument: Instrument) {
    legDrafts.append(
      LegDraft(
        type: .expense,
        accountId: paidLegIndex.flatMap { legDrafts[$0].accountId },
        amountText: "0",
        categoryId: nil,
        categoryText: "",
        earmarkId: nil,
        instrument: defaultInstrument
      ))
  }

  /// Remove the fee leg at the absolute draft index. No-op if the index
  /// is out of bounds or the leg is not `.expense`.
  mutating func removeFee(at index: Int) {
    guard legDrafts.indices.contains(index),
      legDrafts[index].type == .expense
    else { return }
    legDrafts.remove(at: index)
  }
}

// MARK: - Mode Switching (Forward → Trade)

extension TransactionDraft {
  /// Whether the current draft can transition to trade mode without
  /// losing data semantically. True when the existing legs already match
  /// the trade-shape rule (custom → trade) **or** when the draft is
  /// simple income / expense / transfer with at least one accounted leg.
  func canSwitchToTrade(accounts: Accounts) -> Bool {
    if isCustom {
      // Already-trade-shaped legs: 2 .trade + 0+ .expense, all on one
      // account, no category/earmark on .trade legs.
      let tradeCount = legDrafts.filter { $0.type == .trade }.count
      let nonTrade = legDrafts.filter { $0.type != .trade }
      let accountSet = Set(legDrafts.compactMap(\.accountId))
      return tradeCount == 2
        && nonTrade.allSatisfy { $0.type == .expense }
        && accountSet.count == 1
    }
    return relevantLeg.accountId != nil
  }

  /// Convert the draft into trade shape. Mirrors the rules in design §3.3
  /// "Forward". Caller is responsible for ensuring `canSwitchToTrade` is
  /// true; otherwise the result is ill-defined.
  ///
  /// `.trade` legs preserve user-entered signs (`displaysNegated(.trade) == false`).
  /// When the existing leg's display rule differs from `.trade`'s, the carried
  /// `amountText` is re-formatted via `adjustAmountText` so the underlying
  /// signed quantity round-trips unchanged into trade storage.
  mutating func switchToTrade(accounts: Accounts) {
    if isCustom {
      isCustom = false
      return
    }

    let existing = relevantLeg
    let acct = existing.accountId
    let acctInstrument =
      acct.flatMap { accounts.by(id: $0) }?.instrument ?? existing.instrument
    let carried = Self.retypedLeg(existing, as: .trade)
    let blank = LegDraft(
      type: .trade,
      accountId: acct,
      amountText: "0",
      categoryId: nil,
      categoryText: "",
      earmarkId: nil,
      instrument: acctInstrument
    )

    // Income's positive leg becomes Received; everything else (Expense,
    // Transfer-after-counterpart-drop) becomes Paid. Counterpart transfer
    // legs are intentionally discarded.
    let isReceivedFromIncome = (existing.type == .income)
    legDrafts = isReceivedFromIncome ? [blank, carried] : [carried, blank]
    relevantLegIndex = 0
    isCustom = false
  }
}

// MARK: - Mode Switching (Reverse from Trade)

extension TransactionDraft {
  /// Convert a trade-shaped draft into one of the simpler modes. Pass
  /// `nil` for `to` to flip to Custom (lossless escape hatch).
  mutating func switchFromTrade(to target: TransactionType?, accounts: Accounts) {
    if target == nil {
      isCustom = true
      return
    }
    guard let paidIdx = paidLegIndex, let receivedIdx = receivedLegIndex else {
      // Not actually a trade — defensive no-op.
      return
    }
    let paidLeg = legDrafts[paidIdx]
    let receivedLeg = legDrafts[receivedIdx]

    switch target {
    case .income:
      legDrafts = [Self.retypedLeg(receivedLeg, as: .income)]
      relevantLegIndex = 0
    case .expense:
      legDrafts = [Self.retypedLeg(paidLeg, as: .expense)]
      relevantLegIndex = 0
    case .transfer:
      applyTransferLegs(paidLeg: paidLeg, accounts: accounts)
    case .openingBalance, .trade, .none:
      // .openingBalance not user-selectable; .trade is a no-op; nil
      // handled above. Defensive default.
      break
    }
    isCustom = false
  }

  private mutating func applyTransferLegs(paidLeg: LegDraft, accounts: Accounts) {
    let primary = Self.retypedLeg(paidLeg, as: .transfer)
    let other = accounts.sidebarOrdered(excluding: paidLeg.accountId).first
    let counterpart = LegDraft(
      type: .transfer,
      accountId: other?.id,
      amountText: negatedAmountText(primary.amountText),
      categoryId: nil,
      categoryText: "",
      earmarkId: nil,
      instrument: other?.instrument ?? paidLeg.instrument)
    legDrafts = [primary, counterpart]
    relevantLegIndex = 0
  }
}

// MARK: - Trade Paid Display Negation

extension TransactionDraft {
  /// View-side bijection between the trade Paid leg's stored `amountText`
  /// (the signed leg quantity, e.g. `-300`) and what the user types into the
  /// Paid field (the natural-sign value, e.g. `300` for "I paid $300, balance
  /// goes down by $300"). The Received leg is unaffected — users enter
  /// positive amounts and the leg quantity is positive, matching expectation.
  ///
  /// Operates at the character level rather than parse-and-format so partial
  /// input (`""`, `"-"`, `"0."`, `"-0."`) survives mid-keystroke without the
  /// formatter dropping a trailing dot or collapsing a transient `-0` into
  /// `0`. The function is idempotent under composition — `flip(flip(x)) == x`
  /// — so the SwiftUI `Binding`'s get/set round-trip is stable.
  static func flipTradePaidDisplaySign(_ text: String) -> String {
    if text.isEmpty { return text }
    if text == "-" { return text }

    if text.hasPrefix("-") {
      let rest = String(text.dropFirst())
      // Preserve the leading minus when the remainder is a zero-magnitude
      // partial value so `-`, `-0`, `-0.` round-trip cleanly while the user
      // is typing toward `-0.5` (a refund booked against the Paid leg).
      if rest == "0" || rest == "0." { return text }
      return rest
    }

    // Canonical zero stays positive — a fresh blank Paid leg has stored
    // `amountText == "0"`; rendering it as `-0` would be jarring.
    if text == "0" || text == "0." { return text }

    return "-" + text
  }
}

// MARK: - Type Conversion Helpers

extension TransactionDraft {
  /// Re-formats `text` so the same underlying signed quantity that `text`
  /// represents under `fromType`'s display rule round-trips into `toType`'s
  /// display rule. When the two types share `displaysNegated(_:)`, the text
  /// is returned unchanged; otherwise the value is parsed and re-emitted with
  /// the opposite sign (preserving the user's decimal-place precision).
  static func adjustAmountText(
    _ text: String, from fromType: TransactionType, to toType: TransactionType
  ) -> String {
    if displaysNegated(fromType) == displaysNegated(toType) {
      return text
    }
    guard let value = InstrumentAmount.parseQuantity(from: text, decimals: 10) else {
      return text
    }
    let negated = -value
    if negated == .zero {
      return "0"
    }
    let decimalPlaces: Int
    if let dotIndex = text.firstIndex(of: ".") {
      decimalPlaces = text.distance(from: text.index(after: dotIndex), to: text.endIndex)
    } else {
      decimalPlaces = 0
    }
    return negated.formatted(.number.precision(.fractionLength(decimalPlaces)).grouping(.never))
  }
}

extension TransactionDraft {
  /// Carries the existing leg's identity and import metadata through a mode
  /// change, with the same signed quantity and cleared category and earmark.
  private static func retypedLeg(_ source: LegDraft, as type: TransactionType) -> LegDraft {
    var leg = source
    leg.amountText = adjustAmountText(source.amountText, from: source.type, to: type)
    leg.type = type
    leg.categoryId = nil
    leg.categoryText = ""
    leg.earmarkId = nil
    return leg
  }
}
