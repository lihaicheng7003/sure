# A user-initiated deletion can destroy more than the selected entry. A
# transaction can be a transfer leg, a fee (transfer_id), or even both.
# Resolve the entire cascade before asking for approval or changing a row.
class Entry::Removal
  class Forbidden < StandardError; end
  class Conflict < StandardError; end
  class Stale < StandardError; end

  attr_reader :roots, :pairs, :fees, :parts, :refresh, :user

  class << self
    def for_entry(entry, user:, refresh: Entry::BalanceRefresh.new)
      locked do
        rows = Locks.new(user, roots: [ entry ]).lock!
        plan = new(user, rows, rows.roots, rows.pairs, refresh:)
        plan.validate!
        yield plan
      end
    end

    # A duplicate merge may only remove the pending entry itself. Lock both
    # transactions before moving any user data or inheriting the posting date.
    def merge_duplicate(pending, posted, user:)
      locked do
        next false unless pending.account.family_id == user.family_id

        selected = user.family.entries.where(id: [ pending.id, posted.id ]).index_by(&:id)
        next true unless selected.key?(pending.id) # A concurrent merge already removed it.
        next false unless selected.size == 2 && selected.values.all?(&:transaction?)

        rows = Locks.new(user, roots: selected.values).lock!
        source, target = rows.roots.index_by(&:id).values_at(pending.id, posted.id)
        next false unless source.entryable_id == pending.entryable_id && target.entryable_id == posted.entryable_id
        next false unless source.account_id == target.account_id && source.currency == target.currency
        next false unless rows.writable.include?(source.account_id)
        next false unless source.transaction.mergeable_pending? && !target.transaction.pending?

        yield source, target
      end
    rescue Conflict
      false
    end

    # with_edit_lock also reloads the caller's instance, including its legs.
    def for_transfer(transfer, user:, both: false, editing: false, refresh: Entry::BalanceRefresh.new)
      locked do
        transfer.with_edit_lock do
          rows = Locks.new(user, transfer: transfer).lock!
          writable = rows.endpoints.count { |leg| rows.writable.include?(leg.account_id) }
          raise Forbidden if writable < (both ? 2 : 1)

          plan = new(user, rows, [], [ transfer ], refresh:)
          plan.validate! unless editing
          yield plan
        end
      end
    end

    def bulk_delete!(ids, user:)
      locked do
        scope = user.family.entries.where(account_id: user.family.accounts.writable_by(user).select(:id))
        selected = scope.where(id: ids, parent_entry_id: nil).to_a
        rows = Locks.new(user, roots: selected).lock!
        refresh = Entry::BalanceRefresh.new
        pairs_by_id = rows.pairs.index_by(&:id)
        groups = rows.roots.group_by do |root|
          pair = rows.matches[root.entryable_id].first if root.transaction?
          owner = root.transaction.transfer_id if root.transaction?
          (owner if rows.fees.key?(owner)) || pair&.id || root.id
        end
        # Validate every group against the original relationships. Deleting
        # one side first must not unblock a protected part in another group.
        kept = 0
        plans = groups.filter_map do |key, roots|
          pairs = Array.wrap(pairs_by_id[key])
          plan = new(user, rows, roots, pairs, refresh:)
          plan.validate!(bulk: true)
          plan
        rescue Forbidden, Conflict, Entry::SplitPartTransferredError
          kept += roots.size
          nil
        end

        plans.each { |plan| plan.destroy_entries!(schedule: false) }
        refresh.after_commit
        [ plans.sum { |plan| plan.roots.size }, kept, refresh ]
      end
    end

    # A DISTINCT outer join cannot be locked. Stabilize the two inputs
    # separately and then ask the normal, family-scoped policy.
    def writable_accounts(user, ids, visible_only: false)
      accounts = user.family.accounts.where(id: ids.uniq)
      accounts.order(:id).lock("FOR SHARE").pluck(:id)
      AccountShare.where(account_id: ids, user_id: user.id).order(:id).lock("FOR SHARE").pluck(:id)
      accounts = accounts.visible if visible_only
      accounts.writable_by(user).ids.to_set
    end

    private
      def locked
        attempts = 0
        begin
          Entry.transaction(requires_new: true) do
            Entry.connection.select_value(Entry.sanitize_sql_array(
              [ "SELECT set_config('lock_timeout', ?, true)", Transfer.edit_lock_timeout ]
            ))
            Entry.uncached { yield }
          end
        rescue Locks::Changed
          attempts += 1
          retry if attempts < 3
          raise Conflict
        end
      end
  end

  def initialize(user, rows, roots, pairs, refresh:)
    @user, @rows, @roots, @pairs, @refresh = user, rows, roots, pairs, refresh
    @fees = pairs.flat_map { |pair| rows.fees.fetch(pair.id, []) }
    @parts = (roots | fees).flat_map { |entry| rows.parts.fetch(entry.id, []) }
  end

  def validate!(bulk: false)
    raise Forbidden unless removed_entries.all? { |e| @rows.writable.include?(e.account_id) }
    raise Conflict if (roots | fees).any?(&:split_child?)
    raise Conflict if bulk && (fees - roots).any?
    raise Conflict if pairs.any? { |pair| pair.leg_ids.any? { |id| @rows.matches[id].many? } }

    # A fee with its own independent pairing must never take that pairing
    # with it. Nor may selecting its counterpart make a protected part safe.
    (roots | fees).each do |entry|
      next unless entry.transaction?
      matches = @rows.matches[entry.entryable_id]
      raise Conflict if matches.many?
      next unless (match = matches.first)
      raise Conflict if match.id == entry.transaction.transfer_id
      raise Conflict if entry.transaction.transfer_id && @rows.protected?(match)
    end
    raise Conflict if bulk && pairs.any? { |pair| @rows.protected_dependency?(pair) }

    parts.each do |part|
      matches = @rows.matches[part.entryable_id]
      if matches.many? || matches.any? { |pair| @rows.protected?(pair) }
        raise Entry::SplitPartTransferredError, "Remove the transfer on a split part before changing the split"
      end
    end
  end

  def removed_entries
    roots | fees | parts
  end

  def removed_pairs
    (pairs + removed_entries.flat_map { |entry| @rows.matches[entry.entryable_id] }).uniq.sort_by(&:id)
  end

  def review
    @review ||= Review.new(user:, roots:, fees:, parts:, pairs: removed_pairs, lock: true)
  end

  def verify_form!(token, action, target)
    # Older unsigned suggestion buttons may only reject an unchanged, plain
    # pending match. Explicit unlinking is a separate action.
    needs_review = fees.any? || pairs.any? { |pair| pair.notes.present? || (action == :reject && !pair.pending?) }
    review.verify!(token, action, target) if needs_review || token.present?
  end

  def destroy_entries!(schedule: true)
    removed_entries.each { |entry| refresh.add(entry.account) }
    # A selected fee is already removed by the transfer's dependent destroy.
    (roots - fees).each(&:destroy!)
    refresh.after_commit if schedule
  end

  def unlink!(reject:)
    fees.each { |fee| refresh.add(fee.account) }
    transfer = pairs.fetch(0)
    reject ? transfer.reject! : transfer.destroy!
    refresh.after_commit
  end

  def edit_fee!(entry, amount, token:)
    raise Forbidden unless @rows.writable.include?(entry.account_id)
    raise Conflict if entry.split_child? || @rows.matches[entry.entryable_id].any?
    if amount.zero?
      plan = self.class.new(user, @rows, [ entry ], [], refresh:)
      plan.validate!
      review.verify!(token, :clear_fee, entry)
      plan.destroy_entries!(schedule: false)
    else
      raise Conflict if @rows.parts.key?(entry.id)
      entry.update!(amount: amount)
      refresh.add(entry.account)
    end
  end
end
