import Foundation
import Testing

@testable import Moolah

@Suite("TransactionDraft preserves leg ids end-to-end")
struct TransactionDraftLegIdTests {

  @Test("init(from:) populates legId from each source leg")
  func initFromTransactionPopulatesLegId() {
    let leg = TransactionLeg(
      accountId: UUID(),
      instrument: Instrument.defaultTestInstrument,
      quantity: Decimal(-10), type: .expense)
    let txn = Transaction(date: Date(), payee: "Coffee", legs: [leg])
    let draft = TransactionDraft(from: txn)
    #expect(draft.legDrafts.first?.legId == leg.id)
  }

  @Test("toTransaction(id:) round-trips legId for legs that came from a transaction")
  func toTransactionRoundTripsLegId() throws {
    let leg = TransactionLeg(
      accountId: UUID(),
      instrument: Instrument.defaultTestInstrument,
      quantity: Decimal(-10), type: .expense)
    let txn = Transaction(date: Date(), payee: "Coffee", legs: [leg])
    let draft = TransactionDraft(from: txn)
    let rebuilt = try #require(draft.toTransaction(id: txn.id))
    #expect(rebuilt.legs.map(\.id) == [leg.id])
  }

  @Test("A new blank draft keeps its leg identity across saves")
  func blankDraftKeepsLegId() throws {
    var draft = TransactionDraft(accountId: UUID(), instrument: .defaultTestInstrument)
    let transactionId = UUID()
    let first = try #require(draft.toTransaction(id: transactionId))
    draft.setAmount("42")
    let edited = try #require(draft.toTransaction(id: transactionId))
    #expect(edited.legs.map(\.id) == first.legs.map(\.id))
  }

  @Test("A blank earmark draft keeps its leg identity across saves")
  func blankEarmarkDraftKeepsLegId() throws {
    var draft = TransactionDraft(earmarkId: UUID(), instrument: .defaultTestInstrument)
    let transactionId = UUID()
    let first = try #require(draft.toTransaction(id: transactionId))
    draft.setAmount("42")
    let edited = try #require(draft.toTransaction(id: transactionId))
    #expect(edited.legs.map(\.id) == first.legs.map(\.id))
  }

  @Test("Adding a custom leg assigns a fresh identity that survives edits")
  func addLegAssignsStableId() throws {
    let support = TransactionDraftTestSupport()
    var draft = support.makeExpenseDraft()
    draft.isCustom = true
    draft.addLeg(defaultAccountId: support.accountA, instrument: support.instrument)
    let transactionId = UUID()
    let first = try #require(draft.toTransaction(id: transactionId))
    #expect(Set(first.legs.map(\.id)).count == 2)
    #expect(first.legs.last?.id == draft.legDrafts.last?.legId)

    draft.legDrafts[1].amountText = "42"
    let edited = try #require(draft.toTransaction(id: transactionId))
    #expect(edited.legs.map(\.id) == first.legs.map(\.id))
  }

  @Test("Switching to Transfer keeps both leg identities across amount and date edits")
  func transferKeepsLegIds() throws {
    let support = TransactionDraftTestSupport()
    let accounts = support.makeAccounts([
      support.makeAccount(id: support.accountA),
      support.makeAccount(id: support.accountB),
    ])
    let placeholder = Transaction.defaultExpense(
      accountId: support.accountA, instrument: support.instrument)
    var draft = TransactionDraft(from: placeholder)
    draft.setType(.transfer, accounts: accounts)
    let first = try #require(draft.toTransaction(id: placeholder.id))
    #expect(first.legs.first?.id == placeholder.legs.first?.id)
    #expect(Set(first.legs.map(\.id)).count == 2)

    draft.setAmount("5000", accounts: accounts)
    draft.date = Date(timeIntervalSince1970: 1_700_000_000)
    let edited = try #require(draft.toTransaction(id: placeholder.id))
    #expect(edited.legs.map(\.id) == first.legs.map(\.id))
  }

