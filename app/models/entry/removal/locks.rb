# The lock order matches transfer edits and unsplit: original matches, parents,
# then matches on parts and finally the parts. Discovering a new match after
# locking its leg requires starting over, never taking the locks in reverse.
class Entry::Removal::Locks
  class Changed < StandardError; end

  attr_reader :roots, :pairs, :fees, :parts, :matches, :writable, :endpoints

  def initialize(user, roots: [], transfer: nil)
    @user = user
    @roots = roots
    @transfer = transfer
  end

  def lock!
    root_ids = roots.map(&:id).to_set
    ids = roots.select(&:transaction?).map(&:entryable_id)
    primary = (@transfer ? [ @transfer.id ] : Transfer.involving(ids).ids).to_set
    owners = Transaction.where(id: ids).where.not(transfer_id: nil).pluck(:transfer_id)
    fee_ids = Transaction.where(transfer_id: primary).ids.to_set
    related = Transfer.involving(fee_ids).ids
    # An explicit unlink already holds the transfer lock. A nested match
    # might sort before it, so never wait on another editor for that row.
    mode = @transfer && related.any? ? "FOR UPDATE NOWAIT" : true
    locked = Transfer.where(id: primary | owners | related).order(:id).lock(mode).to_a
    @pairs = locked.select { |pair| primary.include?(pair.id) }
    raise Changed unless pairs.size == primary.size

    leg_ids = pairs.flat_map(&:leg_ids).to_set
    parent_ids = (leg_ids | ids | fee_ids).sort
    # A selected leg may itself be paired to a selected parent's child.
    # Don't wait on that parent while holding the child's transfer lock.
    cross = Entry.where(entryable_type: "Transaction", entryable_id: leg_ids).where.not(parent_entry_id: nil).exists?
    parents = lock_entries(parent_ids, root_ids, cross:)
    @roots = parents.select { |e| root_ids.include?(e.id) }
    @endpoints = parents.select { |e| e.transaction? && leg_ids.include?(e.entryable_id) }

    raise Changed unless @transfer || Transfer.involving(ids).ids.to_set == primary
    raise Changed unless Transaction.where(transfer_id: primary).ids.to_set == fee_ids
    raise Changed unless Transaction.where(id: ids).where.not(transfer_id: nil).pluck(:transfer_id).sort == owners.sort
    raise Changed if Transfer.involving(fee_ids).where.not(id: locked.map(&:id)).exists?

    fee_entries = parents.select { |e| e.transaction? && fee_ids.include?(e.entryable_id) }
    @fees = fee_entries.group_by { |e| e.transaction.transfer_id }
    children = lock_parts((roots + fee_entries).map(&:id))
    @parts = children.group_by(&:parent_entry_id)
    # Legacy data can share an unselected leg, too. Locking its transaction
    # prevents new pairings. An existing overlap makes the group ambiguous.
    overlaps = Transfer.involving(leg_ids).where.not(id: locked.map(&:id)).to_a
    @matches = Hash.new { |h, id| h[id] = [] }
    (locked + @part_pairs + overlaps).uniq.each do |pair|
      pair.leg_ids.each { |id| matches[id] << pair }
    end
    @dependents = (fee_entries + children).map(&:entryable_id).to_set
    @protected = Transfer.where(id: (locked + @part_pairs).map(&:id)).protected_matches.ids.to_set
    @writable = Entry::Removal.writable_accounts(@user, (parents + children).map(&:account_id))
    self
  end

  def protected?(pair)
    @protected.include?(pair.id)
  end

  def protected_dependency?(pair)
    protected?(pair) && pair.leg_ids.any? { |id| @dependents.include?(id) }
  end

  private
    def lock_entries(ids, root_ids, cross:)
      locked = Transaction.where(id: ids).order(:id).lock(cross ? "FOR UPDATE NOWAIT" : true).pluck(:id)
      raise Changed unless locked == ids

      entries = Entry.where(entryable_type: "Transaction", entryable_id: ids)
        .or(Entry.where(id: root_ids)).order(:id).lock("FOR NO KEY UPDATE").preload(:account, :entryable).to_a
      raise Changed unless entries.select(&:transaction?).map(&:entryable_id).sort == ids
      raise Changed unless (root_ids - entries.map(&:id)).empty?

      entries
    end

    def lock_parts(parent_ids)
      scope = Entry.where(parent_entry_id: parent_ids)
      ids = scope.pluck(:entryable_id).sort
      @part_pairs = Transfer.involving(ids).order(:id).lock.to_a
      return [] if ids.empty?

      raise Changed unless Transfer.lock_legs(ids) == ids
      children = scope.order(:id).lock.preload(:entryable, :account).to_a
      raise Changed unless children.map(&:entryable_id).sort == ids
      raise Changed if Transfer.involving(ids).where.not(id: @part_pairs.map(&:id)).exists?

      children
    end
end
