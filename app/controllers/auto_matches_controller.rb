class AutoMatchesController < ApplicationController
  layout "settings"

  # The family-wide toggle also affects suggestions on private accounts.
  before_action :require_admin!, only: :update_settings

  def index
    @family = Current.family
    scope = Transfer.awaiting_review
      .where(inflow_transaction_id: accessible_transaction_ids)
      .where(outflow_transaction_id: accessible_transaction_ids)
      .includes(:fee_transactions, inflow_transaction: [ { entry: :account }, :merchant ], outflow_transaction: [ { entry: :account }, :merchant ])
      .order(created_at: :desc)
    @pagy, @pending_transfers = pagy(scope, limit: safe_per_page)
    # Confirm/reject write to both legs (TransfersController#update), so a
    # read-only sharer -- accessible but not writable -- would see dead CTAs
    # that just bounce with a flash. Precompute which accounts they can
    # actually write to, mirroring TransfersController#show's writable check.
    @writable_account_ids = Account.writable_by(Current.user).where(family: @family).ids.to_set
  end

  def update_settings
    was_disabled = Current.family.auto_match_transfers_disabled?
    now_disabled = nil

    # One transaction, so a failed cleanup doesn't leave auto match off with
    # some suggestions still pending.
    Family.transaction do
      Current.family.update!(auto_match_settings_params)
      now_disabled = Current.family.auto_match_transfers_disabled?
      cleanup_pending_auto_matches! if !was_disabled && now_disabled
    end
    # Re-enabling should have an immediate effect rather than waiting for the
    # next scheduled sync -- run the (potentially slow, family-wide) match
    # scan in the background instead of blocking this request.
    AutoMatchTransfersJob.perform_later(Current.family) if was_disabled && !now_disabled

    respond_to do |format|
      format.html do
        flash[:notice] = t(".settings_updated")
        redirect_to auto_matches_path
      end
    end
  end

  def bulk_update
    status = bulk_update_params[:status]
    transfer_ids = Array(bulk_update_params[:transfer_ids]).reject(&:blank?)

    unless %w[confirmed rejected].include?(status) && transfer_ids.present?
      redirect_to auto_matches_path, alert: t(".invalid_selection")
      return
    end

    transfers = Transfer.pending
      .where(id: transfer_ids)
      .where(inflow_transaction_id: accessible_transaction_ids)
      .where(outflow_transaction_id: accessible_transaction_ids)
      .includes(inflow_transaction: { entry: :account }, outflow_transaction: { entry: :account })

    updated_count = 0
    invalid_count = 0
    transfers.each do |transfer|
      begin
        # Reloads under a row lock, so a match a concurrent request already
        # confirmed or rejected is skipped instead of being resolved twice.
        transfer.with_lock do
          next unless transfer.pending?

          Transfer.lock_legs(transfer.leg_ids)
          account_ids = [ transfer.from_account.id, transfer.to_account.id ]
          next unless Entry::Removal.writable_accounts(Current.user, account_ids).size == 2
          if status == "rejected" && !transfer.plain_suggestion?
            invalid_count += 1
            next
          end

          status == "confirmed" ? transfer.confirm! : transfer.reject!
          updated_count += 1
        end
      rescue ActiveRecord::RecordInvalid => e
        raise unless e.record == transfer

        invalid_count += 1
      rescue ActiveRecord::RecordNotFound
        # Already rejected (destroyed) by a concurrent action; skip it and
        # keep going through the rest of the selection.
        next
      end
    end

    notice = status == "confirmed" ? t(".bulk_confirmed", count: updated_count) : t(".bulk_rejected", count: updated_count)
    flash[:alert] = t(".invalid_matches", count: invalid_count) if invalid_count.positive?
    redirect_to auto_matches_path, notice: notice
  end

  private
    def accessible_transaction_ids
      Current.family.transactions
        .joins(entry: :account)
        .merge(Account.accessible_by(Current.user))
        .select(:id)
    end

    def auto_match_settings_params
      { auto_match_transfers_disabled: params[:auto_match_transfers_disabled] == "true" }
    end

    # Turning the toggle off stops future matching but previously suggested
    # pending matches would otherwise sit in the list (and on the
    # transaction rows) indefinitely. Destroy rather than reject!: reject!
    # writes a RejectedTransfer row that permanently excludes the pair from
    # future auto-matching (auto_match_transfers! runs with
    # include_rejected: false), which would surprise a user who re-enables
    # the toggle later expecting the same pairs to resurface.
    def cleanup_pending_auto_matches!
      family_transaction_ids = Current.family.transactions.select(:id)
      # Only clean up genuine auto-match suggestions -- both legs still
      # kind == "standard". A pending transfer imported with a kind already
      # set (Family::DataImporter, Demo::Generator) isn't an auto-match
      # suggestion, so the toggle leaves it in place.
      Transfer.pending
        .where(inflow_transaction_id: family_transaction_ids)
        .where(outflow_transaction_id: family_transaction_ids)
        .joins(:inflow_transaction, :outflow_transaction)
        .where(inflow_transaction: { kind: "standard" }, outflow_transaction: { kind: "standard" })
        .reorder(:id).lock("FOR UPDATE OF transfers").each do |transfer|
          Transfer.lock_legs(transfer.leg_ids)
          next unless transfer.plain_suggestion?
          next unless Transaction.where(id: transfer.leg_ids, kind: "standard").count == 2

          transfer.destroy!
        end
    end

    def bulk_update_params
      params.permit(:status, transfer_ids: [])
    end
end
