class WechatPayImport < ChinesePaymentImport
  XLSX_MIME_TYPES = %w[
    application/vnd.openxmlformats-officedocument.spreadsheetml.sheet
    application/zip
  ].freeze

  DATE_HEADERS = [ "交易时间" ].freeze
  AMOUNT_HEADERS = [ "金额(元)", "金额（元）", "金额" ].freeze
  DIRECTION_HEADERS = [ "收/支", "收支" ].freeze
  CATEGORY_HEADERS = [ "交易类型", "交易分类" ].freeze
  COUNTERPARTY_HEADERS = [ "交易对方", "对方名称" ].freeze
  DESCRIPTION_HEADERS = [ "商品", "商品说明", "商品名称" ].freeze
  PAYMENT_METHOD_HEADERS = [ "支付方式", "收/付款方式", "付款方式" ].freeze
  STATUS_HEADERS = [ "当前状态", "交易状态" ].freeze
  ORDER_ID_HEADERS = [ "交易单号", "交易订单号" ].freeze
  MERCHANT_ORDER_ID_HEADERS = [ "商户单号", "商家订单号" ].freeze
  NOTES_HEADERS = [ "备注" ].freeze

  DEFAULT_COLUMN_MAPPINGS = {
    signage_convention: "inflows_positive",
    date_col_label: DATE_HEADERS.first,
    date_format: "%Y-%m-%d",
    amount_col_label: AMOUNT_HEADERS.first,
    name_col_label: COUNTERPARTY_HEADERS.first,
    account_col_label: PAYMENT_METHOD_HEADERS.first,
    category_col_label: CATEGORY_HEADERS.first,
    notes_col_label: NOTES_HEADERS.first,
    number_format: "1,234.56",
    amount_type_strategy: "signed_amount"
  }.freeze

  def self.default_column_mappings = DEFAULT_COLUMN_MAPPINGS

  def csv_template
    CSV.parse(<<~CSV, headers: true)
      交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
      2026-09-01 12:30:00,商户消费,示例餐厅,午餐,支出,¥28.50,零钱,支付成功,420000000001,190000000001,
    CSV
  end

  def upload_file_type_allowed?(file)
    super || xlsx_upload?(file)
  end

  def normalized_upload_content(file)
    return super unless xlsx_upload?(file)

    XlsxParser.new(file.read).to_csv
  rescue XlsxParser::ParseError => error
    DebugLogEntry.capture(
      category: "imports",
      level: "warn",
      message: "WeChat Pay XLSX upload could not be parsed",
      source: "wechat_pay_import.xlsx",
      metadata: {
        import_id: id,
        filename: file.original_filename.to_s,
        content_type: file.content_type.to_s,
        error_class: error.class.name,
        error_message: error.message
      },
      family: family
    )
    raise Import::InvalidUploadedFileError, error.message
  end

  private

    def xlsx_upload?(file)
      File.extname(file.original_filename.to_s).casecmp?(".xlsx") || file.content_type.in?(XLSX_MIME_TYPES)
    end

    def date_headers = DATE_HEADERS
    def amount_headers = AMOUNT_HEADERS
    def direction_headers = DIRECTION_HEADERS
    def category_headers = CATEGORY_HEADERS
    def counterparty_headers = COUNTERPARTY_HEADERS
    def description_headers = DESCRIPTION_HEADERS
    def payment_method_headers = PAYMENT_METHOD_HEADERS
    def status_headers = STATUS_HEADERS
    def order_id_headers = ORDER_ID_HEADERS
    def merchant_order_id_headers = MERCHANT_ORDER_ID_HEADERS
    def notes_headers = NOTES_HEADERS
    def platform_name = "微信支付"
    def platform_source = "wechat_pay"
    def default_payment_account = "微信零钱"
    def skip_fully_refunded_outflow? = false

    def normalized_payment_account(payment_method)
      payment_method = payment_method.to_s.split(/[&＆]/, 2).first.to_s.strip
      return "微信零钱" if payment_method.blank? || payment_method == "零钱"
      return "微信零钱通" if payment_method == "零钱通"

      payment_method
    end
end
