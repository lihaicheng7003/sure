class AlipayImport < ChinesePaymentImport
  DATE_HEADERS = [ "交易时间", "交易创建时间", "付款时间" ].freeze
  AMOUNT_HEADERS = [ "金额", "金额（元）", "金额(元)" ].freeze
  DIRECTION_HEADERS = [ "收/支", "收支" ].freeze
  CATEGORY_HEADERS = [ "交易分类", "交易类型", "类型" ].freeze
  COUNTERPARTY_HEADERS = [ "交易对方", "对方名称" ].freeze
  DESCRIPTION_HEADERS = [ "商品说明", "商品名称" ].freeze
  PAYMENT_METHOD_HEADERS = [ "收/付款方式", "付款方式", "支付方式" ].freeze
  STATUS_HEADERS = [ "交易状态", "当前状态" ].freeze
  ORDER_ID_HEADERS = [ "交易订单号", "交易号" ].freeze
  MERCHANT_ORDER_ID_HEADERS = [ "商家订单号", "商户订单号" ].freeze
  REFUND_HEADERS = [ "成功退款（元）", "成功退款(元)", "退款金额" ].freeze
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
      交易时间,交易分类,交易对方,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号,商家订单号,备注
      2026-09-01 12:30:00,餐饮美食,示例餐厅,午餐,支出,28.50,招商银行储蓄卡,交易成功,202609010001,M202609010001,
    CSV
  end

  private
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
    def refund_headers = REFUND_HEADERS
    def notes_headers = NOTES_HEADERS
    def platform_name = "支付宝"
    def platform_source = "alipay"
    def default_payment_account = "支付宝余额"

    def normalized_payment_account(payment_method)
      payment_method = payment_method.to_s.split(/[&＆]/, 2).first.to_s.strip
      return "支付宝余额" if payment_method.blank? || payment_method == "余额"
      return "支付宝余额宝" if payment_method == "余额宝"

      payment_method
    end

    # Alipay emits a successful refund as a separate inflow while marking the
    # original purchase "交易关闭". Keep that closed outflow only when a refund
    # row in the same bill references its merchant order, so the two records
    # net correctly. Unmatched closed attempts remain excluded.
    def preserve_failed_record?(row, status, direction)
      return false unless status.include?("交易关闭") && outflow_direction?(direction)

      merchant_order_id = clean_identifier(bill_value(row, merchant_order_id_headers))
      merchant_order_id.present? && refunded_merchant_order_ids.include?(merchant_order_id)
    end

    def refunded_merchant_order_ids
      @refunded_merchant_order_ids ||= csv_rows.filter_map do |row|
        searchable = [
          bill_value(row, category_headers),
          bill_value(row, description_headers),
          bill_value(row, status_headers)
        ].join(" ")
        next unless searchable.include?("退款")

        clean_identifier(bill_value(row, merchant_order_id_headers))
      end.to_set
    end
end
