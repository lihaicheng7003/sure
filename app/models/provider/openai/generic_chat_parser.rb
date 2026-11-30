class Provider::Openai::GenericChatParser
  Error = Class.new(StandardError)

  def initialize(object)
    @object = object
  end

  def parsed
    GenericChatResponse.new(
      id: response_id,
      model: response_model,
      messages: messages,
      function_requests: function_requests,
      assistant_content: message_choice&.dig("content"),
      reasoning_content: message_choice&.dig("reasoning_content")
    )
  end

  private
    attr_reader :object

    GenericChatResponse = Data.define(:id, :model, :messages, :function_requests, :assistant_content, :reasoning_content)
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
