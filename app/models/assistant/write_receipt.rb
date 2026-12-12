# A local record of a write the tool actually completed. Both the fallback
# shown to the user and the context-limited provider reply use this outcome.
class Assistant::WriteReceipt
  RECORDS = {
    "create_transaction" => "transaction", "update_transaction" => "transaction", "delete_transaction" => "transaction",
    "split_transaction" => "transaction", "unsplit_transaction" => "transaction",
    "create_goal" => nil, "import_bank_statement" => nil, "record_valuation" => nil, "update_budget" => nil,
    "create_tag" => "tag", "update_tag" => "tag", "create_category" => "category", "update_category" => "category",
    "delete_category" => nil, "create_rule" => "rule", "update_rule" => "rule", "apply_rule" => "rule",
    "match_transfer" => "transfer", "unmatch_transfer" => "transfer", "update_transfer" => "transfer", "review_transfer" => "transfer",
    "set_opening_balance" => "account", "upload_account_statement" => "statement",
    "create_bill" => "bill", "update_bill" => "bill", "record_bill_payment" => "occurrence"
  }.freeze
  BILL_OUTCOMES = { "create_bill" => "created", "update_bill" => "updated", "record_bill_payment" => "recorded" }.freeze
  IDENTIFIERS = %w[id goal_id entry_id import_id transfer_id].freeze
  FIELDS = (IDENTIFIERS + %w[name filename date month due_on paid remaining status frequency next_due_date amount amount_formatted target_amount_formatted currency]).freeze
  OUTCOMES = %w[success created updated recorded deleted duplicate changed action unmatched rejected already_matched applied_to].freeze

  def self.for_calls(calls)
    seen = Set.new
    calls.filter_map do |call|
      receipt = from(call.function_name, call.function_result)
      next unless receipt
      id = case call.function_name
      when "create_goal" then call.function_result["goal_id"]
      when "create_transaction" then call.function_result.dig("transaction", "entry_id")
      when "record_bill_payment" then call.function_result["payment_receipt_id"] || call.function_result["allocation_id"]
      end
      receipt if id.blank? || seen.add?([ call.function_name, id ])
    end
  end

  def self.from(name, result)
    return unless RECORDS.key?(name) && result.is_a?(Hash)

    result = result.stringify_keys
    return if result["dry_run"] || result["transaction_proposal"]
    completed = result[BILL_OUTCOMES.fetch(name, "success")] == true && !result["error"]
    saved_rule = %w[create_rule update_rule].include?(name) && result["rule_saved"] == true
    return unless completed || saved_rule

    new(name, result)
  end

  def self.failed_attempt(call)
    result = call.function_result
    return unless RECORDS.key?(call.function_name) && result.is_a?(Hash)
    return if result["transaction_proposal"] || result["dry_run"] || result["rule_saved"]
    return unless result["error"].present? || result["success"] == false

    args = call.function_arguments
    args = JSON.parse(args) if args.is_a?(String)
    label = args.values_at("name", "filename", "id", "account_id").find(&:present?) if args.is_a?(Hash)
    [ label || call.function_name, result["message"].presence || result["error"] ].compact_blank.join(" · ")
  rescue JSON::ParserError
    call.function_name
  end

  attr_reader :name

  def initialize(name, result)
    @name, @result = name, result
  end

  def compact
    summary = @result.slice(*OUTCOMES, *FIELDS, "rule_saved", "error", "warning", "message")
    key = RECORDS.fetch(name)
    summary[key] = record.slice(*FIELDS) if key
    summary["after"] = @result["after"].stringify_keys.slice("date", "balance") if name == "set_opening_balance" && @result["after"].is_a?(Hash)
    summary["bill"] = @result["bill"] if name == "record_bill_payment"
    summary.transform_values { |value| bounded(value) }.merge("truncated" => true)
  end

  def label
    if @result["rule_saved"] || @result["duplicate"] || @result["already_matched"] || @result["changed"] == false
      return @result["message"].presence || I18n.t("chat.write_recovery.already_applied", record: title)
    end

    action = I18n.t("chat.write_recovery.actions.#{name}", default: name.humanize)
    amount = record["amount_formatted"] || record["target_amount_formatted"] || record["amount"]
    account = record["account"]
    details = [ action, title, amount, account.is_a?(Hash) && account["name"], @result["warning"] ].compact_blank
    details.uniq.join(" · ")
  end

  private
    def record
      value = @result[RECORDS.fetch(name)]
      value.is_a?(Hash) ? value.stringify_keys : @result
    end

    def title
      return @result["bill"] if name == "record_bill_payment"

      record.values_at("name", "filename", *IDENTIFIERS, "month").find(&:present?)
    end

    def bounded(value)
      case value
      when String then value.truncate(160)
      when Hash then value.transform_values { |field| bounded(field) }
      else value
      end
    end
end
