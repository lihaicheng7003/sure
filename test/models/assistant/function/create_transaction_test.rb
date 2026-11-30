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

  test "derives a stable idempotency key from a confirmed chat message" do
    chat = chats(:one)
    AssistantMessage.create!(
      chat: chat,
      content: "I will create Dinner for 42.50. Please confirm.",
      ai_model: "gpt-4.1",
      created_at: 2.minutes.ago
    )
    confirmation = UserMessage.create!(
      chat: chat,
      content: "确认",
      ai_model: "gpt-4.1",
      created_at: 1.minute.ago
    )
    function = Assistant::Function::CreateTransaction.new(@user, context: { source_message: confirmation })

    first_result = function.call(@params)

    assert_no_difference "Transaction.count" do
      retry_result = function.call(@params.merge("idempotency_key" => SecureRandom.uuid))

      assert_equal true, retry_result[:duplicate]
      assert_equal first_result.dig(:transaction, :id), retry_result.dig(:transaction, :id)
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
