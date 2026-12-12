require "test_helper"

class PurchasePausesControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.to_h.merge("preview_features_enabled" => true))
    sign_in @user
    @attributes = { name: "Headphones", estimated_amount: "699", reason: "For the train", form_key: SecureRandom.uuid }
  end

  test "quick capture preserves the original terms across duplicate submissions" do
    @attributes[:form_key] = new_form_key
    second_key = new_form_key
    assert_not_equal @attributes[:form_key], second_key
    assert_difference("PurchasePause.count", 1) { post purchase_pauses_path, params: { purchase_pause: @attributes } }
    pause = @user.purchase_pauses.sole
    assert_redirected_to purchase_pause_path(pause)
    assert_equal [ @user.family.currency, Date.current + 3 ], [ pause.currency, pause.review_on ]
    assert_no_difference "PurchasePause.count" do
      post purchase_pauses_path, params: { purchase_pause: @attributes.merge(form_key: second_key, name: " HEADPHONES ", estimated_amount: "799", review_on: Date.current + 7) }
    end
    assert_redirected_to purchase_pause_path(pause)
    assert_equal [ 699, Date.current + 3 ], pause.reload.values_at(:estimated_amount, :review_on)
    follow_redirect!
    assert_select "h1", text: "Headphones"
    assert_select "dd", text: "For the train"

    assert pause.review("purchase", version: pause.lock_version)
    third_key = new_form_key
    assert_difference("PurchasePause.count", 1) { post purchase_pauses_path, params: { purchase_pause: @attributes.merge(form_key: third_key) } }
    fresh = @user.purchase_pauses.cooling.sole
    travel_to((Date.current + 5).noon) do
      assert fresh.review("decline", version: fresh.lock_version)
      [ @attributes[:form_key], second_key, third_key ].each do |key|
        assert_no_difference "PurchasePause.count" do
          post purchase_pauses_path, params: { purchase_pause: @attributes.merge(form_key: key, review_on: pause.review_on) }
        end
        assert_redirected_to purchase_pause_path(key == third_key ? fresh : pause)
      end
      assert_equal 1, @user.purchase_pauses.review_summary[:count]
    end
  end

  test "keyless or malformed forms keep the user's input for a safe resubmission" do
    [ nil, "invalid" ].each do |key|
      assert_no_difference "PurchasePause.count" do
        post purchase_pauses_path, params: { purchase_pause: @attributes.merge(form_key: key, currency: "INVALID") }
      end
      assert_response :unprocessable_entity
      assert_select "input[name='purchase_pause[form_key]'][value]", count: 1
      assert_select "input[name='purchase_pause[estimated_amount]'][value='699']"
    end
  end

  test "excess precision is redisplayed verbatim and a corrected bitcoin estimate is stored exactly" do
    price = "0.00123456789"
    attributes = @attributes.merge(currency: "BTC", estimated_amount: price)
    2.times do
      assert_no_difference("PurchasePause.count") { post purchase_pauses_path, params: { purchase_pause: attributes } }
      assert_response :unprocessable_entity
      assert_select "input[name='purchase_pause[estimated_amount]'][value=?]", price
      assert_select "input[name='purchase_pause[form_key]'][value=?]", attributes[:form_key]
    end
    post purchase_pauses_path, params: { purchase_pause: attributes.merge(estimated_amount: "0.00123") }
    pause = @user.purchase_pauses.sole
    assert_redirected_to purchase_pause_path(pause)
    assert_equal BigDecimal("0.00123"), pause.estimated_amount
  end

  test "a corrected price is used for the reward and a later edit cannot overwrite a review" do
    pause = travel_to(4.days.ago) { @user.purchase_pauses.create!(@attributes.merge(estimated_amount: 6990, currency: "USD")) }
    get edit_purchase_pause_path(pause)
    assert_response :success
    estimate = { estimated_amount: "699", currency: "CNY", lock_version: pause.lock_version }
    path = correct_estimate_purchase_pause_path(pause)
    patch path, params: { purchase_pause: estimate.merge(currency: "INVALID") }
    assert_response :unprocessable_entity
    assert_equal 6990, pause.reload.estimated_amount
    patch path, params: { purchase_pause: estimate }
    assert_redirected_to purchase_pause_path(pause)
    patch path, params: { purchase_pause: estimate.merge(estimated_amount: "799") }
    assert_response :conflict
    assert pause.reload.review("decline", version: pause.lock_version)
    patch path, params: { purchase_pause: estimate.merge(estimated_amount: "799", lock_version: pause.lock_version) }
    assert_response :unprocessable_entity
    assert_select "a[href=?]", edit_purchase_pause_path(pause), count: 0
    get edit_purchase_pause_path(pause)
    assert_redirected_to purchase_pause_path(pause)
    assert_equal [ Money.new(699, "CNY") ], @user.purchase_pauses.review_summary[:amounts]
  end

  test "malformed input redisplays the form and posting decision fields cannot skip review" do
    post purchase_pauses_path, params: { purchase_pause: @attributes.merge(estimated_amount: 0, currency: "INVALID") }
    assert_response :unprocessable_entity
    assert_select "form input[name='purchase_pause[name]'][value='Headphones']"
    post purchase_pauses_path, params: { purchase_pause: @attributes.merge(status: "declined", declined_on: Date.current, user_id: users(:family_member).id) }
    pause = @user.purchase_pauses.sole
    assert pause.cooling?
    assert_nil pause.declined_on
    patch purchase_pause_path(pause), params: { purchase_pause: { decision: "decline", lock_version: 0 } }
    assert_response :unprocessable_entity
    assert pause.reload.cooling?
  end

  test "a conflicting correction preserves the draft against the latest saved price and version" do
    pause = @user.purchase_pauses.create!(@attributes.merge(estimated_amount: 6990, currency: "USD"))
    path = correct_estimate_purchase_pause_path(pause)
    draft = { estimated_amount: "699.00", currency: "CNY", lock_version: pause.lock_version }
    assert pause.review("postpone", version: pause.lock_version, next_review: Date.current + 5)

    patch path, params: { purchase_pause: draft }
    assert_response :conflict
    assert_select "[role='alert'] .privacy-sensitive", text: /6,990.*USD/
    assert_select "select[name='purchase_pause[currency]'] option[selected][value='CNY']"
    assert_select "input[name='purchase_pause[estimated_amount]'][value='699.00']"
    current_version = css_select("input[name='purchase_pause[lock_version]']").sole["value"]
    assert_equal pause.reload.lock_version.to_s, current_version
    assert_equal [ 6990, "USD" ], pause.values_at(:estimated_amount, :currency)

    assert pause.correct_estimate(amount: 7100, currency: "EUR", version: current_version)
    patch path, params: { purchase_pause: draft.merge(lock_version: current_version) }
    assert_response :conflict
    assert_select "[role='alert'] .privacy-sensitive", text: /7,100.*EUR/
    patch path, params: { purchase_pause: draft.merge(lock_version: pause.reload.lock_version) }
    assert_redirected_to purchase_pause_path(pause)
    assert_equal [ 699, "CNY", Date.current + 5 ], pause.reload.values_at(:estimated_amount, :currency, :review_on)
  end

  test "dashboard counts and monthly drilldown follow the actual decision" do
    pause = travel_to(4.days.ago) { @user.purchase_pauses.create!(@attributes.merge(currency: "CNY")) }
    get root_path
    assert_select "a[href=?]", new_purchase_pause_path
    assert_select "a[href=?]", purchase_pauses_path(filter: :due), text: /1 item/
    get purchase_pauses_path(filter: :due)
    assert_select "a[href=?]", purchase_pause_path(pause)
    patch purchase_pause_path(pause), params: { purchase_pause: { decision: "decline", lock_version: 0 } }
    assert_redirected_to purchase_pause_path(pause)
    get purchase_pauses_path(filter: :month)
    assert_select "a[href=?]", purchase_pause_path(pause)
    assert_select "strong", text: /699.*CNY/
    patch purchase_pause_path(pause), params: { purchase_pause: { decision: "plan", lock_version: 0 } }
    assert_response :conflict
    patch purchase_pause_path(pause), params: { purchase_pause: { decision: "purchase", lock_version: pause.reload.lock_version } }
    assert_redirected_to purchase_pause_path(pause)
    get purchase_pauses_path(filter: :month)
    assert_select "a[href=?]", purchase_pause_path(pause), count: 0
  end

  test "a legacy price keeps its stored decimals on a conflicting correction and in its monthly reward" do
    @user.update!(locale: "hu")
    pause = @user.purchase_pauses.create!(@attributes.merge(currency: "JPY"))
    pause.update_column(:estimated_amount, BigDecimal("1234.125"))
    stale_version = pause.lock_version
    pause.update!(review_on: Date.current)
    patch correct_estimate_purchase_pause_path(pause), params: { purchase_pause: {
      estimated_amount: "100", currency: "JPY", lock_version: stale_version
    } }
    assert_response :conflict
    assert_select "[role=alert] strong", text: /1\s234,125.*JPY/
    patch purchase_pause_path(pause), params: { purchase_pause: { decision: "decline", lock_version: pause.lock_version } }
    assert_redirected_to purchase_pause_path(pause)
    get purchase_pauses_path(filter: :month)
    assert_select "strong", text: /1\s234,125.*JPY/
  end

  test "postponing a future review requires a date after the existing one" do
    original = Date.current + 10
    pause = @user.purchase_pauses.create!(@attributes.merge(currency: "CNY", review_on: original))
    get purchase_pause_path(pause)
    assert_select "input[name='purchase_pause[review_on]'][min=?]", original.tomorrow.iso8601
    patch purchase_pause_path(pause), params: { purchase_pause: { decision: "postpone", review_on: Date.tomorrow, lock_version: pause.lock_version } }
    assert_response :unprocessable_entity
    assert_equal original, pause.reload.review_on
    assert_equal 0, @user.purchase_pauses.review_summary[:count]
  end

  test "even family administrators cannot read or change another user's pause" do
    other = users(:family_member).purchase_pauses.create!(@attributes.merge(currency: "USD", name: "Private item"))
    get purchase_pauses_path
    assert_select "a[href=?]", purchase_pause_path(other), count: 0
    get purchase_pause_path(other)
    assert_response :not_found
    get expenses_purchase_pause_path(other)
    assert_response :not_found
    post expenses_purchase_pause_path(other), params: { purchase_pause_expense_query: "Book" }
    assert_response :not_found
    get edit_purchase_pause_path(other)
    assert_response :not_found
    patch correct_estimate_purchase_pause_path(other), params: { purchase_pause: { estimated_amount: "10", currency: "USD", lock_version: 0 } }
    assert_response :not_found
    patch purchase_pause_path(other), params: { purchase_pause: { decision: "purchase", lock_version: 0 } }
    assert_response :not_found
    assert other.reload.cooling?
  end

  test "preview access controls the home entry point and direct routes" do
    get plan_path
    assert_select "a[href=?]", purchase_pauses_path
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    get root_path
    assert_select "a[href=?]", new_purchase_pause_path, count: 0
    get purchase_pauses_path
    assert_redirected_to root_path
    assert_no_difference "PurchasePause.count" do
      post purchase_pauses_path, params: { purchase_pause: @attributes }
    end
    assert_redirected_to root_path
  end

  test "a guest cannot create a personal purchase record" do
    @user.update!(role: :guest)
    assert_no_difference "PurchasePause.count" do
      post purchase_pauses_path, params: { purchase_pause: @attributes }
    end
    assert_redirected_to accounts_path
  end

  test "links only an existing expense and stops displaying it once account access is revoked" do
    expense = entries(:transaction)
    pause = @user.purchase_pauses.create!(@attributes.merge(currency: "USD"))
    assert pause.review("purchase", version: 0)
    post expenses_purchase_pause_path(pause), params: { purchase_pause_expense_query: expense.name }
    assert_response :success
    assert_select "td", text: expense.name
    assert_no_difference [ "Entry.count", "Transaction.count" ] do
      patch purchase_pause_path(pause), params: { purchase_pause: { decision: "purchase", entry_id: expense.id, lock_version: pause.lock_version } }
    end
    assert_redirected_to purchase_pause_path(pause)
    follow_redirect!
    assert_select "a[href=?]", transaction_path(expense), text: expense.name
    expense.account.update_column(:owner_id, users(:family_member).id)
    expense.account.account_shares.where(user: @user).delete_all
    get purchase_pause_path(pause)
    assert_select "a[href=?]", transaction_path(expense), count: 0
  end

  test "expense search and pagination keep the literal term out of URLs and request and SQL logs" do
    pause = @user.purchase_pauses.create!(@attributes.merge(currency: "USD"))
    assert pause.review("purchase", version: pause.lock_version)
    term = "Private%_Shop"
    11.times { |i| create_transaction(name: "#{term} #{i}", date: Date.current - i) }
    create_transaction(name: "PrivateXYShop")
    path = expenses_purchase_pause_path(pause)

    log = capture_rails_log do
      post path, params: { purchase_pause_expense_query: term.downcase }
      assert_response :success
      assert_select "input.privacy-sensitive.privacy-sensitive-interactive[name='purchase_pause_expense_query']"
      assert_select "td", text: /Private%_Shop/, count: 10
      assert_select "td", text: "PrivateXYShop", count: 0
      assert_select "button[form][name='page'][value='2']"
      assert_empty request.query_string
      assert_equal "[FILTERED]", request.filtered_parameters["purchase_pause_expense_query"]
      assert css_select("[href]").none? { |element| element["href"].include?("purchase_pause_expense_query") }
      post path, params: { purchase_pause_expense_query: term.downcase, page: 2 }
      assert_select "td", text: "#{term} 10", count: 1
      ActiveRecord::Base.with_connection do |connection|
        connection.unprepared_statement do
          post path, params: { purchase_pause_expense_query: term.downcase }
          assert_select "td", text: /Private%_Shop/, count: 10
        end
      end
    end
    assert_includes log, "[FILTERED]"
    assert_no_match(/private.*shop/i, log)
  end

  test "old expense links filter results and redact the query before the request is logged" do
    pause = @user.purchase_pauses.create!(@attributes.merge(currency: "USD"))
    assert pause.review("purchase", version: pause.lock_version)
    term = "PrivateLegacyMerchant"
    create_transaction(name: term)
    create_transaction(name: "Unrelated merchant")

    log = capture_rails_log do
      get expenses_purchase_pause_path(pause, q: term)
      assert_response :success
      assert_select "td", text: term
      assert_select "td", text: "Unrelated merchant", count: 0
      assert_equal "no-referrer", response.headers["Referrer-Policy"]
      assert_equal "[FILTERED]", request.filtered_parameters["q"]
      assert_select "form[action*='?q=']", count: 0
    end
    assert_includes log, "q=[FILTERED]"
    assert_not_includes log, term
  end

  test "capture, duplicate lookup and price correction keep shopping details out of SQL logs" do
    details = @attributes.merge(name: "PrivateFixtureItem", reason: "PrivateFixtureReason", estimated_amount: "652981.73", currency: "USD")
    corrected = "419825.42"
    log = capture_rails_log do
      post purchase_pauses_path, params: { purchase_pause: details }
      assert_response :redirect
      pause = @user.purchase_pauses.sole
      ActiveRecord::Base.with_connection do |connection|
        connection.unprepared_statement do
          post purchase_pauses_path, params: { purchase_pause: details.merge(form_key: SecureRandom.uuid) }
          assert_redirected_to purchase_pause_path(pause)
          patch correct_estimate_purchase_pause_path(pause), params: { purchase_pause: {
            estimated_amount: corrected, currency: "USD", lock_version: pause.lock_version
          } }
          assert_redirected_to purchase_pause_path(pause)
          assert_equal BigDecimal(corrected), pause.reload.estimated_amount
        end
      end
    end
    assert_includes log, "[FILTERED]"
    [ details[:name], details[:reason], details[:estimated_amount], corrected ].each { |value| assert_not_includes log, value }
  end

  private
    def capture_rails_log
      output = StringIO.new
      logger = ActiveSupport::Logger.new(output)
      Rails.logger.broadcast_to(logger)
      yield
      output.string
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end

    def new_form_key
      get new_purchase_pause_path
      assert_response :success
      css_select("input[name='purchase_pause[form_key]']").sole["value"]
    end
end
