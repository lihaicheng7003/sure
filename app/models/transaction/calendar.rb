class Transaction::Calendar
  attr_reader :month, :days, :totals, :missing_currencies

  def initialize(search, month: nil)
    @month = (self.class.date("#{month}-01") || self.class.date(search.start_date) ||
      self.class.date(search.end_date) || Date.current).beginning_of_month
    currency = search.family.currency
    rows = search.posted_totals_by_day(@month.all_month).to_a
    @days = rows.group_by(&:posted_on).transform_values do |groups|
      Transaction::Search::Totals.from_row(groups.find { |row| !row.count_only }, currency, count: groups.sum(&:transactions_count))
    end

    @currencies_by_day = rows.reject(&:count_only).to_h { |row| [ row.posted_on, row.currencies ] }
    @missing_currencies = ExchangeRate.currencies_without_rate(@currencies_by_day.values.flatten.uniq, to: currency).sort
    zero = Money.new(0, currency)
    values = @days.values
    @totals = Transaction::Search::Totals.new(values.sum(&:count), 0,
      values.sum(zero, &:income_money), values.sum(zero, &:expense_money),
      values.sum(zero, &:transfer_inflow_money), values.sum(zero, &:transfer_outflow_money),
      values.sum(&:transfer_count), values.sum(&:expense_count))
  end

  def grid_dates
    month.beginning_of_week(:sunday)..month.end_of_month.end_of_week(:sunday)
  end

  def missing_currencies_on(date)
    @currencies_by_day.fetch(date, []) & missing_currencies
  end

  # The list rounds once for the whole period. Report any difference from
  # adding the individually formatted days without adjusting an actual day.
  def rounding_differences(transfers:)
    fields = transfers ? { inflow: :transfer_inflow_money, outflow: :transfer_outflow_money } : { income: :income_money, expenses: :expense_money }
    fields.filter_map do |label, field|
      total = totals.public_send(field).for_display
      difference = total - Money.new(days.values.sum { |day| day.public_send(field).for_display.amount }, total.currency)
      [ label, difference ] unless difference.zero?
    end
  end

  def self.date(value)
    return unless value.is_a?(String) && value.match?(/\A(?!0000)\d{4}-\d{2}-\d{2}\z/)
    Date.iso8601(value)
  rescue Date::Error
    nil
  end
end
