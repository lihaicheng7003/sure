require "test_helper"
require_relative "../../../support/ledger_review_test_helper"

class Assistant::Function::RemovalReviewTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include LedgerReviewTestHelper

  setup do
    @user = users(:family_admin)
    @pair = transfers(:one)
    @fee = create_transaction(account: accounts(:credit_card), name: "Service charge", amount: 3)
    @pair.fee_transactions << @fee.transaction
  end

  [ Assistant::Function::DeleteTransaction, Assistant::Function::UnmatchTransfer, Assistant::Function::ReviewTransfer ].each do |tool|
    test "#{tool.name} invalidates previews when a fee, note, attachment, tag or split changes" do
      @function = tool.new(@user)
      args = arguments(tool)
      assert_stale(args) { @fee.update!(amount: 19) }
      assert_stale(args) { @fee.update!(notes: "Private bank note") }
      assert_stale(args) { @fee.transaction.tags << tags(:one) }
      assert_stale(args) { attach_receipt }
      assert_stale(args) do
        @fee.transaction.attachments.purge
        attach_receipt
      end
      assert_stale(args) { @fee.split!([ { name: "A", amount: 9 }, { name: "B", amount: 10 } ]) }
      assert_stale(args) { @fee.child_entries.first.update!(notes: "Private split note") }

      preview = @function.call(args.merge("confirmed" => false))
      assert_includes preview[:review], "19.0 USD"
      assert_includes preview[:review], "9.0 USD"
      assert_match(/Notes to remove\s+2/, preview[:review])
      assert_match(/Attachments to remove\s+1/, preview[:review])
      assert_not_includes preview[:review], "Private"
      assert_not_includes preview[:review], "receipt.png"
    ensure
      @fee.transaction.attachments.purge
    end

    test "#{tool.name} checks fee write access before review and again after approval" do
      member = users(:family_member)
      @function = tool.new(member)
      args = arguments(tool)
      share = account_shares(:credit_card_shared_with_member)
      share.update!(permission: "full_control")
      token = @function.call(args.merge("confirmed" => false)).fetch(:operation_token)
      share.update!(permission: "read_write")
      rejected = @function.call(args.merge("confirmed" => true, "operation_token" => token))
      assert_equal "not_found", rejected[:error]
      assert_not_includes rejected.to_s, @fee.name
      assert_nil @function.call(args.merge("confirmed" => false))[:operation_token]
      assert Entry.exists?(@fee.id)
      assert Transfer.exists?(@pair.id)
      share.update!(permission: "full_control")
      assert reviewed_call(args)[:success]
    end

    test "#{tool.name} asks chat to approve a revised fee instead of consuming an old approval" do
      @function = tool.new(@user)
      result = approve_after_change(arguments(tool)) do |review|
        assert_includes review, "3.0 USD"
        @fee.update!(amount: 19)
      end
      assert_equal "confirmation_required", result[:error]
      assert_includes result.dig(:transaction_proposal, :review), "19.0 USD"
      assert_equal 19, @fee.reload.amount
      assert Transfer.exists?(@pair.id)
    end
  end

  test "a completed unlink retry by transaction id cannot act on a new pairing" do
    @function = Assistant::Function::UnmatchTransfer.new(@user)
    args = { "transaction_id" => @pair.outflow_transaction_id, "reject" => false }
    token = @function.call(args.merge("confirmed" => false)).fetch(:operation_token)
    approved = args.merge("confirmed" => true, "operation_token" => token)
    assert_equal "idempotency_conflict", @function.call(approved.merge("reject" => true))[:error]
    assert_no_difference "RejectedTransfer.count" do
      assert @function.call(approved)[:success]
    end
    replacement = Transfer.create!(inflow_transaction_id: @pair.inflow_transaction_id, outflow_transaction_id: @pair.outflow_transaction_id)
    assert @function.call(approved)[:duplicate]
    assert Transfer.exists?(replacement.id)
  end

  test "an unconsumed approval cannot follow a rematch or a disappearing fee" do
    @function = Assistant::Function::UnmatchTransfer.new(@user)
    args = { "transaction_id" => @pair.outflow_transaction_id, "reject" => false }
    assert_stale(args, fee_survives: false) { @fee.destroy! }
    token = @function.call(args.merge("confirmed" => false)).fetch(:operation_token)
    @pair.destroy!
    replacement = Transfer.create!(inflow_transaction_id: @pair.inflow_transaction_id, outflow_transaction_id: @pair.outflow_transaction_id)
    assert_equal "stale_review", @function.call(args.merge("confirmed" => true, "operation_token" => token))[:error]
    assert Transfer.exists?(replacement.id)
  end

  test "a notes-only rejection needs approval and dry runs never redeem a token" do
    @fee.destroy!
    @pair.update!(notes: "Private note")
    @function = Assistant::Function::ReviewTransfer.new(@user)
    args = arguments(@function.class)
    assert_equal "confirmation_required", @function.call(args)[:error]
    preview = @function.call(args.merge("confirmed" => false))
    assert_not_includes preview[:review], @pair.notes
    approved = args.merge("confirmed" => true, "operation_token" => preview.fetch(:operation_token))
    assert @function.call(approved.merge("dry_run" => true))[:dry_run]
    assert Transfer.exists?(@pair.id)
    assert @function.call(approved)[:success]
    assert_not Transfer.exists?(@pair.id)
  end

  test "a new fee invalidates an ordinary deletion and a mixed currency preview lists both amounts" do
    @function = Assistant::Function::DeleteTransaction.new(@user)
    args = arguments(@function.class)
    assert_stale(args) { @pair.fee_transactions << create_transaction(amount: 7, currency: "EUR").transaction }
    preview = @function.call(args.merge("confirmed" => false))
    assert_includes preview[:review], "3.0 USD"
    assert_includes preview[:review], "7.0 EUR"
  end

  private
    def arguments(tool)
      case tool.name
      when "delete_transaction" then { "id" => @pair.outflow_transaction_id }
      when "unmatch_transfer" then { "transfer_id" => @pair.id, "reject" => false }
      else { "transfer_id" => @pair.id, "action" => "reject" }
      end
    end

    def attach_receipt
      @fee.transaction.attachments.attach(io: StringIO.new(file_fixture("profile_image.png").binread),
        filename: "receipt.png", content_type: "image/png")
    end

    def assert_stale(args, fee_survives: true)
      token = @function.call(args.merge("confirmed" => false)).fetch(:operation_token)
      yield
      result = @function.call(args.merge("confirmed" => true, "operation_token" => token))
      assert_equal "stale_review", result[:error]
      assert Entry.exists?(@fee.id) if fee_survives
      assert Transfer.exists?(@pair.id)
    end
end
