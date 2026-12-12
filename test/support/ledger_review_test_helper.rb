module LedgerReviewTestHelper
  def reviewed_call(args)
    preview = @function.call(args.merge("confirmed" => false))
    assert_equal "confirmation_required", preview[:error], preview.inspect
    assert_predicate preview[:review], :present?
    @function.call(args.merge("confirmed" => true, "operation_token" => preview.fetch(:operation_token)))
  end

  def approve_after_change(args)
    chat = chats(:one)
    source = chat.messages.create!(type: "UserMessage", ai_model: "test", content: "Review this change")
    tool = @function.class.new(@user, context: { source_message: source })
    preview = tool.call(args)
    review = preview.fetch(:transaction_proposal).fetch(:review)
    reply = chat.messages.create!(type: "AssistantMessage", ai_model: "test", content: review)
    reply.tool_calls.create!(type: "ToolCall::Function", provider_id: "review", provider_call_id: "review",
      function_name: tool.name, function_arguments: args.to_json, function_result: preview)
    yield review
    approval = chat.messages.create!(type: "UserMessage", ai_model: "test", content: "确认")
    @function.class.new(@user, context: { source_message: approval }).call(args.merge("confirmed" => true))
  end
end
