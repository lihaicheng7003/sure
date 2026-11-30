# frozen_string_literal: true

class Import::Preflight
  Response = Struct.new(:status, :payload, keyword_init: true)

  class PreflightError < StandardError
    attr_reader :status, :payload

    def initialize(response)
      @status = response.status
      @payload = response.payload
      super(response.payload[:message])
    end
  end

  CONFIG_PARAM_KEYS = %i[
    date_col_label
    amount_col_label
    name_col_label
    category_col_label
    tags_col_label
    notes_col_label
    account_col_label
    qty_col_label
    ticker_col_label
    price_col_label
    entity_type_col_label
    currency_col_label
    exchange_operating_mic_col_label
    date_format
    number_format
    signage_convention
    col_sep
    amount_type_strategy
    amount_type_inflow_value
    rows_to_skip
  ].freeze

  PARAM_KEYS = ([
    :type,
    :account_id,
    :file,
    :raw_file_content
  ] + CONFIG_PARAM_KEYS).freeze

  UNSUPPORTED_PREFLIGHT_IMPORT_TYPES = %w[PdfImport QifImport MonarchImport].freeze
  IMPORT_TYPES = (Import::TYPES - UNSUPPORTED_PREFLIGHT_IMPORT_TYPES).freeze

  def initialize(family:, params:)
    @family = family
    @params = params.to_h.symbolize_keys
  end

  def call
    type = preflight_import_type
    return invalid_import_type_response unless type

    type == "SureImport" ? sure_import_response : csv_import_response(type)
  rescue PreflightError => e
    Response.new(status: e.status, payload: e.payload)
  end

  private
    attr_reader :family, :params

    def preflight_import_type
      type = params[:type].to_s
      return "TransactionImport" if type.blank?

      type if IMPORT_TYPES.include?(type)
    end

    def invalid_import_type_response
      Response.new(
        status: :unprocessable_entity,
        payload: {
          error: "invalid_import_type",
          message: "type must be one of: #{IMPORT_TYPES.join(', ')}"
        }
      )
    end

    def sure_import_response
      upload_attributes = sure_import_upload_attributes
      return missing_sure_content_response unless upload_attributes

      content, filename, content_type, byte_size = upload_attributes
      Response.new(
        status: :ok,
        payload: {
          data: sure_import_preflight_payload(content, filename, content_type, byte_size)
        }
      )
    end

    def csv_import_response(type)
      import = family.imports.build(import_config_params.merge(type: type))
      upload_attributes = csv_upload_attributes(import)
      return missing_csv_content_response unless upload_attributes

      content, filename, content_type, byte_size = upload_attributes
      import.raw_file_str = content
      import.account = preflight_account if params[:account_id].present?
      apply_import_defaults(import)

      return unsupported_import_type_response unless import.requires_csv_workflow?

      unless import.valid?
        return Response.new(
          status: :ok,
          payload: {
            data: csv_preflight_payload(
              import: import,
              type: type,
              filename: filename,
              content_type: content_type,
              byte_size: byte_size,
              parsed_rows_count: 0,
              csv_headers: [],
              missing_required_headers: [],
              errors: validation_errors(import),
              warnings: []
            )
          }
        )
      end

      csv_content = import.csv_content_for_parsing(content)
      csv = Import.parse_csv_str(csv_content, col_sep: import.col_sep)
      parsed_rows_count = csv.length
      csv_headers = Array(csv.headers).compact
      missing_required_headers = missing_required_headers(import, csv_headers)
      errors = validation_errors(import)

      if missing_required_headers.any?
        errors << {
          code: "missing_required_headers",
          message: "Missing required columns: #{missing_required_headers.join(', ')}"
        }
      end

      if parsed_rows_count.zero?
        errors << {
          code: "no_data_rows",
          message: "No data rows were found."
        }
      end

      warnings = []
      warnings << "Row count exceeds this import type's publish limit." if parsed_rows_count > import.max_row_count

      Response.new(
        status: :ok,
        payload: {
          data: csv_preflight_payload(
            import: import,
            type: type,
            filename: filename,
            content_type: content_type,
            byte_size: byte_size,
            parsed_rows_count: parsed_rows_count,
            csv_headers: csv_headers,
            missing_required_headers: missing_required_headers,
            errors: errors,
            warnings: warnings
          )
        }
      )
    end

    def import_config_params
      params.slice(*CONFIG_PARAM_KEYS)
    end

    def preflight_account
      raise ActiveRecord::RecordNotFound unless Api::V1::BaseController.valid_uuid?(params[:account_id])

      family.accounts.find(params[:account_id])
    end

    def csv_upload_attributes(import)
      if params[:file].present?
        csv_file_upload_attributes(params[:file], import)
      elsif params[:raw_file_content].present?
        csv_raw_content_attributes(params[:raw_file_content].to_s)
      end
    end

    def csv_file_upload_attributes(file, import)
      raise_response csv_file_too_large_response if file.size > Import.max_csv_size
      raise_response invalid_csv_file_type_response unless import.upload_file_type_allowed?(file)

      [
        import.normalized_upload_content(file),
        file.original_filename.presence || "import.csv",
        file.content_type.presence || "text/csv",
        file.size
      ]
    rescue Import::InvalidUploadedFileError
      raise_response invalid_payment_bill_response
    end

    def csv_raw_content_attributes(content)
      raise_response csv_content_too_large_response if content.bytesize > Import.max_csv_size

      [ content, "import.csv", "text/csv", content.bytesize ]
    end

    def sure_import_upload_attributes
      if params[:file].present?
        sure_import_file_upload_attributes(params[:file])
      elsif params[:raw_file_content].present?
        sure_import_raw_content_attributes(params[:raw_file_content].to_s)
      end
    end

    def sure_import_file_upload_attributes(file)
      raise_response sure_file_too_large_response if file.size > SureImport.max_ndjson_size

      extension = File.extname(file.original_filename.to_s).downcase
      unless SureImport::ALLOWED_NDJSON_CONTENT_TYPES.include?(file.content_type) || extension.in?(%w[.ndjson .json])
        raise_response invalid_sure_file_type_response
      end

      [
        file.read,
        file.original_filename.presence || "sure-import.ndjson",
        file.content_type.presence || "application/x-ndjson",
        file.size
      ]
    end

    def sure_import_raw_content_attributes(content)
      raise_response sure_content_too_large_response if content.bytesize > SureImport.max_ndjson_size

      [ content, "sure-import.ndjson", "application/x-ndjson", content.bytesize ]
    end

    def sure_import_preflight_payload(content, filename, content_type, byte_size)
      result = SureImport::Preflight.new(
        family: family,
        content: content
      ).call
      stats = result.stats
      # result.warnings are {code, message} hashes internally, but the published
      # OpenAPI contract documents preflight warnings as strings. Surface the
      # human-readable message at the API boundary so the array stays homogeneous and
      # contract-generated clients can still deserialize it.
      warnings = result.warnings.map { |warning| warning.is_a?(Hash) ? warning[:message] : warning }
      warnings << "No importable records were found." if stats[:rows_count].positive? && (stats[:entity_counts] || {}).values.sum.zero?
      warnings << "Row count exceeds this import type's publish limit." if stats[:rows_count] > SureImport.max_row_count

      {
        type: "SureImport",
        valid: result.valid?,
        content: content_payload(filename, content_type, byte_size),
        stats: stats,
        errors: result.errors,
        warnings: warnings
      }
    end

    def content_payload(filename, content_type, byte_size)
      {
        filename: filename,
        content_type: content_type,
        byte_size: byte_size
      }
    end

    def apply_import_defaults(import)
      return unless import.class.respond_to?(:default_column_mappings)

      import.class.default_column_mappings.each do |attribute, value|
        import.public_send("#{attribute}=", value) if import.public_send(attribute).blank?
      end
    end

    def validation_errors(import)
      import.errors.full_messages.map { |message| { code: "validation_failed", message: message } }
    end

    def csv_preflight_payload(import:, type:, filename:, content_type:, byte_size:, parsed_rows_count:, csv_headers:, missing_required_headers:, errors:, warnings:)
      {
        type: type,
        valid: errors.empty?,
        content: content_payload(filename, content_type, byte_size),
        stats: {
          rows_count: parsed_rows_count
        },
        headers: csv_headers,
        required_headers: required_header_labels(import),
        missing_required_headers: missing_required_headers,
        errors: errors,
        warnings: warnings
      }
    end

    def required_header_labels(import)
      import.required_csv_header_groups.map(&:first)
    end

    def missing_required_headers(import, headers)
      normalized_headers = Array(headers).compact.to_h { |header| [ normalized_header(header), header ] }

      import.required_csv_header_groups.filter_map do |aliases|
        aliases.first unless aliases.any? { |header| normalized_headers.key?(normalized_header(header)) }
      end
    end

    def normalized_header(header)
      header.to_s.strip.downcase.gsub(/\*/, "").gsub(/[\s-]+/, "_")
    end

    def missing_csv_content_response
      Response.new(
        status: :unprocessable_entity,
        payload: {
          error: "missing_content",
          message: "Provide a CSV file, a WeChat Pay XLSX file, or raw_file_content."
        }
      )
    end

    def invalid_payment_bill_response
      Response.new(
        status: :unprocessable_entity,
        payload: {
          error: "invalid_file",
          message: "The uploaded payment bill could not be read."
        }
      )
    end

    def missing_sure_content_response
      Response.new(
        status: :unprocessable_entity,
        payload: {
          error: "missing_content",
          message: "Provide a Sure NDJSON file or raw_file_content."
        }
      )
    end

    def csv_file_too_large_response
      Response.new(
        status: :unprocessable_entity,
        payload: {
          error: "file_too_large",
          message: "File is too large. Maximum size is #{Import.max_csv_size / 1.megabyte}MB."
        }
      )
    end

    def csv_content_too_large_response
      Response.new(
        status: :unprocessable_entity,
        payload: {
          error: "content_too_large",
          message: "Content is too large. Maximum size is #{Import.max_csv_size / 1.megabyte}MB."
        }
      )
    end

    def invalid_csv_file_type_response
      Response.new(
        status: :unprocessable_entity,
        payload: {
          error: "invalid_file_type",
          message: "Invalid file type. Please upload a CSV file, or an XLSX file for WeChat Pay imports."
        }
      )
    end

    def sure_file_too_large_response
      Response.new(
        status: :unprocessable_entity,
        payload: {
          error: "file_too_large",
          message: "File is too large. Maximum size is #{SureImport.max_ndjson_size / 1.megabyte}MB."
        }
      )
    end

    def sure_content_too_large_response
      Response.new(
        status: :unprocessable_entity,
        payload: {
          error: "content_too_large",
          message: "Content is too large. Maximum size is #{SureImport.max_ndjson_size / 1.megabyte}MB."
        }
      )
    end

    def invalid_sure_file_type_response
      Response.new(
        status: :unprocessable_entity,
        payload: {
          error: "invalid_file_type",
          message: "Invalid file type. Please upload a Sure NDJSON file."
        }
      )
    end

    def raise_response(response)
      raise PreflightError, response
    end

    def unsupported_import_type_response
      Response.new(
        status: :unprocessable_entity,
        payload: {
          error: "unsupported_import_type",
          message: "Preflight supports CSV import types and SureImport."
        }
      )
    end
end
