require "stringio"
require "zip"
require "rexml/parsers/pullparser"

class WechatPayImport::XlsxParser
  ParseError = Class.new(StandardError)

  MAX_UNCOMPRESSED_BYTES = 50.megabytes
  # Official exports include an explanatory preamble before the 10,000-row bill.
  MAX_WORKSHEET_ROWS = 10_100
  MAX_COLUMNS = 64
  MAX_CELLS_PER_ROW = 64
  MAX_SHARED_STRINGS = 100_000
  MAX_CELL_VALUE_BYTES = 64.kilobytes

  def initialize(content)
    @content = content
    @bytes_read = 0
  end

  def to_csv
    csv_content = nil

    Zip::File.open_buffer(StringIO.new(@content)) do |archive|
      @archive = archive
      rows = worksheet_rows
      header_index = rows.index { |row| header_row?(row) }
      raise ParseError, "The WeChat Pay header row could not be found." unless header_index

      headers = rows.fetch(header_index)
      date_column_index = matching_header_index(headers, WechatPayImport::DATE_HEADERS)

      csv_content = CSV.generate do |csv|
        csv << headers
        rows.drop(header_index + 1).each do |row|
          next if row.compact_blank.empty?

          row[date_column_index] = excel_datetime(row[date_column_index])
          csv << row
        end
      end
    end

    csv_content
  rescue ParseError
    raise
  rescue Zip::Error, REXML::ParseException, ArgumentError, TypeError => error
    raise ParseError, "The WeChat Pay spreadsheet could not be read.", cause: error
  ensure
    @archive = nil
  end

  private
    def worksheet_rows
      entry = @archive.entries
        .select { |candidate| candidate.name.match?(%r{\Axl/worksheets/[^/]+\.xml\z}) }
        .min_by(&:name)
      raise ParseError, "The WeChat Pay spreadsheet has no worksheet." unless entry

      parse_worksheet(read_entry(entry))
    end

    def shared_strings
      return @shared_strings if defined?(@shared_strings)

      entry = @archive.find_entry("xl/sharedStrings.xml")
      return @shared_strings = [] unless entry

      @shared_strings = parse_shared_strings(read_entry(entry))
    end

    # Pull parsing avoids constructing a DOM whose object graph can greatly
    # exceed the uncompressed XML size. Limits are enforced while reading, so
    # maliciously sparse columns and oversized rows fail before allocation.
    def parse_worksheet(content)
      rows = []
      row = nil
      row_cells = 0
      cell = nil
      capture = nil
      parser = REXML::Parsers::PullParser.new(content)

      while parser.has_next?
        event = parser.pull
        if event.start_element?
          name = local_name(event[0])
          case name
          when "row"
            raise ParseError, "The WeChat Pay spreadsheet has too many rows." if rows.size >= MAX_WORKSHEET_ROWS

            row = []
            row_cells = 0
          when "c"
            next unless row
            raise ParseError, "The WeChat Pay spreadsheet has too many cells in one row." if row_cells >= MAX_CELLS_PER_ROW

            attributes = event[1]
            row_cells += 1
            cell = {
              index: column_index(attributes["r"]),
              type: attributes["t"],
              value: +""
            }
          when "v"
            capture = :value if cell
          when "t"
            capture = :inline if cell && cell[:type] == "inlineStr"
          end
        elsif event.text? && capture && cell
          cell[:value] << event[0].to_s
          raise ParseError, "The WeChat Pay spreadsheet contains an oversized cell." if cell[:value].bytesize > MAX_CELL_VALUE_BYTES
        elsif event.end_element?
          name = local_name(event[0])
          case name
          when "v", "t"
            capture = nil
          when "c"
            if row && cell
              row[cell[:index]] = decoded_cell_value(cell)
            end
            cell = nil
            capture = nil
          when "row"
            if row
              row.pop while !row.empty? && row.last.nil?
              rows << row
            end
            row = nil
          end
        end
      end

      rows
    end

    def parse_shared_strings(content)
      strings = []
      current = nil
      capture_text = false
      parser = REXML::Parsers::PullParser.new(content)

      while parser.has_next?
        event = parser.pull
        if event.start_element?
          case local_name(event[0])
          when "si"
            raise ParseError, "The WeChat Pay spreadsheet has too many shared strings." if strings.size >= MAX_SHARED_STRINGS
            current = +""
          when "t"
            capture_text = !current.nil?
          end
        elsif event.text? && capture_text
          current << event[0].to_s
          raise ParseError, "The WeChat Pay spreadsheet contains an oversized cell." if current.bytesize > MAX_CELL_VALUE_BYTES
        elsif event.end_element?
          case local_name(event[0])
          when "t"
            capture_text = false
          when "si"
            strings << current.to_s
            current = nil
          end
        end
      end

      strings
    end

    def decoded_cell_value(cell)
      return cell[:value] if cell[:type] == "inlineStr"
      return if cell[:value].empty?

      cell[:type] == "s" ? shared_strings.fetch(Integer(cell[:value], 10)) : cell[:value]
    rescue IndexError, ArgumentError
      raise ParseError, "The WeChat Pay spreadsheet contains an invalid shared string reference."
    end

    def read_entry(entry)
      remaining = MAX_UNCOMPRESSED_BYTES - @bytes_read
      raise ParseError, "The WeChat Pay spreadsheet is too large to process." if remaining <= 0 || entry.size > remaining

      content = entry.get_input_stream.read(remaining + 1)
      raise ParseError, "The WeChat Pay spreadsheet is too large to process." if content.bytesize > remaining
      raise ParseError, "The WeChat Pay spreadsheet contains unsupported XML declarations." if content.match?(/<!DOCTYPE|<!ENTITY/i)

      @bytes_read += content.bytesize
      content
    end

    def column_index(reference)
      letters = reference.to_s[/\A[A-Z]+/]
      raise ParseError, "The WeChat Pay spreadsheet contains an invalid cell reference." unless letters

      index = letters.each_byte.reduce(0) { |value, byte| value * 26 + byte - 64 } - 1
      raise ParseError, "The WeChat Pay spreadsheet contains too many columns." if index >= MAX_COLUMNS

      index
    end

    def header_row?(row)
      [
        WechatPayImport::DATE_HEADERS,
        WechatPayImport::AMOUNT_HEADERS,
        WechatPayImport::DIRECTION_HEADERS
      ].all? { |aliases| matching_header_index(row, aliases) }
    end

    def matching_header_index(row, aliases)
      normalized_aliases = aliases.map { |header| normalize_header(header) }
      row.index { |value| normalized_aliases.include?(normalize_header(value)) }
    end

    def normalize_header(header)
      header.to_s.strip.downcase.gsub(/\*/, "").gsub(/[\s-]+/, "_")
    end

    def excel_datetime(value)
      return value unless value.to_s.match?(/\A\d+(?:\.\d+)?\z/)

      base_time = workbook_uses_1904_dates? ? Time.utc(1904, 1, 1) : Time.utc(1899, 12, 30)
      seconds = (BigDecimal(value.to_s) * 86_400).round
      (base_time + seconds).strftime("%Y-%m-%d %H:%M:%S")
    end

    def workbook_uses_1904_dates?
      return @workbook_uses_1904_dates if defined?(@workbook_uses_1904_dates)

      entry = @archive.find_entry("xl/workbook.xml")
      return @workbook_uses_1904_dates = false unless entry

      parser = REXML::Parsers::PullParser.new(read_entry(entry))
      date1904 = nil
      while parser.has_next?
        event = parser.pull
        next unless event.start_element? && local_name(event[0]) == "workbookPr"

        date1904 = event[1]["date1904"]
        break
      end
      @workbook_uses_1904_dates = date1904.to_s.in?([ "1", "true" ])
    end

    def local_name(name)
      name.to_s.split(":").last
    end
end
