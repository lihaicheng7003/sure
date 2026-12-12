require "test_helper"
require_relative "../../../support/ledger_review_test_helper"

class Assistant::Function::UnsplitTransactionTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include LedgerReviewTestHelper

  setup do
    @user = users(:family_admin)
    @entry = create_transaction(account: accounts(:depository), amount: 590, name: "Rent")
    @children = @entry.split!([ { name: "A", amount: 295 }, { name: "B", amount: 295 } ])
    @function = Assistant::Function::UnsplitTransaction.new(@user)
  end

  test "unsplitting requires approval of the same parts that are being removed" do
    args = { "id" => @entry.entryable_id }
    assert_equal "confirmation_required", @function.call(args)[:error]
    chat = chats(:one)
    source = chat.messages.create!(type: "UserMessage", ai_model: "test", content: "Undo split")
    tool = Assistant::Function::UnsplitTransaction.new(@user, context: { source_message: source })
    preview = tool.call(args)
    review = preview.fetch(:transaction_proposal).fetch(:review)
    assert_includes review, "295"
    reply = chat.messages.create!(type: "AssistantMessage", ai_model: "test", content: review)
    reply.tool_calls.create!(type: "ToolCall::Function", provider_id: "undo", provider_call_id: "undo",
      function_name: tool.name, function_arguments: args.to_json, function_result: preview)
    approval = chat.messages.create!(type: "UserMessage", ai_model: "test", content: "confirm")
    @entry.resplit!([ { name: "New A", amount: 300 }, { name: "New B", amount: 290 } ])
    approved = Assistant::Function::UnsplitTransaction.new(@user, context: { source_message: approval })
    assert_equal "confirmation_required", approved.call(args.merge("confirmed" => true))[:error]
    assert_equal [ 290, 300 ], @entry.child_entries.order(:amount).pluck(:amount)
  end

  test "adding a note invalidates the approval without exposing note contents" do
    result = approve_after_change("id" => @entry.entryable_id) do
      @children.first.update!(notes: "Private receipt number")
    end
    assert_equal "confirmation_required", result[:error]
    assert_includes result.dig(:transaction_proposal, :review), "Notes to remove  1"
    assert_not_includes result.to_json, "Private receipt number"
    assert_equal "Private receipt number", @children.first.reload.notes
  end

  test "an attachment added after review prevents removal" do
    part = @children.last.transaction
    result = approve_after_change("id" => @entry.entryable_id) do
      File.open(file_fixture("profile_image.png")) do |io|
        part.attachments.attach(io: io, filename: "invoice.png", content_type: "image/png")
      end
    end
    assert_equal "confirmation_required", result[:error]
    assert_includes result.dig(:transaction_proposal, :review), "Attachments to remove  1"
    assert_equal 1, part.reload.attachments.count
  end

  test "removes the parts and restores the original" do
    child_ids = @children.map(&:id)
    child_transaction_ids = @children.map(&:entryable_id)

    result = reviewed_call("confirmed" => true, "id" => @entry.entryable_id)

    assert_equal true, result[:success], result[:message]
    @entry.reload
    assert_not @entry.split_parent?
    assert_not @entry.excluded?
    assert_empty result[:transaction][:children]
    assert_empty Entry.where(id: child_ids)
    assert_empty Transaction.where(id: child_transaction_ids)
  end

  test "accepts the id of a part" do
    result = reviewed_call("confirmed" => true, "id" => @children.first.entryable_id)

    assert_equal true, result[:success], result[:message]
    assert_not @entry.reload.split_parent?
  end

  test "reports transactions that are not split" do
    entry = create_transaction(account: accounts(:depository), amount: 10)

    result = @function.call("confirmed" => true, "id" => entry.entryable_id)

    assert_equal "not_split", result[:error]
  end

  test "does not let read-only collaborators unsplit" do
    entry = create_transaction(account: accounts(:credit_card), amount: 100)
    entry.split!([ { name: "A", amount: 50 }, { name: "B", amount: 50 } ])

    result = Assistant::Function::UnsplitTransaction.new(users(:family_member)).call("confirmed" => true, "id" => entry.entryable_id)

    assert_equal "not_authorized", result[:error]
    assert entry.reload.split_parent?
  end

  test "refuses while a part is a confirmed transfer leg" do
    inflow = create_transaction(account: accounts(:investment), amount: -295, name: "Transfer in")
    Transfer.create!(outflow_transaction: @children.first.transaction, inflow_transaction: inflow.transaction, status: "confirmed", amount: 295)

    result = @function.call("confirmed" => true, "id" => @entry.entryable_id)

    assert_equal "split_part_transferred", result[:error]
    assert @entry.reload.split_parent?
  end
end
