class Assistant::Responder
  ToolCallLimitError = Class.new(StandardError)
  EmptyResponseError = Class.new(StandardError)
  # Rounds, not calls: parallel calls in one round count once. Eight covers a
  # taxonomy lookup, a target lookup, an action, one hint-corrected retry, a
  # verification read and a summary, with margin. Override with
  # ASSISTANT_MAX_TOOL_CALL_ITERATIONS (low-resource hosts may want 2).
  DEFAULT_MAX_TOOL_CALL_ITERATIONS = 8

  def initialize(message:, instructions:, function_tool_caller:, llm:)
    @message = message
    @instructions = instructions
    @function_tool_caller = function_tool_caller
    @llm = llm
  end

  def on(event_name, &block)
    listeners[event_name.to_sym] << block
  end

  def respond(previous_response_id: nil)
    response, response_has_text = request_response(previous_response_id: previous_response_id)
    any_response_has_text = response_has_text
    in_flight_function_results = []
    iteration = 0

    while response.function_requests.any?
      iteration += 1
      if iteration > max_tool_call_iterations
        raise ToolCallLimitError,
              "Assistant exceeded the tool-call limit of #{max_tool_call_iterations} for one response"
      end

      function_tool_calls = function_tool_caller.fulfill_requests(response.function_requests)
      function_results = function_tool_calls.map do |tool_call|
        result = tool_call.to_result
        if response.respond_to?(:reasoning_content)
          result.merge(
            round: iteration,
            assistant_content: response.assistant_content,
            reasoning_content: response.reasoning_content
          )
        else
          result.merge(round: iteration)
        end
      end
      in_flight_function_results.concat(function_results)

      response_event = { id: response.id, function_tool_calls: function_tool_calls }
      response_event[:assistant_content] = response.assistant_content if response.respond_to?(:assistant_content)
      response_event[:reasoning_content] = response.reasoning_content if response.respond_to?(:reasoning_content)
      emit(:response, response_event)

      # On the final permitted round the follow-up request forbids further
      # tool calls via tool_choice, so the model must answer in text with
      # whatever it has gathered instead of the turn dying in
      # ToolCallLimitError. The real tool definitions stay in the request —
      # Anthropic rejects messages containing tool blocks when no tools are
      # defined, so dropping the tool list is not an option.
      final_round = iteration == max_tool_call_iterations

      response, response_has_text = request_response(
        function_results: provider_preserves_response_context? ? function_results : in_flight_function_results.dup,
        previous_response_id: response.id,
        tool_choice: final_round ? :none : nil
      )
      any_response_has_text ||= response_has_text
    end

    raise EmptyResponseError, "Assistant returned neither text nor tool calls" unless any_response_has_text

    final_event = { id: response.id }
    final_event[:reasoning_content] = response.reasoning_content if response.respond_to?(:reasoning_content)
    emit(:response, final_event)
  end

  private
    attr_reader :message, :instructions, :function_tool_caller, :llm

    def request_response(function_results: [], previous_response_id: nil, tool_choice: nil)
      response_has_text = false

      streamer = proc do |chunk|
        if chunk.type == "output_text" && chunk.data.present?
          response_has_text = true
          emit(:output_text, chunk.data)
        end
      end

      response = get_llm_response(
        streamer: streamer,
        function_results: function_results,
        previous_response_id: previous_response_id,
        tool_choice: tool_choice
      )

      response_has_text ||= response.messages.any? { |response_message| response_message.output_text.present? }
      [ response, response_has_text ]
    end

    def provider_preserves_response_context?
      llm.respond_to?(:supports_responses_endpoint?) && llm.supports_responses_endpoint?
    end

    def max_tool_call_iterations
      configured = Integer(ENV.fetch("ASSISTANT_MAX_TOOL_CALL_ITERATIONS", DEFAULT_MAX_TOOL_CALL_ITERATIONS).to_s, 10)
      configured.positive? ? configured : DEFAULT_MAX_TOOL_CALL_ITERATIONS
    rescue ArgumentError
      DEFAULT_MAX_TOOL_CALL_ITERATIONS
    end

    def get_llm_response(streamer:, function_results: [], previous_response_id: nil, tool_choice: nil)
      response = llm.chat_response(
        message.content,
        model: message.ai_model,
        instructions: instructions,
        functions: function_tool_caller.function_definitions,
        function_results: function_results,
        tool_choice: tool_choice,
        messages: openai_messages_payload,
        conversation_history: chat_message_records,
        streamer: streamer,
        previous_response_id: previous_response_id,
        session_id: chat_session_id,
        user_identifier: chat_user_identifier,
        family: message.chat&.user&.family
      )

      unless response.success?
        raise response.error
      end

      response.data
    end

    def emit(event_name, payload = nil)
      listeners[event_name.to_sym].each { |block| block.call(payload) }
    end

    def listeners
      @listeners ||= Hash.new { |h, k| h[k] = [] }
    end

    def chat_session_id
      chat&.id&.to_s
    end

    def chat_user_identifier
      return unless chat&.user_id

      ::Digest::SHA256.hexdigest(chat.user_id.to_s)
    end

    def chat
      @chat ||= message.chat
    end

    # Memoized fetch — both `chat_message_records` and `openai_messages_payload`
    # derive their shape from this one in-memory array so a single chat turn
    # fires one history query instead of two.
    def complete_chat_messages
      return @complete_chat_messages if defined?(@complete_chat_messages)

      @complete_chat_messages =
        if chat&.messages
          chat.messages
              .where(type: [ "UserMessage", "AssistantMessage" ], status: "complete")
              .includes(:tool_calls)
              .ordered
              .to_a
        else
          []
        end
    end

    # Raw Message records preceding the current turn — providers that build
    # their own native message shape (Anthropic) consume this directly so they
    # do not have to round-trip through the OpenAI-shaped payload below.
    def chat_message_records
      complete_chat_messages.reject { |m| m.id == message.id }
    end

    # Builds the OpenAI-shaped messages payload (role: "user" | "assistant" |
    # "tool"; tool_call_id pairing) consumed by Provider::Openai's generic
    # chat path. Anthropic uses chat_message_records instead.
    def openai_messages_payload
      messages = []
      complete_chat_messages.each do |chat_message|
        if chat_message.tool_calls.any? || (chat_message.is_a?(AssistantMessage) && chat_message.tool_call_rounds.present?)
          append_tool_history(messages, chat_message)

        elsif !chat_message.content.blank?
          messages << { role: chat_message.role, content: chat_message.content || "" }
        end
      end
      messages
    end

    def append_tool_history(messages, chat_message)
      # Older turns have no stored reasoning. Replaying their tool calls can be
      # rejected by thinking-mode providers; the completed answer is safe
      # context without recreating an incomplete provider transcript.
      if chat_message.tool_call_rounds.blank? && chat_message.content.present?
        messages << { role: "assistant", content: chat_message.content }
        return
      end

      calls_by_id = chat_message.tool_calls.index_by(&:provider_call_id)
      rounds = chat_message.tool_call_rounds.presence || [ { "call_ids" => calls_by_id.keys } ]

      final_emitted = false
      rounds.each do |round|
        calls = Array(round["call_ids"]).filter_map { |id| calls_by_id.delete(id) }
        if calls.empty?
          next unless Array(round["call_ids"]).empty?

          final_message = { role: "assistant", content: chat_message.content.to_s }
          final_message[:reasoning_content] = round["reasoning_content"] if round.key?("reasoning_content")
          messages << final_message
          final_emitted = true
          next
        end

        assistant = { role: "assistant", content: round.fetch("assistant_content", "").to_s,
                      tool_calls: calls.map(&:to_tool_call) }
        assistant[:reasoning_content] = round["reasoning_content"] if round.key?("reasoning_content")
        messages << assistant
        calls.each { |call| messages << tool_result_message(call.to_result) }
      end

      # Legacy turns predate round metadata; preserve their tool/result pairs.
      if calls_by_id.any?
        messages << { role: "assistant", content: "", tool_calls: calls_by_id.values.map(&:to_tool_call) }
        calls_by_id.each_value { |call| messages << tool_result_message(call.to_result) }
      end

      messages << { role: "assistant", content: chat_message.content } if chat_message.content.present? && !final_emitted
    end

    def tool_result_message(result)
      output = result[:output]
      { role: "tool", tool_call_id: result[:call_id], name: result[:name],
        content: output.nil? ? "" : (output.is_a?(String) ? output : output.to_json) }
    end
end
