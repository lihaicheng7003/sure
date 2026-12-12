require "test_helper"

class Assistant::Function::CreateTransactionTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @user = users(:family_admin)
    @account = accounts(:depository)
    @function = Assistant::Function::CreateTransaction.new(@user)
    @params = {
      "account_id" => @account.id,
      "date" => Date.current.iso8601,
      "amount" => 42.50,
      "nature" => "expense",
      "name" => "Dinner",
      "confirmed" => true,
      "idempotency_key" => SecureRandom.uuid
    }
  end

  test "is registered for builtin chat and MCP" do
    assert_includes Assistant.function_classes(@user), Assistant::Function::CreateTransaction
  end

  test "requires explicit confirmation without creating a transaction" do
    @params["confirmed"] = false

    assert_no_difference "Transaction.count" do
      result = @function.call(@params)

      assert_equal false, result[:success]
      assert_equal "confirmation_required", result[:error]
    end
  end

  test "creates a confirmed expense with optional metadata" do
    category = categories(:subcategory)
    merchant = merchants(:amazon)
    tag = tags(:one)
    @params.merge!(
      "category_id" => category.id,
      "merchant_id" => merchant.id,
      "tag_ids" => [ tag.id ],
      "notes" => "Confirmed in chat"
    )

    assert_difference "Transaction.count", 1 do
      result = @function.call(@params)

      assert_equal true, result[:success]
      assert_equal false, result[:duplicate]
      assert_equal "expense", result.dig(:transaction, :nature)
    end

    entry = @account.entries.order(:created_at).last
    assert_equal BigDecimal("42.5"), entry.amount
    assert_equal @account.currency, entry.currency
    assert_equal "Dinner", entry.name
    assert_equal "Confirmed in chat", entry.notes
    assert_equal category, entry.transaction.category
    assert_equal merchant, entry.transaction.merchant
    assert_equal [ tag.id ], entry.transaction.tag_ids
    assert entry.user_modified?
    assert entry.transaction.locked?(:tag_ids)
  end

  test "stores income as a negative amount" do
    @params["nature"] = "income"

    result = @function.call(@params)

    assert_equal true, result[:success]
    assert_equal BigDecimal("-42.5"), @account.entries.find(result.dig(:transaction, :entry_id)).amount
    assert_equal "income", result.dig(:transaction, :nature)
  end

  test "reuses the same transaction for an idempotent retry" do
    first_result = @function.call(@params)

    assert_no_difference "Transaction.count" do
      second_result = @function.call(@params)

      assert_equal true, second_result[:success]
      assert_equal true, second_result[:duplicate]
      assert_equal first_result.dig(:transaction, :id), second_result.dig(:transaction, :id)
    end
  end

  test "rejects reuse of an idempotency key for different transaction details" do
    @function.call(@params)

    assert_no_difference "Transaction.count" do
      result = @function.call(@params.merge("amount" => 99))

      assert_equal false, result[:success]
      assert_equal "idempotency_conflict", result[:error]
    end
  end

  test "preserves the external reference and refuses a second write for it" do
    params = @params.merge("external_id" => "statement-row-12", "source" => "statement")
    result = @function.call(params)
    entry = @account.entries.find(result.dig(:transaction, :entry_id))
    assert_equal [ "statement", "statement-row-12" ], [ entry.source, entry.external_id ]

    assert_no_difference "Transaction.count" do
      assert @function.call(params)[:duplicate]
      assert_equal "idempotency_conflict", @function.call(params.merge("idempotency_key" => SecureRandom.uuid))[:error]
      assert_equal "idempotency_conflict", @function.call(params.merge("external_id" => "another-row"))[:error]
    end
  end

  test "returns a receipt and warning if the post-create sync cannot be enqueued" do
    Entry.any_instance.stubs(:sync_account_later).raises(StandardError, "job backend unavailable")

    result = @function.call(@params)
    assert result[:created]
    assert_match(/could not be enqueued/, result[:warning])
    assert @account.entries.exists?(result.dig(:transaction, :entry_id))
    assert @function.call(@params)[:duplicate]
  end

  test "runs immediate rules once for the confirmed transaction" do
    @user.family.rules.create!(name: "Immediate", resource_type: "transaction", active: true, apply_immediately: true,
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ])

    result = @function.call(@params)
    assert result[:created]
    assert_enqueued_with(job: ApplyImmediateRulesJob, args: [ @user.family, { transaction_ids: [ result.dig(:transaction, :id) ] } ])
    assert_no_enqueued_jobs(only: ApplyImmediateRulesJob) { @function.call(@params) }
  end

  test "rejects a confirmed write to another family's account" do
    function = Assistant::Function::CreateTransaction.new(users(:josh))
    assert_no_difference "Transaction.count" do
      assert_equal "account_not_found", function.call(@params)[:error]
    end
  end

  test "a displayed proposal binds the amount and account and retries across UUID formats" do
    @user.update!(locale: "zh-CN")
    chat = chats(:one)
    source = chat.messages.create!(type: "UserMessage", ai_model: "gpt-4.1", content: "Record dinner")
    function = Assistant::Function::CreateTransaction.new(@user, context: { source_message: source })
    preview = function.call(@params.merge("confirmed" => false))
    review = preview.fetch(:transaction_proposal).fetch(:review)
    assert_includes review, @account.name
    assert_includes review, "42.5"
    assert_includes review, "支出"
    message = chat.messages.create!(type: "AssistantMessage", ai_model: "gpt-4.1", content: review)
    message.tool_calls.create!(type: "ToolCall::Function", provider_id: "p1", provider_call_id: "p1",
      function_name: function.name, function_arguments: @params.to_json, function_result: preview)
    confirmation = chat.messages.create!(id: "00000000-0000-4000-8000-000000000123", type: "UserMessage", ai_model: "gpt-4.1", content: "确认")
    function = Assistant::Function::CreateTransaction.new(@user, context: { source_message: confirmation })

    assert_no_difference "Transaction.count" do
      assert_equal "confirmation_required", function.call(@params.merge("amount" => 99))[:error]
      assert_equal "confirmation_required", function.call(@params.merge("account_id" => accounts(:credit_card).id))[:error]
    end
    first = function.call(@params)
    assert first[:created], first.inspect
    assert_no_difference "Transaction.count" do
      retry_result = function.call(@params.merge("account_id" => @account.id.upcase, "idempotency_key" => SecureRandom.uuid))
      assert retry_result[:duplicate], retry_result.inspect
      assert_equal first.dig(:transaction, :id), retry_result.dig(:transaction, :id)

      # Previously persisted confirmation/account-only key for this turn.
      entry = Entry.find(first.dig(:transaction, :entry_id))
      entry.update!(idempotency_key: "ad535c33-0466-5450-87c6-8bb0ca497ba5")
      legacy = function.call(@params)
      assert legacy[:duplicate], legacy.inspect
      assert_equal first.dig(:transaction, :id), legacy.dig(:transaction, :id)
    end
  end

  test "a yes to an unrelated assistant message cannot authorize a write" do
    chat = chats(:one)
    chat.messages.create!(type: "AssistantMessage", ai_model: "gpt-4.1", content: "Would you like to see your balance?")
    confirmation = chat.messages.create!(type: "UserMessage", ai_model: "gpt-4.1", content: "好")
    function = Assistant::Function::CreateTransaction.new(@user, context: { source_message: confirmation })
    assert_no_difference "Entry.count" do
      assert_equal "confirmation_required", function.call(@params)[:error]
    end
  end

  [ nil, "ae2cdba2-bcc1-477a-ab18-7f37055dd0ca" ].each do |old_tool_key|
    test "an old confirmation with #{old_tool_key ? "a rotated key" : "no key"} is recognized by its original proposal key" do
      chat = chats(:one)
      source = chat.messages.create!(type: "UserMessage", ai_model: "gpt-4.1", content: "Record dinner")
      builder = Assistant::Function::CreateTransaction.new(@user, context: { source_message: source })
      args = @params.merge("confirmed" => false)
      preview = builder.call(args)
      preview[:transaction_proposal].delete(:key)
      review = chat.messages.find_by!(reply_to_id: source.id)
      review.tool_calls.create!(type: "ToolCall::Function", function_name: builder.name, provider_id: "old1", provider_call_id: "old1",
        function_arguments: args.to_json, function_result: preview)
      review.complete_response!(content: preview.dig(:transaction_proposal, :review))
      confirm = chat.messages.create!(id: "00000000-0000-4000-8000-000000000123", type: "UserMessage", ai_model: "gpt-4.1", content: "确认")

      # Persisted by the old worker for this confirmation UUID and fixture account.
      saved = @function.call(@params.merge("idempotency_key" => "ad535c33-0466-5450-87c6-8bb0ca497ba5"))
      assert saved[:created]
      Transaction.find(saved.dig(:transaction, :id)).update!(extra: {}) unless old_tool_key
      reply = chat.messages.find_by!(reply_to_id: confirm.id)
      reply.tool_calls.create!(type: "ToolCall::Function", function_name: builder.name, provider_id: "old2", provider_call_id: "old2",
        function_arguments: @params.merge("idempotency_key" => old_tool_key).compact.to_json, function_result: saved)
      reply.complete_response!(content: "Dinner recorded.")

      assert_no_difference "Entry.count" do
        repeat = @function.call(@params)
        assert repeat[:duplicate], repeat.inspect
        assert_equal saved.dig(:transaction, :entry_id), repeat.dig(:transaction, :entry_id)
        assert_equal "idempotency_conflict", @function.call(@params.merge("amount" => 20))[:error]
      end
    end
  end

  test "an identical retry succeeds after a rule categorizes the transaction" do
    first = @function.call(@params)
    txn = Transaction.find(first.dig(:transaction, :id))
    txn.update!(category: categories(:food_and_drink))
    assert_no_difference "Entry.count" do
      assert @function.call(@params.merge("idempotency_key" => @params["idempotency_key"].upcase))[:duplicate]
      assert_equal "idempotency_conflict", @function.call(@params.merge("amount" => 99))[:error]
    end
  end

  test "recognizes an older receipt with an uppercase key and no request digest" do
    receipt = @function.call(@params)
    entry = Entry.find(receipt.dig(:transaction, :entry_id))
    entry.update!(idempotency_key: @params.fetch("idempotency_key").upcase)
    entry.transaction.update!(extra: {})
    assert_no_difference "Entry.count" do
      assert @function.call(@params)[:duplicate]
      assert_equal "idempotency_conflict", @function.call(@params.merge("amount" => 20))[:error]
    end
  end

  test "does not propose an amount the ledger would silently round" do
    assert_no_difference "Entry.count" do
      assert_equal "invalid_amount", @function.call(@params.merge("amount" => "42.50001"))[:error]
    end
  end

  test "does not trust a model confirmation flag without a confirmation message" do
    source = messages(:chat1_user)
    function = Assistant::Function::CreateTransaction.new(@user, context: { source_message: source })

    assert_no_difference "Transaction.count" do
      result = function.call(@params)

      assert_equal false, result[:success]
      assert_equal "confirmation_required", result[:error]
    end
  end

  test "rejects an account the user cannot write to" do
    function = Assistant::Function::CreateTransaction.new(users(:family_member))
    @params["account_id"] = accounts(:credit_card).id

    assert_no_difference "Transaction.count" do
      result = function.call(@params)

      assert_equal false, result[:success]
      assert_equal "account_not_found", result[:error]
    end
  end

  test "rejects invalid financial fields" do
    {
      "date" => [ "not-a-date", "invalid_date" ],
      "amount" => [ 0, "invalid_amount" ],
      "nature" => [ "transfer", "invalid_nature" ]
    }.each do |field, (value, expected_error)|
      result = @function.call(@params.merge(field => value, "idempotency_key" => SecureRandom.uuid))

      assert_equal false, result[:success]
      assert_equal expected_error, result[:error]
    end
  end

  test "rejects related records outside the family" do
    other_category = Category.create!(family: families(:empty), name: "Other", color: "#e99537", lucide_icon: "tag")

    result = @function.call(@params.merge("category_id" => other_category.id))

    assert_equal false, result[:success]
    assert_equal "invalid_category", result[:error]
  end
end
