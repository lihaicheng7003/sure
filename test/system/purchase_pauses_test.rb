require "application_system_test_case"

class PurchasePausesTest < ApplicationSystemTestCase
  include EntriesTestHelper

  test "correct an estimate in privacy mode, review it in Chinese and withdraw the reward after buying" do
    user = users(:family_admin)
    user.update!(locale: "zh-CN", preferences: user.preferences.to_h.merge("preview_features_enabled" => true))

    travel_to(4.days.ago) do
      sign_in user
      visit root_path
      first("button[data-privacy-mode-target='toggle']", visible: true).click
      assert_selector "html.privacy-mode", visible: :all
      click_link "我想买"
      fill_in "想买什么", with: "通勤耳机"
      fill_in "预计到手价", with: "6990"
      fill_in "当时为什么想买", with: "通勤时听音乐"
      assert_match(/blur\(/, page.evaluate_script("getComputedStyle(arguments[0]).filter", find_field("预计到手价")))
      click_button "开始冷静期"
      assert_selector "h1", text: "通勤耳机"
      assert_no_match(/699/, find("p[title*='已记下']").text)
      click_link "更正预计价格"
      fill_in "预计到手价", with: "699"
      click_button "保存更正后的价格"
      assert_selector "dd", text: /699/
      assert_text "通勤时听音乐"
      assert_no_button "放弃购买"
    end

    visit root_path
    click_link "有 1 件待复核"
    click_link "通勤耳机"
    assert_text "手头有能替代它的东西吗？"
    click_button "放弃购买"
    assert_text "已放弃"
    assert_no_match(/699/, find("p[title*='主动放弃']").text)
    visit root_path
    reward = find(:link, href: purchase_pauses_path(filter: :month))
    assert_includes reward.text, "本月主动放弃 1 笔消费"
    assert_includes reward.text, "699"
    reward.click
    click_link "通勤耳机"
    click_button "我已购买"
    assert_text "已购买"
    click_link "关联已有支出"
    fill_in "流水名称", with: "无匹配的测试流水"
    click_button "搜索"
    assert_text "没有找到符合条件的已入账支出"
    fill_in "流水名称", with: entries(:transaction).name
    click_button "搜索"
    assert_selector "td.privacy-sensitive", exact_text: entries(:transaction).name
    assert_match(/blur\(/, page.evaluate_script("getComputedStyle(arguments[0]).filter", find_field("流水名称")))
    assert_current_path expenses_purchase_pause_path(user.purchase_pauses.sole)
    click_button "关联这笔支出"
    assert_link entries(:transaction).name, href: transaction_path(entries(:transaction))
    click_link "更换关联的流水"
    click_link "通勤耳机"
    click_link entries(:transaction).name
    assert_selector "dialog[open] ##{dom_id(entries(:transaction), :header)}"
    visit root_path
    assert_link "本月主动放弃 0 笔消费"
  end

  test "bitcoin capture keeps surplus digits for correction and accepts a single satoshi" do
    user = users(:family_admin)
    user.family.update!(currency: "BTC")
    user.update!(preferences: user.preferences.merge("preview_features_enabled" => true))
    sign_in user
    visit new_purchase_pause_path
    fill_in "Item", with: "Book"
    price = find_field("Expected checkout price")
    price.set("0.00123456789")
    click_button "Start cooling-off period"
    assert_equal "0.00123456789", price.value
    assert_equal false, page.evaluate_script("arguments[0].checkValidity()", price)
    assert_empty user.purchase_pauses
    price.set("0.00000001")
    click_button "Start cooling-off period"
    assert_selector "h1", text: "Book"
    assert_equal BigDecimal("0.00000001"), user.purchase_pauses.reload.sole.estimated_amount
  end

  test "changing currency applies its precision immediately and returning to it preserves an exact price" do
    user = users(:family_admin)
    user.family.update!(currency: "JPY")
    user.update!(preferences: user.preferences.merge("preview_features_enabled" => true))
    sign_in user
    visit new_purchase_pause_path
    fill_in "Item", with: "Pen"
    # A stalled format request must never make a new keystroke use the old currency.
    page.execute_script(<<~JS)
      const fetch = window.fetch.bind(window);
      window.fetch = (...args) => new URL(args[0].url || args[0], location.href).pathname.startsWith("/currencies/")
        ? new Promise(() => {}) : fetch(...args);
    JS
    currency = find("select[name='purchase_pause[currency]']")
    price = find_field("Expected checkout price")
    currency.select("KWD")
    price.send_keys("1.234", :tab)
    assert_equal "1.234", price.value
    currency.select("JPY")
    assert_selector "input[name='purchase_pause[estimated_amount]']:invalid"
    currency.select("KWD")
    assert_selector "input[name='purchase_pause[estimated_amount]']:valid"
    assert_equal "1.234", price.value
    click_button "Start cooling-off period"
    assert_selector "h1", text: "Pen"
    pause = user.purchase_pauses.sole
    assert_equal [ "KWD", BigDecimal("1.234") ], pause.values_at(:currency, :estimated_amount)
    travel_to(pause.review_on.noon) do
      visit purchase_pause_path(pause)
      click_button "I'll pass"
      assert_text(/decided against it/i)
      assert_equal [ Money.new(BigDecimal("1.234"), "KWD") ], user.purchase_pauses.review_summary[:amounts]
    end
  end

  test "the full stored price range can be edited and pasted without losing digits" do
    user = users(:family_admin)
    user.update!(preferences: user.preferences.merge("preview_features_enabled" => true))
    pause = user.purchase_pauses.create!(name: "Price range", currency: "CNY", estimated_amount: "100000000000000")
    sign_in user
    visit edit_purchase_pause_path(pause)
    assert_selector "input[name='purchase_pause[estimated_amount]']:valid"
    click_button "Save corrected price"
    assert_selector "h1", text: pause.name
    assert_equal [ "CNY", 100_000_000_000_000 ], pause.reload.values_at(:currency, :estimated_amount)
    visit edit_purchase_pause_path(pause)
    find("select[name='purchase_pause[currency]']").select("BTC")
    price = find_field("Expected checkout price")
    price.set("1000000000000000")
    assert_selector "input[name='purchase_pause[estimated_amount]']:invalid"
    paste_amount(price, "999,999,999,999,999.99999999")
    assert_equal "999999999999999.99999999", price.value
    price.set("999999999999999.99999998+0.00000001")
    price.send_keys(:tab)
    assert_equal "999999999999999.99999999", price.value
    click_button "Save corrected price"
    assert_selector "h1", text: pause.name
    assert_equal PurchasePause::MAX_ESTIMATE, pause.reload.estimated_amount
    visit edit_purchase_pause_path(pause)
    assert_equal PurchasePause::MAX_ESTIMATE.to_s("F"), find_field("Expected checkout price").value
    assert_selector "input[name='purchase_pause[estimated_amount]']:valid"
  end

  test "pasting a localized price from the detail page preserves three decimals after a currency switch" do
    user = users(:family_admin)
    user.update!(locale: "de", preferences: user.preferences.merge("preview_features_enabled" => true))
    pause = user.purchase_pauses.create!(name: "Ticket", currency: "KWD", estimated_amount: "1.234")
    sign_in user
    visit purchase_pause_path(pause)
    displayed_price = find("dd", text: /1,234.*KWD/).text[/\d[\d.,]*/]
    visit edit_purchase_pause_path(pause)
    assert_field "purchase_pause_estimated_amount", with: displayed_price
    price = find_field("purchase_pause_estimated_amount")
    price.set("")
    currency = find("select[name='purchase_pause[currency]']")
    currency.select("USD")
    currency.select("KWD")
    paste_amount(price, displayed_price)
    assert_equal displayed_price, price.value
    find("form[action*='correct_estimate'] [type='submit']").click
    assert_selector "dd", text: /1,234.*KWD/
    assert_equal BigDecimal("1.234"), pause.reload.estimated_amount
  end

  test "opening and submitting a historical fractional yen price requires an explicit correction" do
    user = users(:family_admin)
    user.update!(preferences: user.preferences.merge("preview_features_enabled" => true))
    pause = user.purchase_pauses.create!(name: "Ticket", currency: "JPY", estimated_amount: 1)
    pause.update_column(:estimated_amount, BigDecimal("1.234"))
    sign_in user
    visit purchase_pause_path(pause)
    assert_selector "dd", text: /1\.234.*JPY/
    visit edit_purchase_pause_path(pause)
    assert_selector "#purchase_pause_estimated_amount:invalid"
    click_button "Save corrected price"
    assert_current_path edit_purchase_pause_path(pause)
    assert_field "Expected checkout price", with: "1.234"
    assert_equal BigDecimal("1.234"), pause.reload.estimated_amount
    fill_in "Expected checkout price", with: "120"
    click_button "Save corrected price"
    assert_selector "h1", text: pause.name
    assert_equal 120, pause.reload.estimated_amount
  end

  test "a correction on a stale tab keeps the draft and requires confirmation of the saved price" do
    user = users(:family_admin)
    user.update!(preferences: user.preferences.merge("preview_features_enabled" => true))
    pause = user.purchase_pauses.create!(name: "Headphones", estimated_amount: 6990, currency: "CNY")
    sign_in user
    visit edit_purchase_pause_path(pause)
    fill_in "Expected checkout price", with: "699"
    other = open_new_window
    within_window(other) do
      visit purchase_pause_path(pause)
      find("summary", text: /give it more time/i).click
      find_field("Next review date").set(Date.current + 8)
      click_button "Set review date"
      assert_selector "dd", text: I18n.l(Date.current + 8, format: :long)
    end
    click_button "Save corrected price"
    assert_selector "[role='alert'] .privacy-sensitive", text: /6,990.*CNY/
    assert_equal 699, BigDecimal(find_field("Expected checkout price").value)
    assert_equal 6990, pause.reload.estimated_amount
    click_button "Confirm my corrected price"
    assert_selector "h1", text: pause.name
    assert_equal [ 699, Date.current + 8 ], pause.reload.values_at(:estimated_amount, :review_on)
  ensure
    other&.close
  end

  test "paging a private expense search retains its results and keeps a clean address" do
    user = users(:family_admin)
    user.update!(preferences: user.preferences.merge("preview_features_enabled" => true))
    pause = user.purchase_pauses.create!(name: "Book", currency: "USD", estimated_amount: 19)
    assert pause.review("purchase", version: pause.lock_version)
    11.times { |i| create_transaction(name: "Stationery #{i}", date: Date.current - i) }
    12.times { |i| create_transaction(name: "Office chair #{i}", date: Date.current - i) }
    sign_in user
    visit expenses_purchase_pause_path(pause, q: "Stationery")
    assert_current_path expenses_purchase_pause_path(pause)
    assert_field "Expense name", with: "Stationery"
    assert_selector "td", text: /Stationery/, count: 10
    fill_in "Expense name", with: "Office chair"
    within("turbo-frame[id^='expense_results']") do
      assert_selector "td", text: /Stationery/, count: 10
      find("nav button[name='page']", exact_text: "2").click
      assert_selector "td", exact_text: "Stationery 10"
      assert_selector "td", text: /Stationery/, count: 1
      find("select[name='per_page']").select("20")
      assert_selector "td", text: /Stationery/, count: 11
    end
    assert_current_path expenses_purchase_pause_path(pause)
    assert_field "Expense name", with: "Office chair"
    click_button "Search"
    assert_selector "td", text: /Office chair/, count: 12
    assert_no_selector "td", text: /Stationery/
  end

  test "searching an expense after another tab reopens the purchase returns to its current details" do
    user = users(:family_admin)
    user.update!(preferences: user.preferences.merge("preview_features_enabled" => true))
    pause = user.purchase_pauses.create!(name: "Book", currency: "USD", estimated_amount: 19)
    assert pause.review("purchase", version: pause.lock_version)
    sign_in user
    visit expenses_purchase_pause_path(pause)
    assert_field "Expense name"
    other = open_new_window
    within_window(other) do
      visit purchase_pause_path(pause)
      find("summary", text: /return to cooling off/i).click
      click_button "Set review date"
      assert_link "Correct estimated price"
    end
    fill_in "Expense name", with: "Stationery"
    click_button "Search"
    assert_current_path purchase_pause_path(pause)
    assert_link "Correct estimated price"
    assert_text "You can link an expense after marking this item as purchased."
    assert_no_field "Expense name"
  ensure
    other&.close
  end

  test "postponing on a phone keeps the original price and moves the review reminder" do
    user = users(:family_admin)
    user.update!(preferences: user.preferences.to_h.merge("preview_features_enabled" => true))
    pause = travel_to(4.days.ago) { user.purchase_pauses.create!(name: "Commuter bag", estimated_amount: 49, currency: "USD") }
    sign_in user
    page.current_window.resize_to(390, 844)
    visit purchase_pause_path(pause)
    find("summary", text: /give it more time/i).click
    next_date = Date.current + 5
    find_field("Next review date").set(next_date)
    click_button "Set review date"
    assert_selector "dd", text: I18n.l(next_date, format: :long)
    assert_no_button "I'll pass"
    assert_equal [ next_date, 49, nil ], pause.reload.values_at(:review_on, :estimated_amount, :declined_on)
    visit root_path
    assert_link "0 items ready to review"
  end

  private
    def paste_amount(field, text)
      page.execute_script(<<~JS, field, text)
        const clipboard = new DataTransfer();
        clipboard.setData("text/plain", arguments[1]);
        arguments[0].dispatchEvent(new ClipboardEvent("paste", { clipboardData: clipboard, bubbles: true, cancelable: true }));
      JS
    end
end
