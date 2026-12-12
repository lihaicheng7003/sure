module Transaction::Splittable
  extend ActiveSupport::Concern

  def splittable?
    !transfer? && !entry.split_child? && !entry.split_parent? && !pending? && !entry.excluded? && !paired_for_transfer?
  end

  # A suggested pair and one under review can both have ordinary kinds.
  def paired_for_transfer?
    persisted? && Transfer.involving(id).exists?
  end

  # Why #splittable? is false, worded for API and assistant callers.
  def not_splittable_reason
    return "Transaction is part of a transfer" if transfer?
    return "Transaction is already split" if entry.split_parent?
    return "Transaction is pending" if pending?
    return "Transaction is excluded" if entry.excluded?
    return I18n.t("activerecord.errors.models.entry.attributes.base.resolve_transfer") if paired_for_transfer?

    "Transaction is not splittable"
  end
end
