import XCTest
@testable import Sendoff

/// Editing and deleting a Sendoff. The database side is checked in supabase/tests/rules_test.sql
/// (0009_edit_and_delete.sql); MockStore follows the same rules.
final class EditAndDeleteTests: XCTestCase {

    func testEditingRoundTripsAndClearsOptionalLines() async throws {
        let store = MockStore()
        let jo = MockStore.sampleCollecting
        var d = SendoffDraft(jo)
        XCTAssertEqual(d.recipientName, jo.recipientName)
        XCTAssertEqual(d.fromLine, "Platform team")

        d.recipientName = "  Jo Lindqvist-Berg "
        d.fromLine = "   "
        d.coverMessage = "See you on the other side."
        d.reveal = .onDate
        let saved = try await store.update(d.applied(to: jo))
        XCTAssertEqual(saved.recipientName, "Jo Lindqvist-Berg")
        XCTAssertNil(saved.fromLine, "a cleared line is saved as nothing")
        XCTAssertEqual(saved.coverMessage, "See you on the other side.")
        XCTAssertNotNil(saved.opensAt, "switching to a date keeps one")

        d.reveal = .manual
        XCTAssertNil(d.applied(to: jo).opensAt, "open-when-I-say has no date")
    }

    func testAnOpenedSendoffCannotBeEdited() async {
        let store = MockStore()
        var maria = MockStore.sampleSendoff
        maria.recipientName = "Someone else"
        do {
            _ = try await store.update(maria)
            XCTFail("an opened Sendoff was edited")
        } catch {}
    }

    func testDeletingAnUntouchedPaidSendoffReturnsTheCredit() async throws {
        let store = MockStore()
        var d = SendoffDraft(); d.recipientName = "Mraia Typo"
        let s = try await store.create(d)
        let credit = try await store.recordPurchase(.single, transactionID: "tx-del-1")[0]
        _ = try await store.redeem(credit.id, for: s.id)
        let spent = try await store.entitlements()[0]
        XCTAssertFalse(spent.isAvailable)

        let returned = try await store.delete(sendoff: s.id)
        XCTAssertEqual(returned, 1)
        let left = try await store.mySendoffs()
        XCTAssertFalse(left.contains { $0.id == s.id })
        let back = try await store.entitlements()[0]
        XCTAssertTrue(back.isAvailable, "the credit can be spent again")
    }

    func testDeletingBeforeItOpensReturnsTheCreditEvenWithEntries() async throws {
        let store = MockStore()
        var d = SendoffDraft(); d.recipientName = "Sam Lee"
        let s = try await store.create(d)
        let credit = try await store.recordPurchase(.single, transactionID: "tx-del-2")[0]
        _ = try await store.redeem(credit.id, for: s.id)
        var entry = ContributionDraft(); entry.authorName = "Kim"; entry.body = "Good luck."
        _ = try await store.submit(entry, to: s.id)

        let returned = try await store.delete(sendoff: s.id)
        XCTAssertEqual(returned, 1)
        let entries = try await store.contributions(for: s.id)
        XCTAssertTrue(entries.isEmpty, "entries go with it")
        let back = try await store.entitlements()[0]
        XCTAssertTrue(back.isAvailable, "a few entries don't cost them the credit")
    }

    func testDeletingAnOpenedSendoffKeepsTheCreditSpent() async throws {
        let store = MockStore()
        var d = SendoffDraft(); d.recipientName = "Ana Gomez"
        let s = try await store.create(d)
        let credit = try await store.recordPurchase(.plus, transactionID: "tx-del-3")[0]
        _ = try await store.redeem(credit.id, for: s.id)
        try await store.setState(s.id, .open)

        let returned = try await store.delete(sendoff: s.id)
        XCTAssertEqual(returned, 0)
        let still = try await store.entitlements()[0]
        XCTAssertFalse(still.isAvailable, "it was used")
    }
}
