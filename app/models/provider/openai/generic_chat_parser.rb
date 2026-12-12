class Provider::Openai::GenericChatParser
  Error = Class.new(StandardError)

  def initialize(object)
    @object = object
  end

  def parsed(next_pages: [])
    reason = object.dig("choices", 0, "finish_reason")
    if reason.present? && !%w[stop tool_calls].include?(reason)
      raise Provider::Openai::Error.new("The provider returned an incomplete reply (#{reason}).", failure_code: (:output_limit if reason == "length"))
    end

    GenericChatResponse.new(
      id: response_id,
      model: response_model,
      messages: messages,
      function_requests: function_requests,
      assistant_content: message_choice&.dig("content"),
      reasoning_content: message_choice&.dig("reasoning_content"),
      next_pages: next_pages
    )
  end

  private
    attr_reader :object

    GenericChatResponse = Data.define(:id, :model, :messages, :function_requests, :assistant_content, :reasoning_content, :next_pages)
    ChatMessage = Provider::LlmConcept::ChatMessage
    ChatFunctionRequest = Provider::LlmConcept::ChatFunctionRequest

    def response_id
      object.dig("id")
    end

    def response_model
      object.dig("model")
    end

    def message_choice
      object.dig("choices", 0, "message")
    end

    def messages
      content = message_choice&.dig("content")
      return [] if content.blank?

      [
        ChatMessage.new(
          id: response_id,
          output_text: content
        )
      ]
    end

    def function_requests
      tool_calls = message_choice&.dig("tool_calls") || []

      tool_calls.map do |tool_call|
        ChatFunctionRequest.new(
          id: tool_call.dig("id"),
          call_id: tool_call.dig("id"),
          function_name: tool_call.dig("function", "name"),
          function_args: tool_call.dig("function", "arguments"),
          extra_content: tool_call.dig("extra_content")
        )
      end
    end
end
