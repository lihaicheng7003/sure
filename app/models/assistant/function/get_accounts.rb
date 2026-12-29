class Assistant::Function::GetAccounts < Assistant::Function
  class << self
    def name
      "get_accounts"
    end

    def description
      <<~INSTRUCTIONS
        List current balances and IDs for account_ids filters. Request
        include_balance_series only for history. Missing terms mean unknown.

        Loans: interest_rate applies on as_of_date. base_interest_rate is the
        original rate when different. Fixed monthly_payment is contractual,
        even after maturity. Variable monthly_payment is the next installment
        with recorded changes through its due date, absent after maturity.

        Cards: `apr` is the APR in force on `as_of_date`. `after_intro_apr`
        applies from `intro_apr_expires_on`. Use credit_limit for the limit.
        Confirm available_credit with the user since it may mean the limit
        or the unused amount.

        minimum_payment is a stored fixed or Plaid minimum. For percentage
        cards, last_statement_minimum is the last statement's percentage
        minimum subject to minimum_payment_floor, or Plaid's figure if
        reported for that statement. It is capped at a known balance and
        says nothing about payment status. It may be absent when nothing was
        owed, the balance is unknown or the percentage and floor are zero.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [],
      properties: {
        include_balance_series: {
          type: "boolean",
          description: "Include a historical balance series per account (defaults to false)"
        },
        series_period: {
          type: "string",
          enum: Period::PERIODS.keys,
          description: "Period for the balance series (defaults to last_365_days)"
        }
      }
    )
  end

  def call(params = {})
    include_series = params["include_balance_series"] == true
    period = series_period(params)
    as_of_date = Date.current

    {
      as_of_date: as_of_date,
      accounts: accounts_scope(include_series).map do |account|
        payload = {
          id: account.id,
          name: account.name,
          balance: account.balance,
          currency: account.currency,
          balance_formatted: account.balance_money.format,
          classification: account.classification,
          type: account.accountable_type,
          subtype: account.subtype,
          start_date: account.start_date,
          is_linked: account.linked?,
          provider: account.provider_name,
          status: account.status
        }

        terms = account_terms(account, as_of_date)
        payload[:terms] = terms if terms.present?

        if include_series
          series = historical_balances(account, period)
          payload[:historical_balances] = series if series
        end
        payload
      end
    }
  end

  private
    # No balances preload: the series goes through Balance::ChartSeriesBuilder,
    # which runs its own query keyed by account ids.
    def accounts_scope(_include_series)
      user.accessible_accounts.visible.includes(:account_providers, :accountable)
    end

    # The accountable record holds the only borrowing terms Sure stores, and
    # this tool used to drop the delegated record entirely, so an assistant
    # asked "what is my loan costing me" had nothing to answer with even though
    # the rate was sitting in the database. Only the types that carry financial
    # terms are serialized; the rest (Depository, Property, ...) return nil and
    # the key is omitted.
    def account_terms(account, as_of_date)
      case account.accountable
      when Loan then loan_terms(account.accountable, as_of_date)
      when CreditCard then credit_card_terms(account.accountable, as_of_date)
      end
    end

    # `compact` throughout: a nil rate must read as "the user never entered it",
    # never as zero. An entirely empty hash is dropped by the caller.
    #
    # Rate and repayment are read the way the loan's Overview tab reads them, so
    # the assistant never quotes a figure the user's own loan page contradicts.
    # Once a variable loan has a recorded rate change, the `interest_rate` column
    # is only the rate it started at, not the one it charges.
    def loan_terms(loan, as_of_date)
      interest_rate = loan.current_variable_rate(as_of_date)
      monthly_payment = payment_in_force(loan, as_of_date)
      original_balance = loan.original_balance

      {
        interest_rate: interest_rate,
        base_interest_rate: (loan.interest_rate if loan.interest_rate != interest_rate),
        rate_type: loan.rate_type,
        term_months: loan.term_months,
        monthly_payment: monthly_payment&.amount,
        monthly_payment_formatted: monthly_payment&.format,
        original_balance: original_balance&.amount,
        original_balance_formatted: original_balance&.format
      }.compact
    end

    # Loan#monthly_payment stays nil for a variable loan, which has no single
    # contracted repayment. It always has the next one, though, sized at every
    # change recorded before it, and that is what the Overview tab quotes. Nil
    # when there is no schedule or it has run out, so the key is omitted rather
    # than reported as zero.
    def payment_in_force(loan, as_of_date)
      return loan.monthly_payment unless loan.variable_rate_type?

      loan.amortization_schedule&.payment_in_force(as_of_date)
    end

    def credit_card_terms(credit_card, as_of_date)
      {
        apr: credit_card.effective_apr(on: as_of_date),
        after_intro_apr: credit_card.after_intro_apr,
        intro_apr_expires_on: credit_card.intro_apr_expires_on,
        minimum_payment: credit_card.minimum_payment,
        last_statement_minimum: last_statement_minimum(credit_card),
        minimum_payment_percent: credit_card.minimum_payment_percent,
        minimum_payment_floor: credit_card.minimum_payment_floor,
        annual_fee: credit_card.annual_fee,
        available_credit: credit_card.available_credit,
        credit_limit: credit_card.credit_limit,
        expiration_date: credit_card.expiration_date
      }.compact
    end

    # With a percentage minimum, the minimum due on the last statement, the
    # figure the card's Overview quotes.
    def last_statement_minimum(credit_card)
      return nil if credit_card.minimum_payment_percent.nil?

      credit_card.minimum_payment_for(credit_card.last_statement_balance_money)&.amount
    end

    def historical_balances(account, period)
      effective_start = [ account.start_date, period.start_date ].max
      # An account whose start date lies beyond the period (start_date derives
      # from the first entry, which can be future-dated) simply has no series;
      # it must not fail the whole accounts listing.
      return nil if effective_start > period.end_date

      effective = Period.custom(start_date: effective_start, end_date: period.end_date)
      balance_series = account.balance_series(period: effective, interval: effective.interval)

      to_ai_time_series(balance_series)
    end

    def series_period(params)
      key = params["series_period"].to_s

      Period.valid_key?(key) ? Period.from_key(key) : Period.from_key("last_365_days")
    end
end
