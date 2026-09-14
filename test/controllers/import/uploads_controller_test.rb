require "test_helper"
require Rails.root.join("test/support/wechat_xlsx_test_helper").to_s

class Import::UploadsControllerTest < ActionDispatch::IntegrationTest
  include WechatXlsxTestHelper

  setup do
    sign_in @user = users(:family_admin)
    @import = imports(:transaction)
  end

  test "show" do
    get import_upload_url(@import)
    assert_response :success
  end

  test "uploads valid csv by copy and pasting" do
    patch import_upload_url(@import), params: {
      import: {
        raw_file_str: file_fixture("imports/valid.csv").read,
        col_sep: ","
      }
    }

    assert_redirected_to import_configuration_url(@import, template_hint: true)
    assert_equal "CSV uploaded successfully.", flash[:notice]
  end

  test "uploads valid csv by file" do
    patch import_upload_url(@import), params: {
      import: {
        import_file: file_fixture_upload("imports/valid.csv"),
        col_sep: ","
      }
    }

    assert_redirected_to import_configuration_url(@import, template_hint: true)
    assert_equal "CSV uploaded successfully.", flash[:notice]
  end

  test "uploads an Alipay CSV with metadata before the header" do
    alipay_import = @user.family.imports.create!(type: "AlipayImport")
    content = <<~CSV
      支付宝交易记录明细查询
      账号:[example@example.com]
      交易时间,交易分类,交易对方,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号
      2024-01-02 12:30:00,餐饮美食,示例餐厅,午餐,支出,28.50,余额,交易成功,ALI-1
    CSV

    patch import_upload_url(alipay_import), params: {
      import: { raw_file_str: content, col_sep: "," }
    }

    assert_redirected_to import_configuration_url(alipay_import, template_hint: true)
    assert_equal content, alipay_import.reload.raw_file_str
  end

  test "uploads and normalizes an official-style WeChat Pay XLSX bill" do
    wechat_import = @user.family.imports.create!(type: "WechatPayImport")

    patch import_upload_url(wechat_import), params: {
      import: { import_file: wechat_xlsx_upload, col_sep: "," }
    }

    assert_redirected_to import_configuration_url(wechat_import, template_hint: true)
    assert_equal "交易时间", wechat_import.reload.csv_headers.first
    assert_not wechat_import.raw_file_str.start_with?("PK")
  end

  test "rejects a corrupt WeChat Pay XLSX bill" do
    wechat_import = @user.family.imports.create!(type: "WechatPayImport")
    corrupt_upload = Rack::Test::UploadedFile.new(
      StringIO.new("not a spreadsheet"),
      XLSX_CONTENT_TYPE,
      true,
      original_filename: "wechat-pay.xlsx"
    )

    patch import_upload_url(wechat_import), params: {
      import: { import_file: corrupt_upload, col_sep: "," }
    }

    assert_response :unprocessable_entity
    assert_equal I18n.t("import.uploads.show.payment_bill_invalid"), flash[:alert]
    assert_not wechat_import.reload.uploaded?
  end

  test "account select does not leak unshared family accounts (#1803)" do
    sign_in users(:family_member)

    get import_upload_url(@import)

    assert_response :success
    assert_select 'select[name="import[account_id]"] option', text: "Checking Account"
    assert_select 'select[name="import[account_id]"] option', text: "Collectable Account", count: 0
    assert_select 'select[name="import[account_id]"] option', text: "IOU (personal debt to friend)", count: 0
    assert_select 'select[name="import[account_id]"] option', text: "Plaid Depository Account", count: 0
  end

  test "respects SURE_IMPORT_MAX_NDJSON_SIZE_MB when uploading Sure import file (#3010)" do
    configured_limit = 2.megabytes
    SureImport.stubs(:max_ndjson_size).returns(configured_limit)

    sure_import = imports(:sure)
    oversized_file = Rack::Test::UploadedFile.new(
      StringIO.new("x" * (configured_limit + 1)),
      "application/x-ndjson",
      original_filename: "all.ndjson"
    )

    patch import_upload_url(sure_import), params: {
      import: { ndjson_file: oversized_file }
    }

    assert_response :unprocessable_entity
    assert_equal I18n.t("imports.create.file_too_large", max_size: configured_limit / 1.megabyte), flash[:alert]
  end

  test "invalid csv cannot be uploaded" do
    patch import_upload_url(@import), params: {
      import: {
        import_file: file_fixture_upload("imports/invalid.csv"),
        col_sep: ","
      }
    }

    assert_response :unprocessable_entity
    assert_equal "Must be valid CSV with headers and at least one row of data", flash[:alert]
  end
end