  @Test("Switching between simple types preserves the retained leg")
  func simpleModeChangesKeepLegId() throws {
    let support = TransactionDraftTestSupport()
    let accounts = support.makeAccounts([
      support.makeAccount(id: support.accountA),
      support.makeAccount(id: support.accountB),
    ])
    let placeholder = Transaction.defaultExpense(
      accountId: support.accountA, instrument: support.instrument)
    let originalId = try #require(placeholder.legs.first?.id)
    var draft = TransactionDraft(from: placeholder)

    draft.setType(.income, accounts: accounts)
    #expect(draft.relevantLeg.legId == originalId)
    draft.setType(.transfer, accounts: accounts)
    #expect(draft.relevantLeg.legId == originalId)
    draft.setType(.expense, accounts: accounts)
    #expect(draft.legDrafts.map(\.legId) == [originalId])
  }

  @Test("Re-adding a removed transfer counterpart creates a distinct leg")
  func readdedCounterpartHasNewId() throws {
    let support = TransactionDraftTestSupport()
    let accounts = support.makeAccounts([
      support.makeAccount(id: support.accountA),
      support.makeAccount(id: support.accountB),
    ])
    let placeholder = Transaction.defaultExpense(
      accountId: support.accountA, instrument: support.instrument)
    var draft = TransactionDraft(from: placeholder)
    draft.setType(.transfer, accounts: accounts)
    let original = try #require(draft.toTransaction(id: placeholder.id))
    draft.setType(.expense, accounts: accounts)
    draft.setType(.transfer, accounts: accounts)
    let restored = try #require(draft.toTransaction(id: placeholder.id))
    #expect(restored.legs.last?.id != original.legs.last?.id)
  }

  @Test("A new trade fee keeps its identity across edits")
  func feeKeepsLegId() throws {
    let support = TransactionDraftTestSupport()
    let accounts = support.makeAccounts([support.makeAccount(id: support.accountA)])
    var draft = support.makeExpenseDraft()
    draft.switchToTrade(accounts: accounts)
    draft.appendFee(defaultInstrument: support.instrument)
    let transactionId = UUID()
    let first = try #require(draft.toTransaction(id: transactionId))
    #expect(Set(first.legs.map(\.id)).count == 3)

    draft.legDrafts[2].amountText = "5"
    let edited = try #require(draft.toTransaction(id: transactionId))
    #expect(edited.legs.map(\.id) == first.legs.map(\.id))
  }

  @Test("applyAutofill never carries the source's leg ids, so saving can't steal its rows")
  func applyAutofillDoesNotReuseSourceLegIds() throws {
    let sourceLeg = TransactionLeg(
      accountId: UUID(),
      instrument: Instrument.defaultTestInstrument,
      quantity: Decimal(-25), type: .expense,
      categoryId: UUID())
    let source = Transaction(
      date: Date(timeIntervalSince1970: 0),
      payee: "Coffee",
      legs: [sourceLeg])

    // A blank draft has its own identity even before persistence.
    var draft = TransactionDraft(accountId: nil, instrument: Instrument.defaultTestInstrument)
    let originalIds = draft.legDrafts.map(\.legId)

    draft.applyAutofill(
      from: source, categories: Categories(from: []), accounts: Accounts(from: []))

    // The carried leg's content matches `source` but it gets an id of its
    // own — never the source's — so the GRDB upsert can't collide with or
    // steal `source.legs[0]`.
    let carriedIds = Set(draft.legDrafts.map(\.legId))
    #expect(draft.legDrafts.map(\.legId) == originalIds)
    #expect(!carriedIds.contains(sourceLeg.id))

    let saved = try #require(draft.toTransaction(id: UUID()))
    #expect(saved.legs.first?.id != sourceLeg.id)
  }

