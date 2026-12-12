require "test_helper"
require "timeout"

class TransferDateConcurrencyTest < ActiveSupport::TestCase
  include EntriesTestHelper
  self.use_transactional_tests = false

  setup do
    @date = Date.new(2024, 2, 12)
    @debit = create_transaction(account: accounts(:depository), amount: 25, date: @date)
    @credit = create_transaction(account: accounts(:credit_card), amount: -25, date: @date)
  end

  teardown do
    @debit.destroy!
    @credit.destroy!
  end

  test "opposite edits that each fit the original dates cannot commit an eight day gap" do
    pair.save!
    result = race_with(-> { @debit.update!(date: @date - 4) }) do
      Entry.find(@credit.id).update(date: @date + 4)
    end
    assert_equal false, result
    assert_equal @date, @credit.reload.date
  end

  test "a match waiting on an unpaired date edit checks the committed date" do
    result = race_with(-> { @debit.update!(date: @date - 5) }) { pair.save }
    assert_equal false, result
    assert_nil @credit.transaction.reload.transfer
  end

  test "a date edit waiting on a new match leaves the new pair valid" do
    result = race_with(-> { pair.save! }) { Entry.find(@debit.id).update(date: @date - 5) }
    assert_equal false, result
    assert_equal @date, @debit.reload.date
    assert @debit.transaction.transfer.valid?
  end

  { inflow: :outflow_transaction_id, outflow: :inflow_transaction_id }.each do |shared, other_key|
    test "two competing matches cannot claim the same #{shared}" do
      other_leg = shared == :inflow ? @debit : @credit
      other = create_transaction(account: other_leg.account, amount: other_leg.amount, date: @date)
      result = race_with(-> { pair.save! }) do
        rival = pair
        rival.assign_attributes(other_key => other.entryable_id)
        [ rival.save, rival.errors.of_kind?(:"#{shared}_transaction_id", :taken) ]
      end
      assert_equal [ false, true ], result
      assert_nil other.transaction.reload.transfer
    ensure
      other&.destroy!
    end
  end

  test "an amount edit waiting on a new match leaves both amounts intact" do
    result = race_with(-> { pair.save! }) { Entry.find(@debit.id).update_transaction_details(amount: 60) }
    assert_equal false, result
    assert_equal 25, @debit.reload.amount
    assert @debit.transaction.transfer.valid?
  end

  test "overlapping account auto-matches do not claim the same inflow twice" do
    family = @debit.account.family
    other = create_transaction(account: accounts(:other_asset), amount: @debit.amount, date: @date)
    race_with(-> { family.auto_match_transfers!(account: @debit.account) }) do
      Family.find(family.id).auto_match_transfers!(account: other.account)
    end
    assert_equal [ @debit.entryable_id ], Transfer.where(inflow_transaction_id: @credit.entryable_id).pluck(:outflow_transaction_id)
    assert_nil other.transaction.reload.transfer
  ensure
    other&.destroy!
  end

  private
    def pair
      Transfer.new(inflow_transaction: Transaction.find(@credit.entryable_id), outflow_transaction: Transaction.find(@debit.entryable_id))
    end

    def race_with(first, &second)
      pid = Queue.new
      worker = nil
      Entry.transaction do
        first.call
        worker = Thread.new do
          Entry.connection_pool.with_connection do |connection|
            pid << connection.select_value("SELECT pg_backend_pid()")
            second.call
          end
        end

        # Commit only once the other request has read our old state and
        # reached the contested lock (or finished without acquiring one).
        Timeout.timeout(10) do
          backend = Integer(pid.pop)
          Entry.uncached do
            until !worker.alive? || Entry.connection.select_value("SELECT cardinality(pg_blocking_pids(#{backend})) > 0")
              sleep 0.01
            end
          end
        end
      end
      worker.value
    ensure
      worker&.join(10)
    end
end
