require "application_system_test_case"

class LedgerRemovalsSystemTest < ApplicationSystemTestCase
  setup do
    @pair = Transfer::Creator.new(family: users(:family_admin).family, source_account_id: accounts(:depository).id,
      destination_account_id: accounts(:credit_card).id, date: Date.current, amount: 100, destination_fee_amount: 3).create
    @debit = @pair.outflow_transaction.entry
    @fee = @pair.fee_transactions.sole.entry
  end

  test "a bank correction exposes the debit but cannot grant access to delete a card fee" do
    credit = @pair.inflow_transaction.entry
    credit.date = Date.current - 45
    credit.save_provider_transaction!
    sign_in users(:family_member)
    visit transactions_url
    open_delete_dialog(transaction_path(@debit))
    find("#confirm-dialog button[value=confirm]").click
    assert_text I18n.t("accounts.not_authorized")
    assert @pair.reload.needs_review?
    assert Entry.exists?(@debit.id)
    assert Entry.exists?(@fee.id)
  end

  test "unlinking reviews fees and leaves both original entries" do
    sign_in users(:family_admin)
    visit transactions_url
    open_delete_dialog(transfer_path(@pair))
    assert_selector "#confirm-dialog", text: "3.0 USD"
    find("#confirm-dialog button[value=confirm]").click
    assert_text I18n.t("transfers.destroy.success")
    assert_not Entry.exists?(@fee.id)
    assert Entry.exists?(@debit.id)
    assert Entry.exists?(@pair.inflow_transaction.entry.id)
  end

  test "a reviewed fee can be removed without unlinking the payment" do
    sign_in users(:family_admin)
    visit transactions_url
    open_debit_drawer(transfer_path(@pair))
    within "#drawer" do
      find("form:has(input[name=destination_fee_token]) button[type=submit]").click
    end
    assert_selector "#confirm-dialog", text: "3.00"
    find("#confirm-dialog button[value=confirm]").click
    assert_no_selector "#drawer form:has(input[name=destination_fee_token])"
    assert_not Entry.exists?(@fee.id)
    assert @pair.reload.confirmed?
    assert Entry.exists?(@debit.id)
    assert Entry.exists?(@pair.inflow_transaction.entry.id)
  end

  test "an old suggestion cannot reject a noted transfer and a fresh row can still confirm it" do
    sign_in users(:family_admin)
    suggestion = transfers(:one)
    visit auto_matches_url
    row = "tr##{dom_id(suggestion)}"
    reject = find("#{row} form[action*='rejected'] button")
    suggestion.update!(notes: "Keep this note")
    reject.click
    assert_text I18n.t("ledger_removal.stale")
    assert_no_selector "#{row} form[action*='rejected']"
    find("#{row} form[action*='confirmed'] button").click
    assert_no_selector row
    assert suggestion.reload.confirmed?
    assert_equal "Keep this note", suggestion.notes
  end

  private
    def open_debit_drawer(path)
      link = find("##{dom_id(@debit)} a[data-clickable-row-target=link]")
      assert_equal path, URI(link[:href]).path
      link.click
    end

    def open_delete_dialog(path)
      open_debit_drawer(path)
      within "#drawer" do
        find(:xpath, ".//*[normalize-space(text())='Settings']", match: :first).click
        find("form[action='#{path}']:has(input[value=delete]) button[type=submit]").click
      end
      assert_selector "#confirm-dialog", visible: true
    end
end
