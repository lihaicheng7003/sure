require "test_helper"
require "concurrent"

# Unsplitting or deleting a split while a transfer on one of the parts is
# confirmed or removed must end in a consistent state. The split action must
# either succeed or be refused, and an unlink racing it must succeed, never
# fail with a deadlock. A racing confirm fails with RecordNotFound when the
# split action removed its transfer first, and then leaves the legs alone.
# Real threads on real connections, so this needs real commits.
class EntryUnsplitConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @family = Family.create!(name: "Unsplit Race", currency: "USD")
    @checking = Account.create!(
      family: @family, name: "Checking", currency: "USD",
      balance: 0, accountable: Depository.new)
    @loan = Account.create!(
      family: @family, name: "Mortgage", currency: "USD",
      balance: 0, accountable: Loan.new)
  end

  teardown do
    account_ids = [ @checking.id, @loan.id ]
    transaction_ids = Entry.where(account_id: account_ids, entryable_type: "Transaction").pluck(:entryable_id)
    Transfer.where(outflow_transaction_id: transaction_ids).or(Transfer.where(inflow_transaction_id: transaction_ids)).delete_all
    Entry.where(account_id: account_ids).where.not(parent_entry_id: nil).delete_all
    Entry.where(account_id: account_ids).delete_all
    Transaction.where(id: transaction_ids).delete_all
    # Provider diagnostics outlive their family through ON DELETE SET NULL.
    DebugLogEntry.where(family: @family).delete_all
    @checking.destroy
    @loan.destroy
    @family.destroy
  end

  test "a new match and a first split cannot claim the same transaction" do
    5.times do
      entry = @checking.entries.create!(name: "Payment", date: Date.current, amount: 100, currency: "USD", entryable: Transaction.new)
      credit = @loan.entries.create!(name: "Payment", date: Date.current, amount: -100, currency: "USD", entryable: Transaction.new)
      transfer = Transfer.new(inflow_transaction: credit.transaction, outflow_transaction: entry.transaction)
      parts = [ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ]
      race(split_action: -> { Entry.find(entry.id).split_once!(parts) }, other: -> { transfer.save! },
        other_may_raise: ActiveRecord::RecordInvalid)

      ActiveRecord::Base.uncached do
        assert_equal entry.reload.split_parent?, !Transfer.involving(entry.entryable_id).exists?
      end
    end
  end

  test "a bank correction racing an undo keeps the transfer and both parts" do
    parent, transfer = split_with_part_transfer(status: "confirmed")
    credit = transfer.inflow_transaction.entry
    credit.update_columns(source: "plaid", external_id: SecureRandom.uuid)
    correction = lambda do
      bank_entry = Entry.find(credit.id)
      bank_entry.date = Date.current - 45
      bank_entry.save_provider_transaction!
    end

    race(split_action: -> { parent.unsplit_once! }, other: correction)

    assert transfer.reload.needs_review?
    assert_equal Date.current - 45, credit.reload.date
    assert_equal 2, parent.reload.child_entries.count
  end

  test "unsplitting while a part's transfer is confirmed keeps the split or removes the transfer" do
    5.times do
      parent, transfer = split_with_part_transfer(status: "pending")

      race(split_action: -> { parent.unsplit_once! }, other: -> { transfer.confirm! }, other_may_raise: ActiveRecord::RecordNotFound)

      # Uncached: this thread's query cache still holds the rows read before the race.
      ActiveRecord::Base.uncached do
        if Entry.find(parent.id).split_parent?
          assert Transfer.find(transfer.id).confirmed?, "a split that stays must keep its confirmed transfer"
        else
          assert_not Transfer.exists?(transfer.id), "an unsplit must not leave the transfer behind"
          assert_equal "standard", Transaction.find(transfer.inflow_transaction_id).kind, "a confirm after the unsplit must not change the loan leg"
        end
      end
    end
  end

  test "unsplitting while a part's transfer is removed keeps the split or removes the transfer" do
    5.times do
      parent, transfer = split_with_part_transfer(status: "pending")
      # Confirming gives the legs transfer kinds, so removing the transfer
      # updates them before it deletes the transfer row.
      transfer.confirm!

      race(split_action: -> { parent.unsplit_once! }, other: -> { transfer.destroy! })

      ActiveRecord::Base.uncached do
        if Transfer.exists?(transfer.id)
          assert Transfer.find(transfer.id).confirmed?
          assert Entry.find(parent.id).split_parent?, "a split must not be removed while its transfer stays"
        end
      end
    end
  end

  test "deleting a split while a part's transfer is confirmed keeps both or removes both" do
    owner = @family.users.create!(first_name: "Owner", email: "owner-#{SecureRandom.uuid}@example.com", password: user_password_test)
    @checking.update!(owner:)
    5.times do
      parent, transfer = split_with_part_transfer(status: "pending")

      race(split_action: -> { parent.destroy_by_user!(owner) }, other: -> { transfer.confirm! }, other_may_raise: ActiveRecord::RecordNotFound)

      ActiveRecord::Base.uncached do
        if Entry.exists?(parent.id)
          assert Transfer.find(transfer.id).confirmed?, "a split that stays must keep its confirmed transfer"
        else
          assert_not Transfer.exists?(transfer.id), "deleting the split must not leave the transfer behind"
          assert_equal "standard", Transaction.find(transfer.inflow_transaction_id).kind, "a confirm after the delete must not change the loan leg"
        end
      end
    end
  end

  private
    def split_with_part_transfer(status:)
      parent = Entry.create!(
        account: @checking, name: "Mortgage payment", date: Date.current,
        amount: 100, currency: "USD", entryable: Transaction.new)
      part = parent.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ]).first
      loan_entry = Entry.create!(
        account: @loan, name: "Payment", date: Date.current,
        amount: -60, currency: "USD", entryable: Transaction.new)
      transfer = Transfer.create!(inflow_transaction: loan_entry.transaction, outflow_transaction: part.transaction, status: status, amount: 60)

      [ Entry.find(parent.id), Transfer.find(transfer.id) ]
    end

    # Starts both actions at the same moment. The split action may only
    # succeed or be refused; the other action may only raise other_may_raise.
    def race(split_action:, other:, other_may_raise: nil)
      errors = Concurrent::Array.new
      latch = Concurrent::CountDownLatch.new(2)

      threads = [ [ split_action, Entry::SplitPartTransferredError ], [ other, other_may_raise ] ].map do |action, allowed|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            latch.count_down
            latch.wait(5)
            action.call
          rescue => e
            errors << e unless allowed && e.is_a?(allowed)
          end
        end
      end
      threads.each(&:join)

      assert_empty errors.map { |e| "#{e.class}: #{e.message}" }
    end
end
