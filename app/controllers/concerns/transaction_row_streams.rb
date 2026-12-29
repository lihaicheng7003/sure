module TransactionRowStreams
  private
    # Match the list that owns the rows. Only unfiltered, flat account
    # activity shows a running balance, calculated once for all changed rows.
    def transaction_row_streams(entries, view_ctx:, is_filtered:, grouped: nil)
      compact = Current.user.preview_features_enabled? && Current.user.transactions_compact?
      flat = compact && !Current.user.transactions_group_by_date?
      show_balance = flat && view_ctx == "account" && !is_filtered
      balances = show_balance ? Account::RunningBalanceCalculator.new(entries).running_balances : {}
      @accessible_account_ids ||= Current.user.accessible_accounts.pluck(:id) if compact

      entries.map do |entry|
        context = { view_ctx:, is_filtered:, in_split_group: helpers.in_split_group?(entry, grouped) }
        options = if compact
          helpers.compact_entry_render_options(entry, **context, flat:, running_balance: balances[entry.id], hide_balance: !show_balance)
        else
          { partial: "entries/entry", locals: context.merge(entry:) }
        end
        turbo_stream.replace(entry, **options)
      end
    end
end
