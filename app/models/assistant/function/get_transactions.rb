class Assistant::Function::GetTransactions < Assistant::Function
  class << self
    def default_page_size
      50
    end

    def name
      "get_transactions"
    end

    def description
      <<~INSTRUCTIONS
        Search transactions by exact account, category, merchant or tag name. Use get_income_statement for long periods.
        amount is unsigned. classification gives direction. Filter income and expense together to omit transfers.
        kind identifies transfers and one-time items. transfer_account names the other account.
        Absent pending or excluded means false. Pending rows may change. Group missing merchants by clean_name.
        rail gives the payment method. Only refund identifies money returned. operation_date is the payment date.
        Amount filters and order use the family currency at the transaction date. Unpriced rows rank last.
        When reporting totals or threshold matches, name any unconverted_currencies whose amounts could not be evaluated.
        total_income and total_expenses cover all pages, excluding tax-advantaged accounts and amounts without FX.
        These totals include entries excluded from reports. investment_activity_label identifies investment activity.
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
        page: {
          type: "integer",
          minimum: 1,
          description: "Page number (defaults to 1)"
        },
        page_size: {
          type: "integer",
          minimum: 1,
          maximum: MAX_PAGE_SIZE,
          description: "Results per page (defaults to #{self.class.default_page_size}); use small values to save tokens"
        },
        order: {
          type: "string",
          enum: [ "asc", "desc" ],
          description: "Sort direction (defaults to desc)"
        },
        sort_by: {
          type: "string",
          enum: [ "date", "amount" ],
          description: "Date (default) or absolute amount in the family currency at the entry date"
        },
        search: {
          type: "string",
          description: "Search for transactions by name"
        },
        amount: {
          type: "string",
          description: "Unsigned threshold in the family currency, converted at the transaction date. Use with amount_operator."
        },
        amount_operator: {
          type: "string",
          description: "Operator for amount (must be used with amount)",
          enum: [ "equal", "less", "greater" ]
        },
        start_date: {
          type: "string",
          description: "Start date for transactions in YYYY-MM-DD format"
        },
        end_date: {
          type: "string",
          description: "End date for transactions in YYYY-MM-DD format"
        },
        types: {
          type: "array",
          description: "Filter by kind; [\"income\", \"expense\"] excludes transfers between the user's own accounts",
          items: { enum: [ "income", "expense", "transfer" ] },
          minItems: 1,
          uniqueItems: true
        },
        statuses: {
          type: "array",
          description: "Filter by status",
          items: { enum: [ "pending", "confirmed" ] },
          minItems: 1,
          uniqueItems: true
        },
        account_ids: {
          type: "array",
          description: "Filter by account UUIDs as returned by get_accounts",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        accounts: {
          type: "array",
          description: "Filter by exact account names as returned by get_accounts",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        categories: {
          type: "array",
          description: "Filter by exact category names as returned by get_categories (\"Uncategorized\" is accepted)",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        merchants: {
          type: "array",
          description: "Filter by exact merchant names as returned by get_merchants",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        tags: {
          type: "array",
          description: "Filter by exact tag names as returned by get_tags",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        }
      }
    )
  end

  def call(params = {})
    # A provider outside strict mode may send keys the schema does not
    # declare; Transaction::Search must only see the declared filters.
    unknown = params.keys - params_schema[:properties].keys.map(&:to_s)
    raise ArgumentError, "Unknown arguments: #{unknown.join(", ")}" if unknown.any?

    search_params = params.except("order", "page", "page_size", "sort_by")
    search_params["status"] = search_params.delete("statuses") if search_params.key?("statuses")

    # The categories filter now matches Category::UNCATEGORIZED_FILTER_VALUE, a stable
    # sentinel, rather than the localized display name. params_schema still documents
    # (and the AI still passes) the literal "Uncategorized", so translate it here --
    # unless the family has a real category with that exact name, which takes priority
    # (get_categories never lists the synthetic option, so a real category by that
    # name is what the AI actually meant).
    if search_params["categories"].present?
      uncategorized_aliases = [ "Uncategorized", Category.uncategorized_name ].uniq
      real_names_matching_alias = family.categories.where(name: uncategorized_aliases).pluck(:name)
      search_params["categories"] = search_params["categories"].map do |name|
        next name if real_names_matching_alias.include?(name)
        uncategorized_aliases.include?(name) ? Category::UNCATEGORIZED_FILTER_VALUE : name
      end
    end

    accessible_account_ids = user.accessible_accounts.visible.pluck(:id)

    search = Transaction::Search.new(
      family,
      filters: search_params,
      accessible_account_ids: accessible_account_ids,
      family_currency_amounts: true, include_excluded_amounts: true
    )
    transactions_query = search.transactions_scope
    ascending = params["order"] == "asc"
    by_amount = params["sort_by"] == "amount"
    pagy_query = if by_amount
      search.transactions_by_amount(ascending: ascending)
    else
      ascending ? transactions_query.chronological : transactions_query.reverse_chronological
    end

    # By default, we give a small page size to force the AI to use filters effectively and save on tokens
    page_size = resolved_page_size(params)
    pagy = Pagy.new(count: transactions_query.count, page: resolved_page(params), limit: page_size)
    paginated_transactions = pagy_query.includes(
      { entry: :account },
      :category, :merchant, :tags,
      transfer_as_outflow: { inflow_transaction: { entry: :account } },
      transfer_as_inflow: { outflow_transaction: { entry: :account } }
    ).offset(pagy.offset).limit(pagy.limit)

    totals = search.totals

    normalized_transactions = paginated_transactions.map do |txn|
      entry = txn.entry
      row = {
        id: txn.id,
        entry_id: entry.id,
        name: entry.name,
        date: entry.date,
        amount: entry.amount.abs,
        currency: entry.currency,
        formatted_amount: entry.amount_money.abs.format,
        classification: entry.amount < 0 ? "income" : "expense",
        account: entry.account.name,
        notes: entry.notes,
        category: txn.category&.name,
        merchant: txn.merchant&.name,
        tags: txn.tags.map(&:name),
        is_transfer: txn.transfer?,
        kind: txn.kind
      }

      # Sparse by design: these are false on the large majority of rows, and a
      # `"pending": false` on every line of a 50-row page is pure token cost.
      # The tool description tells the caller that an absent key means false.
      row[:pending] = true if txn.pending?
      row[:excluded] = true if entry.excluded?

      row[:investment_activity_label] = txn.investment_activity_label if txn.investment_activity_label.present?

      # A transfer's two legs can sit on either side of a sharing boundary: the
      # visible leg is legitimately in this result, but naming the account on
      # the other end would disclose an account this user cannot reach. The key
      # is then left out rather than blanked, matching the sparse convention.
      counterparty = transfer_counterparty_account(txn)
      row[:transfer_account] = counterparty.name if counterparty && accessible_account_ids.include?(counterparty.id)

      apply_label_hints(row, entry)

      row
    end

    result = {
      transactions: normalized_transactions,
      total_results: pagy.count,
      page: pagy.page,
      page_size: page_size,
      total_pages: pagy.pages,
      total_income: totals.income_money.format,
      total_expenses: totals.expense_money.format
    }
    result[:amount_sort_currency] = family.currency if by_amount
    missing = search.unconverted_currencies
    result[:unconverted_currencies] = missing if missing.any?
    result
  end

  private
    # Raw bank labels ("CB 02/09 CARREFOUR MARKET") are what most rows carry
    # when no merchant was ever detected, and they defeat both grouping and
    # categorization. The cleaned form is emitted only when it actually differs,
    # so a user-written name costs nothing.
    #
    # operation_date is emitted only when it disagrees with the stored date. The
    # two differ exactly when the provider recorded a settlement date while the
    # card was used earlier, which is the gap that makes fee timing impossible
    # to explain from `date` alone.
    def apply_label_hints(row, entry)
      label = Transaction::LabelNormalizer.normalize(entry.name, on: entry.date, region: family.country)

      row[:clean_name] = label.name if label.normalized?(entry.name)
      row[:rail] = label.rail if label.rail
      row[:operation_date] = label.operation_date if label.operation_date && label.operation_date != entry.date

      row
    end

    # The transfer pair is already preloaded for both directions (see the
    # `includes` above), so naming the other side costs no extra query. Without
    # it an assistant sees `is_transfer: true` and cannot tell a card payment
    # from a move into savings.
    def transfer_counterparty_account(txn)
      transfer = txn.transfer
      return nil unless transfer

      other = transfer.inflow_transaction_id == txn.id ? transfer.outflow_transaction : transfer.inflow_transaction
      other&.entry&.account
    end
end