  @Test("applyAutofill reuses the draft's own leg id so repeated saves don't churn")
  func applyAutofillReusesOwnLegId() throws {
    // A new transaction always opens from a placeholder that was persisted
    // up front, so its single leg already owns a stable id. Autofill must
    // reuse that id rather than mint a fresh one on every debounced save —
    // leg-id churn is what surfaces as a duplicate leg during sync apply
    // (#872, https://github.com/moolah-rocks/moolah-native/issues/872).
    let placeholderLeg = TransactionLeg(
      accountId: UUID(),
      instrument: Instrument.defaultTestInstrument,
      quantity: .zero, type: .expense)
    let placeholder = Transaction(date: Date(), payee: "", legs: [placeholderLeg])
    var draft = TransactionDraft(from: placeholder)

    let sourceLeg = TransactionLeg(
      accountId: UUID(),
      instrument: Instrument.defaultTestInstrument,
      quantity: Decimal(-25), type: .expense,
      categoryId: UUID())
    let source = Transaction(
      date: Date(timeIntervalSince1970: 0), payee: "Coffee", legs: [sourceLeg])

    draft.applyAutofill(
      from: source, categories: Categories(from: []), accounts: Accounts(from: []))

    // Reuses this transaction's own leg id — not the source's.
    #expect(draft.legDrafts.map(\.legId) == [placeholderLeg.id])
    #expect(placeholderLeg.id != sourceLeg.id)

    // So saving twice yields the same leg id: no per-keystroke leg swap.
    let first = try #require(draft.toTransaction(id: placeholder.id))
    let second = try #require(draft.toTransaction(id: placeholder.id))
    #expect(first.legs.map(\.id) == [placeholderLeg.id])
    #expect(second.legs.map(\.id) == first.legs.map(\.id))
  }

  @Test("applyAutofill gives extra legs from a multi-leg source stable ids")
  func applyAutofillStabilisesExtraLegIds() throws {
    let placeholderLeg = TransactionLeg(
      accountId: UUID(),
      instrument: Instrument.defaultTestInstrument,
      quantity: .zero, type: .expense)
    let placeholder = Transaction(date: Date(), payee: "", legs: [placeholderLeg])
    var draft = TransactionDraft(from: placeholder)

    let legA = TransactionLeg(
      accountId: UUID(), instrument: Instrument.defaultTestInstrument,
      quantity: Decimal(-25), type: .transfer)
    let legB = TransactionLeg(
      accountId: UUID(), instrument: Instrument.defaultTestInstrument,
      quantity: Decimal(25), type: .transfer)
    let source = Transaction(
      date: Date(timeIntervalSince1970: 0), payee: "Rent", legs: [legA, legB])

    draft.applyAutofill(
      from: source, categories: Categories(from: []), accounts: Accounts(from: []))

    // Each carried leg has its own id, with the first reusing the
    // placeholder's id and none reusing the source's.
    #expect(draft.legDrafts.first?.legId == placeholderLeg.id)
    let carriedIds = Set(draft.legDrafts.map(\.legId))
    #expect(carriedIds.count == 2)
    #expect(carriedIds.isDisjoint(with: [legA.id, legB.id]))

    // Saving twice is idempotent — identical leg ids, no churn.
    let first = try #require(draft.toTransaction(id: placeholder.id))
    let second = try #require(draft.toTransaction(id: placeholder.id))
    #expect(first.legs.map(\.id) == second.legs.map(\.id))
  }

  @Test("changing the payee re-runs autofill and keeps the same stable leg id")
  func applyAutofillTwiceKeepsSameLegId() throws {
    // The user can pick one payee, then change their mind and pick another.
    // The second autofill reads the already-stable id the first one pinned,
    // so the leg id never drifts — no churn across repeated autofills.
    let placeholderLeg = TransactionLeg(
      accountId: UUID(),
      instrument: Instrument.defaultTestInstrument,
      quantity: .zero, type: .expense)
    let placeholder = Transaction(date: Date(), payee: "", legs: [placeholderLeg])
    var draft = TransactionDraft(from: placeholder)

    let coffee = Transaction(
      date: Date(timeIntervalSince1970: 0), payee: "Coffee",
      legs: [
        TransactionLeg(
          accountId: UUID(), instrument: Instrument.defaultTestInstrument,
          quantity: Decimal(-25), type: .expense)
      ])
    draft.applyAutofill(from: coffee, categories: Categories(from: []))
    #expect(draft.legDrafts.map(\.legId) == [placeholderLeg.id])

    let lunch = Transaction(
      date: Date(timeIntervalSince1970: 0), payee: "Lunch",
      legs: [
        TransactionLeg(
          accountId: UUID(), instrument: Instrument.defaultTestInstrument,
          quantity: Decimal(-15), type: .expense)
      ])
    draft.applyAutofill(from: lunch, categories: Categories(from: []))
    #expect(draft.legDrafts.map(\.legId) == [placeholderLeg.id])
  }
}
