# frozen_string_literal: true

require "test_helper"
require "timeout"

class FamilyMerchantTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @family = families(:dylan_family)
  end

  test "uploaded logo takes precedence over the website logo" do
    merchant = FamilyMerchant.create!(family: @family, name: "Logo Merchant", logo_url: "https://cdn.example/logo.png")
    merchant.logo.attach(io: file_fixture("profile_image.png").open, filename: "logo.png", content_type: "image/png")

    assert_match %r{\A/rails/active_storage/representations/}, merchant.logo_url
  end

  test "rejects a logo that is not an image" do
    merchant = FamilyMerchant.new(family: @family, name: "Text Logo Merchant")
    merchant.logo.attach(io: file_fixture("test.txt").open, filename: "logo.txt", content_type: "text/plain")

    assert_not merchant.valid?
    assert merchant.errors.of_kind?(:logo, :invalid_content_type)
  end

  test "remove_logo purges the uploaded logo and falls back to the website logo" do
    merchant = FamilyMerchant.create!(family: @family, name: "Removed Logo Merchant", logo_url: "https://cdn.example/logo.png")
    merchant.logo.attach(io: file_fixture("profile_image.png").open, filename: "logo.png", content_type: "image/png")

    merchant.update!(remove_logo: true)

    assert_not merchant.reload.logo.attached?
    assert_equal "https://cdn.example/logo.png", merchant.logo_url
  end

  test "remove_logo enqueues the blob purge only after the save commits" do
    merchant = FamilyMerchant.create!(family: @family, name: "Committed Purge Merchant")
    merchant.logo.attach(io: file_fixture("profile_image.png").open, filename: "logo.png", content_type: "image/png")

    FamilyMerchant.transaction do
      merchant.update!(remove_logo: true)
      assert_no_enqueued_jobs only: ActiveStorage::PurgeJob
    end

    assert_enqueued_jobs 1, only: ActiveStorage::PurgeJob
  end

  test "preserves user-selected color on creation" do
    merchant = FamilyMerchant.create!(
      family: @family,
      name: "Custom Color Merchant",
      color: "#123456"
    )

    assert_equal "#123456", merchant.color
  end

  test "sets random default color when color is blank" do
    merchant = FamilyMerchant.create!(
      family: @family,
      name: "Default Color Merchant"
    )

    assert_includes FamilyMerchant::COLORS, merchant.color
  end

  test "preserves existing color on update" do
    merchant = FamilyMerchant.create!(
      family: @family,
      name: "Original Merchant",
      color: "#123456"
    )

    merchant.update!(name: "Renamed Merchant")
    assert_equal "#123456", merchant.reload.color
  end

  test "replaces invalid hex color with default sample" do
    merchant = FamilyMerchant.create!(
      family: @family,
      name: "Invalid Color Merchant",
      color: "invalid-color"
    )

    assert_includes FamilyMerchant::COLORS, merchant.color
  end

  test "find_or_create_with_name reuses an existing merchant instead of raising" do
    existing = FamilyMerchant.create!(family: @family, name: "Existing Merchant")

    merchant, created = FamilyMerchant.find_or_create_with_name(@family, "Existing Merchant", website_url: "https://ignored.example")

    assert_equal existing, merchant
    assert_not created
    assert_nil merchant.website_url
  end

  test "find_or_create_with_name creates a new merchant when none exists" do
    merchant, created = FamilyMerchant.find_or_create_with_name(@family, "Brand New Merchant", website_url: "https://new.example")

    assert created
    assert_equal "Brand New Merchant", merchant.name
    assert_equal "https://new.example", merchant.website_url
  end

  test "find_or_create_with_name recovers from a RecordInvalid uniqueness conflict" do
    existing = FamilyMerchant.create!(family: @family, name: "Race Merchant")
    relation = @family.merchants

    relation.stub :find_by, nil do
      merchant, created = FamilyMerchant.find_or_create_with_name(@family, "Race Merchant")

      assert_equal existing, merchant
      assert_not created
    end
  end
end

# A duplicate name reaching the database's unique index (rather than being
# caught by the model's own uniqueness validation first) needs a genuine
# second, concurrently-committing connection to reproduce: Postgres only
# raises RecordNotUnique, instead of the app-level RecordInvalid, when the
# conflicting row wasn't yet visible to this session's own validation query.
# Runs without transactional fixtures so the writer thread's commit is
# visible to the reader's separate connection.
class FamilyMerchantConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    # The test's main thread, writer thread and reader thread each hold their
    # own checked-out connection at once. The default pool (RAILS_MAX_THREADS,
    # 3) leaves zero headroom for that, so under CI's parallelized test load a
    # thread's connection checkout can itself queue behind another test's use
    # of the pool, throwing off the race entirely. Widen it for this test only.
    @original_db_config = ActiveRecord::Base.connection_db_config
    if @original_db_config.max_connections.to_i < 6
      ActiveRecord::Base.establish_connection(@original_db_config.configuration_hash.except(:pool).merge(max_connections: 6))
    else
      @original_db_config = nil
    end

    @family = Family.create!(
      name: "Race Family", currency: "USD", locale: "en", country: "US",
      date_format: "%m/%d/%Y", timezone: "UTC"
    )
  end

  teardown do
    @family.destroy
  ensure
    ActiveRecord::Base.establish_connection(@original_db_config) if @original_db_config
  end

  test "find_or_create_with_name survives a real unique-constraint violation without aborting the caller's transaction" do
    name = "Race Merchant"
    writer_inserted = Queue.new
    release_writer = Queue.new
    reader_pid = Queue.new
    writer = nil
    reader = nil

    begin
      writer = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          ActiveRecord::Base.transaction do
            FamilyMerchant.create!(family: @family, name: name)
            writer_inserted << connection.select_value("SELECT pg_backend_pid()")
            release_writer.pop
          end
        end
      end

      writer_pid = Timeout.timeout(10) { writer_inserted.pop }
      reader = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          reader_pid << connection.select_value("SELECT pg_backend_pid()")

          ActiveRecord::Base.transaction do
            merchant, created = FamilyMerchant.find_or_create_with_name(@family, name)
            # Proves the rescued RecordNotUnique didn't poison this transaction.
            count_inside_tx = @family.merchants.where(name: name).count
            { merchant: merchant, created: created, count_inside_tx: count_inside_tx }
          end
        end
      end

      pid = Timeout.timeout(10) { reader_pid.pop }
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
      # Release the writer only once its uncommitted insert actually blocks
      # this reader. Each poll needs the database's current lock state.
      ActiveRecord::Base.uncached do
        until ActiveRecord::Base.connection.select_value("SELECT #{Integer(writer_pid)} = ANY(pg_blocking_pids(#{Integer(pid)}))")
          flunk "reader finished before waiting for the writer" if reader.join(0.01)
          flunk "reader did not wait for the writer's insert" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        end
      end

      release_writer << true
      # .value joins the thread and re-raises any exception it raised, instead
      # of leaving the test hanging on a queue that a dead reader never pushed to.
      result = reader.value

      assert_equal name, result[:merchant].name
      assert_not result[:created]
      assert_equal 1, result[:count_inside_tx]
      assert_equal 1, @family.merchants.where(name: name).count
    ensure
      # Unblocks the writer even if an assertion above failed, so its thread
      # (and checked-out connection) don't leak past this test.
      release_writer << true
      writer&.join(2)
      reader&.join(2)
    end
  end
end
