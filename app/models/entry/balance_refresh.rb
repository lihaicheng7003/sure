# Capture accounts before a cascade removes their entries. A sync already in
# progress may have read the old ledger even if its window covers the change.
class Entry::BalanceRefresh
  def initialize
    @accounts = Set.new
  end

  def add(account)
    @accounts << account
  end

  def after_commit
    ActiveRecord.after_all_transactions_commit do
      @accounts.each do |account|
        account.sync_later(fresh_balance: true)
      rescue StandardError => e
        @failed = true
        Rails.logger.error("Failed to queue balance refresh for account #{account.id} (#{e.class})")
      end
    end
  end

  def failed?
    !!@failed
  end
end
