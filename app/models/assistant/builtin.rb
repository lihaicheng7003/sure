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
    assistant_message ||= AssistantMessage.new(chat: chat, reply_to: message, content: "", ai_model: message.ai_model, status: :pending)

    approved = Assistant::TransactionConfirmation.approved_calls(message, chat.user)
    return apply_confirmed_transactions(message, assistant_message, approved) if approved.any?

    call_count = assistant_message.tool_calls.count

    llm_provider = get_model_provider(message.ai_model)
    unless llm_provider
      raise StandardError, build_no_provider_error_message(message.ai_model)
    end

    responder = Assistant::Responder.new(
      message: message,
      instructions: instructions,
      function_tool_caller: function_tool_caller(message, llm_provider),
      llm: llm_provider,
      reply: assistant_message.gate_id,
      around_tool_round: ->(&work) {
        assistant_message.with_active_response(expected_calls: call_count) do
          chat.check_assistant_consent!
          assistant_message.save! if assistant_message.new_record?
          work.call
        end
      }
    )

    proposals = []
    completion = {}

    responder.on(:before_step) do
      assistant_message.with_active_response(expected_calls: call_count) { chat.check_assistant_consent! }
    end

    responder.on(:request) do |waited|
      next unless assistant_message.pending?

      assistant_message.waited!(waited)
      chat.broadcast_pending_status(assistant_message, I18n.t("chats.thinking"))
    end

    responder.on(:output_text) do |text|
      raise Chat::ResponseCancelled unless assistant_message.append_text!(text, expected_calls: call_count)
    end

    responder.on(:response) do |data|
      if data[:function_tool_calls].present?
        assistant_message.tool_calls.concat(data[:function_tool_calls])
        call_count += data[:function_tool_calls].size
        proposals.concat(Assistant::TransactionConfirmation.proposals(data[:function_tool_calls]))
        if data.key?(:assistant_content) || data.key?(:reasoning_content)
          assistant_message.tool_call_rounds += [ {
            "call_ids" => data[:function_tool_calls].map(&:provider_call_id),
            "assistant_content" => data[:assistant_content],
            "reasoning_content" => data[:reasoning_content]
          }.compact ]
          assistant_message.save!
        end
      else
        if data.key?(:reasoning_content) || data.key?(:next_pages)
          completion[:tool_call_rounds] = assistant_message.tool_call_rounds + [ {
            "call_ids" => [],
            "reasoning_content" => data[:reasoning_content],
            "next_pages" => data[:next_pages]
          }.compact ]
        end
        completion[:provider_id] = data[:id] if native_responses?(llm_provider)
      end
    end

    responder.respond(previous_response_id: previous_response_id(message, llm_provider))
    finish_response(assistant_message, proposals, completion.merge(expected_calls: call_count))
  rescue AssistantMessage::ConcurrentDelivery
    nil
  rescue Chat::ResponseCancelled => e
    assistant_message&.discard_partial_response! unless recover_successful_writes!(assistant_message, e)
  rescue => e
    return if recover_successful_writes!(assistant_message, e)
    return finish_response(assistant_message, proposals, { expected_calls: call_count }) if proposals.present?

    return if assistant_message&.persisted? && !assistant_message.discard_partial_response!
    chat.add_error(e, source_message: message)
  end

  private

    attr_reader :functions

    def apply_confirmed_transactions(message, reply, approved)
      reply.with_active_response(expected_calls: 0) do
        chat.check_assistant_consent!
        reply.save! if reply.new_record?
        available = functions.map { |fn| fn.new(chat.user, context: { source_message: message, approved_calls: approved }) }
        caller = Assistant::FunctionToolCaller.new(available)
        calls = approved.map do |proposal|
          args = JSON.parse(ToolCall::Function.serialize_arguments(proposal.function_arguments)).merge("confirmed" => true)
          key = proposal.function_result.dig("transaction_proposal", "key")
          args["idempotency_key"] = key if key
          id = "call_#{proposal.id.delete('-')}"
          request = Provider::LlmConcept::ChatFunctionRequest.new(id: id, call_id: id, function_name: proposal.function_name, function_args: args.to_json)
          call = nil
          # A rejected item must leave no changes, including when its tool
          # converts a validation exception into an error result.
          ApplicationRecord.transaction(requires_new: true) do
            call = caller.fulfill_requests([ request ]).sole
            raise ActiveRecord::Rollback unless call.function_result["success"] == true
          end
          call
        end
        reply.tool_calls.concat(calls)
        reply.update!(content: reply.write_receipt_text(calls), status: :complete, provider_id: nil)
      end
    end

    def native_responses?(provider)
      provider.respond_to?(:supports_responses_endpoint?) && provider.supports_responses_endpoint?
    end

    def previous_response_id(message, provider)
      return unless native_responses?(provider)

      history = chat.history_before(message)
      previous = history.last
      return unless previous.is_a?(AssistantMessage) && previous.ai_model == message.ai_model
      return if previous.provider_id.blank?

      # Concurrent answers can form separate remote chains. Replay the
      # visible transcript if another answer arrived after that chain began.
      if previous.reply_to && history.where(type: "AssistantMessage").where.not(id: previous.id)
          .where("updated_at > ?", previous.reply_to.created_at).exists?
        return
      end
      previous.provider_id
    end

    def finish_response(assistant_message, proposals, attributes)
      if proposals.present?
        review = Assistant::TransactionConfirmation.review(proposals)
        unless assistant_message.content.to_s.end_with?(review)
          attributes[:content] = [ assistant_message.content.presence, review ].compact.join("\n\n")
        end
      end
      assistant_message.complete_response!(**attributes)
    rescue Chat::ResponseCancelled, AssistantMessage::ConcurrentDelivery
      false
    end

    def function_tool_caller(message, provider)
      available = functions.map { |fn| fn.new(chat.user, context: { source_message: message }) }
      if available.any? && provider.is_a?(Provider::Openai)
        available << Assistant::Function::SelectTool.new(available.map(&:name))
      end
      Assistant::FunctionToolCaller.new(available)
    end

    # A provider can reject the final, text-only follow-up after write tools
    # have already committed. Treating that as a failed turn hides the durable
    # result and makes the Retry button tempting, which can repeat the write.
    # Preserve the tool calls and finish the bubble with a deterministic local
    # receipt instead. The provider failure is still captured for diagnostics.
    def recover_successful_writes!(assistant_message, error)
      return false unless assistant_message && !assistant_message.destroyed?

      completed_writes = assistant_message.restore_write_receipt!
      return false if completed_writes.blank?
      capture_write_recovery!(assistant_message, error, completed_writes)
      true
    rescue => recovery_error
      Rails.logger.error(
        "Could not recover assistant write receipt: #{recovery_error.class}: #{recovery_error.message}"
      )
      false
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
          tool_names: tool_calls.map(&:name),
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
