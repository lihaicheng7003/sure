require "cgi"
require "stringio"
require "zip"

module WechatXlsxTestHelper
  XLSX_CONTENT_TYPE = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"

  def build_wechat_xlsx
    strings = []
    string_index = lambda do |value|
      strings.index(value) || strings.push(value).length - 1
    end
    shared_cell = lambda do |reference, value|
      %(<c r="#{reference}" t="s"><v>#{string_index.call(value)}</v></c>)
    end
    numeric_cell = ->(reference, value) { %(<c r="#{reference}"><v>#{value}</v></c>) }

    headers = [ "交易时间", "交易类型", "交易对方", "商品", "收/支", "金额(元)", "支付方式", "当前状态", "交易单号", "商户单号", "备注" ]
    first_row = [ "商户消费", "示例餐厅", "午餐", "支出", "零钱", "支付成功", "WX-XLSX-1", "MERCHANT-1", "/" ]
    second_row = [ "微信红包", "示例好友", "红包", "收入", "零钱", "已存入零钱", "WX-XLSX-2", "MERCHANT-2", "/" ]

    rows = []
    rows << %(<row r="1">#{shared_cell.call("A1", "微信支付账单明细")}</row>)
    rows << %(<row r="2"/>)
    rows << %(<row r="3"><c r="C3" s="1"/></row>)
    rows << %(<row r="17">#{shared_cell.call("A17", "----------------------微信支付账单明细列表--------------------")}</row>)
    rows << %(<row r="18">#{headers.each_with_index.map { |value, index| shared_cell.call("#{("A".ord + index).chr}18", value) }.join}</row>)
    rows << transaction_row_xml(19, excel_serial(2024, 5, 1, 12, 30), "28.50", first_row, shared_cell, numeric_cell)
    rows << transaction_row_xml(20, excel_serial(2024, 5, 2, 13, 0), "200.00", second_row, shared_cell, numeric_cell)

    shared_strings_xml = <<~XML
      <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
      <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="#{strings.length}" uniqueCount="#{strings.length}">
        #{strings.map { |value| "<si><t>#{CGI.escapeHTML(value)}</t></si>" }.join}
      </sst>
    XML
    worksheet_xml = <<~XML
      <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
      <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        <sheetData>#{rows.join}</sheetData>
      </worksheet>
    XML
    workbook_xml = <<~XML
      <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
      <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><workbookPr date1904="false"/></workbook>
    XML

    buffer = Zip::OutputStream.write_buffer do |archive|
      {
        "xl/sharedStrings.xml" => shared_strings_xml,
        "xl/worksheets/sheet1.xml" => worksheet_xml,
        "xl/workbook.xml" => workbook_xml
      }.each do |name, content|
        archive.put_next_entry(name)
        archive.write(content)
      end
    end
    buffer.rewind
    buffer.read
  end

  def wechat_xlsx_upload
    Rack::Test::UploadedFile.new(
      StringIO.new(build_wechat_xlsx),
      XLSX_CONTENT_TYPE,
      true,
      original_filename: "wechat-pay.xlsx"
    )
  end

  private
    def transaction_row_xml(number, date, amount, values, shared_cell, numeric_cell)
      string_columns = %w[B C D E G H I J K]
      string_cells = string_columns.zip(values).map { |column, value| shared_cell.call("#{column}#{number}", value) }

      %(<row r="#{number}">#{numeric_cell.call("A#{number}", date)}#{string_cells.first(4).join}#{numeric_cell.call("F#{number}", amount)}#{string_cells.drop(4).join}</row>)
    end

    def excel_serial(year, month, day, hour, minute)
      (Time.utc(year, month, day, hour, minute) - Time.utc(1899, 12, 30)) / 86_400.0
    end
end
