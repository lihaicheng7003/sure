require "test_helper"
require_relative "../../../support/ledger_review_test_helper"

class Assistant::Function::DeleteTransactionTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include LedgerReviewTestHelper

  setup do
    @user = users(:family_admin)
    @transaction = transactions(:one)
    @function = Assistant::Function::DeleteTransaction.new(@user)
  end

  test "requires confirmation before deleting a writable transaction" do
    assert_no_difference [ "Transaction.count", "Entry.count" ] do
      assert_equal "confirmation_required", @function.call("id" => @transaction.id)[:error]
    end
  end

  test "a new split invalidates the chat deletion and shows the parts at risk" do
    entry = create_transaction(account: accounts(:depository), amount: 100)
    result = approve_after_change("id" => entry.entryable_id) do
      entry.split_once!([ { name: "A", amount: 30 }, { name: "B", amount: 70 } ])
    end
    assert_equal "confirmation_required", result[:error]
    assert_includes result.dig(:transaction_proposal, :review), "Parts to remove"
    assert_equal [ 30, 70 ], entry.reload.child_entries.order(:amount).pluck(:amount)
  end

  test "a mixed chat batch confirms only the changed deletion a second time" do
    @user.update!(locale: "zh-CN")
    chat = chats(:one)
    source = chat.messages.create!(type: "UserMessage", ai_model: "test", content: "Delete both")
    entries = [ "Lunch", "Dinner" ].map { |name| create_transaction(amount: 100, name: name) }
    tool = @function.class.new(@user, context: { source_message: source })
    reply = chat.messages.create!(type: "AssistantMessage", ai_model: "test", content: "Review")
    calls = entries.map do |entry|
      args = { "id" => entry.entryable_id, "confirmed" => false }
      reply.tool_calls.create!(type: "ToolCall::Function", provider_id: "test", provider_call_id: entry.id,
        function_name: tool.name, function_arguments: args.to_json, function_result: tool.call(args))
    end
    reply.update!(content: Assistant::TransactionConfirmation.review(calls))
    entries.last.split_once!([ { name: "A", amount: 30 }, { name: "B", amount: 70 } ])

    assistant = Assistant::Builtin.new(chat, functions: [ @function.class ])
    assistant.expects(:get_model_provider).never
    confirm = lambda do
      approval = chat.messages.create!(type: "UserMessage", ai_model: "test", content: "确认")
      pending = chat.messages.find_by!(reply_to_id: approval.id)
      assistant.respond_to(approval, assistant_message: pending)
      pending.reload
    end

    result = confirm.call
    assert_not Entry.exists?(entries.first.id)
    assert_equal 2, entries.last.reload.child_entries.count
    assert_includes result.content, "交易在上次核对后有变动"
    assert_includes result.content, "将移除的明细"
    assert_equal 1, Assistant::TransactionConfirmation.proposals(result.tool_calls).size
    second = confirm.call
    assert_equal 1, second.tool_calls.size
    assert_not Entry.exists?(entries.last.id)
    assert_not Entry.exists?(parent_entry_id: entries.last.id)
  end

  test "deletes a transaction and its ledger entry" do
    entry_id = @transaction.entry.id

    result = reviewed_call("confirmed" => true, "id" => @transaction.id)

    assert_equal true, result[:success]
    assert_equal true, result[:deleted]
    assert_equal @transaction.id, result[:transaction][:id]
    assert_equal entry_id, result[:transaction][:entry_id]

    # The transaction and its root entry are both gone.
    assert_nil Transaction.find_by(id: @transaction.id)
    assert_nil Entry.find_by(id: entry_id)
  end

  test "returns not_found for an unknown id" do
    result = @function.call("confirmed" => true, "id" => "00000000-0000-0000-0000-000000000000")

    assert_equal false, result[:success]
    assert_equal "not_found", result[:error]
  end

  test "returns not_found when the account_id guard does not match" do
    other_account = accounts(:other_asset)

    result = @function.call("confirmed" => true, "id" => @transaction.id, "account_id" => other_account.id)

    assert_equal false, result[:success]
    assert_equal "not_found", result[:error]

    # The guard mismatched, so nothing was deleted.
    assert Transaction.exists?(@transaction.id)
  end

  test "does not let read-only collaborators delete transactions" do
    transaction = transactions(:transfer_in)
    function = Assistant::Function::DeleteTransaction.new(users(:family_member))

    result = function.call("confirmed" => true, "id" => transaction.id)

    assert_equal false, result[:success]
    assert_equal "not_found", result[:error]
    assert Transaction.exists?(transaction.id)
  end

  test "does not let a user from a different family delete a transaction" do
    # josh belongs to the `empty` family; the transaction belongs to
    # `dylan_family`. Cross-family ids are structurally unresolvable and must
    # not leak existence.
    function = Assistant::Function::DeleteTransaction.new(users(:josh))

    result = function.call("confirmed" => true, "id" => @transaction.id)

    assert_equal false, result[:success]
    assert_equal "not_found", result[:error]
    assert Transaction.exists?(@transaction.id)
  end

  test "rejects deleting a split child transaction" do
    Entry.any_instance.stubs(:split_child?).returns(true)

    result = @function.call("confirmed" => true, "id" => @transaction.id)

    assert_equal false, result[:success]
    assert_equal "split_child", result[:error]
    assert Transaction.exists?(@transaction.id)
  end

  test "refuses deleting a split whose part is linked as a transfer" do
    parent = create_transaction(account: accounts(:depository), amount: 100, name: "Mortgage")
    part = parent.split!([ { name: "Principal", amount: 60 }, { name: "Interest", amount: 40 } ]).first
    transfer = link_split_part_to_loan(part)

    result = @function.call("confirmed" => true, "id" => parent.transaction.id)

    assert_equal false, result[:success]
    assert_equal "split_part_transferred", result[:error]
    assert Entry.exists?(parent.id)
    assert Transfer.exists?(transfer.id)
  end

  test "returns delete_aborted when a before_destroy guard aborts the destroy" do
    Entry.any_instance.stubs(:destroy!).raises(ActiveRecord::RecordNotDestroyed)

    result = reviewed_call("confirmed" => true, "id" => @transaction.id)

    assert_equal false, result[:success]
    assert_equal "delete_aborted", result[:error]
    assert Transaction.exists?(@transaction.id)
  end

  test "reports deleted with a warning when the post-delete sync fails to enqueue" do
    # The transaction is already destroyed by the time sync_account_later runs,
    # so an enqueue failure must not be reported as a failed deletion.
    Entry.any_instance.stubs(:destroy!)
    Entry.any_instance.stubs(:sync_account_later).raises(StandardError, "job backend unavailable")

    result = reviewed_call("confirmed" => true, "id" => @transaction.id)

    assert_equal true, result[:success]
    assert_equal true, result[:deleted]
    assert_match(/could not be enqueued/, result[:warning])
  end
end
