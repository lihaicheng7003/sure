class Assistant::Responder
  ToolCallLimitError = Class.new(StandardError)
  EmptyResponseError = Class.new(StandardError)
  # Rounds, not calls: parallel calls in one round count once. Eight covers a
  # taxonomy lookup, a target lookup, an action, one hint-corrected retry, a
  # verification read and a summary, with margin. Override with
  # ASSISTANT_MAX_TOOL_CALL_ITERATIONS (low-resource hosts may want 2).
  DEFAULT_MAX_TOOL_CALL_ITERATIONS = 8

  # Splits in-flight function results into tool rounds, in order. #respond
  # tags each result with the :round that produced it; providers that rebuild
  # the in-flight history replay one tool-call message plus its results per
  # round, so every follow-up request extends the previous one instead of
  # rewriting it. Results without a :round tag form a single round.
  def self.group_by_round(function_results)
    function_results.chunk_while { |a, b| a[:round] == b[:round] }.to_a
  end

  # reply: the id the reply has at its model host's gate (AssistantMessage#gate_id).
  def initialize(message:, instructions:, function_tool_caller:, llm:, reply: nil, around_tool_round: ->(&work) { work.call })
    @message = message
    @instructions = instructions
    @function_tool_caller = function_tool_caller
    @llm = llm
    @around_tool_round = around_tool_round
    @reply = reply
  end

  def on(event_name, &block)
    listeners[event_name.to_sym] << block
  end

  def respond(previous_response_id: nil)
    response, response_has_text = request_response(previous_response_id: previous_response_id)
    in_flight_function_results = []
    iteration = 0
    selection_rounds = 0

    while response.function_requests.any?
      if response.function_requests.all? { |request| request.function_name == Assistant::Function::SelectTool.name }
        selection_rounds += 1
      else
        iteration += 1
      end
      if iteration > max_tool_call_iterations || selection_rounds > max_tool_call_iterations
        raise ToolCallLimitError,
              "Assistant exceeded the tool-call limit of #{max_tool_call_iterations} for one response"
      end

      function_results = @around_tool_round.call do
        fulfill_round(response, iteration + selection_rounds, in_flight_function_results)
      end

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
    end

    unless response_has_text
      reason = in_flight_function_results.empty? ? "Assistant returned neither text nor tool calls" : "Provider returned an empty final summary"
      raise EmptyResponseError, reason
    end

    final_event = { id: response.id }
    final_event[:next_pages] = response.next_pages if response.respond_to?(:next_pages) && response.next_pages.present?
    final_event[:reasoning_content] = response.reasoning_content if response.respond_to?(:reasoning_content) && !response.reasoning_content.nil?
    emit(:response, final_event)
    response_has_text
  end

  private
    attr_reader :message, :instructions, :function_tool_caller, :llm, :reply

    def fulfill_round(response, round, in_flight_function_results)
      function_tool_calls = function_tool_caller.fulfill_requests(response.function_requests)
      function_results = function_tool_calls.map(&:to_result)
      recorded = in_flight_function_results.pluck(:call_id).to_set
      new_calls = function_tool_calls.reject { |call| recorded.include?(call.provider_call_id) }
      return function_results if new_calls.empty?

      metadata = {}
      if response.respond_to?(:assistant_content)
        metadata[:assistant_content] = response.assistant_content
        metadata[:reasoning_content] = response.reasoning_content unless response.reasoning_content.nil?
      elsif provider_preserves_response_context?
        # Responses follow-ups normally use a cursor. Keep the preamble and
        # call grouping locally for a later turn that has to replay the chain.
        metadata[:assistant_content] = response.messages.filter_map(&:output_text).join.presence
      end
      emit(:response, metadata.merge(id: response.id, function_tool_calls: new_calls))
      in_flight_function_results.concat(new_calls.map { |call| call.to_result.merge(metadata, round: round) })
      function_results
    end

    def request_response(function_results: [], previous_response_id: nil, tool_choice: nil)
      response_has_text = false

      leading_whitespace = +""

      streamer = proc do |chunk|
        # A whitespace-only chunk is real text (OpenAI streams the space before a number as its own chunk),
        # but a message cannot be saved with whitespace-only content, so hold leading whitespace back
        # until the first non-blank chunk arrives and emit it together with that chunk.
        if chunk.type == "output_text" && !chunk.data.to_s.empty?
          if response_has_text
            emit(:output_text, chunk.data)
          elsif chunk.data.blank?
            leading_whitespace << chunk.data
          else
            response_has_text = true
            emit(:output_text, leading_whitespace + chunk.data)
            leading_whitespace = +""
          end
        end
      end

      begin
        response = get_llm_response(
          streamer: streamer,
          function_results: function_results,
          previous_response_id: previous_response_id,
          tool_choice: tool_choice
        )
      rescue Provider::Openai::Error => error
        raise unless error.failure_code == :previous_response_not_found && previous_response_id.present? && function_results.empty? && !response_has_text

        # Only the first request can be replayed from the visible transcript.
        previous_response_id = nil
        leading_whitespace.clear
        retry
      end

      unless response_has_text
        response.messages.each do |response_message|
          next if response_message.output_text.blank?
          emit(:output_text, response_message.output_text)
          response_has_text = true
        end
      end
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
      response = Ai::Sequencer.hold_for_chat(chat_endpoint, user: chat&.user, reply:, on_place: ->(waited) { emit(:request, waited) }) do
        # Both consent and the reply can change while we wait for a model slot.
        emit(:before_step)
        Usage.capture("ai_assistant_served_daily")
        llm.chat_response(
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
      end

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

    def chat_endpoint
      return @chat_endpoint if defined?(@chat_endpoint)

      @chat_endpoint = Ai::Sequencer.chat_endpoint(chat&.user)
    end

    # Memoized fetch — both `chat_message_records` and `openai_messages_payload`
    # derive their shape from this one in-memory array so a single chat turn
    # fires one history query instead of two.
    def complete_chat_messages
      return @complete_chat_messages if defined?(@complete_chat_messages)

      @complete_chat_messages =
        if chat && message.created_at
          chat.history_before(message).includes(:tool_calls).to_a << message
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
        elsif chat_message.content.present?
          messages << { role: chat_message.role, content: chat_message.content || "" }
        end
      end
      messages
    end

    def append_tool_history(messages, chat_message)
      deepseek = [ chat_message.ai_model, message.ai_model ].any? { |model| model.to_s.match?(/deepseek/i) }
      if chat_message.tool_call_rounds.blank? || (deepseek && chat_message.provider_id.present? && chat_message.tool_call_rounds.none? { |round| round["reasoning_content"] })
        # DeepSeek cannot replay legacy or native tool rounds whose reasoning was never stored.
        legacy = { role: "assistant", content: chat_message.content.to_s }
        legacy[:tool_calls] = chat_message.tool_calls.map(&:to_tool_call) unless deepseek
        messages << legacy if legacy[:content].present? || legacy[:tool_calls].present?
        chat_message.tool_calls.each { |call| messages << tool_result_message(call.to_result) } unless deepseek
        return
      end

      # Generic providers stream intermediate text into the same chat bubble.
      # Replay it once in its original round and leave only the summary in the final message.
      intermediate_text = chat_message.tool_call_rounds.filter_map { |round| round["assistant_content"] }.join
      final = { role: "assistant", content: chat_message.content.to_s.delete_prefix(intermediate_text) }
      chat_message.each_tool_round do |round, calls|
        if round["call_ids"] == []
          final[:reasoning_content] = round["reasoning_content"] unless round["reasoning_content"].nil?
          next
        end

        next if calls.empty?

        assistant = { role: "assistant", content: round["assistant_content"].to_s, tool_calls: calls.map(&:to_tool_call) }
        assistant[:reasoning_content] = round["reasoning_content"] unless round["reasoning_content"].nil?
        messages << assistant
        calls.each { |call| messages << tool_result_message(call.to_result) }
      end

      messages << final if final[:content].present? || final.key?(:reasoning_content)
    end

    def tool_result_message(result)
      output = result[:output]
      content = output.nil? || output.is_a?(String) ? output.to_s : output.to_json
      { role: "tool", tool_call_id: result[:call_id], content: content }
    end
end
