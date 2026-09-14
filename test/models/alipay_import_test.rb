require "test_helper"

class AlipayImportTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @account = accounts(:depository)
  end

  test "applies fixed Alipay mappings after create" do
    import = @family.imports.create!(type: "AlipayImport")

    AlipayImport.default_column_mappings.each do |attribute, value|
      assert_equal value, import.public_send(attribute)
    end
  end

  test "detects the header after the Alipay preamble and normalizes rows" do
    import = alipay_import(<<~CSV)
      支付宝交易记录明细查询
      账号:[example@example.com]
      起始日期:[2024-01-01]    终止日期:[2024-01-31]
      交易时间,交易分类,交易对方,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号,商家订单号,备注
      2024-01-02 12:30:00,餐饮美食,示例餐厅,午餐,支出,28.50,招商银行储蓄卡,交易成功,`202401020001,`M202401020001,工作餐
      2024-01-03 08:00:00,收入,示例公司,工资,收入,"8,000.00",支付宝余额,交易成功,202401030001,,
    CSV

    assert_equal "交易时间", import.csv_headers.first

    import.generate_rows_from_csv
    rows = import.rows.ordered

    assert_equal 2, rows.count
    assert_equal Date.new(2024, 1, 2), Date.parse(rows.first.date)
    assert_equal BigDecimal("28.5"), rows.first.signed_amount
    assert_equal BigDecimal("-8000"), rows.second.signed_amount
    assert_equal "招商银行储蓄卡", rows.first.account
    assert_equal "支付宝", rows.first.tags
    assert_includes rows.first.notes, "202401020001"
  end

  test "supports legacy headers, nets partial refunds, and skips failed or fully refunded expenses" do
    import = alipay_import(<<~CSV)
      支付宝交易记录明细列表
      交易创建时间,类型,交易对方,商品名称,金额（元）,收/支,交易状态,付款方式,交易号,商户订单号,成功退款（元）,备注
      2024-02-01 10:00:00,消费,商户甲,商品甲,100.00,支出,交易成功,余额,OLD-1,M-1,20.00,部分退款
      2024-02-02 10:00:00,消费,商户乙,商品乙,50.00,支出,已全额退款,余额,OLD-2,M-2,0.00,
      2024-02-03 10:00:00,消费,商户丙,商品丙,30.00,支出,交易关闭,余额,OLD-3,M-3,0.00,
    CSV

    import.generate_rows_from_csv

    assert_equal 1, import.rows.count
    assert_equal BigDecimal("80"), import.rows.first.signed_amount
    assert_includes import.rows.first.notes, "退款金额：20.0 CNY"
  end

  test "keeps a closed purchase when a separate refund references the same merchant order" do
    import = alipay_import(<<~CSV)
      交易时间,交易分类,交易对方,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号,商家订单号,备注
      2024-02-10 12:01:00,退款,商户甲,退款-商品甲,不计收支,149.89,工商银行储蓄卡(3063)&优惠,退款成功,REFUND-1,MATCHED-1,
      2024-02-10 12:00:00,数码电器,商户甲,商品甲,支出,149.89,工商银行储蓄卡(3063)&银行立减金,交易关闭,ORDER-1,MATCHED-1,
      2024-02-10 11:00:00,数码电器,商户乙,未付款商品,支出,88.00,工商银行储蓄卡(3063),交易关闭,ORDER-2,UNMATCHED-2,
    CSV

    import.generate_rows_from_csv
    rows = import.rows.ordered

    assert_equal 2, rows.count
    assert_equal BigDecimal("0"), rows.sum(&:signed_amount)
    assert_equal [ "工商银行储蓄卡(3063)" ], rows.pluck(:account).uniq
  end

  test "publishes metadata and does not duplicate the same Alipay order" do
    content = <<~CSV
      交易时间,交易分类,交易对方,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号,商家订单号,备注
      2024-03-01 12:00:00,餐饮美食,示例餐厅,午餐,支出,36.00,余额,交易成功,ALI-ORDER-1,ALI-MERCHANT-1,
    CSV

    first_import = alipay_import(content)
    prepare_and_publish(first_import)
    entry = first_import.entries.first

    assert_equal "alipay", entry.source
    assert_equal "ALI-ORDER-1", entry.external_id
    assert_equal "ALI-MERCHANT-1", entry.transaction.extra.dig("alipay", "merchant_order_id")
    assert entry.import_locked?

    second_import = alipay_import(content)
    second_import.generate_rows_from_csv
    second_import.sync_mappings

    assert_no_difference([ "Entry.count", "Transaction.count" ]) do
      second_import.publish
    end
    assert_equal "complete", second_import.status
  end

  test "decodes a GB18030 Alipay export" do
    content = <<~CSV.encode("GB18030")
      支付宝交易记录明细查询
      交易时间,交易分类,交易对方,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号,商家订单号,备注
      2024-04-01 09:00:00,交通出行,地铁,乘车码,支出,3.00,余额,交易成功,GB-1,,
    CSV

    import = alipay_import(content)
    import.generate_rows_from_csv

    assert_equal "地铁", import.rows.first.name
    assert_equal BigDecimal("3"), import.rows.first.signed_amount
  end

  private
    def alipay_import(content)
      @family.imports.create!(type: "AlipayImport", account: @account, raw_file_str: content, col_sep: ",")
    end

    def prepare_and_publish(import)
      import.generate_rows_from_csv
      import.sync_mappings
      import.reload.publish
      assert_equal "complete", import.status
    end
end
