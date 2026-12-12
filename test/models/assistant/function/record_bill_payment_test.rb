require "test_helper"

class Assistant::Function::RecordBillPaymentTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @family.recurring_transactions.destroy_all
    @series = @family.recurring_transactions.create!(
      name: "Rent", account: accounts(:depository), amount: 2000, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: 1.month.ago.to_date, next_expected_date: Date.current,
      status: "active", manual: true
    )
    @occurrence = @series.recurring_occurrences.open_status.order(:due_on).first
  end

  test "omitting amount settles the occurrence in full" do
    result = call_tool({})

    assert result[:recorded]
    assert_equal "paid", result[:occurrence][:status]
    assert @occurrence.reload.paid?
    assert_equal 2000, @occurrence.allocations.sum(:allocated_amount)
  end

  test "a backdated full settlement carries its payment date into the allocation" do
    paid_on = Date.current - 6

    result = call_tool("paid_on" => paid_on.iso8601)

    assert result[:recorded]
    assert_equal paid_on, @occurrence.reload.allocations.sole.paid_on,
      "the settlement must record the stated payment date, not today"
  end

  test "a partial payment leaves the occurrence open and partially paid" do
    result = call_tool("amount" => 500)

    assert result[:recorded]
    occurrence = @occurrence.reload
    assert occurrence.scheduled?, "500 against 2000 is not rent"
    assert occurrence.partially_paid?
    assert_equal "$1,500.00", result[:occurrence][:remaining]
  end

  test "fresh callers for the same chat payment reuse its allocation but a new instruction can pay again" do
    chat = chats(:one)
    message = chat.messages.create!(type: "UserMessage", ai_model: "gpt-4.1", content: "Record one payment")
    params = { "bill_id" => @series.id, "occurrence_due_on" => @occurrence.due_on.iso8601, "amount" => 15 }
    invoke = ->(source, args) { Assistant::Function::RecordBillPayment.new(@user, context: { source_message: source }).call(args) }
    assert_no_difference "Entry.count" do
      assert invoke.call(message, params)[:recorded]
      assert invoke.call(UserMessage.find(message.id), params.merge("amount" => "15.00"))[:duplicate]
      assert invoke.call(message, params.except("occurrence_due_on"))[:duplicate]
      assert_equal 15, @occurrence.allocations.sole.allocated_amount
      next_message = chat.messages.create!(type: "UserMessage", ai_model: "gpt-4.1", content: "Record another payment")
      assert invoke.call(next_message, params)[:recorded]
      assert_equal 30, @occurrence.allocations.sum(:allocated_amount)
    end
  end

  test "a repeated settlement returns its original cycle after the next one opens" do
    series = declare_capped_bill(amount: 100)
    source = chats(:one).messages.create!(type: "UserMessage", ai_model: "gpt-4.1", content: "Settle this bill")
    args = { "bill_id" => series.id }
    invoke = ->(args) { Assistant::Function::RecordBillPayment.new(@user, context: { source_message: source }).call(args) }
    original = invoke.call(args)
    repeat = invoke.call(args.merge("occurrence_due_on" => original.dig(:occurrence, :due_on)))
    assert original[:recorded], original.inspect
    assert repeat[:duplicate], repeat.inspect
    assert_equal original[:occurrence], repeat[:occurrence]
    assert_equal 1, series.recurring_occurrences.paid.count
    assert_equal 0, series.current_occurrence.allocations.count
  end

  test "one chat instruction may pay two different cycles with the same amount" do
    series = declare_capped_bill(amount: 100)
    current, future = series.recurring_occurrences.open_status.order(:due_on).first(2)
    source = chats(:one).messages.create!(type: "UserMessage", ai_model: "gpt-4.1", content: "Pay part of both bills")
    tool = Assistant::Function::RecordBillPayment.new(@user, context: { source_message: source })
    args = { "bill_id" => series.id, "amount" => 15 }

    first = tool.call(args.merge("occurrence_due_on" => future.due_on.iso8601))
    second = tool.call(args)
    assert first[:recorded]
    assert second[:recorded]
    assert tool.call(args.merge("occurrence_due_on" => current.due_on.iso8601))[:duplicate]
    assert tool.call(args.merge("occurrence_due_on" => future.due_on.iso8601))[:duplicate]
    assert_equal [ 15, 15 ], [ current, future ].map { |cycle| cycle.allocations.sole.allocated_amount }
  end

  test "settlement and its explicit amount replay the original cycle in either order" do
    [ 100, 120 ].each_with_index do |full_amount, i|
      series = declare_capped_bill(amount: full_amount)
      current, following = series.recurring_occurrences.order(:due_on)
      tool = chat_tool("Pay only the current bill once")
      args = { "bill_id" => series.id }
      full, numeric = args, args.merge("amount" => full_amount)
      first, second = i.zero? ? [ full, numeric ] : [ numeric, full ]
      receipt = tool.call(first)
      assert receipt[:recorded]
      assert tool.call(second)[:duplicate]
      assert_equal receipt[:payment_receipt_id], tool.call(second.merge("occurrence_due_on" => current.due_on.iso8601))[:payment_receipt_id]
      assert tool.call(numeric.merge("idempotency_key" => SecureRandom.uuid))[:duplicate]
      assert tool.call(numeric.merge("idempotency_key" => SecureRandom.uuid))[:error]
      assert_equal full_amount, current.allocations.sole.allocated_amount
      assert_empty following.allocations
    end
  end

  test "a zero-balance settlement has a receipt even without an allocation" do
    series = declare_capped_bill(amount: 100)
    previous, current = series.recurring_occurrences.order(:due_on)
    previous.update!(due_on: Date.current - 30)
    current.update!(due_on: Date.current)
    RecurringTransaction::Allocator.new(previous).mark_paid!
    previous.reload.reopen!
    tools = chat_tool("Close the covered occurrence")
    args = { "bill_id" => series.id }
    assert_no_difference "RecurringAllocation.count" do
      first = tools.call(args)
      repeat = tools.call(args)
      assert first[:recorded]
      assert_nil first[:allocation_id]
      assert_predicate first[:payment_receipt_id], :present?
      assert repeat[:duplicate]
      assert_equal first[:payment_receipt_id], repeat[:payment_receipt_id]
    end
    assert previous.reload.paid?
    assert current.reload.scheduled?
  end

  test "a previously recorded payment pins its original cycle and payment date in a new chat instruction" do
    [ [ 15, 120 ], [ 100, 100 ] ].each do |amount, total|
      series = declare_capped_bill(amount: total)
      original, following = series.recurring_occurrences.order(:due_on)
      args = { "bill_id" => series.id, "amount" => amount, "idempotency_key" => SecureRandom.uuid }
      first = call_tool(args.merge("paid_on" => Date.yesterday.iso8601))
      tool = chat_tool("Retry my original payment once")
      assert_no_difference [ "RecurringPaymentReceipt.count", "RecurringAllocation.count" ] do
        assert tool.call(args)[:duplicate]
        repeat = tool.call(args.except("idempotency_key"))
        assert repeat[:duplicate]
        assert_equal first[:payment_receipt_id], repeat[:payment_receipt_id]
      end
      assert_equal amount, original.allocations.sole.allocated_amount
      assert_empty following.allocations
    end
  end

  test "replaying a named future payment leaves the current cycle available in the same instruction" do
    series = declare_capped_bill(amount: 100)
    current, future = series.recurring_occurrences.order(:due_on)
    args = { "bill_id" => series.id, "amount" => 15, "idempotency_key" => SecureRandom.uuid }
    future_args = args.merge("occurrence_due_on" => future.due_on.iso8601)
    assert call_tool(future_args)[:recorded]

    tool = chat_tool("Check the payment made ahead and pay 15 on the current bill")
    assert tool.call(future_args)[:duplicate]
    assert tool.call(args.merge("idempotency_key" => SecureRandom.uuid))[:recorded]
    assert_equal [ 15, 15 ], [ current, future ].map { |cycle| cycle.allocations.sum(:allocated_amount) }
  end

  test "a payment that closes the bill within tolerance can be replayed as a settlement" do
    series = declare_capped_bill(amount: 100)
    original, following = series.recurring_occurrences.order(:due_on)
    tool = chat_tool("Record the final payment of 95")
    args = { "bill_id" => series.id, "idempotency_key" => SecureRandom.uuid }
    first = tool.call(args.merge("amount" => 95))
    assert original.reload.paid?
    assert_no_difference "RecurringAllocation.count" do
      repeat = tool.call(args)
      assert repeat[:duplicate], repeat.inspect
      assert_equal first[:payment_receipt_id], repeat[:payment_receipt_id]
    end
    assert_equal 95, original.allocations.sole.allocated_amount
    assert_empty following.allocations
  end

  test "payment keys distinguish two equal payments and bind the amount, bill and dates" do
    tool = chat_tool("I paid this bill twice today, 15 in the morning and 15 in the evening")
    args = { "bill_id" => @series.id, "amount" => 15, "idempotency_key" => SecureRandom.uuid }
    first = tool.call(args)
    second = tool.call(args.merge("idempotency_key" => SecureRandom.uuid))
    assert first[:recorded]
    assert second[:recorded]
    assert_not_equal first[:allocation_id], second[:allocation_id]
    assert_equal 30, @occurrence.allocations.sum(:allocated_amount)

    assert_no_difference "RecurringAllocation.count" do
      assert_equal first[:allocation_id], tool.call(args.merge("idempotency_key" => args["idempotency_key"].upcase))[:allocation_id]
      [ { "amount" => 16 }, { "amount" => nil }, { "paid_on" => Date.yesterday.iso8601 },
        { "occurrence_due_on" => Date.tomorrow.iso8601 }, { "bill_id" => declare_capped_bill(amount: 100).id } ].each do |change|
        assert_equal "idempotency_conflict", tool.call(args.merge(change))[:error]
      end
    end
  end

  test "amounts that the ledger would round cannot create an extra payment" do
    tool = chat_tool("Record one payment of 15")
    args = { "bill_id" => @series.id }
    assert_no_difference [ "RecurringPaymentReceipt.count", "RecurringAllocation.count" ] do
      assert_match(/precision/, tool.call(args.merge("amount" => "15.00001"))[:error])
    end
    assert tool.call(args.merge("amount" => 15))[:recorded]
    assert_equal 15, @occurrence.allocations.sole.allocated_amount
  end

  test "rejected writes leave a key usable and removing a recorded payment does not recreate it on retry" do
    args = { "amount" => 15, "idempotency_key" => SecureRandom.uuid }
    assert_no_difference [ "RecurringPaymentReceipt.count", "RecurringAllocation.count" ] do
      assert call_tool(args.merge("amount" => 3000))[:error]
    end
    result = call_tool(args)
    assert result[:recorded]
    RecurringTransaction::Allocator.new(@occurrence).unallocate!(@occurrence.allocations.sole)
    assert_match(/removed/, call_tool(args)[:error])
    assert_empty @occurrence.allocations
  end

  test "an invalid payment amount is refused with a hint, not raised" do
    result = call_tool("amount" => 0)

    assert result[:error].present?
    assert_includes result[:hint], "get_bill_details"
    assert_equal 0, @occurrence.reload.allocations.count
  end

  test "after settling, the next open occurrence becomes the payable one" do
    call_tool({})

    result = call_tool("amount" => 100)

    assert result[:recorded], "the series' next open occurrence takes the payment"
    next_open = @series.recurring_occurrences.open_status.order(:due_on).first
    assert next_open.partially_paid?
  end

  test "a closed or unknown due date lists the open ones" do
    result = call_tool("occurrence_due_on" => (Date.current - 3).iso8601)

    assert_match(/No open occurrence/, result[:error])
    assert_includes result[:hint], @occurrence.due_on.iso8601
  end

  test "payments go through the Allocator write path" do
    result = call_tool("amount" => 500, "paid_on" => (Date.current - 1).iso8601)

    assert result[:recorded]
    allocation = @occurrence.allocations.sole
    assert_equal "user_created", allocation.source
    assert_equal Date.current - 1, allocation.paid_on
  end


  test "a second distinct payment cannot overfill the cycle" do
    series = declare_capped_bill(amount: 2000)
    args = { "bill_id" => series.id, "amount" => 1500 }

    first = call_tool(args)
    second = call_tool(args)

    assert first[:recorded]
    assert second[:error].present?, "the retry must be refused, not absorbed"
    assert_match(/more than the/, second[:error])

    occurrence = series.recurring_occurrences.order(:due_on).first
    assert_equal 1500, occurrence.allocations.confirmed.sum(:allocated_amount)
  end

  test "an amount larger than the cycle owes is refused" do
    series = declare_capped_bill(amount: 2000)

    result = call_tool("bill_id" => series.id, "amount" => 999_999)

    assert result[:error].present?
    assert_equal 0, series.recurring_occurrences.order(:due_on).first.allocations.count
  end

  # After a cycle settles, the next one becomes current. A retried settle used
  # to fall through and pay it, closing two cycles from two identical requests.
  test "a repeated full settle does not pay the following cycle" do
    series = declare_capped_bill(amount: 2000)

    args = { "bill_id" => series.id, "idempotency_key" => SecureRandom.uuid }
    first = call_tool(args)
    assert call_tool(args)[:duplicate]
    second = call_tool("bill_id" => series.id)

    assert first[:recorded]
    assert second[:error].present?, "nothing is owed once the due cycle is settled"
    assert_match(/pay ahead/, second[:hint])
    assert_equal 1, series.recurring_occurrences.where(status: "paid").count
  end

  test "paying ahead still works when the cycle is named" do
    series = declare_capped_bill(amount: 2000)
    call_tool("bill_id" => series.id)
    future = series.recurring_occurrences.open_status.order(:due_on).first

    result = call_tool("bill_id" => series.id, "occurrence_due_on" => future.due_on.iso8601)

    assert result[:recorded], "naming the date is the deliberate act a retry never performs"
  end

  test "non-finite and negative amounts are refused instead of coerced" do
    series = declare_capped_bill(amount: 2000)

    %w[Infinity NaN].each do |value|
      result = Assistant::Function::RecordBillPayment.new(@user).call("bill_id" => series.id, "amount" => value)
      assert_equal "amount is not a number", result[:error]
    end

    negative = Assistant::Function::RecordBillPayment.new(@user).call("bill_id" => series.id, "amount" => -500)
    assert_equal "amount must be greater than zero", negative[:error],
      "a negative used to be flipped with .abs and recorded as a payment"

    assert_equal 0, series.recurring_occurrences.order(:due_on).first.allocations.count
  end

  # "" is not "no amount": a present-but-blank value used to skip the amount
  # branch entirely and settle the whole occurrence.
  test "a blank amount is malformed input, not a settlement" do
    series = declare_capped_bill(amount: 100)

    result = Assistant::Function::RecordBillPayment.new(@user).call("bill_id" => series.id, "amount" => "")

    assert_match(/not a number/, result[:error])
    assert_equal 0, series.recurring_occurrences.order(:due_on).first.allocations.count
  end

  test "a read-only account share cannot record payments" do
    series = declare_capped_bill(amount: 100)
    series.update!(account: accounts(:credit_card))
    member = users(:family_member)

    result = Assistant::Function::RecordBillPayment.new(member).call("bill_id" => series.id)

    assert_match(/read-only/, result[:error])
    assert_equal 0, series.recurring_occurrences.order(:due_on).first.allocations.count
  end

  private

    def declare_capped_bill(amount:)
      due = Date.current
      series = @family.recurring_transactions.create!(
        name: "Rent #{amount}", account: accounts(:depository), amount: amount,
        currency: "USD", status: "active", bill_type: "bill", manual: true,
        dedup_scope: "rent-#{amount}", expected_day_of_month: due.day,
        last_occurrence_date: 1.month.ago.to_date, next_expected_date: due
      )
      series.recurring_occurrences.destroy_all
      series.recurring_occurrences.create!(
        family: @family, original_due_on: due, due_on: due,
        currency: "USD", expected_amount: amount, status: "scheduled"
      )
      series.recurring_occurrences.create!(
        family: @family, original_due_on: due + 30, due_on: due + 30,
        currency: "USD", expected_amount: amount, status: "scheduled"
      )
      series.reload
    end

    def call_tool(params)
      Assistant::Function::RecordBillPayment.new(@user).call({ "bill_id" => @series.id, "idempotency_key" => SecureRandom.uuid }.merge(params))
    end

    def chat_tool(instruction)
      source = chats(:one).messages.create!(type: "UserMessage", ai_model: "gpt-4.1", content: instruction)
      Assistant::Function::RecordBillPayment.new(@user, context: { source_message: source })
    end
end
