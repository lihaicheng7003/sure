require "test_helper"

class LedgerRemovalsTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    sign_in @user
    @transfer = Transfer::Creator.new(family: @user.family, source_account_id: accounts(:depository).id,
      destination_account_id: accounts(:credit_card).id, amount: 100, date: Date.current, destination_fee_amount: 3).create
    @debit = @transfer.outflow_transaction.entry
    @credit = @transfer.inflow_transaction.entry
    @fee = @transfer.fee_transactions.sole.entry
  end

  test "a bank correction does not let a writer delete a fee in a read only account" do
    @credit.date = Date.current - 45
    @credit.save_provider_transaction!
    sign_in users(:family_member)
    assert_not @debit.reload.transaction.transfer?
    delete transaction_url(@debit)
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
    assert @transfer.reload.needs_review?
    assert_equal Date.current - 45, @credit.reload.date
    assert Entry.exists?(@debit.id)
    assert Entry.exists?(@fee.id)
  end

  test "a signed leg deletion keeps the credit and queues a fresh balance for both affected accounts" do
    token = form_token(transaction_url(@debit))
    assert_includes response.body, "3.0 USD"
    pending = Sync.where(syncable: [ @debit.account, @fee.account ], status: "pending")
    pending.update_all(window_start_date: Date.current)
    assert_equal 2, pending.count
    assert_no_difference "Sync.count" do
      delete transaction_url(@debit), params: { removal_token: token }
    end
    assert_equal [ nil, nil ], pending.pluck(:window_start_date)
    assert_not Transfer.exists?(@transfer.id)
    assert_not Entry.exists?(@debit.id)
    assert_not Entry.exists?(@fee.id)
    assert_equal "standard", @credit.reload.transaction.kind
  end

  test "missing or changed approval and a token for the wrong operation all preserve the fee" do
    token = form_token(transfer_url(@transfer))
    delete transfer_url(@transfer)
    assert_equal I18n.t("ledger_removal.stale"), flash[:alert]
    patch transfer_url(@transfer), params: { transfer: { status: "rejected" }, removal_token: token }
    assert_equal I18n.t("ledger_removal.stale"), flash[:alert]
    delete transaction_url(@debit), params: { removal_token: token }
    assert_equal I18n.t("ledger_removal.stale"), flash[:alert]
    @fee.update!(amount: 19)
    delete transfer_url(@transfer), params: { removal_token: token }
    assert_equal I18n.t("ledger_removal.stale"), flash[:alert]
    assert_equal 19, @fee.reload.amount
    assert_no_rejection

    token = form_token(transfer_url(@transfer))
    delete transfer_url(@transfer), params: { removal_token: token }
    assert_not Entry.exists?(@fee.id)
    assert Entry.exists?(@debit.id)
    assert Entry.exists?(@credit.id)
  end

  test "deleting a standalone fee keeps its owner and both legs" do
    delete transaction_url(@fee)
    assert_not Entry.exists?(@fee.id)
    assert Transfer.exists?(@transfer.id)
    assert_equal "cc_payment", @debit.reload.transaction.kind
    assert Entry.exists?(@credit.id)
  end

  test "a fee in a second confirmed transfer is protected even if it has no split" do
    pair = link_split_part_to_loan(@fee)
    delete transfer_url(@transfer), params: { removal_token: form_token(transfer_url(@transfer)) }
    assert_equal I18n.t("ledger_removal.conflict"), flash[:alert]
    patch transfer_url(@transfer), params: { transfer: { destination_fee_amount: 19, notes: "Discard" } }
    assert_nil @transfer.reload.notes
    assert_equal 3, @fee.reload.amount
    assert Transfer.exists?(pair.id)
    assert_no_rejection
  end

  test "a protected fee part prevents deleting a leg, unlinking, rejecting or clearing a fee" do
    nested = link_split_part_to_loan(split_fee.first)
    token = form_token(transfer_url(@transfer))
    delete transfer_url(@transfer), params: { removal_token: token }
    assert_equal I18n.t("ledger_removal.conflict"), flash[:alert]
    patch transfer_url(@transfer), params: { transfer: { status: "rejected" } }
    delete transaction_url(@debit), params: { removal_token: form_token(transaction_url(@debit)) }
    assert_equal I18n.t("account.entries.destroy.part_transferred"), flash[:alert]
    patch transfer_url(@transfer), params: { transfer: { destination_fee_amount: 0, source_fee_amount: 7, amount: 200, notes: "Discard" } }
    assert_equal I18n.t("ledger_removal.conflict"), flash[:alert]
    assert_nil @transfer.reload.notes
    assert_equal 100, @debit.reload.amount
    assert_equal [ @fee.entryable_id ], @transfer.fee_transactions.ids
    assert_equal 2, @fee.reload.child_entries.count
    assert Transfer.exists?(nested.id)
    assert_no_rejection
  end

  test "malformed amounts cannot accidentally clear fees" do
    patch transfer_url(@transfer), params: { transfer: { destination_fee_amount: "unknown", notes: "Discard" } }
    assert_equal I18n.t("ledger_removal.conflict"), flash[:alert]
    assert_nil @transfer.reload.notes
    assert_equal 3, @fee.reload.amount
  end

  test "an approval for a vanished fee cannot change the rest of the transfer" do
    token = clear_fee_token(:destination)
    @fee.destroy!
    patch transfer_url(@transfer), params: {
      transfer: { destination_fee_amount: "0", notes: "Discard" }, destination_fee_token: token
    }

    assert_equal I18n.t("ledger_removal.stale"), flash[:alert]
    assert_nil @transfer.reload.notes
    assert Entry.exists?(@credit.id)
  end

  test "expired approval cannot clear a fee even if its amount is unchanged" do
    token = clear_fee_token(:destination)
    travel 31.minutes do
      patch transfer_url(@transfer), params: { transfer: { destination_fee_amount: "0" }, destination_fee_token: token }
      assert_equal I18n.t("ledger_removal.stale"), flash[:alert]
      assert_equal 3, @fee.reload.amount
      assert @transfer.reload.confirmed?
    end
  end

  test "a protected transfer on a selected fee survives selection of its own counterpart too" do
    nested = link_split_part_to_loan(@fee)
    bulk_delete(@debit, @fee, nested.inflow_transaction.entry)
    assert_equal "0 transactions deleted", flash[:notice]
    assert Transfer.exists?(@transfer.id)
    assert Transfer.exists?(nested.id)
    assert Entry.exists?(@fee.id)
  end

  test "neither editor can change a split fee total but notes can change" do
    split_fee
    patch transfer_url(@transfer), params: { transfer: { destination_fee_amount: 19 } }
    assert_equal 3, @fee.reload.amount
    patch transaction_url(@fee), params: { entry: { amount: "19" } }
    assert_equal @fee.child_entries.sum(:amount), @fee.reload.amount
    patch transaction_url(@fee), params: { entry: { notes: "Keep" } }
    assert_equal "Keep", @fee.reload.notes
    token = clear_fee_token(:destination)
    patch transfer_url(@transfer), params: { transfer: { destination_fee_amount: "0" }, destination_fee_token: token }
    assert_not Entry.exists?(@fee.id)
    assert Transfer.exists?(@transfer.id)
  end

  test "only current approval for the selected fee can clear it" do
    patch transfer_url(@transfer), params: { transfer: { source_fee_amount: "4" } }
    old = clear_fee_token(:destination)
    @fee.update!(amount: 19)
    [ nil, old, clear_fee_token(:source), form_token(transfer_url(@transfer)) ].each do |token|
      patch transfer_url(@transfer), params: {
        transfer: { destination_fee_amount: "0", amount: "120", notes: "Discard" }, destination_fee_token: token
      }
      assert_equal I18n.t("ledger_removal.stale"), flash[:alert]
      assert_equal 19, @fee.reload.amount
      assert_equal 100, @debit.reload.amount
      assert_nil @transfer.reload.notes
    end

    token = clear_fee_token(:destination)
    patch transfer_url(@transfer), params: { transfer: { destination_fee_amount: "0" }, destination_fee_token: token }
    assert_not Entry.exists?(@fee.id)
    assert_equal 4, @transfer.reload.derived_source_fee_amount
    assert @transfer.confirmed?
  end

  test "bulk deletion skips an unselected fee group but still removes an ordinary transaction and valuation" do
    other = create_transaction
    valuation = create_valuation
    bulk_delete(@debit, other, valuation)
    assert Entry.exists?(@debit.id)
    assert Entry.exists?(@fee.id)
    assert_not Entry.exists?(other.id)
    assert_not Entry.exists?(valuation.id)
    assert_equal "2 transactions deleted", flash[:notice]
    assert flash[:alert].present?
  end

  test "bulk deletion handles a selected fee before a leg once and keeps an unselected leg" do
    bulk_delete(@fee, @debit, @fee)
    assert_equal "2 transactions deleted", flash[:notice]
    assert_not Entry.exists?(@debit.id)
    assert_not Entry.exists?(@fee.id)
    assert Entry.exists?(@credit.id)
  end

  test "a bulk selection of both legs and the fee counts each once" do
    bulk_delete(@credit, @debit, @fee, @debit)
    assert_equal "3 transactions deleted", flash[:notice]
    assert_empty Entry.where(id: [ @debit, @credit, @fee ])
  end

  test "selecting a fee, its parent transfer and a linked part's counterpart cannot bypass the part guard" do
    nested = link_split_part_to_loan(split_fee.first)
    other = nested.inflow_transaction.entry
    bulk_delete(other, @fee, @debit)
    assert_equal "0 transactions deleted", flash[:notice]
    assert Transfer.exists?(nested.id)
    assert Transfer.exists?(@transfer.id)
    assert Entry.exists?(other.id)
    assert Entry.exists?(@fee.id)
  end

  test "unexpected association loss rolls back the entire batch and its refresh" do
    entries = [ create_transaction, create_transaction ]
    calls = 0
    fail_second = ->(_record) { raise ActiveRecord::RecordNotFound if (calls += 1) == 2 }
    Entry.set_callback(:destroy, :before, fail_second)
    assert_no_difference "Sync.count" do
      bulk_delete(*entries)
    end
    assert_equal 2, calls
    assert_equal 2, Entry.where(id: entries).count
    assert_equal I18n.t("ledger_removal.failed"), flash[:alert]
    assert_nil flash[:notice]
  ensure
    Entry.skip_callback(:destroy, :before, fail_second)
  end

  private
    def clear_fee_token(side)
      get transfer_url(@transfer)
      assert_response :success
      css_select("input[name=#{side}_fee_token]").sole["value"]
    end

    def assert_no_rejection
      assert_not RejectedTransfer.exists?(outflow_transaction_id: @debit.entryable_id, inflow_transaction_id: @credit.entryable_id)
    end

    def form_token(url)
      get url
      assert_response :success
      selector = "form[action='#{URI.parse(url).path}'] input[name=removal_token]"
      assert_select selector, count: 1
      css_select(selector).first["value"]
    end

    def bulk_delete(*records)
      post transactions_bulk_deletion_url, params: { bulk_delete: { entry_ids: records.map(&:id) } }
      assert_response :redirect
    end

    def split_fee
      @fee.split!([ { name: "A", amount: 2 }, { name: "B", amount: 1 } ])
    end
end
