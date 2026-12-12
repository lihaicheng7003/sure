require "test_helper"
require "concurrent"

class Assistant::Function::RecordBillPaymentConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @family = Family.create!(name: "Concurrent bill payments", currency: "USD")
    @user = @family.users.create!(first_name: "Bill owner", email: "bills-#{SecureRandom.uuid}@example.com", password: user_password_test)
    @account = @family.accounts.create!(owner: @user, name: "Checking", accountable: Depository.new, currency: "USD", balance: 0)
    @bill = bill("Electric")
  end

  teardown { @family.destroy! }

  test "simultaneous deliveries of one payment return one allocation" do
    results = concurrent_payments([ @bill, @bill ])
    assert results.all? { |result| result[:recorded] }, results.inspect
    assert_equal 1, results.count { |result| result[:duplicate] }
    assert_equal [ @bill.current_occurrence.allocations.sole.id ], results.pluck(:allocation_id).uniq
    assert_equal 15, @bill.current_occurrence.confirmed_allocated
  end

  test "racing to use one key for different bills commits only the winning payment" do
    other = bill("Water")
    results = concurrent_payments([ @bill, other ])
    assert_equal 1, results.count { |result| result[:recorded] }, results.inspect
    assert_equal 1, results.count { |result| result[:error] == "idempotency_conflict" }
    assert_equal 15, [ @bill, other ].sum { |series| series.current_occurrence.confirmed_allocated }
  end

  private
    def bill(name)
      @family.recurring_transactions.create!(name: name, account: @account, amount: 100, currency: "USD", manual: true,
        expected_day_of_month: Date.current.day, anchor_date: Date.current, last_occurrence_date: 1.month.ago.to_date,
        next_expected_date: Date.current, status: "active")
    end

    def concurrent_payments(bills)
      key = SecureRandom.uuid
      ready = Concurrent::CountDownLatch.new(bills.size)
      bills.map do |series|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            tool = Assistant::Function::RecordBillPayment.new(User.find(@user.id))
            ready.count_down
            raise "Payment workers failed to start" unless ready.wait(10)
            tool.call("bill_id" => series.id, "amount" => 15, "idempotency_key" => key)
          end
        end
      end.map(&:value)
    end
end
