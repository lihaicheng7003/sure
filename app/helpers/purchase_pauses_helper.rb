module PurchasePausesHelper
  def purchase_pause_amount(money)
    precision = [ money.currency.default_precision, money.amount.scale ].max
    "#{format_money(money, precision: precision, significant: false)} #{money.currency.iso_code}"
  end

  def purchase_pause_link(text, **options)
    render DS::Link.new(text: tag.span(text, class: "privacy-sensitive"), **options)
  end

  def purchase_pause_estimate_input(pause)
    raw = pause.estimated_amount_before_type_cast
    return raw if pause.estimated_amount_came_from_user? && raw.is_a?(String)

    pause.estimated_amount&.to_s("F")&.delete_suffix(".0")
  end

  def purchase_pause_button(pause, decision, label: t("purchase_pauses.actions.#{decision}"), variant: :secondary, expense: nil)
    render DS::Button.new(text: label, variant: variant, href: purchase_pause_path(pause), method: :patch,
                          params: { purchase_pause: { decision: decision, lock_version: pause.lock_version, entry_id: expense&.id }.compact })
  end
end
