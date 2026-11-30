class Assistant::Builtin < Assistant::Base
  include Assistant::Provided
  include Assistant::Configurable

  attr_reader :instructions

  class << self
    def for_chat(chat)
      config = config_for(chat)
      new(chat, instructions: config[:instructions], functions: config[:functions])
    end
  end

  def initialize(chat, instructions: nil, functions: [])
    super(chat)
    @instructions = instructions
    @functions = functions
  end

  def respond_to(message, assistant_message: nil)
    assistant_message ||= AssistantMessage.new(chat: chat, content: "", ai_model: message.ai_model)

    llm_provider = get_model_provider(message.ai_model)
    unless llm_provider
      raise StandardError, build_no_provider_error_message(message.ai_model)
    end

    responder = Assistant::Responder.new(
      message: message,
      instructions: instructions,
      function_tool_caller: function_tool_caller(message),
      llm: llm_provider
    )

    latest_response_id = chat.latest_assistant_response_id
    proposals = []

    responder.on(:output_text) do |text|
      if assistant_message.content.blank?
        Chat.transaction do
          assistant_message.append_text!(text)
          chat.update_latest_response!(latest_response_id)
        end
      else
        assistant_message.append_text!(text)
      end
    end

    responder.on(:response) do |data|
      if data[:function_tool_calls].present?
        assistant_message.tool_calls.concat(data[:function_tool_calls])
        proposals.concat(Assistant::TransactionConfirmation.proposals(data[:function_tool_calls]))
        if data.key?(:assistant_content) || data.key?(:reasoning_content)
          assistant_message.tool_call_rounds += [ {
            "call_ids" => data[:function_tool_calls].map(&:provider_call_id),
            "assistant_content" => data[:assistant_content],
            "reasoning_content" => data[:reasoning_content]
          }.compact ]
          assistant_message.save! if assistant_message.persisted?
        end
        latest_response_id = data[:id]
      else
        if data.key?(:reasoning_content)
          assistant_message.tool_call_rounds += [ {
            "call_ids" => [],
            "reasoning_content" => data[:reasoning_content]
          } ]
          assistant_message.save! if assistant_message.persisted?
        end
        chat.update_latest_response!(data[:id])
      end
    end

    responder.respond(previous_response_id: latest_response_id)
    append_proposals(assistant_message, proposals)
  rescue => e
    recovered = recover_successful_writes!(assistant_message, e)
    return if append_proposals(assistant_message, proposals) || recovered

    if assistant_message&.persisted?
      if assistant_message.content.blank?
        assistant_message.destroy
      else
        # Demote partially-streamed turns to `failed` so the responder's history builders (`#openai_messages_payload`, `#chat_message_records`) exclude them.
        assistant_message.update_columns(status: "failed")
      end
    end
    chat.add_error(e)
  end

  private

    attr_reader :functions

    def append_proposals(assistant_message, proposals)
      return false if proposals.blank?

      review = Assistant::TransactionConfirmation.review(proposals)
      return true if assistant_message.content.to_s.end_with?(review)

      assistant_message.append_text!(assistant_message.content.present? ? "\n\n#{review}" : review)
    end

    def function_tool_caller(message)
      Assistant::FunctionToolCaller.new(
        functions.map { |fn| fn.new(chat.user, context: { source_message: message }) }
      )
    end

    # A provider can reject the final, text-only follow-up after write tools
    # have already committed. Treating that as a failed turn hides the durable
    # result and makes the Retry button tempting, which can repeat the write.
    # Preserve the tool calls and finish the bubble with a deterministic local
    # receipt instead. The provider failure is still captured for diagnostics.
    def recover_successful_writes!(assistant_message, error)
      return false unless assistant_message && !assistant_message.destroyed?

      completed_writes = assistant_message.tool_calls.select do |tool_call|
        Assistant::TransactionConfirmation::TOOLS.include?(tool_call.function_name) &&
          tool_result(tool_call)["success"] == true
      end
      return false if completed_writes.empty?

      return false unless assistant_message.append_text!(write_recovery_message(completed_writes))
      chat.clear_error if chat.error.present?
      capture_write_recovery!(assistant_message, error, completed_writes)
      true
    rescue => recovery_error
      Rails.logger.error(
        "Could not recover assistant write receipt: #{recovery_error.class}: #{recovery_error.message}"
      )
      false
    end

    def write_recovery_message(tool_calls)
      locale = chat.user.locale.presence || I18n.default_locale

      I18n.with_locale(locale) do
        lines = tool_calls.map do |tool_call|
          result = tool_result(tool_call)
          transaction = result.fetch("transaction", {})
          label = transaction["name"].presence || transaction["id"].presence || tool_call.function_name
          label = "#{I18n.t("chat.write_recovery.deleted")} · #{label}" if tool_call.function_name == "delete_transaction"
          amount = transaction["amount_formatted"].presence
          account = transaction.dig("account", "name").presence
          details = [ amount, account ].compact.join(" · ")
          "- #{label}#{details.present? ? "（#{details}）" : ""}"
        end

        [
          I18n.t("chat.write_recovery.completed", count: tool_calls.size),
          "",
          *lines,
          "",
          I18n.t("chat.write_recovery.provider_summary_failed")
        ].join("\n")
      end
    end

    def tool_result(tool_call)
      tool_call.function_result.to_h.stringify_keys
    end

    def capture_write_recovery!(assistant_message, error, tool_calls)
      DebugLogEntry.capture(
        category: "assistant",
        level: "warn",
        message: "Write tools completed but the provider failed to generate the final response",
        source: "assistant.write_recovery",
        metadata: {
          chat_id: chat.id,
          message_id: assistant_message.id,
          tool_names: tool_calls.map(&:function_name),
          error_class: error.class.name,
          error_message: error.message
        },
        family: chat.user.family
      )
    end

    def build_no_provider_error_message(requested_model)
      available_providers = registry.providers
      if available_providers.empty?
        "No LLM provider configured that supports model '#{requested_model}'. " \
          "Please configure an LLM provider (e.g., OpenAI) in settings."
      else
        provider_details = available_providers.map do |provider|
          "  - #{provider.provider_name}: #{provider.supported_models_description}"
        end.join("\n")
        "No LLM provider configured that supports model '#{requested_model}'.\n\n" \
          "Available providers:\n#{provider_details}\n\n" \
          "Please either:\n" \
          "  1. Use a supported model from the list above, or\n" \
          "  2. Configure a provider that supports '#{requested_model}' in settings."
      end
    end
end
