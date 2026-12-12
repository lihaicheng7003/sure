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

  private
    def open_delete_dialog(path)
      find("##{dom_id(@debit)} a[data-clickable-row-target=link][href='#{path}']").click
      within "#drawer" do
        find(:xpath, ".//*[normalize-space(text())='Settings']", match: :first).click
        find("form[action='#{path}']:has(input[value=delete]) button[type=submit]").click
      end
      assert_selector "#confirm-dialog", visible: true
    end
end
