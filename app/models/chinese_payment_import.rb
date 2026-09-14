class ChinesePaymentImport < TransactionImport
  after_create :set_payment_mappings

  FAILED_STATUS_PATTERNS = %w[失败 已关闭 交易关闭 未付款 等待付款].freeze
  FULL_REFUND_STATUS_PATTERNS = %w[已全额退款 全额退款 对方已退还].freeze
  INFLOW_PATTERNS = %w[收入 收款 转入 存入 提现 退款].freeze
  OUTFLOW_PATTERNS = %w[支出 付款 转出 充值 还款].freeze

  def generate_rows_from_csv
    rows.destroy_all

    mapped_rows = bill_records.map do |record|
      {
        source_row_number: record.fetch(:source_row_number),
        account: record.fetch(:account),
        date: record.fetch(:date),
        amount: record.fetch(:amount).to_s,
        currency: "CNY",
        name: record.fetch(:name),
        category: record.fetch(:category),
        tags: platform_name,
        notes: record.fetch(:notes)
      }
    end

    if mapped_rows.empty?
      errors.add(:base, I18n.t("imports.errors.no_payment_bill_records"))
      raise ActiveRecord::RecordInvalid, self
    end

    rows.insert_all!(mapped_rows)
    update_column(:rows_count, rows.count)
  end

  def import!
    transaction do
      mappings.each(&:create_mappable!)

      new_transactions = []
      claimed_entry_ids = Set.new
      claimed_external_ids = Set.new
      records_by_source_row = bill_records.index_by { |record| record.fetch(:source_row_number) }

      rows.ordered.each do |row|
        record = records_by_source_row[row.source_row_number]
        next unless record

        mapped_account = account || mappings.accounts.mappable_for(row.account)
        raise_unmapped_account!(row, mapped_account) unless mapped_account

        category = mappings.categories.mappable_for(row.category)
        tags = row.tags_list.map { |tag| mappings.tags.mappable_for(tag) }.compact
        external_id = record[:external_id]

        if external_id.present?
          external_key = [ mapped_account.id, external_id ]
          next if claimed_external_ids.include?(external_key)

          claimed_external_ids.add(external_key)
          existing_entry = mapped_account.entries.find_by(source: platform_source, external_id: external_id)
          next if existing_entry
        end

        adapter = Account::ProviderImportAdapter.new(mapped_account)
        duplicate_entry = adapter.find_duplicate_transaction(
          date: row.date_iso,
          amount: row.signed_amount,
          currency: "CNY",
          name: row.name,
          exclude_entry_ids: claimed_entry_ids
        )

        if duplicate_entry
          claim_existing_entry!(duplicate_entry, external_id)
          claimed_entry_ids.add(duplicate_entry.id)
          next
        end

        new_transactions << Transaction.new(
          category: category,
          tags: tags,
          kind: record.fetch(:funds_movement) ? :funds_movement : :standard,
          extra: { platform_source => record.fetch(:metadata) },
          entry: Entry.new(
            account: mapped_account,
            date: row.date_iso,
            amount: row.signed_amount,
            name: row.name,
            currency: "CNY",
            notes: row.notes,
            external_id: external_id,
            source: external_id.present? ? platform_source : nil,
            import: self,
            import_locked: true
          )
        )
      end

      Transaction.import!(new_transactions, recursive: true) if new_transactions.any?
    end
  end

  def csv_content_for_parsing(content = raw_file_str)
    csv_content = normalize_chinese_encoding(content.to_s).sub(/\A\uFEFF/, "")
    lines = csv_content.lines
    header_index = lines.index { |line| platform_header_line?(line) }
    normalized = header_index ? lines.drop(header_index).join : csv_content

    super(normalized)
  end

  def required_csv_header_groups
    [ date_headers, amount_headers, direction_headers ]
  end

  def mapping_steps
    steps = [ Import::CategoryMapping, Import::TagMapping ]
    steps << Import::AccountMapping if account.nil?
    steps
  end

  def column_keys
    base = %i[date amount name currency category tags notes]
    base.unshift(:account) if account.nil?
    base
  end

  private
    def set_payment_mappings
      assign_attributes(self.class.default_column_mappings)
      save!
    end

    # Import registers this callback by method name, so overriding it keeps the
    # mainland encoding behavior scoped to these two bill formats.
    def ensure_utf8_encoding
      return if raw_file_str.nil? || raw_file_str.bytesize.zero? || !will_save_change_to_raw_file_str?

      self.raw_file_str = normalize_chinese_encoding(raw_file_str)
    end

    def bill_records
      @bill_records ||= csv_rows.each_with_index.filter_map do |row, index|
        build_bill_record(row, index + 1)
      end
    end

    def build_bill_record(row, source_row_number)
      raw_date = bill_value(row, date_headers)
      raw_amount = bill_value(row, amount_headers)
      return if raw_date.blank? && raw_amount.blank?

      status = clean_bill_value(bill_value(row, status_headers))
      direction = clean_bill_value(bill_value(row, direction_headers))
      return if failed_status?(status) && !preserve_failed_record?(row, status, direction)

      amount = sanitize_number(raw_amount)
      return if amount.blank?

      amount = amount.to_d
      return if skip_fully_refunded_outflow? && !inflow_direction?(direction) && full_refund_status?(status)

      refund_amount = sanitize_number(bill_value(row, refund_headers)).to_d
      if outflow_direction?(direction) && refund_amount.positive?
        amount = [ amount - refund_amount, 0.to_d ].max
      end
      return if amount.zero? && (refund_amount.positive? || full_refund_status?(status))

      flow = cash_flow(direction, row)
      signed_amount = flow == :inflow ? amount : -amount
      external_id = clean_identifier(bill_value(row, order_id_headers))
      merchant_order_id = clean_identifier(bill_value(row, merchant_order_id_headers))
      counterparty = clean_bill_value(bill_value(row, counterparty_headers))
      description = clean_bill_value(bill_value(row, description_headers))
      payment_method = clean_bill_value(bill_value(row, payment_method_headers))
      category = clean_bill_value(bill_value(row, category_headers))
      raw_notes = clean_bill_value(bill_value(row, notes_headers))

      {
        source_row_number: source_row_number,
        account: normalized_payment_account(payment_method),
        date: normalized_date(raw_date),
        amount: signed_amount,
        name: counterparty.presence || description.presence || default_row_name,
        category: category,
        notes: combined_notes(description, raw_notes, external_id, merchant_order_id, refund_amount),
        external_id: external_id.presence || merchant_order_id.presence,
        funds_movement: neutral_direction?(direction),
        metadata: {
          "transaction_id" => external_id,
          "merchant_order_id" => merchant_order_id,
          "status" => status,
          "direction" => direction,
          "payment_method" => payment_method,
          "refund_amount" => refund_amount.positive? ? refund_amount.to_s("F") : nil
        }.compact
      }
    end

    def bill_value(row, aliases)
      csv_value(row, aliases.first, *aliases.drop(1))
    end

    def normalized_date(value)
      value.to_s.strip[/\d{4}[-\/]\d{1,2}[-\/]\d{1,2}/].to_s.tr("/", "-")
    end

    def clean_bill_value(value)
      value.to_s.strip.delete_prefix("`").strip
    end

    def clean_identifier(value)
      identifier = clean_bill_value(value)
      identifier unless identifier.blank? || identifier.in?(%w[- -- /])
    end

    def cash_flow(direction, row)
      return :inflow if inflow_direction?(direction)
      return :outflow if outflow_direction?(direction)

      searchable = [
        bill_value(row, category_headers),
        bill_value(row, description_headers),
        bill_value(row, notes_headers),
        bill_value(row, status_headers)
      ].join(" ")

      return :inflow if INFLOW_PATTERNS.any? { |pattern| searchable.include?(pattern) }
      return :outflow if OUTFLOW_PATTERNS.any? { |pattern| searchable.include?(pattern) }

      :outflow
    end

    def inflow_direction?(direction)
      direction.include?("收入") || direction == "收"
    end

    def outflow_direction?(direction)
      direction.include?("支出") || direction == "支"
    end

    def neutral_direction?(direction)
      !inflow_direction?(direction) && !outflow_direction?(direction)
    end

    def failed_status?(status)
      FAILED_STATUS_PATTERNS.any? { |pattern| status.include?(pattern) }
    end

    def preserve_failed_record?(_row, _status, _direction) = false

    def full_refund_status?(status)
      FULL_REFUND_STATUS_PATTERNS.any? { |pattern| status.include?(pattern) }
    end

    def skip_fully_refunded_outflow? = true

    def combined_notes(description, raw_notes, external_id, merchant_order_id, refund_amount)
      values = []
      values << description if description.present?
      values << raw_notes if raw_notes.present? && raw_notes != description
      values << "#{platform_name}交易号：#{external_id}" if external_id.present?
      values << "商家订单号：#{merchant_order_id}" if merchant_order_id.present?
      values << "退款金额：#{refund_amount.to_s("F")} CNY" if refund_amount.positive?
      values.join(" · ")
    end

    def claim_existing_entry!(entry, external_id)
      return if external_id.blank? || entry.external_id.present? || entry.source.present?

      entry.update!(external_id: external_id, source: platform_source)
    rescue ActiveRecord::RecordNotUnique
      # Another row or concurrent import already claimed this platform record.
      nil
    end

    def raise_unmapped_account!(row, mapped_account)
      return if mapped_account

      account_name = row.account.presence || "(blank)"
      message = I18n.t(
        "imports.errors.unmapped_account",
        row: row.source_row_number,
        account: account_name,
        default: "Row %{row}: Account '%{account}' is not mapped to an existing account."
      )
      errors.add(:base, message)
      raise Import::MappingError, message
    end

    def normalize_chinese_encoding(content)
      candidate = content.dup
      candidate.force_encoding(Encoding::UTF_8)
      return candidate if candidate.valid_encoding?

      content.dup.force_encoding("GB18030").encode("UTF-8", invalid: :replace, undef: :replace)
    end

    def platform_header_line?(line)
      values = CSV.parse_line(line, col_sep: col_sep)
      headers = Array(values).map { |value| normalize_header(value) }

      [ date_headers, amount_headers, direction_headers ].all? do |aliases|
        aliases.any? { |header| headers.include?(normalize_header(header)) }
      end
    rescue CSV::MalformedCSVError
      false
    end

    def date_headers = raise NotImplementedError
    def amount_headers = raise NotImplementedError
    def direction_headers = raise NotImplementedError
    def category_headers = []
    def counterparty_headers = []
    def description_headers = []
    def payment_method_headers = []
    def status_headers = []
    def order_id_headers = []
    def merchant_order_id_headers = []
    def refund_headers = []
    def notes_headers = []
    def platform_name = raise NotImplementedError
    def platform_source = raise NotImplementedError
    def default_payment_account = platform_name
    def normalized_payment_account(payment_method) = payment_method.presence || default_payment_account
end
