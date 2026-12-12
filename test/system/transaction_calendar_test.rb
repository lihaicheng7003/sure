require "application_system_test_case"

class TransactionCalendarTest < ApplicationSystemTestCase
  setup do
    user = users(:family_member)
    user.update!(preferences: user.preferences.to_h.merge("preview_features_enabled" => true))
    @account = accounts(:depository)
    sign_in user
  end

  test "both calendars mark the family's today in the grid and the narrow agenda" do
    user = users(:family_member)
    user.update!(show_sidebar: true, show_ai_sidebar: true)
    user.family.update!(timezone: "America/Los_Angeles")
    travel_to Time.utc(2025, 1, 1, 0, 30) do
      today = Date.new(2024, 12, 31)
      add("Today's posted payment", today, 12)
      selector = "time[data-calendar-today][datetime='2024-12-31']"

      page.current_window.resize_to(1800, 900)
      visit calendar_transactions_path(month: "2024-12", q: { search: "posted payment" })
      within "a[aria-current='date']" do
        assert_selector "#{selector} [aria-hidden='true'] > span:first-child", exact_text: "31"
        assert_selector "#{selector} span[title='Today']", exact_text: "Today"
      end
      assert_selector "#total-expense", exact_text: "$12.00"

      page.current_window.resize_to(1280, 900)
      within "a[aria-current='date']" do
        assert_selector "#{selector} > span[aria-hidden='true']", text: /December 31, 2024\s+Today/
      end

      page.current_window.resize_to(390, 844)
      visit calendar_transactions_path(month: "2024-12", q: { search: "No matching payment" })
      page.scroll_to(find(selector, visible: :all), align: :center)
      assert_selector "#{selector}[aria-current='date']", count: 1
      assert_text "No posted transactions match this day"
      assert_selector "#total-transactions", exact_text: "0"
      assert_no_selector "#transaction-calendar-days a"

      visit bills_path(view: "calendar", month: "2024-12")
      page.scroll_to(find("[data-bills-agenda] #{selector}", visible: :all), align: :center)
      assert_selector "[data-bills-agenda] #{selector}", count: 1
      assert_text "No bills due today."
      page.current_window.resize_to(1800, 900)
      assert_selector "[data-bills-month-grid] #{selector} [aria-hidden='true'] > span:first-child", exact_text: "31"
      assert_selector "[data-bills-month-grid] #{selector} span[title='Today']", exact_text: "Today"
      assert_no_selector "[data-bills-agenda]", visible: :visible

      find("#bills-month-next").click
      assert_text "January 2025"
      assert_no_selector "[data-calendar-today]", visible: :all
      assert_link "Back to this month"
    end
  end

  test "filtered calendar switches from desktop month grid to a phone agenda and opens the same day" do
    users(:family_member).update!(show_sidebar: true, show_ai_sidebar: true)
    page.current_window.resize_to(1800, DEFAULT_VIEWPORT_HEIGHT)
    date = Date.new(2024, 2, 29)
    category = categories(:food_and_drink)
    lunch = @account.entries.create!(name: "Calendar lunch", amount: 12, currency: "USD", date: date, entryable: Transaction.new(category: category))
    @account.entries.create!(name: "Calendar supplies", amount: 90, currency: "USD", date: date, entryable: Transaction.new)

    visit transactions_path(q: { account_ids: [ @account.id ], categories: [ category.name ], start_date: date.beginning_of_month.iso8601 })
    click_link "Calendar", exact: true
    assert_selector "#total-expense", text: "$12.00"
    assert_selector "#transaction-calendar-days time", visible: :visible, count: 29
    assert_no_text "Calendar lunch"
    find("a[aria-label='Next month']").click
    assert_text "March 2024"
    find("a[aria-label='Previous month']").click
    assert_text "February 2024"

    page.current_window.resize_to(1280, 844)
    assert_selector "#transaction-calendar-days time", visible: :visible, count: 1
    page.current_window.resize_to(1024, 844)
    narrow_search = find("#q_search")
    assert_operator narrow_search.native.rect.width, :>=, 64
    narrow_search.click
    assert_selector "#q_search:focus"
    page.current_window.resize_to(390, 844)
    switcher = find("[role=group][aria-label='Transaction view']")
    assert_operator switcher.native.rect.width, :<, switcher.find(:xpath, "..").native.rect.width
    search = find("#transactions-search input[name='q[search]']", visible: :all)
    page.scroll_to(search, align: :center)
    search.set("Calendar").send_keys(:enter)
    assert_current_path(/q%5Bsearch%5D=Calendar/, ignore_query: false)
    assert_selector "#total-expense", text: "$12.00"
    assert_no_selector "#toggle-checkboxes-button"
    page.scroll_to(find("#transaction-calendar-days", visible: :all), align: :center)
    assert_selector "#transaction-calendar-days time", visible: :visible, count: 1
    within "#transaction-calendar-days" do
      find("a:has(time[datetime='2024-02-29'])").click
    end
    within "turbo-frame#drawer" do
      assert_link "Calendar lunch"
      assert_no_text "Calendar supplies"
      assert_text "$12.00"
      click_link "Calendar lunch"
      assert_selector "#header_entry_#{lunch.id}"
      find("button[data-action*='dialog#close']").click
    end
    click_link "Back to this month"
    within "nav[aria-label='Calendar month']" do
      assert_selector "h2", exact_text: I18n.l(@account.family.local_date, format: :month_year)
      assert_no_link "Back to this month"
    end
    page.scroll_to(find("#transaction-search-filters", visible: :all), align: :center)
    assert_selector "#transaction-search-filters", text: category.name
  end

  test "search does not submit draft filters when opened from the search field" do
    date = Date.new(2024, 12, 14)
    add("Calendar receipt one", date, 12)
    add("Calendar receipt two", date, 48, account: accounts(:credit_card))
    visit calendar_transactions_path(month: "2024-12", q: { search: "Calendar receipt" })

    find("#transaction-filters-button").click
    within("#transaction-filters-menu") { click_button "Cancel" }

    find("#q_search").send_keys([ :control, "a" ], "Calendar receipt one")
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      check @account.name
      # Let a pending blur submission fire before we click Apply.
      page.evaluate_async_script("const done = arguments[0]; setTimeout(done, 650)")
      assert_equal({ "search" => "Calendar receipt" },
        Rack::Utils.parse_nested_query(URI.parse(current_url).query).fetch("q"))
    end
    assert_selector "#total-expense", exact_text: "$60.00"
    within("#transaction-filters-menu") { click_button "Apply" }
    assert_selector "#total-expense", exact_text: "$12.00"
    query = Rack::Utils.parse_nested_query(URI.parse(current_url).query).fetch("q")
    assert_equal [ @account.id ], query.fetch("account_ids")
  end

  test "selecting a disabled account shows its posted history" do
    add("Retired account receipt", Date.new(2024, 12, 14), 35)
    @account.disable!
    visit calendar_transactions_path(month: "2024-12", q: { search: "Retired account receipt" })
    assert_selector "#total-transactions", exact_text: "0"

    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      check @account.name
      click_button "Apply"
    end
    assert_selector "#total-transactions", exact_text: "1"
    assert_selector "#total-expense", exact_text: "$35.00"

    visit calendar_transactions_path(month: "2024-12",
      q: { search: "Retired account receipt", account_ids: [ @account.id ], active_accounts_only: true })
    assert_selector "#total-transactions", exact_text: "0"
  end

  test "keyboard navigation keeps focus across the year and focuses the month title when a link disappears" do
    visit calendar_transactions_path(month: "2024-12", q: { search: "Calendar" })
    find("a[aria-label='Next month']").send_keys(:enter)
    assert_selector "h2 time[datetime='2025-01']"
    assert_selector "a[aria-label='Next month']:focus"
    page.send_keys(:enter)
    assert_selector "h2 time[datetime='2025-02']"
    assert_selector "a[aria-label='Next month']:focus"
    find_link("Back to this month").send_keys(:enter)
    assert_selector "h2:focus time[datetime='#{@account.family.local_date.strftime("%Y-%m")}']"

    limit = (@account.family.local_date + 13.months).beginning_of_month
    visit bills_path(view: "calendar", month: limit.prev_month.strftime("%Y-%m"))
    find("a[aria-label='Next month']").send_keys(:enter)
    assert_selector "h2:focus time[datetime='#{limit.strftime("%Y-%m")}']"
    assert_no_selector "a[aria-label='Next month']"
  end

  test "selecting one of two same-named accounts narrows a fresh or legacy calendar filter" do
    other = accounts(:credit_card)
    other.update!(name: @account.name)
    date = Date.new(2024, 12, 14)
    add("Twin account purchase", date, 12)
    add("Twin account purchase", date, 48, account: other)
    filters = { search: "Twin account purchase" }
    visit calendar_transactions_path(month: "2024-12", q: filters)
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      check "#{@account.name} · USD · #{@account.id.first(8)}"
      click_button "Apply"
    end
    assert_selector "#total-transactions", exact_text: "1"
    assert_selector "#total-expense", exact_text: "$12.00"
    assert_selector "#transaction-search-filters", text: @account.id.first(8)

    visit calendar_transactions_path(month: "2024-12", q: filters.merge(accounts: [ @account.name ]))
    assert_selector "#total-expense", exact_text: "$60.00"
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      assert_checked_field "#{@account.name} · USD · #{other.id.first(8)}"
      uncheck "#{@account.name} · USD · #{@account.id.first(8)}"
      click_button "Apply"
    end
    assert_selector "#total-expense", exact_text: "$48.00"
    assert_equal [ other.id ], Rack::Utils.parse_nested_query(URI.parse(current_url).query).fetch("q").fetch("account_ids")

    page.go_back
    assert_selector "#total-expense", exact_text: "$60.00"
    find("#q_search").set("Twin account").send_keys(:enter)
    assert_selector "#transaction-search-filters", text: '"Twin account"'
    assert_selector "#total-expense", exact_text: "$60.00"
  end

  test "dismissing filter edits restores the applied fields before the next search or apply" do
    date = Date.new(2024, 12, 14)
    add("Calendar receipt", date, 1532.48)
    visit calendar_transactions_path(month: "2024-12", q: { account_ids: [ @account.id ], amount_operator: "greater", amount: "50" })
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      uncheck @account.name
      check accounts(:credit_card).name
      click_button "Amount", exact: true
      select "Less than"
      fill_in "q_amount", with: 1
      click_button "Date", exact: true
      find("input[name='q[start_date]']").set(date.next_month)
      click_button "Cancel"
    end
    find("#q_search").set("Calendar receipt").send_keys(:enter)
    assert_selector "#transaction-search-filters", text: "Calendar receipt"
    assert_selector "#total-expense", exact_text: "$1,532.48"
    assert_selector "h2 time[datetime='2024-12']"
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      assert_checked_field @account.name
      assert_unchecked_field accounts(:credit_card).name
      click_button "Amount", exact: true
      assert_field "q_amount_operator", with: "greater"
      assert_field "q_amount", with: "50"
      fill_in "q_amount", with: "2000"
      find_field("q_amount").send_keys(:escape)
    end
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      assert_field "q_amount", with: "50"
      click_button "Apply"
    end
    assert_selector "#total-expense", exact_text: "$1,532.48"
  end

  test "a successful drawer edit updates the calendar and keeps the editor open" do
    date = Date.new(2024, 2, 12)
    entry = add("Calendar cafeteria", date, 16)
    visit calendar_transactions_path(month: "2024-02", q: { search: entry.name })
    assert_selector "#total-expense", exact_text: "$16.00"
    find("#transaction-calendar-days a:has(time[datetime='2024-02-12'])").click
    within("#drawer") { click_link entry.name }
    within "#drawer" do
      find_field("Date").set(date.tomorrow)
      assert_selector "#header_entry_#{entry.id}", text: "February 13"
    end
    assert_selector "#transaction-calendar-days a:has(time[datetime='2024-02-13'])", visible: :all
    assert_no_selector "#transaction-calendar-days a:has(time[datetime='2024-02-12'])", visible: :all
    within "#drawer" do
      name = find("input[name='entry[name]']")
      name.set("Office lunch")
      name.send_keys(:tab)
    end
    assert_selector "#total-transactions", exact_text: "0", visible: :all
    within("#drawer dialog[open]") { find("button[data-action*='dialog#close']").click }
    assert_selector "#total-expense", exact_text: "$0.00"
    assert_no_selector "#transaction-calendar-days a"
    assert_equal "Office lunch", entry.reload.name
  end

  test "an account from a dashboard link can be replaced or cleared in the filter menu" do
    date = Date.new(2024, 2, 12)
    other = accounts(:credit_card)
    add("Calendar audit A", date, 16)
    add("Calendar audit B", date, 57, account: other)
    visit transactions_path(q: { start_date: date.iso8601, search: "Calendar audit", account_ids: [ @account.id ] })
    click_link "Calendar", exact: true
    assert_selector "h2", exact_text: "February 2024"
    assert_selector "#total-expense", exact_text: "$16.00"
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      assert_checked_field @account.name
      uncheck @account.name
      check other.name
      click_button "Apply"
    end
    assert_selector "#total-expense", exact_text: "$57.00"
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      uncheck other.name
      click_button "Apply"
    end
    assert_selector "#total-expense", exact_text: "$73.00"
  end

  test "removing the active tag in the drawer refreshes the filtered month" do
    entry = add("Calendar tagged lunch", Date.new(2024, 2, 12), 16)
    tag = tags(:one)
    entry.transaction.tags << tag
    visit calendar_transactions_path(month: "2024-02", q: { search: entry.name, tags: [ tag.name ] })
    assert_selector "#total-expense", exact_text: "$16.00"
    find("#transaction-calendar-days a:has(time[datetime='2024-02-12'])").click
    within("#drawer") { click_link entry.name }
    within "#drawer" do
      find("summary", text: /\Adetails\z/i).click
      find("[data-tag-select-target='button']").click
      find("[role='option'][data-tag-id='#{tag.id}']").click
    end
    assert_selector "#total-transactions", exact_text: "0", visible: :all
    assert_empty entry.transaction.reload.tags
  end

  test "a tag save finishing after a different day opens refreshes only the calendar" do
    first = add("Calendar tagged lunch", Date.new(2024, 2, 12), 16)
    second = add("Calendar tagged dinner", first.date.tomorrow, 12)
    tag = tags(:one)
    [ first, second ].each { |entry| entry.transaction.tags << tag }
    visit calendar_transactions_path(month: "2024-02", q: { search: "Calendar tagged", tags: [ tag.name ] })
    assert_selector "#total-expense", exact_text: "$28.00"
    find("#transaction-calendar-days a:has(time[datetime='2024-02-12'])").click
    within("#drawer") { click_link first.name }
    page.execute_script(<<~JS)
      const fetch = window.fetch.bind(window);
      window.fetch = async (...args) => {
        const response = await fetch(...args);
        if (args[1]?.method === "PATCH" && new URL(response.url).pathname.endsWith("/tags")) {
          await new Promise(resolve => {
            window.releaseTagResponse = resolve;
            document.documentElement.dataset.tagResponseHeld = "true";
          });
        }
        return response;
      };
    JS
    within "#drawer" do
      find("summary", text: /\Adetails\z/i).click
      find("[data-tag-select-target='button']").click
      find("[role='option'][data-tag-id='#{tag.id}']").click
    end
    assert_selector "html[data-tag-response-held]"
    within("#drawer dialog[open]") { find("button[data-action*='dialog#close']").click }
    find("#transaction-calendar-days a:has(time[datetime='2024-02-13'])").click
    assert_selector "#drawer dialog[open]", text: second.name
    page.execute_script("window.releaseTagResponse()")
    assert_selector "#total-expense", exact_text: "$12.00"
    assert_selector "#drawer dialog[open]", text: second.name
    assert_empty first.transaction.reload.tags
  end

  test "applying a legacy account filter keeps its intersection until the account selection changes" do
    date = Date.new(2024, 2, 12)
    other = accounts(:credit_card)
    add("Legacy filter", date, 16)
    add("Legacy filter", date, 57, account: other)
    visit calendar_transactions_path(month: "2024-02", q: { search: "Legacy", account_ids: [ @account.id ], accounts: [ other.name ] })
    assert_selector "#total-expense", exact_text: "$0.00"

    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      assert_unchecked_field @account.name
      assert_unchecked_field other.name
    end
    find("#transactions-search input[name='q[search]']").set("Legacy filter").send_keys(:enter)
    assert_current_path(/q%5Bsearch%5D=Legacy(?:\+|%20)filter/, ignore_query: false)
    assert_selector "#total-expense", exact_text: "$0.00"

    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      check other.name
      click_button "Apply"
    end
    assert_selector "#total-expense", exact_text: "$57.00"
  end

  test "editing a date range brings it into view and a list round trip remembers the browsed month" do
    march = Date.new(2024, 3, 12)
    add("Calendar range March", march, 20)
    add("Calendar range April", march.next_month, 30)
    visit calendar_transactions_path(month: "2024-02", q: { search: "Calendar range" })
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      click_button "Date", exact: true
      find("input[name='q[start_date]']").set(march.beginning_of_month)
      find("input[name='q[end_date]']").set(march.next_month.end_of_month)
      click_button "Apply"
    end
    assert_selector "h2", exact_text: "March 2024"
    assert_selector "#total-expense", exact_text: "$20.00"

    find("a[aria-label='Next month']").click
    assert_selector "h2", exact_text: "April 2024"
    click_link "List", exact: true
    assert_selector "#total-expense", exact_text: "$50.00"
    click_link "Calendar", exact: true
    assert_selector "h2", exact_text: "April 2024"
    assert_selector "#total-expense", exact_text: "$30.00"
  end

  test "an earlier end date selects its month and other filter edits keep an explicitly browsed month" do
    date = Date.new(2024, 3, 12)
    add("March calendar payment", date, 20)
    visit calendar_transactions_path(month: "2024-05", q: { search: "March calendar" })
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      click_button "Date", exact: true
      find("input[name='q[end_date]']").set(date.end_of_month)
      click_button "Apply"
    end
    assert_selector "h2", exact_text: "March 2024"
    assert_selector "#total-expense", exact_text: "$20.00"

    find("a[aria-label='Next month']").click
    assert_selector "h2", exact_text: "April 2024"
    find("#q_search").send_keys([ :control, "a" ], "payment", :enter)
    assert_current_path(/q%5Bsearch%5D=payment/, ignore_query: false)
    assert_selector "h2", exact_text: "April 2024"
    assert_selector "#total-expense", exact_text: "$0.00"
  end

  test "a one-sided transfer editor shows the saved date on rejection and clears the error on correction" do
    transfer = transfers(:one)
    transfer.confirm!
    debit = transfer.outflow_transaction.entry
    date = transfer.inflow_transaction.entry.date
    account_shares(:credit_card_shared_with_member).destroy!
    visit calendar_transactions_path(month: debit.date.strftime("%Y-%m"), q: { account_ids: [ debit.account_id ], search: debit.name })
    find("#transaction-calendar-days a:has(time[datetime='#{debit.date.iso8601}'])").click
    within("#drawer") { click_link debit.name }
    within "#drawer" do
      find_field("Date").set(date - 31)
      assert_selector "[role=alert]", text: "within 30 days"
      assert_selector "#header_entry_#{debit.id}", text: I18n.l(debit.date, format: :long)
      assert_field "Date", with: debit.date.iso8601
      name = find_field("Name")
      name.set("Renamed transfer leg")
      name.send_keys(:tab)
      assert_no_selector "[role=alert]", text: "within 30 days"
      assert_field "Date", with: debit.date.iso8601
      find_field("Date").set(date - 30)
      assert_no_selector "[role=alert]", text: "within 30 days"
      assert_selector "#header_entry_#{debit.id}", text: I18n.l(date - 30, format: :long)
    end
    assert_equal date - 30, debit.reload.date
  end

  private
    def add(name, date, amount, account: @account)
      account.entries.create!(name: name, date: date, amount: amount, currency: "USD", entryable: Transaction.new)
    end
end
