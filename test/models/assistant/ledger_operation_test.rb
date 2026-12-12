require "test_helper"

class Assistant::LedgerOperationTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_member)
    @account = accounts(:depository)
    @entry = create_transaction(account: @account, amount: 100, name: "Shopping")
    @tool = Assistant::Function::SplitTransaction.new(@user)
    @args = { "id" => @entry.entryable_id, "splits" => [ { "amount" => "30" }, { "amount" => "70" } ] }
  end

  test "a preview expires and an unknown token never creates a new operation" do
    args = approved
    travel 16.minutes do
      assert_equal "confirmation_required", @tool.call(args)[:error]
      DataCleanerJob.perform_now
      assert_no_difference "Assistant::LedgerOperation.count" do
        assert_equal "confirmation_required", @tool.call(args)[:error]
        assert_equal "confirmation_required", @tool.call(args.merge("operation_token" => SecureRandom.hex(32)))[:error]
      end
    end
    assert_not @entry.reload.split_parent?
  end

  test "one token cannot be used by another user or for another tool" do
    args = approved
    [ users(:family_admin), users(:josh) ].each do |other|
      result = Assistant::Function::SplitTransaction.new(other).call(args)
      assert_equal "confirmation_required", result[:error]
      assert_nil result[:transaction]
    end
    assert_equal "idempotency_conflict", Assistant::Function::DeleteTransaction.new(@user).call(args)[:error]
    assert_not @entry.reload.split_parent?
    assert @tool.call(args.to_a.reverse.to_h)[:success]
  end

  test "loss of write access blocks both first use and delivery of a previous receipt" do
    consumed = approved
    assert @tool.call(consumed)[:success]
    @entry.reload.unsplit_once!
    unused = approved
    account_shares(:depository_shared_with_member).update!(permission: "read_only")
    [ consumed, unused ].each do |args|
      result = @tool.call(args)
      assert_equal "confirmation_required", result[:error]
      assert_nil result[:transaction]
    end
    assert_not @entry.reload.split_parent?
  end

  %w[split_transaction unsplit_transaction].each do |name|
    test "replaying #{name} by parent ID cannot replace a subsequent edit" do
      @entry.split!([ { name: "A", amount: 40 }, { name: "B", amount: 60 } ])
      if name == "split_transaction"
        @args["replace_existing"] = true
      else
        @tool = Assistant::Function::UnsplitTransaction.new(@user)
        @args = { "id" => @entry.entryable_id }
      end
      args = approved
      assert @tool.call(args)[:success]
      parts = [ { name: "New A", amount: 20, notes: "Keep" }, { name: "New B", amount: 80 } ]
      @entry.reload.split_parent? ? @entry.resplit!(parts) : @entry.split_once!(parts)
      assert @tool.call(args)[:duplicate]
      assert_equal [ 20, 80 ], @entry.reload.child_entries.order(:amount).pluck(:amount)
      assert_equal "Keep", @entry.child_entries.find_by!(name: "New A").notes
    end
  end

  test "a completed first split is not replayed after an undo or receipt cleanup" do
    args = approved
    assert @tool.call(args)[:success]
    @entry.reload.unsplit_once!
    travel 1.day do
      DataCleanerJob.perform_now
      assert @tool.call(args)[:duplicate]
    end
    travel 31.days do
      DataCleanerJob.perform_now
      assert_equal "confirmation_required", @tool.call(args)[:error]
    end
    assert_not @entry.reload.split_parent?
  end

  test "the receipt and change roll back together if saving the receipt fails" do
    args = approved
    Assistant::LedgerOperation.any_instance.stubs(:update!).raises(ActiveRecord::StatementInvalid)
    Entry.any_instance.expects(:sync_account_later).never
    assert_raises(ActiveRecord::StatementInvalid) { @tool.call(args) }
    assert_not @entry.reload.split_parent?
    assert_not @entry.excluded?
  end

  test "changing a tag on a child invalidates the external undo even without touching the parent" do
    child = @entry.split!([ { name: "Food", amount: 30 }, { name: "Travel", amount: 70 } ]).first
    @tool = Assistant::Function::UnsplitTransaction.new(@user)
    @args = { "id" => child.entryable_id }
    args = approved
    child.transaction.tags << tags(:one)
    assert_equal "stale_review", @tool.call(args)[:error]
    assert_equal [ tags(:one) ], child.reload.transaction.tags.to_a
    assert_equal 2, @entry.reload.child_entries.count
  end

  private
    def approved
      preview = @tool.call(@args.merge("confirmed" => false))
      @args.merge("confirmed" => true, "operation_token" => preview.fetch(:operation_token))
    end
end
