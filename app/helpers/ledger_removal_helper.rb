module LedgerRemovalHelper
  def removal_options(target, action)
    deleting = action == :delete
    transfer = deleting ? target.transaction.transfer : target
    return { confirm: CustomConfirm.for_noun_deletion("transaction") } unless transfer

    review = transfer_removal_review(transfer)
    params = { removal_token: review&.token(action, target) }.compact
    return { params: } if action == :reject && review&.fees.blank? && transfer.notes.blank?

    title = deleting ? t("transactions.show.delete_title") : t("transfers.show.delete_title")
    body = deleting ? t("ledger_removal.delete_leg") : t("transfers.show.delete_subtitle")
    body += " " + t("ledger_removal.fees", fees: review.fee_summary) if review&.fees.present?
    {
      params:,
      confirm: CustomConfirm.new(title:, body:, destructive: true)
    }
  end

  def clear_fee_button(transfer, account, side)
    review = transfer_removal_review(transfer)
    fees = review&.fees&.select { |entry| entry.account_id == account.id }
    return unless fees&.one?

    fee = fees.first
    title = t("transfers.show.clear_fee", account: account.name)
    body = t("transfers.show.clear_fee_confirm", amount: format_money(fee.amount_money))
    render DS::Button.new(
      icon: "trash-2", variant: :icon, size: :sm, title:, aria: { label: title },
      href: transfer_path(transfer), method: :patch, frame: "_top",
      params: { transfer: { "#{side}_fee_amount" => 0 }, "#{side}_fee_token" => review.token(:clear_fee, fee) },
      confirm: CustomConfirm.new(title:, body:, destructive: true)
    )
  end

  private
    def transfer_removal_review(transfer)
      @transfer_removal_reviews ||= {}
      @transfer_removal_reviews.fetch(transfer.id) do
        @transfer_removal_reviews[transfer.id] = Entry::Removal::Review.for_form(transfer, user: Current.user)
      end
    end
end
