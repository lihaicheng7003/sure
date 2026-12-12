require "test_helper"

class TransferTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include ActiveJob::TestHelper

  setup do
    @outflow = transactions(:transfer_out)
    @inflow = transactions(:transfer_in)
  end

  test "editing either leg uses the saved counterpart and the current transfer status" do
    transfer = transfers(:one)
    debit = @outflow.entry
    credit = @inflow.entry
    debit.update!(date: credit.date - 4)
    assert_not debit.update(date: credit.date - 5)
    assert debit.errors.of_kind?(:date, :outside_transfer_window)
    assert_equal credit.date - 4, debit.reload.date

    transfer.confirm!
    credit.update!(date: debit.date + 30)
    assert_not credit.update(date: debit.date + 31)
    assert_equal debit.date + 30, credit.reload.date
    assert transfer.reload.update(notes: "Verified")
  end

  test "matching reads a corrected leg date even if the candidate was already loaded" do
    debit = create_transaction(account: accounts(:depository), amount: 25, date: Date.current)
    credit = create_transaction(account: accounts(:credit_card), amount: -25, date: Date.current)
    candidate = Transfer.new(inflow_transaction: credit.transaction, outflow_transaction: debit.transaction)
    assert candidate.valid?
    Entry.find(debit.id).update!(date: Date.current - 5)
    assert_not candidate.save
    assert candidate.errors.of_kind?(:base, :within_days)
  end

  test "legacy matches sharing a leg all constrain edits to its date" do
    first = transfers(:one)
    date = first.inflow_transaction.entry.date
    first.outflow_transaction.entry.update!(date: date - 2)
    other = create_transaction(account: first.from_account, amount: first.outflow_transaction.entry.amount, date: date + 2)
    # Historical rows could share one leg through the composite unique index.
    Transfer.insert!({ inflow_transaction_id: first.inflow_transaction_id, outflow_transaction_id: other.entryable_id })

    credit = first.inflow_transaction.entry
    [ date - 3, date + 3 ].each do |proposed|
      assert_not credit.update(date: proposed)
      assert credit.errors.of_kind?(:date, :outside_transfer_window)
      assert_equal date, credit.reload.date
    end
    assert credit.update(date: date + 1)
    Transfer.find_by!(outflow_transaction_id: other.entryable_id).reject!
    first.confirm!
    assert first.reload.confirmed?
  end

  test "a provider can correct both dates in stages and subsequent edits are validated again" do
    transfers(:one).confirm!
    debit = @outflow.entry
    credit = @inflow.entry
    corrected = credit.date - 40
    [ debit, credit ].each do |entry|
      entry.date = corrected
      entry.save_provider_transaction!
    end
    assert transfers(:one).reload.valid?
    assert_not debit.update(date: corrected - 31)
    assert debit.errors.of_kind?(:date, :outside_transfer_window)
  end

  test "transfer destroyed if either transaction is destroyed" do
    assert_difference [ "Transfer.count", "Transaction.count", "Entry.count" ], -1 do
      @outflow.entry.destroy
    end
  end

  test "deleting one leg gives the other leg back the standard kind" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:credit_card))
    transfer.confirm!
    outflow = transfer.outflow_transaction
    assert_equal "cc_payment", outflow.reload.kind

    assert_difference "Transfer.count", -1 do
      transfer.inflow_transaction.entry.destroy!
    end

    assert_equal "standard", outflow.reload.kind
  end

  test "deleting a leg of a pending transfer leaves the other leg's kind alone" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:credit_card))
    transfer.inflow_transaction.update!(kind: "one_time")

    transfer.outflow_transaction.entry.destroy!

    assert_equal "one_time", transfer.inflow_transaction.reload.kind
  end

  test "destroy resets the transfer kinds of a confirmed transfer, like destroy!" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:credit_card))
    transfer.confirm!

    transfer.destroy

    assert_equal "standard", transfer.outflow_transaction.reload.kind
    assert_equal "standard", transfer.inflow_transaction.reload.kind
  end

  %w[pending corrected confirmed confirmed_corrected].each do |state|
    test "removing a #{state} match preserves a standalone retry key" do
      account = accounts(:depository)
      tool = Assistant::Function::CreateTransaction.new(users(:family_admin))
      args = { "account_id" => account.id, "name" => "Audit payment", "date" => Date.current.iso8601, "amount" => 450,
        "nature" => "expense", "confirmed" => true, "idempotency_key" => SecureRandom.uuid }
      assert tool.call(args)[:success]
      debit = account.entries.find_by!(name: "Audit payment")
      credit = create_transaction(account: accounts(:credit_card), amount: -450, source: "plaid", external_id: "audit")
      pair = Transfer.create!(inflow_transaction: credit.transaction, outflow_transaction: debit.transaction)
      assert pair.pending?
      pair.confirm! if state.start_with?("confirmed")
      if state.end_with?("corrected")
        credit.date = Date.current - 45
        credit.save_provider_transaction!
        assert pair.reload.needs_review?
      end
      pair.reject!
      assert tool.call(args)[:success]
      assert_equal 1, account.entries.where(name: "Audit payment").count
      assert_equal args["idempotency_key"], debit.reload.idempotency_key
    end
  end

  test "matching two independent manual entries never claims their retry keys" do
    debit = create_transaction(account: accounts(:depository), amount: 100)
    credit = create_transaction(account: accounts(:credit_card), amount: -100)
    debit.update!(idempotency_key: key = SecureRandom.uuid)
    credit.update!(idempotency_key: other = SecureRandom.uuid)
    pair = Transfer.create!(outflow_transaction: debit.transaction, inflow_transaction: credit.transaction)
    pair.confirm!
    assert_raises(Transfer::Creator::StaleIdempotencyKeyError) do
      Transfer::Creator.new(family: debit.account.family, source_account_id: debit.account_id,
        destination_account_id: credit.account_id, date: debit.date, amount: 100, idempotency_key: key).create
    end
    pair.destroy!
    assert_equal key, debit.reload.idempotency_key
    assert_equal other, credit.reload.idempotency_key
  end

  test "legacy transfer keys are recognized only as a pair" do
    key = SecureRandom.uuid
    creator = Transfer::Creator.new(family: families(:dylan_family), source_account_id: accounts(:depository).id,
      destination_account_id: accounts(:credit_card).id, date: Date.current, amount: 100, idempotency_key: key)
    pair = creator.create
    assert_equal key, pair.reload.creation_key
    pair.update_column(:creation_key, nil)
    assert_equal pair, creator.create
    pair.destroy!
    assert_nil pair.outflow_transaction.entry.reload.idempotency_key
    assert_nil pair.inflow_transaction.entry.reload.idempotency_key
  end

  test "destroy! clears the idempotency key so a retried request can create a new transfer" do
    idempotency_key = SecureRandom.uuid

    transfer = Transfer::Creator.new(
      family: families(:dylan_family),
      source_account_id: accounts(:depository).id,
      destination_account_id: accounts(:credit_card).id,
      date: Date.current,
      amount: 100,
      idempotency_key: idempotency_key
    ).create

    transfer.destroy!

    assert_nil transfer.outflow_transaction.entry.reload.idempotency_key
    assert_nil transfer.inflow_transaction.entry.reload.idempotency_key

    # A retry of the original create request (e.g. the user resubmits after
    # rejecting/undoing the first transfer) must not find a stale entry with
    # this key and raise RecordNotUnique - it should create a fresh transfer.
    assert_difference "Transfer.count", 1 do
      Transfer::Creator.new(
        family: families(:dylan_family),
        source_account_id: accounts(:depository).id,
        destination_account_id: accounts(:credit_card).id,
        date: Date.current,
        amount: 100,
        idempotency_key: idempotency_key
      ).create
    end
  end

  test "transfer has different accounts, opposing amounts, and within 4 days of each other" do
    outflow_entry = create_transaction(date: 1.day.ago.to_date, account: accounts(:depository), amount: 500)
    inflow_entry = create_transaction(date: Date.current, account: accounts(:credit_card), amount: -500)

    assert_difference -> { Transfer.count } => 1 do
      Transfer.create!(
        inflow_transaction: inflow_entry.transaction,
        outflow_transaction: outflow_entry.transaction,
      )
    end
  end

  test "transfer cannot have 2 transactions from the same account" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500)
    inflow_entry = create_transaction(date: 1.day.ago.to_date, account: accounts(:depository), amount: -500)

    transfer = Transfer.new(
      inflow_transaction: inflow_entry.transaction,
      outflow_transaction: outflow_entry.transaction,
    )

    assert_no_difference -> { Transfer.count } do
      transfer.save
    end

    assert_equal "Must be from different accounts", transfer.errors.full_messages.first
  end

  test "Transfer transactions must have opposite amounts" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500)
    inflow_entry = create_transaction(date: Date.current, account: accounts(:credit_card), amount: -400)

    transfer = Transfer.new(
      inflow_transaction: inflow_entry.transaction,
      outflow_transaction: outflow_entry.transaction,
    )

    assert_no_difference -> { Transfer.count } do
      transfer.save
    end

    assert_equal "Must have opposite amounts", transfer.errors.full_messages.first
  end

  test "transfer dates must be within 4 days of each other" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500)
    inflow_entry = create_transaction(date: 5.days.ago.to_date, account: accounts(:credit_card), amount: -500)

    transfer = Transfer.new(
      inflow_transaction: inflow_entry.transaction,
      outflow_transaction: outflow_entry.transaction,
    )

    assert_no_difference -> { Transfer.count } do
      transfer.save
    end

    assert_equal "Must be within 4 days", transfer.errors.full_messages.first
  end

  test "transfer must be from the same family" do
    family1 = families(:empty)
    family2 = families(:dylan_family)

    family1_account = family1.accounts.create!(name: "Family 1 Account", balance: 5000, currency: "USD", accountable: Depository.new)
    family2_account = family2.accounts.create!(name: "Family 2 Account", balance: 5000, currency: "USD", accountable: Depository.new)

    outflow_txn = create_transaction(date: Date.current, account: family1_account, amount: 500)
    inflow_txn = create_transaction(date: Date.current, account: family2_account, amount: -500)

    transfer = Transfer.new(
      inflow_transaction: inflow_txn.transaction,
      outflow_transaction: outflow_txn.transaction,
    )

    assert transfer.invalid?
    assert_equal "Must be from same family", transfer.errors.full_messages.first
  end

  test "transaction can only belong to one transfer" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500)
    inflow_entry1 = create_transaction(date: Date.current, account: accounts(:credit_card), amount: -500)
    inflow_entry2 = create_transaction(date: Date.current, account: accounts(:credit_card), amount: -500)

    Transfer.create!(inflow_transaction: inflow_entry1.transaction, outflow_transaction: outflow_entry.transaction)

    assert_raises ActiveRecord::RecordInvalid do
      Transfer.create!(inflow_transaction: inflow_entry2.transaction, outflow_transaction: outflow_entry.transaction)
    end
  end

  test "confirm! marks both legs with the destination account's transfer kinds" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:credit_card))

    transfer.confirm!

    assert transfer.reload.confirmed?
    assert_equal "cc_payment", transfer.outflow_transaction.reload.kind
    assert_equal "funds_movement", transfer.inflow_transaction.reload.kind
  end

  test "confirm! schedules recurring detection so suggestions built from the legs are retired" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:credit_card))

    assert_enqueued_with(job: IdentifyRecurringTransactionsJob, args: ->(args) { args.first == transfer.to_account.family_id }) do
      transfer.confirm!
    end
  end

  test "confirm! schedules recurring detection only once the enclosing transaction commits" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:credit_card))
    IdentifyRecurringTransactionsJob.expects(:schedule_for).never

    Transfer.transaction do
      transfer.confirm!
      raise ActiveRecord::Rollback
    end
  end

  test "confirm! assigns the investment contributions category to an uncategorized outflow" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:investment))

    transfer.confirm!

    outflow = transfer.outflow_transaction.reload
    assert_equal "investment_contribution", outflow.kind
    assert_equal families(:dylan_family).investment_contributions_category, outflow.category
  end

  test "confirm! keeps an outflow category the user already set" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:investment))
    transfer.outflow_transaction.update!(category: categories(:income))

    transfer.confirm!

    assert_equal categories(:income), transfer.outflow_transaction.reload.category
  end

  test "confirm! on a transfer removed in the meantime raises and leaves the legs alone" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:loan))
    stale = Transfer.find(transfer.id)
    transfer.destroy!

    assert_raises(ActiveRecord::RecordNotFound) { stale.confirm! }
    assert_equal "standard", transfer.inflow_transaction.reload.kind
    assert_equal "standard", transfer.outflow_transaction.reload.kind
  end

  test "destroy! on a copy loaded before a confirm resets the kinds the confirm set" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:credit_card))
    # The unlink request loads both legs for its permission check.
    stale = Transfer.find(transfer.id)
    stale.from_account
    stale.to_account
    transfer.confirm!

    stale.destroy!

    assert_equal "standard", transfer.inflow_transaction.reload.kind
    assert_equal "standard", transfer.outflow_transaction.reload.kind
  end

  test "reject! leaves the kind of a pending transfer's transactions alone" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:credit_card))
    transfer.outflow_transaction.update!(kind: "one_time")

    transfer.reject!

    assert_equal "one_time", transfer.outflow_transaction.reload.kind
    assert_equal "standard", transfer.inflow_transaction.reload.kind
  end

  test "reject! keeps a transfer kind that predates a pending match" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:credit_card))
    transfer.outflow_transaction.update!(kind: "funds_movement")

    transfer.reject!

    assert_equal "funds_movement", transfer.outflow_transaction.reload.kind
  end

  test "reject! resets the transfer kinds of a confirmed transfer" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:credit_card))
    transfer.confirm!

    transfer.reject!

    assert_equal "standard", transfer.outflow_transaction.reload.kind
    assert_equal "standard", transfer.inflow_transaction.reload.kind
  end

  test "update_investment_contribution! turns a contribution into a plain transfer and back" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:investment))
    transfer.confirm!
    assert transfer.investment_contribution?

    assert transfer.update_investment_contribution!(false)

    outflow = transfer.outflow_transaction.reload
    assert_equal "funds_movement", outflow.kind
    assert_nil outflow.category
    assert outflow.locked?(:kind)
    assert_not transfer.investment_contribution?
    assert_not transfer.categorizable?

    assert transfer.update_investment_contribution!(true)

    outflow.reload
    assert_equal "investment_contribution", outflow.kind
    assert_equal families(:dylan_family).investment_contributions_category, outflow.category
    assert transfer.investment_contribution?
    assert transfer.categorizable?
  end

  test "update_investment_contribution! keeps a category the user chose" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:investment))
    transfer.outflow_transaction.update!(category: categories(:food_and_drink))
    transfer.confirm!

    transfer.update_investment_contribution!(false)

    assert_equal categories(:food_and_drink), transfer.outflow_transaction.reload.category
  end

  test "update_investment_contribution! leaves transfers that cannot be a contribution alone" do
    payment = create_pending_transfer(from: accounts(:depository), to: accounts(:credit_card))
    payment.confirm!
    pending = create_pending_transfer(from: accounts(:depository), to: accounts(:investment))

    assert_not payment.update_investment_contribution!(false)
    assert_not pending.update_investment_contribution!(false)

    assert_equal "cc_payment", payment.outflow_transaction.reload.kind
    assert_not payment.outflow_transaction.locked?(:kind)
    assert_equal "standard", pending.outflow_transaction.reload.kind
  end

  test "kind_for_leg keeps a plain transfer the user chose over a contribution" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:investment))
    transfer.confirm!
    transfer.update_investment_contribution!(false)

    assert_equal "funds_movement", transfer.reload.kind_for_leg(transfer.outflow_transaction)
    assert_equal "funds_movement", transfer.kind_for_leg(transfer.inflow_transaction)
  end

  test "reject! drops the contribution choice with the transfer" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:investment))
    transfer.confirm!
    transfer.update_investment_contribution!(false)

    transfer.reject!

    outflow = transfer.outflow_transaction.reload
    assert_equal "standard", outflow.kind
    assert_not outflow.locked?(:kind)
  end

  test "kind_for_account returns investment_contribution for investment accounts" do
    assert_equal "investment_contribution", Transfer.kind_for_account(accounts(:investment))
  end

  test "kind_for_account returns investment_contribution for crypto accounts" do
    assert_equal "investment_contribution", Transfer.kind_for_account(accounts(:crypto))
  end

  test "kind_for_account returns loan_payment for loan accounts" do
    assert_equal "loan_payment", Transfer.kind_for_account(accounts(:loan))
  end

  test "kind_for_account returns cc_payment for credit card accounts" do
    assert_equal "cc_payment", Transfer.kind_for_account(accounts(:credit_card))
  end

  test "kind_for_account returns funds_movement for depository accounts" do
    assert_equal "funds_movement", Transfer.kind_for_account(accounts(:depository))
  end

  test "kind_for_account returns funds_movement for investment-to-investment transfers" do
    assert_equal "funds_movement", Transfer.kind_for_account(accounts(:crypto), from_account: accounts(:investment))
    assert_equal "funds_movement", Transfer.kind_for_account(accounts(:investment), from_account: accounts(:crypto))
  end

  test "kind_for_account still returns investment_contribution when the source isn't an investment account" do
    assert_equal "investment_contribution", Transfer.kind_for_account(accounts(:investment), from_account: accounts(:depository))
  end

  test "categorizable? is true for loan payment transfers" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500, kind: "loan_payment")
    inflow_entry = create_transaction(date: Date.current, account: accounts(:loan), amount: -500, kind: "loan_payment")

    transfer = Transfer.create!(inflow_transaction: inflow_entry.transaction, outflow_transaction: outflow_entry.transaction)

    assert transfer.categorizable?
  end

  test "categorizable? is true for investment contribution transfers" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500, kind: "investment_contribution")
    inflow_entry = create_transaction(date: Date.current, account: accounts(:investment), amount: -500, kind: "investment_contribution")

    transfer = Transfer.create!(inflow_transaction: inflow_entry.transaction, outflow_transaction: outflow_entry.transaction)

    assert transfer.categorizable?
  end

  test "categorizable? is false for regular funds movement transfers" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500, kind: "funds_movement")
    inflow_entry = create_transaction(date: Date.current, account: accounts(:connected), amount: -500, kind: "funds_movement")

    transfer = Transfer.create!(inflow_transaction: inflow_entry.transaction, outflow_transaction: outflow_entry.transaction)

    refute transfer.categorizable?
  end

  test "categorizable? is false for credit card payment transfers" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500, kind: "cc_payment")
    inflow_entry = create_transaction(date: Date.current, account: accounts(:credit_card), amount: -500, kind: "cc_payment")

    transfer = Transfer.create!(inflow_transaction: inflow_entry.transaction, outflow_transaction: outflow_entry.transaction)

    refute transfer.categorizable?
  end

  test "categorizable? bases on destination account even if the outflow's kind is stale" do
    # Account::ProviderImportAdapter can reassign an already-matched leg's
    # kind on a later sync without touching its Transfer. Simulate a stale
    # "funds_movement" kind left on the outflow of an investment_contribution
    # transfer -- categorizable? must still key off to_account, not the kind.
    outflow_entry = create_transaction(date: Date.current, account: accounts(:depository), amount: 500, kind: "investment_contribution")
    inflow_entry = create_transaction(date: Date.current, account: accounts(:investment), amount: -500, kind: "investment_contribution")

    transfer = Transfer.create!(inflow_transaction: inflow_entry.transaction, outflow_transaction: outflow_entry.transaction)
    outflow_entry.transaction.update_column(:kind, "funds_movement")

    assert transfer.reload.categorizable?
  end

  test "categorizable? is false without a destination account" do
    transfer = transfers(:one)
    transfer.stubs(:to_account).returns(nil)

    assert_not transfer.categorizable?
  end

  test "categorizable? matches how Transfer::Creator classifies investment-to-investment transfers" do
    outflow_entry = create_transaction(date: Date.current, account: accounts(:investment), amount: 500, kind: "funds_movement")
    inflow_entry = create_transaction(date: Date.current, account: accounts(:crypto), amount: -500, kind: "funds_movement")

    transfer = Transfer.create!(inflow_transaction: inflow_entry.transaction, outflow_transaction: outflow_entry.transaction)

    refute transfer.categorizable?
  end

  test "has_source_fee? returns true when source fee present" do
    transfer = transfers(:one)
    entry = accounts(:depository).entries.create!(name: "Fee", date: Date.current, amount: 5, currency: "USD", entryable: Transaction.new(kind: "standard"))
    transfer.fee_transactions << entry.entryable
    assert transfer.has_source_fee?
    assert transfer.has_fees?
  end

  test "has_destination_fee? returns true when destination fee present" do
    transfer = transfers(:one)
    entry = accounts(:credit_card).entries.create!(name: "Fee", date: Date.current, amount: 5, currency: "USD", entryable: Transaction.new(kind: "standard"))
    transfer.fee_transactions << entry.entryable
    assert transfer.has_destination_fee?
    assert transfer.has_fees?
  end

  test "has_fees? returns false when no fees" do
    transfer = transfers(:one)
    refute transfer.has_fees?
  end

  test "total_fee sums source and destination fees" do
    transfer = transfers(:one)
    entry1 = accounts(:depository).entries.create!(name: "Fee", date: Date.current, amount: 3, currency: "USD", entryable: Transaction.new(kind: "standard"))
    entry2 = accounts(:credit_card).entries.create!(name: "Fee", date: Date.current, amount: 2, currency: "USD", entryable: Transaction.new(kind: "standard"))
    transfer.fee_transactions << entry1.entryable << entry2.entryable
    assert_equal 5, transfer.total_fee
  end

  test "with_edit_lock raises Removed for a transfer deleted meanwhile" do
    transfer = transfers(:one)
    Transfer.where(id: transfer.id).delete_all

    ran = false
    assert_raises(Transfer::Removed) { transfer.with_edit_lock { ran = true } }
    assert_not ran
  end

  test "with_edit_lock bounds lock waits for the rest of its transaction" do
    inside = transfers(:one).with_edit_lock { Transfer.connection.select_value("SHOW lock_timeout") }

    assert_equal Transfer.edit_lock_timeout, inside
  end

  test "removing a principal-only loan payment re-syncs the loan from the payment date" do
    loan = accounts(:loan)
    loan.loan.update_column(:principal_only_transfers, true)
    transfer = create_pending_transfer(from: accounts(:depository), to: loan, date: 5.days.ago.to_date)

    assert_difference -> { loan.syncs.count }, 1 do
      transfer.destroy!
    end

    sync = loan.syncs.order(:created_at).last
    assert_enqueued_with(job: SyncJob, args: [ sync ])
    assert_operator sync.window_start_date, :<=, 5.days.ago.to_date
  end

  test "rejecting a principal-only loan payment re-syncs the loan" do
    loan = accounts(:loan)
    loan.loan.update_column(:principal_only_transfers, true)
    transfer = create_pending_transfer(from: accounts(:depository), to: loan, date: 5.days.ago.to_date)

    assert_difference -> { loan.syncs.count }, 1 do
      transfer.reject!
    end

    assert_enqueued_with(job: SyncJob, args: [ loan.syncs.order(:created_at).last ])
  end

  test "removing a principal-only loan payment widens a pending loan sync instead of adding one" do
    loan = accounts(:loan)
    loan.loan.update_column(:principal_only_transfers, true)
    transfer = create_pending_transfer(from: accounts(:depository), to: loan, date: 5.days.ago.to_date)
    pending_sync = loan.syncs.create!(window_start_date: 1.day.ago.to_date)

    assert_no_difference -> { loan.syncs.count } do
      assert_no_enqueued_jobs(only: SyncJob) do
        transfer.destroy!
      end
    end

    assert_equal 5.days.ago.to_date, pending_sync.reload.window_start_date
  end

  test "removing a loan payment without principal-only transfers syncs neither account" do
    loan = accounts(:loan)
    transfer = create_pending_transfer(from: accounts(:depository), to: loan)

    assert_no_difference [ -> { loan.syncs.count }, -> { accounts(:depository).syncs.count } ] do
      transfer.destroy!
    end
  end

  test "removing a transfer between two non-loan accounts syncs neither account" do
    transfer = create_pending_transfer(from: accounts(:depository), to: accounts(:credit_card))

    assert_no_difference [ -> { accounts(:depository).syncs.count }, -> { accounts(:credit_card).syncs.count } ] do
      transfer.destroy!
    end
  end

  test "deleting the loan leg of a principal-only loan payment does not sync the deleted entry" do
    loan = accounts(:loan)
    loan.loan.update_column(:principal_only_transfers, true)
    transfer = create_pending_transfer(from: accounts(:depository), to: loan)

    assert_difference "Transfer.count", -1 do
      assert_no_difference -> { loan.syncs.count } do
        transfer.inflow_transaction.entry.destroy!
      end
    end
  end

  private
    def create_pending_transfer(from:, to:, date: Date.current)
      outflow_entry = create_transaction(date: date, account: from, amount: 500)
      inflow_entry = create_transaction(date: date, account: to, amount: -500)

      Transfer.create!(inflow_transaction: inflow_entry.transaction, outflow_transaction: outflow_entry.transaction)
    end
end
