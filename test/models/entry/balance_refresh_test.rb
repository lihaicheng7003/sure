require "test_helper"
require "timeout"
require_relative "../../support/ledger_review_test_helper"

class Entry::BalanceRefreshTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include LedgerReviewTestHelper
  self.use_transactional_tests = false

  setup do
    @family = Family.create!(name: "Balance sync", currency: "USD", auto_match_transfers_disabled: true)
    @user = @family.users.create!(first_name: "Owner", email: "owner-#{SecureRandom.uuid}@example.com", password: user_password_test)
    @from = manual_account(Depository, 1000)
    @to = manual_account(CreditCard, 500)
    @function = Assistant::Function::DeleteTransaction.new(@user)
    clear_enqueued_jobs
    @pair = Transfer::Creator.new(family: @family, source_account_id: @from.id, destination_account_id: @to.id,
      amount: 100, date: Date.yesterday, destination_fee_amount: 3).create
    perform_enqueued_jobs(only: SyncJob)
    assert_equal [ 403, 403 ], card_balance
  end

  teardown { @family.destroy! }

  test "deleting a payment removes its fee and recalculates both affected accounts" do
    assert_difference "Sync.count", 2 do
      assert reviewed_call("id" => @pair.outflow_transaction_id)[:success]
    end
    perform_enqueued_jobs(only: SyncJob)
    assert_equal 1000, @from.reload.balance
    assert_equal [ 400, 400 ], card_balance
  end

  test "a rolled back unlink never schedules a refresh" do
    assert_no_enqueued_jobs only: SyncJob do
      Entry.transaction do
        Entry::Removal.for_transfer(@pair, user: @user) { |plan| plan.unlink!(reject: true) }
        raise ActiveRecord::Rollback
      end
    end
    assert Transfer.exists?(@pair.id)
    assert_equal 1, @pair.reload.fee_transactions.count
    assert_equal [ 403, 403 ], card_balance
  end

  test "a regular duplicate merge refreshes balances once including the inherited posting date" do
    pending = @from.entries.create!(name: "Pending", date: Date.yesterday, amount: 10, currency: "USD",
      entryable: Transaction.new(extra: { "simplefin" => { "pending" => true } }))
    posted = @from.entries.create!(name: "Booked", date: Date.current, amount: 10, currency: "USD", entryable: Transaction.new)
    assert_difference -> { @from.syncs.count }, 1 do
      assert pending.transaction.merge_with_duplicate!(user: @user, posted_entry: posted)
      perform_enqueued_jobs(only: SyncJob)
    end
    assert_equal Date.yesterday, posted.reload.date
    assert_equal 890, @from.reload.balance
    assert_equal 890, @from.balances.find_by!(date: Date.yesterday).end_balance
  end

  test "a family sync that finishes consumes the balance refresh without a second sync" do
    family_sync = @family.syncs.create!(window_start_date: Date.current)
    family_sync.perform
    pending = family_sync.children.find_by!(syncable: @to)
    pending.update!(data: { "keep" => true })
    assert_no_difference -> { @to.syncs.count } do
      assert reviewed_call("id" => @pair.outflow_transaction_id)[:success]
      perform_enqueued_jobs(only: SyncJob)
    end
    assert pending.reload.completed?
    assert pending.data["keep"]
    assert_equal [ 400, 400 ], card_balance
  end

  %i[before after].each do |order|
    test "cancelling a family sync started #{order} an entry edit preserves its balance refresh" do
      entry = @from.entries.create!(name: "Lunch", date: Date.yesterday, amount: 10, currency: "USD", entryable: Transaction.new)
      entry.sync_account_later
      perform_enqueued_jobs(only: SyncJob)
      assert_equal 890, @from.reload.balance

      family_sync = @family.syncs.create!(window_start_date: Date.current)
      family_sync.perform if order == :before
      entry.update!(amount: 25)
      entry.sync_account_later
      family_sync.perform if order == :after

      pending = family_sync.children.find_by!(syncable: @from)
      assert pending.pending?
      assert family_sync.request_cancel!
      assert pending.reload.stale?
      perform_enqueued_jobs(only: SyncJob)
      assert_equal 875, @from.reload.balance
      assert_equal 875, @from.balances.find_by!(date: Date.yesterday).end_balance
      assert_empty @from.syncs.incomplete
    end

    test "cancelling family sync started #{order} deletion preserves queued balance changes" do
      family_sync = @family.syncs.create!(window_start_date: Date.current)
      family_sync.perform if order == :before
      assert reviewed_call("id" => @pair.outflow_transaction_id)[:success]
      family_sync.perform if order == :after
      pending = family_sync.children.where(syncable: [ @from, @to ])
      assert_equal 2, pending.count
      assert pending.all?(&:pending?)
      assert family_sync.request_cancel!
      assert pending.reload.all?(&:stale?)

      perform_enqueued_jobs(only: SyncJob)
      assert_equal 1000, @from.reload.balance
      assert_equal [ 400, 400 ], card_balance
      assert_empty @to.syncs.incomplete
    end
  end

  test "a failure scheduling one account does not block the others" do
    refresh = Entry::BalanceRefresh.new
    @from.stubs(:sync_later).raises(StandardError)
    refresh.add(@from)
    refresh.add(@to)
    refresh.add(@to)
    assert_difference -> { @to.syncs.count }, 1 do
      refresh.after_commit
    end
    assert refresh.failed?
  end

  %w[completed stale].each do |status|
    test "fees removed after an in-flight calculation refresh the balance when the job becomes #{status}" do
      running = @to.syncs.create!
      written = Queue.new
      release = Queue.new
      # Pause this one real job between calculation and finalization.
      running.define_singleton_method(:finalize_if_all_children_finalized) do
        written << true
        Timeout.timeout(30) { release.pop }
        super()
      end
      worker = Thread.new { Sync.connection_pool.with_connection { running.perform } }
      Timeout.timeout(25) { written.pop }
      current = Sync.find(running.id)
      assert current.syncing?
      assert_equal [ 403, 403 ], card_balance
      assert reviewed_call("id" => @pair.outflow_transaction_id)[:success]
      assert current.reload.full_resync_requested?
      assert current.request_cancel! if status == "stale"
      release << true
      worker.value
      assert_equal status, current.reload.status
      perform_enqueued_jobs(only: SyncJob)
      assert_equal [ 400, 400 ], card_balance
    ensure
      release << true
      worker&.join(30)
    end
  end

  private
    def manual_account(type, opening)
      account = @family.accounts.create!(name: type.name, owner: @user, currency: "USD", balance: opening,
        cash_balance: opening, accountable: type.new)
      account.entries.create!(name: "Opening", date: Date.current - 3, amount: opening, currency: "USD",
        entryable: Valuation.new(kind: "opening_anchor"))
      account
    end

    def card_balance
      @to.reload
      [ @to.balance, @to.balances.where(date: ..Date.current).order(date: :desc).first.end_balance ]
    end
end
