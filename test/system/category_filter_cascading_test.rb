require "application_system_test_case"

class CategoryFilterCascadingTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)

    Entry.delete_all # clean slate

    @parent = categories(:food_and_drink)
    @child_one = categories(:subcategory) # "Restaurants"
    @child_two = @user.family.categories.create!(name: "Groceries", parent: @parent, color: "#4da568", lucide_icon: "shopping-bag")

    @child_one_transaction = create_transaction("restaurant purchase", 2.days.ago.to_date, 50, category: @child_one)
    @child_two_transaction = create_transaction("grocery run", 1.day.ago.to_date, 30, category: @child_two)

    visit transactions_url
  end

  test "checking a parent category checks all its subcategories" do
    find("#transaction-filters-button").click

    within "#transaction-filters-menu" do
      click_button "Category"
      check(@parent.name)

      assert find_field(@child_one.name).checked?
      assert find_field(@child_two.name).checked?
    end
  end

  test "unchecking one subcategory unchecks the parent and excludes only that subcategory from the filter" do
    find("#transaction-filters-button").click

    within "#transaction-filters-menu" do
      click_button "Category"
      check(@parent.name)
      uncheck(@child_one.name)

      assert_not find_field(@parent.name).checked?
      assert find_field(@child_two.name).checked?

      click_button "Apply"
    end

    # Only the still-checked subcategory's transaction should show — the
    # deselected child must not sneak back in via the parent match.
    assert_selector "#" + dom_id(@child_two_transaction)
    assert_no_selector "#" + dom_id(@child_one_transaction)
  end

  test "re-checking all subcategories re-checks the parent" do
    find("#transaction-filters-button").click

    within "#transaction-filters-menu" do
      click_button "Category"
      check(@parent.name)
      uncheck(@child_one.name)
      check(@child_one.name)

      assert find_field(@parent.name).checked?

      click_button "Apply"
    end

    assert_selector "#" + dom_id(@child_one_transaction)
    assert_selector "#" + dom_id(@child_two_transaction)
  end

  test "reopening a parent-only filter from the URL keeps it checked and active on Apply" do
    visit transactions_url(q: { categories: [ @parent.name ] })

    assert_selector "#" + dom_id(@child_one_transaction)
    assert_selector "#" + dom_id(@child_two_transaction)

    find("#transaction-filters-button").click

    within "#transaction-filters-menu" do
      click_button "Category"

      assert find_field(@parent.name).checked?
      assert find_field(@child_one.name).checked?
      assert find_field(@child_two.name).checked?

      click_button "Apply"
    end

    assert_selector "#" + dom_id(@child_one_transaction)
    assert_selector "#" + dom_id(@child_two_transaction)
  end

  test "dismissing a draft restores a partially selected category and its children" do
    visit transactions_url(q: { categories: [ @child_one.name ] })
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      click_button "Category"
      check @child_two.name
      assert_checked_field @parent.name
    end
    find("main h1").click
    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      assert_checked_field @child_one.name
      assert_unchecked_field @child_two.name
      assert_selector "input:indeterminate", id: find_field(@parent.name)[:id]
      click_button "Apply"
    end
    assert_selector "#" + dom_id(@child_one_transaction)
    assert_no_selector "#" + dom_id(@child_two_transaction)
  end

  test "searching after cancel preserves a child-only query even when all children were selected" do
    parent_transaction = create_transaction("category purchase", Date.current, 90, category: @parent)
    visit transactions_url(q: { categories: [ @child_one.name, @child_two.name ] })

    find("#transaction-filters-button").click
    within "#transaction-filters-menu" do
      click_button "Category"
      assert_unchecked_field @parent.name
      click_button "Cancel"
    end
    find("#q_search").set("purchase").send_keys(:enter)
    assert_current_path(/q%5Bsearch%5D=purchase/, ignore_query: false)
    assert_selector "#" + dom_id(@child_one_transaction)
    assert_no_selector "#" + dom_id(parent_transaction)
    query = Rack::Utils.parse_nested_query(URI.parse(current_url).query).fetch("q")
    assert_equal [ @child_one.name, @child_two.name ].sort, query.fetch("categories").sort
    assert_equal "purchase", query.fetch("search")
  end

  private

    def create_transaction(name, date, amount, category:)
      accounts(:depository).entries.create! \
        name: name,
        date: date,
        amount: amount,
        currency: "USD",
        entryable: Transaction.new(category: category)
    end
end
