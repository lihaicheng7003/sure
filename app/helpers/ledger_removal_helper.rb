module LedgerRemovalHelper
  def removal_options(target, action)
    deleting = action == :delete
    transfer = deleting ? target.transaction.transfer : target
    return { confirm: CustomConfirm.for_noun_deletion("transaction") } unless transfer

    review = Entry::Removal::Review.for_form(transfer, user: Current.user)
    return {} if action == :reject && review.nil? && transfer.notes.blank?

    title = deleting ? t("transactions.show.delete_title") : t("transfers.show.delete_title")
    body = deleting ? t("ledger_removal.delete_leg") : t("transfers.show.delete_subtitle")
    body += " " + t("ledger_removal.fees", fees: review.fee_summary) if review
    {
      params: { removal_token: review&.token(action, target) }.compact,
      confirm: CustomConfirm.new(title:, body:, destructive: true)
    }
  end
end
