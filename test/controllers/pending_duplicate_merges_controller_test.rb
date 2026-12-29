require "test_helper"

class PendingDuplicateMergesControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:depository)
  end

  test "new displays pending transaction and candidate posted transactions" do
    pending_transaction = create_pending_transaction(amount: -50, account: @account)
    posted_transaction = create_transaction(amount: -50, account: @account)

    get new_transaction_pending_duplicate_merges_path(pending_transaction)

    assert_response :success
  end

  test "new redirects if transaction is not pending" do
    posted_transaction = create_transaction(amount: -50, account: @account)

    get new_transaction_pending_duplicate_merges_path(posted_transaction)

    assert_redirected_to transactions_path
    assert_equal "This feature is only available for pending transactions", flash[:alert]
  end

  test "create merges pending transaction with selected posted transaction" do
    pending_transaction = create_pending_transaction(amount: -50, account: @account)
    posted_transaction = create_transaction(amount: -50, account: @account)

    assert_difference "Entry.count", -1 do
      post transaction_pending_duplicate_merges_path(pending_transaction), params: {
        pending_duplicate_merges: {
          posted_entry_id: posted_transaction.id
        }
      }
    end

    assert_redirected_to transactions_path
    assert_equal "Pending transaction merged with posted transaction", flash[:notice]
    assert_nil Entry.find_by(id: pending_transaction.id), "Pending entry should be deleted after merge"
  end

  test "create redirects back to referer after successful merge" do
    pending_transaction = create_pending_transaction(amount: -50, account: @account)
    posted_transaction = create_transaction(amount: -50, account: @account)

    assert_difference "Entry.count", -1 do
      post transaction_pending_duplicate_merges_path(pending_transaction),
        params: {
          pending_duplicate_merges: {
            posted_entry_id: posted_transaction.id
          }
        },
        headers: { "HTTP_REFERER" => account_path(@account) }
    end

    assert_redirected_to account_path(@account)
    assert_equal "Pending transaction merged with posted transaction", flash[:notice]
  end

  test "create redirects with error if no posted entry selected" do
    pending_transaction = create_pending_transaction(amount: -50, account: @account)

    post transaction_pending_duplicate_merges_path(pending_transaction), params: {
      pending_duplicate_merges: {
        posted_entry_id: ""
      }
    }

    assert_redirected_to transactions_path
    assert_equal "Please select a posted transaction to merge with", flash[:alert]
  end

  test "a rejected manual merge leaves the original suggestion and user data intact" do
    source = create_pending_transaction(amount: 50, account: @account, notes: "Keep")
    posted = create_transaction(amount: 50, account: @account)
    previous = create_transaction(amount: 50, account: @account)
    source.transaction.update!(extra: source.transaction.extra.merge("potential_posted_match" => { "entry_id" => previous.id }))
    pair = link_split_part_to_loan(source, status: "pending")

    post transaction_pending_duplicate_merges_path(source), params: { pending_duplicate_merges: { posted_entry_id: posted.id } }

    assert_redirected_to transactions_path
    assert_predicate flash[:alert], :present?
    assert_equal previous, source.reload.transaction.potential_duplicate_entry
    assert_equal "Keep", source.notes
    assert_nil posted.reload.notes
    assert Transfer.exists?(pair.id)
  end

  test "annotation access cannot merge or view the manual merge picker" do
    source = create_pending_transaction(account: @account)
    posted = create_transaction(account: @account)
    source.transaction.update!(extra: source.transaction.extra.merge("potential_posted_match" => { "entry_id" => posted.id }))
    get transaction_path(source)
    assert_select "form[action=?]", merge_duplicate_transaction_path(source.transaction)
    assert_select "a[href=?]", new_transaction_pending_duplicate_merges_path(source)

    account_shares(:depository_shared_with_member).update!(permission: "read_write")
    sign_in users(:family_member)

    get transaction_path(source)
    assert_response :success
    assert_select "form[action=?]", merge_duplicate_transaction_path(source.transaction), count: 0
    assert_select "a[href=?]", new_transaction_pending_duplicate_merges_path(source), count: 0
    get new_transaction_pending_duplicate_merges_path(source)
    assert_redirected_to transactions_path
    post transaction_pending_duplicate_merges_path(source), params: { pending_duplicate_merges: { posted_entry_id: posted.id } }
    assert_redirected_to transactions_path
    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
    assert Entry.exists?(source.id)
  end

  test "manual and suggested merges cannot remove a transfer with a read only fee" do
    source = create_pending_transaction(account: @account)
    posted = create_transaction(account: @account)
    source.transaction.update!(extra: source.transaction.extra.merge("potential_posted_match" => { "entry_id" => posted.id }))
    card = accounts(:credit_card)
    credit = create_transaction(account: card, amount: -source.amount)
    pair = Transfer.create!(outflow_transaction: source.transaction, inflow_transaction: credit.transaction, status: :confirmed)
    fee = create_transaction(account: card, amount: 3)
    pair.fee_transactions << fee.transaction
    sign_in users(:family_member)

    get transaction_path(source)
    assert_response :success
    assert_select "form[action=?] button[disabled]", merge_duplicate_transaction_path(source.transaction)
    assert_select "form[action=?] button:not([disabled])", dismiss_duplicate_transaction_path(source.transaction)
    get new_transaction_pending_duplicate_merges_path(source)
    assert_response :success
    assert_includes response.body, I18n.t("pending_duplicate_merges.new.protected_entry")
    assert_select "input[type=radio][value=?][disabled]", posted.id
    assert_select "form[action=?] [type=submit]", transaction_pending_duplicate_merges_path(source), count: 0

    post transaction_pending_duplicate_merges_path(source), params: { pending_duplicate_merges: { posted_entry_id: posted.id } }
    assert_predicate flash[:alert], :present?
    assert Transfer.exists?(pair.id)
    post merge_duplicate_transaction_path(source.transaction)
    assert_predicate flash[:alert], :present?
    assert Transfer.exists?(pair.id)
    assert_equal 4, Entry.where(id: [ source, posted, fee, credit ]).count
  end

  test "pending_duplicate_candidates excludes pending transactions" do
    pending_transaction = create_pending_transaction(amount: -50, account: @account)
    posted_transaction = create_transaction(amount: -50, account: @account)
    another_pending = create_pending_transaction(amount: -40, account: @account)

    candidates = pending_transaction.entryable.pending_duplicate_candidates

    assert_includes candidates.map(&:id), posted_transaction.id
    assert_not_includes candidates.map(&:id), another_pending.id
  end

  test "pending_duplicate_candidates only shows same account and currency" do
    pending_transaction = create_pending_transaction(amount: -50, account: @account, currency: "USD")
    same_account_transaction = create_transaction(amount: -50, account: @account, currency: "USD")
    different_account_transaction = create_transaction(amount: -50, account: accounts(:investment), currency: "USD")
    different_currency_transaction = create_transaction(amount: -50, account: @account, currency: "EUR")

    candidates = pending_transaction.entryable.pending_duplicate_candidates

    assert_includes candidates.map(&:id), same_account_transaction.id
    assert_not_includes candidates.map(&:id), different_account_transaction.id
    assert_not_includes candidates.map(&:id), different_currency_transaction.id
  end

  test "create rejects merge with pending transaction" do
    pending_transaction = create_pending_transaction(amount: -50, account: @account)
    another_pending = create_pending_transaction(amount: -50, account: @account)

    assert_no_difference "Entry.count" do
      post transaction_pending_duplicate_merges_path(pending_transaction), params: {
        pending_duplicate_merges: {
          posted_entry_id: another_pending.id
        }
      }
    end

    assert_redirected_to transactions_path
    assert_equal "Invalid transaction selected for merge", flash[:alert]
  end

  # Transaction#pending? calls "no" pending, and pending_duplicate_candidates
  # does not offer it; the controller must not accept it when posted directly.
  test "create rejects merge with a transaction whose pending flag is \"no\"" do
    pending_transaction = create_pending_transaction(amount: -50, account: @account)
    said_no = create_transaction(amount: -50, account: @account)
    said_no.entryable.update!(extra: { "simplefin" => { "pending" => "no" } })

    assert_no_difference "Entry.count" do
      post transaction_pending_duplicate_merges_path(pending_transaction), params: {
        pending_duplicate_merges: {
          posted_entry_id: said_no.id
        }
      }
    end

    assert_redirected_to transactions_path
    assert_equal "Invalid transaction selected for merge", flash[:alert]
  end

  test "create rejects merge with transaction from different account" do
    pending_transaction = create_pending_transaction(amount: -50, account: @account)
    different_account_transaction = create_transaction(amount: -50, account: accounts(:investment))

    assert_no_difference "Entry.count" do
      post transaction_pending_duplicate_merges_path(pending_transaction), params: {
        pending_duplicate_merges: {
          posted_entry_id: different_account_transaction.id
        }
      }
    end

    assert_redirected_to transactions_path
    assert_equal "Invalid transaction selected for merge", flash[:alert]
  end

  test "create rejects merge with transaction in different currency" do
    pending_transaction = create_pending_transaction(amount: -50, account: @account, currency: "USD")
    different_currency_transaction = create_transaction(amount: -50, account: @account, currency: "EUR")

    assert_no_difference "Entry.count" do
      post transaction_pending_duplicate_merges_path(pending_transaction), params: {
        pending_duplicate_merges: {
          posted_entry_id: different_currency_transaction.id
        }
      }
    end

    assert_redirected_to transactions_path
    assert_equal "Invalid transaction selected for merge", flash[:alert]
  end

  test "create rejects merge with invalid entry id" do
    pending_transaction = create_pending_transaction(amount: -50, account: @account)

    assert_no_difference "Entry.count" do
      post transaction_pending_duplicate_merges_path(pending_transaction), params: {
        pending_duplicate_merges: {
          posted_entry_id: 999999
        }
      }
    end

    assert_redirected_to transactions_path
    assert_equal "Invalid transaction selected for merge", flash[:alert]
  end

  test "an annotate-only member cannot consume an excluded pending transaction" do
    account_shares(:depository_shared_with_member).update!(permission: "read_write")
    sign_in users(:family_member)
    pending_transaction = create_pending_transaction(amount: -50, account: @account)
    pending_transaction.update!(excluded: true)
    pending_transaction.lock_saved_attributes!
    posted_transaction = create_transaction(amount: -50, account: @account)

    post transaction_pending_duplicate_merges_path(pending_transaction), params: {
      pending_duplicate_merges: { posted_entry_id: posted_transaction.id }
    }

    assert_equal I18n.t("accounts.not_authorized"), flash[:alert]
    assert pending_transaction.reload.user_excluded?
    assert_not posted_transaction.reload.excluded?
  end

  private

    def create_pending_transaction(attributes = {})
      # Create a transaction with pending metadata
      transaction = create_transaction(attributes)

      # Mark it as pending by adding extra metadata
      transaction.entryable.update!(
        extra: {
          "simplefin" => {
            "pending" => true
          }
        }
      )

      transaction
    end
end
