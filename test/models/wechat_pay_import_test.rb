require "test_helper"
require Rails.root.join("test/support/wechat_xlsx_test_helper").to_s

class WechatPayImportTest < ActiveSupport::TestCase
  include WechatXlsxTestHelper

  setup do
    @family = families(:dylan_family)
    @account = accounts(:depository)
  end

  test "detects WeChat Pay preamble, currency symbols, and income signs" do
    import = wechat_import(<<~CSV)
      微信支付账单明细,,,,,,,,,,
      微信昵称：[示例用户],,,,,,,,,,
      共2笔记录,,,,,,,,,,
      交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
      2024-05-01 12:00:00,商户消费,示例餐厅,午餐,支出,¥28.50,零钱&优惠,支付成功,`WX-1,`M-WX-1,
      2024-05-02 13:00:00,微信红包,示例好友,红包,收入,¥200.00,零钱,已存入零钱,WX-2,,
    CSV

    assert_equal "交易时间", import.csv_headers.first

    import.generate_rows_from_csv
    rows = import.rows.ordered

    assert_equal BigDecimal("28.5"), rows.first.signed_amount
    assert_equal BigDecimal("-200"), rows.second.signed_amount
    assert_equal "微信零钱", rows.first.account
    assert_equal "微信支付", rows.first.tags
  end

  test "converts an official-style XLSX export before parsing transactions" do
    import = @family.imports.create!(type: "WechatPayImport", account: @account)
    normalized_csv = import.normalized_upload_content(wechat_xlsx_upload)
    import.update!(raw_file_str: normalized_csv, col_sep: ",")

    assert_equal "交易时间", import.csv_headers.first

    import.generate_rows_from_csv
    rows = import.rows.ordered

    assert_equal 2, rows.count
    assert_equal "2024-05-01", rows.first.date
    assert_equal BigDecimal("28.5"), rows.first.signed_amount
    assert_equal BigDecimal("-200"), rows.second.signed_amount
    assert_includes rows.first.notes, "WX-XLSX-1"
  end

  test "rejects a corrupt XLSX upload" do
    import = @family.imports.create!(type: "WechatPayImport", account: @account)
    upload = Rack::Test::UploadedFile.new(
      StringIO.new("not a spreadsheet"),
      XLSX_CONTENT_TYPE,
      true,
      original_filename: "wechat-pay.xlsx"
    )

    assert_raises(Import::InvalidUploadedFileError) do
      import.normalized_upload_content(upload)
    end
  end

  test "rejects an XLSX worksheet with a cell beyond the supported column limit" do
    worksheet = <<~XML
      <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <sheetData><row r="1"><c r="BM1"><v>1</v></c></row></sheetData>
      </worksheet>
    XML
    content = Zip::OutputStream.write_buffer do |archive|
      archive.put_next_entry("xl/worksheets/sheet1.xml")
      archive.write(worksheet)
    end.tap(&:rewind).read

    error = assert_raises(WechatPayImport::XlsxParser::ParseError) do
      WechatPayImport::XlsxParser.new(content).to_csv
    end

    assert_includes error.message, "too many columns"
  end

  test "keeps neutral balance movements out of budget analytics" do
    import = wechat_import(<<~CSV)
      交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
      2024-06-01 12:00:00,零钱提现,微信支付,提现到银行卡,不计收支,100.00,零钱,提现成功,WX-MOVE-1,,
    CSV

    prepare_and_publish(import)
    entry = import.entries.first

    assert_equal BigDecimal("-100"), entry.amount
    assert_equal "funds_movement", entry.transaction.kind
    assert_equal "wechat_pay", entry.source
  end

  test "skips failed payments and keeps both sides of WeChat refunds" do
    import = wechat_import(<<~CSV)
      交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
      2024-07-01 12:00:00,商户消费,商户甲,商品甲,支出,10.00,零钱,支付失败,WX-FAIL,,
      2024-07-02 12:00:00,商户消费,商户乙,商品乙,支出,20.00,零钱,已全额退款,WX-REFUND,,
      2024-07-03 12:00:00,商户退款,商户乙,商品乙退款,收入,20.00,零钱,已全额退款,WX-REFUND-IN,,
      2024-07-03 12:00:00,商户消费,商户丙,商品丙,支出,30.00,零钱,支付成功,WX-OK,,
    CSV

    import.generate_rows_from_csv

    assert_equal 3, import.rows.count
    assert_equal BigDecimal("30"), import.rows.sum(&:signed_amount)
    assert_equal [ "商户乙", "商户乙", "商户丙" ], import.rows.ordered.pluck(:name)
  end

  test "rejects a file with no completed payment records" do
    import = wechat_import(<<~CSV)
      交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
      2024-07-01 12:00:00,商户消费,商户甲,商品甲,支出,10.00,零钱,支付失败,WX-FAIL,,
    CSV

    error = assert_raises(ActiveRecord::RecordInvalid) { import.generate_rows_from_csv }

    assert_includes error.record.errors[:base], I18n.t("imports.errors.no_payment_bill_records")
    assert_equal 0, import.rows_count
  end

  private
    def wechat_import(content)
      @family.imports.create!(type: "WechatPayImport", account: @account, raw_file_str: content, col_sep: ",")
    end

    def prepare_and_publish(import)
      import.generate_rows_from_csv
      import.sync_mappings
      import.reload.publish
      assert_equal "complete", import.status
    end
end
