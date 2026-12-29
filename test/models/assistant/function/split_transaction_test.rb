require "test_helper"
require_relative "../../../support/ledger_review_test_helper"

class Assistant::Function::SplitTransactionTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include LedgerReviewTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @entry = create_transaction(account: accounts(:depository), amount: 590, name: "Rent")
    @transaction = @entry.entryable
    @function = Assistant::Function::SplitTransaction.new(@user)
  end

  test "the assistant can apply only the displayed split and records the result locally" do
    @user.update!(locale: "zh-CN")
    category = categories(:food_and_drink)
    chat = chats(:one)
    source = chat.messages.create!(type: "UserMessage", ai_model: "test", content: "Split rent")
    args = { "id" => @transaction.id, "confirmed" => true, "splits" => [
      { "name" => "My share", "amount" => "350", "category_id" => category.id },
      { "name" => "Other share", "amount" => "240", "excluded" => true }
    ] }
    assert_equal "confirmation_required", @function.call(args.except("confirmed"))[:error]
    tool = Assistant::Function::SplitTransaction.new(@user, context: { source_message: source })
    preview = tool.call(args)
    review = preview.fetch(:transaction_proposal).fetch(:review)
    assert_includes review, %(1. "My share" · 350.0 · 分类 "#{category.name}")
    assert_includes review, %(\n      2. "Other share" · 240.0 · 已从预算和报表中排除)
    assert_not_includes review, category.id
    assert_not @entry.reload.split_parent?
    reply = chat.messages.create!(type: "AssistantMessage", ai_model: "test", content: review)
    reply.tool_calls.create!(type: "ToolCall::Function", provider_id: "split", provider_call_id: "split",
      function_name: tool.name, function_arguments: args.to_json, function_result: preview)
    approval = chat.messages.create!(type: "UserMessage", ai_model: "test", content: "confirm")
    approved = Assistant::Function::SplitTransaction.new(@user, context: { source_message: approval })
    altered = args.deep_dup
    altered["splits"].last["excluded"] = false
    assert_equal "confirmation_required", approved.call(altered)[:error]
    original_name = category.name
    category.update!(name: "A different category")
    assert_equal "confirmation_required", approved.call(args)[:error]
    category.update!(name: original_name)
    assert_not @entry.reload.split_parent?

    assistant = Assistant::Builtin.new(chat, functions: [ Assistant::Function::SplitTransaction ])
    assistant.expects(:get_model_provider).never
    pending = chat.messages.find_by!(reply_to_id: approval.id)
    assistant.respond_to(approval, assistant_message: pending)
    assert_predicate pending.reload, :complete?
    assert_includes pending.content, "Rent"
    assert_equal [ 240, 350 ], @entry.child_entries.order(:amount).pluck(:amount)
    assert_equal true, @entry.child_entries.find_by!(name: "Other share").excluded?
    assert_equal "already_split", approved.call(args)[:error]
  end

  test "changing a child note after the replacement preview invalidates chat approval" do
    part = @entry.split!([ { name: "A", amount: 295, notes: "Before" }, { name: "B", amount: 295 } ]).first
    args = { "id" => part.entryable_id, "replace_existing" => true,
      "splits" => [ { "amount" => "90" }, { "amount" => "500" } ] }
    result = approve_after_change(args) do |review|
      assert_includes review, "Notes to remove  1"
      part.update!(notes: "After")
    end
    assert_equal "confirmation_required", result[:error]
    assert_equal "After", part.reload.notes
  end

  test "splits into parts that sum to the original and excludes the parent" do
    category = categories(:food_and_drink)

    result = reviewed_call(
      "confirmed" => true, "id" => @transaction.id,
      "splits" => [
        { "name" => "My rent", "amount" => "295", "category_id" => category.id },
        { "name" => "Flatmate's rent", "amount" => "295", "excluded" => true }
      ]
    )

    assert_equal true, result[:success], result[:message]
    assert_equal 2, result[:transaction][:children].size

    @entry.reload
    assert @entry.split_parent?
    assert @entry.excluded?
    assert_equal 590, @entry.child_entries.sum(:amount)

    mine, flatmate = @entry.child_entries.order(:created_at).to_a
    assert_equal category, mine.entryable.category
    assert_not mine.excluded?
    assert flatmate.excluded?
  end

  test "gives each part its own merchant and tags" do
    merchant = merchants(:amazon)
    tag = tags(:one)

    result = reviewed_call(
      "confirmed" => true, "id" => @transaction.id,
      "splits" => [
        { "amount" => "295", "merchant_id" => merchant.id, "tag_ids" => [ tag.id ] },
        { "amount" => "295" }
      ]
    )

    assert_equal true, result[:success], result[:message]
    first, second = @entry.reload.child_entries.order(:created_at).map(&:entryable)
    assert_equal merchant, first.merchant
    assert_equal [ tag ], first.tags.to_a
    assert_empty second.tags
  end

  test "splits income using positive amounts like get_transactions returns" do
    income = create_transaction(account: accounts(:depository), amount: -200, name: "Refund")

    result = reviewed_call(
      "confirmed" => true, "id" => income.entryable_id,
      "splits" => [ { "amount" => "150" }, { "amount" => "50" } ]
    )

    assert_equal true, result[:success], result[:message]
    assert_equal [ -150, -50 ], income.reload.child_entries.order(:created_at).pluck(:amount)
    assert_equal [ "150.0", "50.0" ], result[:transaction][:children].map { |c| c[:amount] }
    assert_equal [ "income" ] * 2, result[:transaction][:children].map { |c| c[:classification] }
    assert_equal "income", result[:transaction][:classification]
  end

  test "a repeated income split ignores order but preserves the number of each part" do
    income = create_transaction(account: accounts(:depository), amount: -90, name: "Refund")
    a = { "amount" => "30", "name" => "A", "tag_ids" => [ tags(:one).id, tags(:two).id ] }
    b = { "amount" => "30", "name" => "B" }
    args = { "confirmed" => true, "id" => income.entryable_id, "replace_existing" => true }
    original = reviewed_call(args.merge("splits" => [ a, b, a ]))
    assert original[:success]

    reordered = a.merge("tag_ids" => a["tag_ids"].reverse, "amount" => "30.0000")
    retry_result = reviewed_call(args.merge("splits" => [ b, reordered, a ]))
    assert retry_result[:duplicate]
    assert_equal original[:transaction], retry_result[:transaction]

    changed = reviewed_call(args.merge("splits" => [ b, a, b ]))
    assert changed[:success]
    assert_not changed[:duplicate]
    assert_equal %w[A B B], income.child_entries.order(:name).pluck(:name)
  end

  test "rejects negative amounts" do
    result = @function.call(
      "confirmed" => true, "id" => @transaction.id,
      "splits" => [ { "amount" => "-10" }, { "amount" => "600" } ]
    )

    assert_equal "invalid_amount", result[:error]
    assert_not @entry.reload.split_parent?
  end

  test "rejects amounts with more than four decimal places instead of rounding them" do
    result = @function.call(
      "confirmed" => true, "id" => @transaction.id,
      "splits" => [ { "amount" => "295.00004" }, { "amount" => "295.00004" } ]
    )

    assert_equal "invalid_amount", result[:error]
    assert_not @entry.reload.split_parent?
  end

  test "reports a saved split with a warning when the sync cannot be enqueued" do
    Entry.any_instance.stubs(:sync_account_later).raises(StandardError, "queue down")

    result = reviewed_call(
      "confirmed" => true, "id" => @transaction.id,
      "splits" => [ { "amount" => "295" }, { "amount" => "295" } ]
    )

    assert_equal true, result[:success]
    assert_match "could not be enqueued", result[:warning]
    assert @entry.reload.split_parent?
  end

  test "names parts after the original when no name is given" do
    result = reviewed_call(
      "confirmed" => true, "id" => @transaction.id,
      "splits" => [ { "amount" => "290" }, { "amount" => "300" } ]
    )

    assert_equal true, result[:success], result[:message]
    assert_equal [ "Rent", "Rent" ], @entry.reload.child_entries.pluck(:name)
  end

  test "names parts after the original when the name is not a string" do
    result = reviewed_call(
      "confirmed" => true, "id" => @transaction.id,
      "splits" => [ { "name" => 42, "amount" => "290" }, { "name" => [ "x" ], "amount" => "300" } ]
    )

    assert_equal true, result[:success], result[:message]
    assert_equal [ "Rent", "Rent" ], @entry.reload.child_entries.pluck(:name)
  end

  test "rejects amounts that do not sum to the original" do
    result = @function.call(
      "confirmed" => true, "id" => @transaction.id,
      "splits" => [ { "amount" => "295" }, { "amount" => "290" } ]
    )

    assert_equal false, result[:success]
    assert_equal "amounts_do_not_sum", result[:error]
    assert_not @entry.reload.split_parent?
  end

  test "rejects a single part" do
    result = @function.call("confirmed" => true, "id" => @transaction.id, "splits" => [ { "amount" => "590" } ])

    assert_equal "invalid_splits", result[:error]
  end

  test "rejects non-numeric amounts" do
    result = @function.call(
      "confirmed" => true, "id" => @transaction.id,
      "splits" => [ { "amount" => "lots" }, { "amount" => "590" } ]
    )

    assert_equal "invalid_amount", result[:error]
  end

  test "rejects categories outside the family" do
    other = Category.create!(family: families(:empty), name: "Other", color: "#e99537", lucide_icon: "tag")

    result = @function.call(
      "confirmed" => true, "id" => @transaction.id,
      "splits" => [ { "amount" => "295", "category_id" => other.id }, { "amount" => "295" } ]
    )

    assert_equal false, result[:success]
    assert_equal "invalid_category", result[:error]
    assert_not @entry.reload.split_parent?
  end

  test "does not re-split unless replace_existing is set" do
    @entry.split!([ { name: "A", amount: 295 }, { name: "B", amount: 295 } ])

    result = @function.call(
      "confirmed" => true, "id" => @transaction.id,
      "splits" => [ { "amount" => "390" }, { "amount" => "200" } ]
    )

    assert_equal "already_split", result[:error]
    assert_equal [ 295, 295 ], @entry.reload.child_entries.order(:created_at).pluck(:amount)
  end

  test "replaces the parts when replace_existing is set, addressed by a child id" do
    children = @entry.split!([ { name: "A", amount: 295 }, { name: "B", amount: 295 } ])

    result = reviewed_call(
      "confirmed" => true, "id" => children.first.entryable_id,
      "replace_existing" => true,
      "splits" => [ { "amount" => "390" }, { "amount" => "100" }, { "amount" => "100" } ]
    )

    assert_equal true, result[:success], result[:message]
    assert_equal @transaction.id, result[:transaction][:id]
    assert_equal [ 390, 100, 100 ], @entry.reload.child_entries.order(:created_at).pluck(:amount)
  end

  test "refuses transfers" do
    transfer = create_transaction(account: accounts(:depository), amount: 100, kind: "funds_movement")

    result = @function.call(
      "confirmed" => true, "id" => transfer.entryable_id,
      "splits" => [ { "amount" => "50" }, { "amount" => "50" } ]
    )

    assert_equal false, result[:success]
    assert_equal "not_splittable", result[:error]
    assert_not transfer.reload.split_parent?
  end

  test "does not let read-only collaborators split" do
    entry = create_transaction(account: accounts(:credit_card), amount: 100)
    function = Assistant::Function::SplitTransaction.new(users(:family_member))

    result = function.call(
      "confirmed" => true, "id" => entry.entryable_id,
      "splits" => [ { "amount" => "50" }, { "amount" => "50" } ]
    )

    assert_equal "not_authorized", result[:error]
    assert_not entry.reload.split_parent?
  end

  test "does not find transactions in another family" do
    function = Assistant::Function::SplitTransaction.new(users(:empty))

    result = function.call(
      "confirmed" => true, "id" => @transaction.id,
      "splits" => [ { "amount" => "295" }, { "amount" => "295" } ]
    )

    assert_equal "not_found", result[:error]
  end

  test "rejects an excluded flag that is not a JSON boolean" do
    [ "true", "false", 1, "yes" ].each do |value|
      result = @function.call(
        "confirmed" => true, "id" => @transaction.id,
        "splits" => [ { "amount" => "295", "excluded" => value }, { "amount" => "295" } ]
      )

      assert_equal "invalid_excluded", result[:error], value.inspect
    end
    assert_not @entry.reload.split_parent?
  end

  test "refuses to re-split while a part is a confirmed transfer leg" do
    part = @entry.split!([ { name: "A", amount: 295 }, { name: "B", amount: 295 } ]).first
    inflow = create_transaction(account: accounts(:investment), amount: -295, name: "Transfer in")
    Transfer.create!(outflow_transaction: part.transaction, inflow_transaction: inflow.transaction, status: "confirmed", amount: 295)

    result = @function.call(
      "confirmed" => true, "id" => @transaction.id,
      "replace_existing" => true,
      "splits" => [ { "amount" => "290" }, { "amount" => "300" } ]
    )

    assert_equal "split_part_transferred", result[:error]
    assert_equal %w[A B], @entry.reload.child_entries.order(:name).pluck(:name)
  end

  test "assigns optional notes to split parts and returns them" do
    result = reviewed_call(
      "id" => @transaction.id,
      "splits" => [
        { "name" => "My rent", "amount" => "295", "notes" => "April share" },
        { "name" => "Flatmate's rent", "amount" => "295" }
      ]
    )

    assert_equal true, result[:success], result[:message]
    assert_equal [ "April share", nil ], result[:transaction][:children].map { |c| c[:notes] }
    assert_equal [ "April share", nil ], @entry.reload.child_entries.order(:created_at).pluck(:notes)
  end

  test "review shows escaped notes and only a change of notes replaces the parts" do
    args = { "id" => @transaction.id, "replace_existing" => true,
      "splits" => [ { "amount" => "290", "notes" => "Gym\nApril" }, { "amount" => "300" } ] }
    preview = @function.call(args.merge("confirmed" => false))
    assert_includes preview.fetch(:review), 'Notes "Gym\nApril"'
    first = reviewed_call(args)
    assert first[:success]
    retry_result = reviewed_call(args)
    assert retry_result[:duplicate]
    assert_equal first[:transaction], retry_result[:transaction]

    args["splits"].first["notes"] = "May"
    changed = reviewed_call(args)
    assert changed[:success]
    assert_not changed[:duplicate]
    assert_equal "May", @entry.reload.child_entries.find_by!(amount: 290).notes
  end

  test "rejects non-string notes" do
    result = @function.call(
      "id" => @transaction.id,
      "splits" => [ { "amount" => "295", "notes" => 123 }, { "amount" => "295" } ]
    )

    assert_equal "invalid_notes", result[:error]
    assert_not @entry.reload.split_parent?
  end
end
