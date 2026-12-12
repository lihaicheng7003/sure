require "test_helper"

class Transaction::CalendarTest < ActiveSupport::TestCase
  setup do
    travel_to Time.zone.local(2025, 4, 18, 12)
    @family = families(:dylan_family)
    @account = @family.accounts.create!(owner: users(:family_admin), name: "Calendar cash", accountable: Depository.new, balance: 0, currency: "USD")
    @date = Date.new(2025, 4, 4)
  end

  test "posted daily amounts reconcile with the list across splits, transfers and dated exchange rates" do
    ExchangeRate.where(from_currency: %w[GBP INR], to_currency: "USD").delete_all
    ExchangeRate.create!(from_currency: "GBP", to_currency: "USD", date: @date, rate: 1.25)
    ExchangeRate.create!(from_currency: "GBP", to_currency: "USD", date: @date.tomorrow, rate: 1.5)
    add(80).split!([ { name: "Groceries", amount: 30 }, { name: "Supplies", amount: 50 } ])
    add(-20, currency: "GBP")
    add(10, currency: "GBP", date: @date.tomorrow)
    add(100, kind: "funds_movement")
    add(300, currency: "INR")
    add(900, extra: { "plaid" => { "pending" => true } })
    add(500, date: Date.tomorrow)
    add(700, date: @date.prev_month)

    search = Transaction::Search.new(@family, accessible_account_ids: [ @account.id ])
    calendar = Transaction::Calendar.new(search)
    assert_equal [ @date, @date.tomorrow ], calendar.days.keys.sort
    first = calendar.days.fetch(@date)
    assert_equal [ 5, 25, 80, 100 ], [ first.count, first.income_money.amount, first.expense_money.amount, first.transfer_outflow_money.amount ]
    assert_equal 15, calendar.days.fetch(@date.tomorrow).expense_money.amount
    assert_equal [ "INR" ], calendar.missing_currencies
    assert_equal [ "INR" ], calendar.missing_currencies_on(@date)
    assert_empty calendar.missing_currencies_on(@date.tomorrow)
    list = Transaction::Search.new(@family, accessible_account_ids: [ @account.id ],
      filters: { start_date: @date.beginning_of_month.iso8601, end_date: Date.current.iso8601, status: [ "confirmed" ] })
    assert_equal list.totals, calendar.totals
    assert_equal first.count, search.posted_transactions_on(@date).count
  end

  test "list and calendar include posted amounts that merchant reporting excludes" do
    add(100)
    add(20).update!(excluded: true)
    args = { accessible_account_ids: [ @account.id ] }
    ledger = Transaction::Search.new(@family, **args, include_excluded_amounts: true)
    reporting = Transaction::Search.new(@family, **args)
    calendar = Transaction::Calendar.new(ledger)
    assert_not_equal ledger.cache_key_base, reporting.cache_key_base
    assert_equal 120, ledger.totals.expense_money.amount
    assert_equal ledger.totals, calendar.days.fetch(@date)
    assert_equal ledger.totals, calendar.totals
    assert_equal 100, reporting.totals.expense_money.amount
    assert_equal 1, reporting.totals.expense_count
    assert_equal 2, ledger.totals.expense_count
  end

  test "FX is rounded just once in the monthly total and any displayed rounding difference is disclosed" do
    ExchangeRate.create!(from_currency: "SGD", to_currency: "USD", date: @date, rate: 0.755)
    [ @date, @date.tomorrow ].each { |date| add(1, date: date, currency: "SGD") }
    calendar = Transaction::Calendar.new(Transaction::Search.new(@family, accessible_account_ids: [ @account.id ]))
    assert_equal "$1.51", calendar.totals.expense_money.format
    assert_equal "$0.76", calendar.days.fetch(@date).expense_money.format
    assert_equal [ [ :expenses, Money.new(-0.01, "USD") ] ], calendar.rounding_differences(transfers: false)
  end

  test "tax advantaged rows count and open without changing the income expense or missing currency totals" do
    ira = @family.accounts.create!(name: "Calendar retirement", accountable: Investment.new(subtype: "roth_ira"), balance: 0, currency: "USD")
    add(200, account: ira, currency: "INR")
    add(15)
    add(100, date: @date.tomorrow, account: ira)
    search = Transaction::Search.new(@family, accessible_account_ids: [ @account.id, ira.id ])
    calendar = Transaction::Calendar.new(search, month: "2025-04")
    assert_equal [ 2, 1 ], [ calendar.days.fetch(@date).count, calendar.days.fetch(@date.tomorrow).count ]
    assert_equal 15, calendar.totals.expense_money.amount
    assert_empty calendar.missing_currencies
    assert_equal 1, search.posted_transactions_on(@date.tomorrow).count
  end

  test "empty months and invalid dates fall back safely and respect an existing date range" do
    search = Transaction::Search.new(@family, accessible_account_ids: [], filters: { end_date: "2024-02-29" })
    calendar = Transaction::Calendar.new(search, month: "2025-13")
    assert_equal Date.new(2024, 2, 1), calendar.month
    assert_equal 35, calendar.grid_dates.count
    assert_empty calendar.days
    assert_equal 0, calendar.totals.income_money.amount
    assert_nil Transaction::Calendar.date("2025-02-29")
    assert_nil Transaction::Calendar.date("0000-01-01")
  end

  private
    def add(amount, date: @date, account: @account, currency: "USD", kind: "standard", extra: {})
      account.entries.create!(name: "Movement", date: date, amount: amount, currency: currency, entryable: Transaction.new(kind: kind, extra: extra))
    end
end
