require "test_helper"

class Assistant::WriteReceiptTest < ActiveSupport::TestCase
  test "read tools, dry runs, proposed transactions and errors cannot produce a write receipt" do
    [
      [ "preview_rule", { success: true } ],
      [ "get_accounts", { success: true } ],
      [ "set_opening_balance", { success: true, dry_run: true } ],
      [ "create_transaction", { transaction_proposal: { review: "Review" }, success: true } ],
      [ "apply_rule", { error: "preview_stale", success: false } ],
      [ "record_bill_payment", { error: "Already settled" } ],
      [ "create_goal", nil ]
    ].each do |name, data|
      assert_nil Assistant::WriteReceipt.from(name, data), name
    end
  end

  test "bill receipts preserve the actual payment, bill and due date under compaction" do
    result = { recorded: true, bill: "Rent", occurrence: { due_on: "2026-06-01", paid: "$25", status: "scheduled" } }
    receipt = Assistant::WriteReceipt.from("record_bill_payment", result)
    assert_equal result.deep_stringify_keys.merge("truncated" => true), receipt.compact
    assert_includes I18n.with_locale(:"zh-CN") { receipt.label }, "已记录账单付款 · Rent"
  end
end
