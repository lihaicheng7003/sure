require "test_helper"
require "timeout"

class Entry::RemovalConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @family = Family.create!(name: "Removal race", currency: "USD")
    @owner = create_user
    @bank = @family.accounts.create!(name: "Bank", currency: "USD", balance: 0, owner: @owner, accountable: Depository.new)
    @card = @family.accounts.create!(name: "Card", currency: "USD", balance: 0, owner: @owner, accountable: CreditCard.new)
  end

  teardown { @family.destroy! }

  test "a selected root deleted before the batch locks it does not interrupt the other deletions" do
    entries = Array.new(3) { create_entry }
    other = entries.second
    result = while_waiting(
      lock: other.transaction,
      worker: -> { Entry::Removal.bulk_delete!(entries.map(&:id), user: @owner) }
    ) { other.destroy! }

    assert_equal [ 2, 0 ], result.take(2)
    assert_empty Entry.where(id: entries.map(&:id))
    assert_equal 1, @bank.syncs.count
  end

  test "overlapping reverse selections each count only the roots they delete" do
    ids = Array.new(6) { create_entry.id }
    gate = Concurrent::CyclicBarrier.new(2)
    workers = [ ids.take(5), ids.reverse.take(5) ].map do |selection|
      Thread.new do
        Entry.connection_pool.with_connection do
          gate.wait(10)
          Entry::Removal.bulk_delete!(selection, user: @owner)
        end
      end
    end
    assert_equal 6, workers.sum { |worker| worker.value.first }
    assert_empty Entry.where(id: ids)
  end

  test "an unlink waiting on the transfer rechecks a downgraded fee share" do
    pair = transfer_with_fee
    member = create_user
    @bank.account_shares.create!(user: member, permission: "full_control")
    share = @card.account_shares.create!(user: member, permission: "full_control")
    unlink = lambda do
      Entry::Removal.for_transfer(Transfer.find(pair.id), user: member) { |plan| plan.unlink!(reject: true) }
    rescue Entry::Removal::Forbidden
      :denied
    end

    assert_equal :denied, while_waiting(lock: pair, worker: unlink) { share.update!(permission: "read_only") }
    assert_equal 1, pair.reload.fee_transactions.count
    assert_not RejectedTransfer.exists?(outflow_transaction_id: pair.outflow_transaction_id)
  end

  test "a duplicate merge rechecks write access after waiting for the posted transaction" do
    member = create_user
    share = @bank.account_shares.create!(user: member, permission: "full_control")
    pending = create_entry
    pending.transaction.update!(extra: { "simplefin" => { "pending" => true } })
    posted = create_entry
    merge = -> { Transaction.find(pending.entryable_id).merge_with_duplicate!(user: member, posted_entry: posted) }

    assert_equal false, while_waiting(lock: posted.transaction, worker: merge) { share.update!(permission: "read_only") }
    assert Entry.exists?(pending.id)
    assert_not posted.reload.protected_from_sync?
    assert_empty @bank.syncs
  end

  test "a deletion waiting on fee edits sees the new amount before approving" do
    pair = transfer_with_fee
    fee = pair.fee_transactions.sole.entry
    args = { "id" => pair.outflow_transaction_id }
    tool = Assistant::Function::DeleteTransaction.new(@owner)
    token = tool.call(args.merge("confirmed" => false)).fetch(:operation_token)
    worker = -> { tool.call(args.merge("confirmed" => true, "operation_token" => token)) }
    result = while_waiting(lock: pair, worker:) { fee.update!(amount: 19) }
    assert_equal "stale_review", result[:error]
    assert_equal 19, fee.reload.amount
    assert Transfer.exists?(pair.id)
  end

  test "a fee becoming protected while its owner is being unlinked keeps both pairs" do
    pair = transfer_with_fee
    fee = pair.fee_transactions.sole.entry
    part = fee.split!([ { name: "A", amount: 1 }, { name: "B", amount: 2 } ]).first
    other = create_entry(amount: -1)
    nested = Transfer.create!(outflow_transaction: part.transaction, inflow_transaction: other.transaction, status: "pending")
    unlink = lambda do
      Entry::Removal.for_transfer(Transfer.find(pair.id), user: @owner) { |plan| plan.unlink!(reject: true) }
    rescue Entry::SplitPartTransferredError
      :protected
    end

    assert_equal :protected, while_waiting(lock: nested, worker: unlink) { nested.confirm! }
    assert nested.reload.confirmed?
    assert_equal 2, fee.reload.child_entries.count
    assert Transfer.exists?(pair.id)
  end

  private
    def create_entry(amount: 10)
      @bank.entries.create!(entryable: Transaction.new, name: "Payment", date: Date.current, currency: "USD", amount:)
    end

    def create_user
      @family.users.create!(first_name: "Member", email: "user-#{SecureRandom.uuid}@example.com", password: user_password_test)
    end

    def transfer_with_fee
      Transfer::Creator.new(family: @family, source_account_id: @bank.id, destination_account_id: @card.id,
        date: Date.current, amount: 100, destination_fee_amount: 3).create
    end

    # Commit the competing edit only once PostgreSQL reports the worker
    # waiting for this connection. No timing assumptions about the queries.
    def while_waiting(lock:, worker:)
      pid = Queue.new
      thread = nil
      Entry.transaction do
        lock.lock!
        thread = Thread.new do
          Entry.connection_pool.with_connection do |connection|
            pid << connection.select_value("SELECT pg_backend_pid()")
            worker.call
          end
        end
        backend = Integer(pid.pop)
        waiting = Entry.sanitize_sql_array([ "SELECT pg_backend_pid() = ANY(pg_blocking_pids(?))", backend ])
        Timeout.timeout(10) do
          Entry.uncached do
            until Entry.connection.select_value(waiting)
              flunk "the worker did not wait on the locked record" unless thread.alive?
              sleep 0.01
            end
          end
        end
        yield
      end
      thread.value
    ensure
      thread&.join(10)
    end
end
