require "test_helper"
require "concurrent"
require "timeout"

class Assistant::LedgerOperationConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @family = Family.create!(name: "Concurrent ledger changes", currency: "USD")
    @user = @family.users.create!(first_name: "Owner", email: "owner-#{SecureRandom.uuid}@example.com", password: user_password_test)
    @account = @family.accounts.create!(owner: @user, name: "Checking", accountable: Depository.new, currency: "USD", balance: 0)
    @entry = @account.entries.create!(name: "Shop", date: Date.current, amount: 100, currency: "USD", entryable: Transaction.new)
    @entry.split!([ { name: "A", amount: 50 }, { name: "B", amount: 50 } ])
  end

  teardown { @family.destroy! }

  test "concurrent deliveries commit one replacement and return one duplicate receipt" do
    args = replacement
    results = concurrent_replacements(args, args)
    assert results.all? { |r| r[:success] }, results.inspect
    assert_equal 1, results.count { |r| r[:duplicate] }
    assert_equal [ 30, 70 ], @entry.reload.child_entries.order(:amount).pluck(:amount)
  end

  test "two different approvals for the same parts cannot both commit" do
    results = concurrent_replacements(replacement, replacement)
    assert_equal 1, results.count { |r| r[:success] }, results.inspect
    assert_equal 1, results.count { |r| r[:error] == "stale_review" }
  end

  test "a deletion waiting on a part sees the committed note" do
    part = @entry.child_entries.first
    result = delete_during_edit { part.update!(notes: "Keep this receipt") }

    assert_equal "stale_review", result[:error]
    assert_equal "Keep this receipt", part.reload.notes
    assert_equal 2, @entry.reload.child_entries.count
  end

  test "an attachment upload can commit while deletion waits on the part" do
    transaction = @entry.child_entries.first.transaction
    result = delete_during_edit do
      transaction.with_lock do
        transaction.attachments.attach(io: StringIO.new(file_fixture("profile_image.png").binread),
          filename: "receipt.png", content_type: "image/png")
      end
    end

    assert_equal "stale_review", result[:error]
    assert_equal 1, transaction.reload.attachments.count
    assert_equal 2, @entry.reload.child_entries.count
  ensure
    transaction&.attachments&.purge
  end

  test "unsplit rechecks the share after waiting for the attachment inventory" do
    member = @family.users.create!(first_name: "Member", email: "member-#{SecureRandom.uuid}@example.com", password: user_password_test)
    share = @account.account_shares.create!(user: member, permission: "full_control")
    transaction = @entry.transaction
    transaction.attachments.attach(io: StringIO.new(file_fixture("profile_image.png").binread),
      filename: "receipt.png", content_type: "image/png")
    tool = Assistant::Function::UnsplitTransaction.new(member)
    args = { "id" => transaction.id }
    token = tool.call(args.merge("confirmed" => false)).fetch(:operation_token)
    submit = -> { tool.call(args.merge("confirmed" => true, "operation_token" => token)) }

    result = during_lock_wait(submit, before: -> { transaction.attachments.first.lock! }) do
      share.update!(permission: "read_only")
    end
    assert_equal "not_found", result[:error]
    assert_equal 2, @entry.reload.child_entries.count
    assert_nil Assistant::LedgerOperation.find_by!(user: member).completed_at
  ensure
    transaction&.attachments&.purge
  end

  private
    def delete_during_edit(&edit)
      args = { "id" => @entry.entryable_id, "confirmed" => false }
      preview = Assistant::Function::DeleteTransaction.new(@user).call(args)
      args.merge!("confirmed" => true, "operation_token" => preview.fetch(:operation_token))
      submit = -> { Assistant::Function::DeleteTransaction.new(User.find(@user.id)).call(args) }
      during_lock_wait(submit, before: edit)
    end

    def during_lock_wait(submit, before:)
      pid = Queue.new
      worker = nil
      Entry.transaction do
        before.call
        worker = Thread.new do
          Entry.connection_pool.with_connection do |connection|
            pid << connection.select_value("SELECT pg_backend_pid()")
            submit.call
          end
        end

        # Commit only once PostgreSQL confirms the worker is waiting on us.
        Timeout.timeout(10) do
          blocked = Entry.sanitize_sql_array([ "SELECT pg_backend_pid() = ANY(pg_blocking_pids(?))", Integer(pid.pop) ])
          Entry.uncached do
            until Entry.connection.select_value(blocked)
              flunk "operation did not wait for the edit" unless worker.alive?
              sleep 0.01
            end
          end
        end
        yield if block_given?
      end
      worker.value
    ensure
      worker&.join(10)
    end

    def replacement
      args = { "id" => @entry.entryable_id, "replace_existing" => true, "splits" => [ { "amount" => "30" }, { "amount" => "70" } ] }
      preview = Assistant::Function::SplitTransaction.new(@user).call(args.merge("confirmed" => false))
      args.merge("confirmed" => true, "operation_token" => preview.fetch(:operation_token))
    end

    def concurrent_replacements(*requests)
      ready = Concurrent::CountDownLatch.new(requests.size)
      requests.map do |params|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            tool = Assistant::Function::SplitTransaction.new(User.find(@user.id))
            ready.count_down
            raise "Workers failed to start" unless ready.wait(10)
            tool.call(params)
          end
        end
      end.map(&:value)
    end
end
