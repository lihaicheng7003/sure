class Transactions::BulkDeletionsController < ApplicationController
  def create
    ids = params.require(:bulk_delete).permit(entry_ids: [])[:entry_ids]
    deleted, kept, refresh = Entry::Removal.bulk_delete!(ids, user: Current.user)
    alerts = []
    alerts << t(".part_transferred", count: kept) if kept.positive?
    alerts << t("ledger_removal.balance_pending") if refresh.failed?
    flash[:alert] = alerts.join(" ") if alerts.any?
    redirect_back_or_to transactions_url, notice: t(".deleted", count: deleted)
  rescue ActiveRecord::ActiveRecordError, Entry::Removal::Conflict => e
    Rails.logger.error("Bulk deletion rolled back for family #{Current.family.id} (#{e.class})")
    redirect_back_or_to transactions_url, alert: t("ledger_removal.failed")
  end
end
