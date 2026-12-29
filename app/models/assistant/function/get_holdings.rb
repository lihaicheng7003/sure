class Assistant::Function::GetHoldings < Assistant::Function
  SUPPORTED_ACCOUNT_TYPES = %w[Investment Crypto].freeze

  class << self
    def default_page_size
      50
    end

    def name
      "get_holdings"
    end

    def description
      <<~INSTRUCTIONS
        Search current Investment and Crypto holdings by account name or ticker. Amounts are in each holding's currency.
        account_weight (also returned as weight) is its percent of its account. portfolio_weight is its percent
        of all matching holdings across every page, excluding cash, converted to the family currency.
        total_value sums the convertible holdings. If total_value_complete is false, report it as a subtotal,
        name the unconverted_currencies and do not infer portfolio percentages.
        Lots are oldest first; an opening lot predates recorded trades. Null lots do not reconcile to the holding.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [ "page" ],
      properties: {
        page: {
          type: "integer",
          minimum: 1,
          description: "Page number"
        },
        page_size: { type: "integer", minimum: 1, maximum: MAX_PAGE_SIZE, description: "Holdings per page (default 50)" },
        accounts: {
          type: "array",
          description: "Exact Investment or Crypto account names from get_accounts. Omit for all accessible portfolios.",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        securities: {
          type: "array",
          description: "Exact security ticker symbols. Omit to list all matching positions.",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        }
      }
    )
  end

  def call(params = {})
    holdings = build_holdings_query(params).includes(:security, :account).to_a

    rates = ExchangeRate.rates_for(holdings.map(&:currency), to: family.currency, date: Date.current)
    family_amounts = holdings.index_with do |holding|
      next 0.to_d if holding.amount.zero?

      rate = rates[holding.currency]
      holding.amount * rate if rate
    end
    unconverted_currencies = holdings.filter_map { |holding| holding.currency unless family_amounts[holding] }.uniq.sort
    total_value = family_amounts.values.compact.sum

    ordered_holdings = holdings.sort_by do |holding|
      value = family_amounts[holding]
      [ value.nil? ? 1 : 0, -value.to_d, holding.id ]
    end
    pagy = Pagy.new(count: ordered_holdings.size, page: resolved_page(params), limit: resolved_page_size(params))
    paginated_holdings = ordered_holdings[pagy.offset, pagy.limit] || []

    open_lots = Holding.open_lots_for(paginated_holdings)
    Holding.preload_avg_costs(paginated_holdings, open_lots: open_lots)

    normalized_holdings = paginated_holdings.map do |holding|
      account_weight = holding.weight(unconvertible: nil)&.round(2)
      portfolio_weight = (100 * family_amounts.fetch(holding) / total_value).round(2) if unconverted_currencies.empty? && !total_value.zero?
      {
        ticker: holding.ticker,
        name: holding.name,
        quantity: holding.qty.to_f,
        price: holding.price.to_f,
        currency: holding.currency,
        amount: holding.amount.to_f,
        formatted_amount: holding.amount_money.format,
        weight: account_weight,
        account_weight: account_weight&.to_f,
        portfolio_weight: portfolio_weight&.to_f,
        family_currency_amount: family_amounts[holding]&.to_f,
        average_cost: holding.avg_cost&.to_f,
        formatted_average_cost: holding.avg_cost&.format,
        lots: open_lots[holding.id]&.map { |lot| normalized_lot(lot) },
        account: holding.account.name,
        date: holding.date
      }
    end

    {
      holdings: normalized_holdings,
      total_results: pagy.count,
      page: pagy.page,
      page_size: pagy.limit,
      total_pages: pagy.pages,
      total_value: Money.new(total_value, family.currency).format,
      family_currency: family.currency,
      total_value_complete: unconverted_currencies.empty?,
      unconverted_currencies: unconverted_currencies
    }.merge(left_out_currencies(unconverted_currencies))
  end

  private
    # One open lot of a position: the opening lot (units held before the first
    # trade) has no acquisition date and, unless the user set one, no cost.
    def normalized_lot(lot)
      unit_cost = lot.unit_cost && Money.new(lot.unit_cost, lot.currency)
      {
        opening: lot.opening?,
        acquired_on: lot.acquired_on,
        quantity: lot.qty.to_f,
        unit_cost: unit_cost&.amount&.to_f,
        currency: lot.currency,
        formatted_unit_cost: unit_cost&.format,
        manual_cost: lot.manual_cost?
      }
    end

    def build_holdings_query(params)
      accounts = investment_accounts

      if params["accounts"].present?
        accounts = accounts.where(name: params["accounts"])
      end

      # The rows each account's Holdings tab shows, so the quantity and average
      # cost match it. On a provider-linked account these are the provider rows
      # on the latest snapshot date. The newest row there can be a calculated
      # one dated today, whose cost basis covers only the imported trades.
      holdings = Holding.where(id: accounts.flat_map { |account| account.current_holdings.ids })

      if params["securities"].present?
        holdings = holdings.joins(:security).where(securities: { ticker: params["securities"] })
      end

      holdings
    end

    def investment_accounts
      user.accessible_accounts.visible.where(accountable_type: SUPPORTED_ACCOUNT_TYPES)
    end
end
