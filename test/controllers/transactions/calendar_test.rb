require "test_helper"

class Transactions::CalendarTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_member)
    @user.update!(preferences: @user.preferences.to_h.merge("preview_features_enabled" => true))
    sign_in @user
    @date = Date.new(2024, 2, 29)
    @category = categories(:food_and_drink)
    @account = accounts(:depository)
    @q = { account_ids: [ @account.id ], categories: [ @category.name ] }
  end

  test "month controls show the selected year and month and take filtered views back to the current month" do
    @user.update!(locale: "zh-CN")
    travel_to Time.utc(2025, 1, 15, 12) do
      filters = @q.merge(start_date: "2024-12-01")
      current = calendar_transactions_path(month: "2025-01", q: filters)
      previous = calendar_transactions_path(month: "2024-12", q: filters)
      get current
      assert_select "nav[aria-label='日历月份']" do
        assert_select "a[aria-label='上个月'][href=?]", previous
        assert_select "a[aria-label='下个月'] + h2 time[datetime='2025-01']", text: "2025年01月"
        assert_select "a", text: "回到本月", count: 0
        assert_select "a", text: "今天", count: 0
      end

      get previous
      assert_select "nav[aria-label='日历月份']" do
        assert_select "a[aria-label='下个月'][href=?]", current
        assert_select "h2 time[datetime='2024-12']", text: "2024年12月"
        assert_select "h2 + a[href=?]", current, text: "回到本月"
      end
    end
  end

  test "the calendar view switch and month navigation are localized in each supported language" do
    keys = %w[title list view_label months previous next back_to_current_month]
    LanguagesHelper::SUPPORTED_LOCALES.each do |locale|
      missing = keys.reject { |key| I18n.exists?("transactions.calendar.#{key}", locale, fallback: false) }
      assert_empty missing, "Missing calendar controls in #{locale}"
      %w[shared.calendar.today shared.calendar.no_posted_transactions shared.calendar.no_bills_today transactions.searches.filters.amount_currency_hint].each do |key|
        assert I18n.exists?(key, locale, fallback: false), "Missing #{key} in #{locale}"
      end
    end

    @user.update!(locale: "fr")
    get calendar_transactions_url(month: "2024-12")
    assert_select "html[lang='fr']"
    assert_select "nav[aria-label='Mois du calendrier']" do
      assert_select "a[aria-label='Mois précédent']"
      assert_select "a[aria-label='Mois suivant']"
      assert_select "time", text: "décembre 2024"
      assert_select "a", text: "Revenir au mois en cours"
    end
  end

  test "calendar navigation and the day drawer retain active filters and list posted entries on demand" do
    11.times { |i| add("Lunch #{i}", @account) }
    add("Other category", @account, category: nil)
    add("Other account", accounts(:credit_card))
    add("Pending lunch", @account, extra: { "plaid" => { "pending" => true } })

    get calendar_transactions_url(month: "2024-02", q: @q)
    assert_response :success
    assert_select "#total-transactions", text: "11"
    assert_select "#total-expense", text: "$110.00"
    assert_select "#transaction-calendar-days a[data-turbo-frame=drawer]", count: 1 do |links|
      day_url = URI.parse(links.first["href"])
      assert_equal @date.iso8601, Rack::Utils.parse_nested_query(day_url.query)["date"]
      assert_equal @q.stringify_keys, Rack::Utils.parse_nested_query(day_url.query)["q"]
    end
    assert_select "a[aria-label='Next month']" do |links|
      assert_equal "2024-03", Rack::Utils.parse_nested_query(URI.parse(links.first["href"]).query)["month"]
    end
    assert_select "a", text: /Lunch 0/, count: 0
    get calendar_day_transactions_url(date: @date, q: @q, per_page: 10), headers: { "Turbo-Frame" => "drawer" }
    assert_response :success
    assert_select "turbo-frame#drawer tbody tr", count: 10
    assert_select "a", text: /Other category|Other account|Pending lunch/, count: 0
    link = css_select("a").find { |a| a.text.strip == "Next page" }
    assert link
    get link["href"], headers: { "Turbo-Frame" => "drawer" }
    assert_response :success
    assert_select "turbo-frame#drawer tbody tr", count: 1
    get calendar_day_transactions_url(date: "2024-02-30")
    assert_response :bad_request
  end

  test "month navigation keeps a request locale across transactions and bills" do
    @user.update!(locale: "zh-CN")
    get calendar_transactions_path(month: "2024-12", locale: "fr", q: @q)
    assert_select "#transaction-filters[src=?]", filters_transactions_path(q: @q, view: "calendar", month: "2024-12", locale: "fr")
    next_transaction_month = assert_select("#transactions-month-next[aria-label='Mois suivant']").first["href"]
    get next_transaction_month
    assert_select "#transactions-month h2 time[datetime='2025-01']", text: "janvier 2025"

    get bills_path(view: "calendar", month: (Date.current - 1.month).strftime("%Y-%m"), locale: "fr")
    next_bill_month = assert_select("#bills-month-next[aria-label='Mois suivant']").first["href"]
    get next_bill_month
    assert_select "#bills-month-previous[aria-label='Mois précédent']"
  end

  test "calendar and detail protect another member's private accounts including their currencies" do
    private_account = @user.family.accounts.create!(owner: users(:family_admin), name: "Private", accountable: Depository.new, balance: 0, currency: "USD")
    add("Private INR charge", private_account, currency: "INR")
    add("Public lunch", @account)

    get calendar_transactions_url(month: "2024-02")
    assert_response :success
    assert_select "#total-transactions", text: "1"
    assert_no_match(/Private INR charge|\bINR\b/, css_select("main").text)
    get calendar_day_transactions_url(date: @date, q: { account_ids: [ private_account.id ] })
    assert_response :success
    assert_select "turbo-frame#drawer tbody tr", count: 0
    assert_no_match(/Private INR charge/, response.body)
  end

  test "clearing either one filter or all filters stays in the selected calendar month" do
    delete clear_filter_transactions_url(view: "calendar", month: "2024-02", q: @q, param_key: "categories", param_value: @category.name)
    assert_redirected_to calendar_transactions_path(month: "2024-02", q: { account_ids: [ @account.id ] })
    get filters_transactions_url(view: "calendar", month: "2024-02", q: @q), headers: { "Turbo-Frame" => "transaction-filters" }
    assert_response :success
    assert_select "a[href=?]", calendar_transactions_path(month: "2024-02")
  end

  test "excluded entries contribute to the ledger total and are identified in the day drawer" do
    @user.update!(locale: "zh-CN")
    add("计入报表", @account)
    add("已报销", @account).update!(excluded: true)
    ira = @user.family.accounts.create!(owner: @user, name: "退休账户", accountable: Investment.new(subtype: "roth_ira"), balance: 0, currency: "USD")
    add("退休扣款", ira).update!(excluded: true)
    add("退休缴费", ira)
    filters = @q.merge(account_ids: [ @account.id, ira.id ])
    get calendar_transactions_url(month: "2024-02", q: filters)
    assert_select "#total-transactions", text: "4"
    assert_select "#total-expense", text: /20/
    assert_select "p", text: /税收优惠账户的流水只计笔数/
    get calendar_day_transactions_url(date: @date, q: filters), headers: { "Turbo-Frame" => "drawer" }
    assert_select "#drawer tbody tr", text: /已报销.*已从预算和报表中排除/m, count: 1
    assert_select "#drawer tbody tr", text: /计入报表.*已从预算和报表中排除/m, count: 0
    assert_select "#drawer tbody tr", text: /退休扣款.*已从预算和报表中排除.*仅计笔数/m
    assert_select "#drawer tbody tr", text: /退休缴费.*仅计笔数/m
    assert_select "#drawer tbody tr", text: /已报销.*仅计笔数/m, count: 0
  end

  test "a paired transfer opens together when both accounts are visible and otherwise keeps the visible leg" do
    transfer = transfers(:one)
    debit = transfer.outflow_transaction.entry
    debit.transaction.update!(kind: "standard")
    url = calendar_day_transactions_url(date: debit.date, q: { account_ids: [ debit.account_id ], search: debit.name })
    get url
    assert_select "#drawer a[href=?]", transfer_path(transfer), text: debit.name

    transfer.confirm!
    get url
    assert_select "#drawer a[href=?]", transfer_path(transfer), text: debit.name

    account_shares(:credit_card_shared_with_member).destroy!
    get url
    assert_select "#drawer a[href=?]", transaction_path(debit), text: debit.name
    assert_select "#drawer a[href=?]", transfer_path(transfer), count: 0
  end

  test "an invalid transfer leg date returns a visible error and leaves the transfer editable" do
    transfer = transfers(:one)
    transfer.confirm!
    debit = transfer.outflow_transaction.entry
    original = debit.date
    patch transaction_url(debit), params: { entry: { date: (original - 31).iso8601 } }, as: :turbo_stream
    assert_response :unprocessable_entity
    assert_select "#drawer", text: /within 30 days of the other side/
    assert_equal original, debit.reload.date
    assert transfer.reload.valid?
  end

  test "a pending match protects financial fields in the single visible leg editor" do
    pair = transfers(:one)
    debit = pair.outflow_transaction.entry
    debit.transaction.update!(kind: "standard")
    account_shares(:credit_card_shared_with_member).destroy!
    get transaction_url(debit)
    assert_select "#drawer input[name='entry[date]']:not([disabled])"
    %w[amount nature currency].each { |key| assert_select "#drawer [name='entry[#{key}]']", count: 0 }

    original = debit.values_at(:amount, :currency, :name)
    patch transaction_url(debit), params: { entry: { amount: 60, nature: "inflow", currency: "EUR", name: "Changed" } }, as: :turbo_stream
    assert_response :unprocessable_entity
    assert_select "#drawer [role=alert]", text: /other side of the transfer/
    assert_equal original, debit.reload.values_at(:amount, :currency, :name)
    assert pair.reload.valid?
  end

  test "Chinese calendar flags the specific day with a missing rate and retains the original amount in details" do
    @user.update!(locale: "zh-CN")
    ExchangeRate.where(from_currency: "INR", to_currency: "USD").delete_all
    add("午餐", @account, currency: "INR")
    get calendar_transactions_url(month: "2024-02", q: @q)
    assert_response :success
    assert_select "#transaction-calendar-days a", text: /1 笔交易.*缺少 INR 汇率/m
    assert_select "h2", text: "2024年02月"
    get calendar_day_transactions_url(date: @date, q: @q), headers: { "Turbo-Frame" => "drawer" }
    assert_select "turbo-frame#drawer tbody td", text: /午餐/
    assert_select "turbo-frame#drawer tbody td", text: /10/
  end

  test "preview controls both calendar routes independently of recurring bills" do
    @user.family.update!(recurring_transactions_disabled: true)
    get transactions_url
    assert_select "a[href*='/transactions/calendar']", text: "Calendar"
    get calendar_transactions_url
    assert_response :success
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    get calendar_transactions_url
    assert_redirected_to root_url
    get calendar_day_transactions_url(date: @date)
    assert_redirected_to root_url
    get transactions_url(filter_cleared: 1)
    assert_select "a[href*='/transactions/calendar']", count: 0
  end

  private
    def add(name, account, category: @category, currency: "USD", extra: {})
      account.entries.create!(name: name, amount: 10, currency: currency, date: @date, entryable: Transaction.new(category: category, extra: extra))
    end
end
