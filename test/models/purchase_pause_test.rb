require "test_helper"
require "concurrent"

class PurchasePauseTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @pauses = @user.purchase_pauses
  end

  test "a new item cools off for three local calendar days and a postponement moves the due date" do
    Time.use_zone("Asia/Singapore") do
      travel_to(Time.utc(2026, 2, 27, 17)) do
        pause = record
        assert_equal Date.new(2026, 3, 3), pause.review_on
        assert_not pause.review("decline", version: 0)
        assert_not pause.review("plan", version: 0)
        assert_not pause.review("postpone", version: 0, next_review: Date.current)
        assert_not pause.review("postpone", version: 0, next_review: Date.tomorrow)
        assert_not pause.review("postpone", version: 0, next_review: pause.review_on)
        assert_equal Date.new(2026, 3, 4), pause.earliest_next_review_on
        assert pause.review("postpone", version: 0, next_review: "2026-03-05")
        assert_empty @pauses.due
        assert_equal 0, @pauses.review_summary[:count]
      end
      travel_to(Time.utc(2026, 3, 4, 16)) do
        pause = @pauses.sole
        assert_equal [ pause.id ], @pauses.due.ids
        assert pause.review("plan", version: pause.lock_version)
        assert_empty @pauses.due
        assert_equal 0, @pauses.review_summary[:count]
      end
    end
  end

  test "a reward belongs to the original decision month and a later purchase withdraws it" do
    pause = travel_to(Date.new(2026, 3, 21)) { record }
    travel_to(Date.new(2026, 3, 31)) do
      assert pause.review("decline", version: 0)
      assert_equal [ Money.new(699, "USD") ], @pauses.review_summary[:amounts]
    end
    travel_to(Date.new(2026, 4, 1)) do
      assert pause.review("decline", version: pause.lock_version)
      assert_equal Date.new(2026, 3, 31), pause.reload.declined_on
      assert_equal 0, @pauses.review_summary[:count]
      assert_empty @pauses.review_summary[:amounts]
      assert_no_difference [ "Entry.count", "Transaction.count" ] do
        assert pause.review("purchase", version: pause.lock_version)
      end
      assert_nil pause.reload.declined_on
    end
    travel_to(Date.new(2026, 3, 31)) { assert_equal 0, @pauses.review_summary[:count] }
  end

  test "monthly rewards are scoped to the person and grouped by the original currency" do
    usd, eur, other = travel_to(4.days.ago) do
      [ record, record(name: "Shoes", currency: "EUR", estimated_amount: "32.50"),
        record(user: users(:family_member), name: "Camera", estimated_amount: 500) ]
    end
    [ usd, eur, other ].each { |pause| assert pause.review("decline", version: 0) }
    assert_equal({ due: 0, count: 2, amounts: [ Money.new(BigDecimal("32.50"), "EUR"), Money.new(699, "USD") ] }, @pauses.review_summary)

    assert eur.review("postpone", version: eur.lock_version, next_review: Date.tomorrow)
    assert_nil eur.reload.declined_on
    assert_equal [ Money.new(699, "USD") ], @pauses.review_summary[:amounts]
  end

  test "stale decisions and reopening a duplicate cannot undo a newer decision" do
    pause = travel_to(4.days.ago) { record }
    assert pause.review("decline", version: 0)
    assert_not pause.review("purchase", version: 0)
    assert pause.errors.of_kind?(:base, :stale)
    assert pause.reload.declined?

    record(name: "HEADPHONES")
    assert_not pause.review("postpone", version: pause.lock_version, next_review: Date.tomorrow)
    assert pause.errors.of_kind?(:base, :already_open)
    assert pause.reload.declined?
    assert_equal 1, @pauses.review_summary[:count]
  end

  test "only visible posted expense entries can be linked and losing the entry keeps the purchase" do
    pause = record(user: users(:family_member))
    private_account = accounts(:depository)
    private_account.account_shares.where(user: pause.user).delete_all
    assert_not pause.review("purchase", version: 0, expense_id: entries(:transaction).id)
    assert pause.reload.cooling?

    own_pause = record
    assert_not own_pause.review("purchase", version: 0, expense_id: entries(:transfer_in).id)
    assert_not own_pause.review("purchase", version: 0, expense_id: entries(:valuation).id)
    assert_no_difference "Entry.count" do
      assert own_pause.review("purchase", version: 0, expense_id: entries(:transaction).id)
    end
    assert_equal entries(:transaction), own_pause.reload.entry
    entries(:transaction).destroy!
    assert own_pause.reload.purchased?
    assert_nil own_pause.entry_id
  end

  test "rejects past initial dates and prices outside the currency's precision and range" do
    pause = @pauses.new(name: "Book", currency: "XYZ", estimated_amount: "0.000000001", review_on: Date.current)
    assert_not pause.valid?
    assert pause.errors[:review_on].present?
    assert pause.errors[:currency].present?
    assert pause.errors[:estimated_amount].present?
    pause.assign_attributes(currency: "USD", review_on: Date.tomorrow)
    [ "0", "-2", "xyz", "Infinity", "1.001", "1000000000000000" ].each do |amount|
      pause.estimated_amount = amount
      assert_not pause.valid?, amount
    end
    pause.assign_attributes(currency: "BTC", estimated_amount: "999999999999999.12345678")
    assert pause.save
    assert_equal BigDecimal("999999999999999.12345678"), pause.reload.estimated_amount
    assert_not pause.correct_estimate(amount: "999999999999999.123456781", currency: "BTC", version: pause.lock_version)
    assert pause.correct_estimate(amount: "0.00000001", currency: "BTC", version: pause.lock_version)
    assert_equal BigDecimal("0.00000001"), pause.reload.estimated_amount
  end

  test "reviewing a legacy sub-cent price preserves its original estimate" do
    pause = travel_to(4.days.ago) { record }
    pause.update_column(:estimated_amount, BigDecimal("1.2345"))
    assert pause.review("decline", version: pause.lock_version)
    assert_equal BigDecimal("1.2345"), pause.reload.estimated_amount
  end

  test "the same form key can be used independently by different people" do
    attributes = { name: "Book", currency: "USD", estimated_amount: 15, form_key: SecureRandom.uuid }
    first = @pauses.new(attributes).capture
    second = users(:family_member).purchase_pauses.new(attributes).capture
    assert_predicate first, :persisted?
    assert_predicate second, :persisted?
    assert_not_equal first, second
    assert_equal first, @pauses.new(attributes).capture
  end

  private
    def record(user: @user, **overrides)
      user.purchase_pauses.create!({ name: "Headphones", currency: "USD", estimated_amount: 699 }.merge(overrides))
    end
end

class PurchasePauseSubmissionConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  test "simultaneous submissions of one form both return the same committed record" do
    owner = users(:family_admin)
    name = "Headphones #{SecureRandom.uuid}"
    attributes = { name: name, estimated_amount: 699, currency: "CNY", form_key: SecureRandom.uuid }
    ready = Concurrent::CountDownLatch.new(2)
    ids = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          pause = User.find(owner.id).purchase_pauses.new(attributes)
          ready.count_down
          raise "both submissions must start" unless ready.wait(10)

          pause.capture.id
        end
      end
    end.map(&:value)
    item = owner.purchase_pauses.with_item_name(name).sole
    assert_equal [ item.id, item.id ], ids
    assert_equal 1, PurchasePause::Submission.where(purchase_pause: item).count
  ensure
    owner.purchase_pauses.with_item_name(name).delete_all if owner && name
  end
end
