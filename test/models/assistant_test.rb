require "test_helper"

class AssistantTest < ActiveSupport::TestCase
  include ProviderTestHelper
  include EntriesTestHelper

  test "default registry includes the analytical read tools and gates preview reads" do
    default_classes = Assistant.function_classes

    assert_includes default_classes, Assistant::Function::GetMerchants
    assert_includes default_classes, Assistant::Function::GetRecurringTransactions
    assert_not_includes default_classes, Assistant::Function::GetInsights
    assert_not_includes default_classes, Assistant::Function::GetValuations

    preview_user = users(:family_admin)
    preview_user.update!(preferences: (preview_user.preferences || {}).merge("preview_features_enabled" => true))
    preview_classes = Assistant.function_classes(preview_user)

    assert_includes preview_classes, Assistant::Function::GetInsights
    assert_includes preview_classes, Assistant::Function::GetValuations
  end

  test "guest registry leaves out the tools that change categories and tags" do
    guest_classes = Assistant.function_classes(family_guest)
    # With preview features on, so a preview-gated tool in the list is offered
    # to the member and the comparison is about the guest rule alone.
    member = users(:family_admin)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    member_classes = Assistant.function_classes(member)

    Assistant::FAMILY_CONFIG_FUNCTION_CLASSES.each do |fn_class|
      assert_not_includes guest_classes, fn_class
      assert_includes member_classes, fn_class
    end
    assert_includes guest_classes, Assistant::Function::GetCategories
  end

  test "guest registry leaves out the rule write tools" do
    guest_classes = Assistant.function_classes(family_guest)
    admin_classes = Assistant.function_classes(users(:family_admin))

    [
      Assistant::Function::CreateRule,
      Assistant::Function::UpdateRule,
      Assistant::Function::ApplyRule,
      Assistant::Function::PreviewRule
    ].each do |fn_class|
      assert_includes admin_classes, fn_class
      assert_not_includes guest_classes, fn_class
    end
  end

  test "guest registry keeps the rule read tools" do
    guest_classes = Assistant.function_classes(family_guest)

    assert_includes guest_classes, Assistant::Function::GetRules
    assert_includes guest_classes, Assistant::Function::GetRuleOptions
  end

  setup do
    @chat = chats(:two)
    @message = @chat.messages.create!(
      type: "UserMessage",
      content: "What is my net worth?",
      ai_model: "gpt-4.1"
    )
    @assistant = Assistant.for_chat(@chat)
    @provider = mock
    @expected_session_id = @chat.id.to_s
    @expected_user_identifier = ::Digest::SHA256.hexdigest(@chat.user_id.to_s)
    @expected_conversation_history = [
      { role: "user", content: "Can you help me understand my spending habits?" },
      { role: "user", content: "What is my net worth?" }
    ]
  end

  test "errors get added to chat" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider)

    error = StandardError.new("test error")
    @provider.expects(:chat_response).returns(provider_error_response(error))

    @chat.expects(:add_error).with(error, source_message: @message).once

    assert_no_difference "AssistantMessage.count"  do
      @assistant.respond_to(@message)
    end
  end

  test "handles missing provider gracefully with helpful error message" do
    # Simulate no provider configured (returns nil)
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(nil)

    # Mock the registry to return empty providers
    mock_registry = mock("registry")
    mock_registry.stubs(:providers).returns([])
    @assistant.stubs(:registry).returns(mock_registry)

    @chat.expects(:add_error).with do |error|
      assert_includes error.message, "No LLM provider configured that supports model 'gpt-4.1'"
      assert_includes error.message, "Please configure an LLM provider (e.g., OpenAI) in settings."
      true
    end

    assert_no_difference "AssistantMessage.count" do
      @assistant.respond_to(@message)
    end
  end

  test "shows available providers in error message when model not supported" do
    # Simulate provider exists but doesn't support the model
    @assistant.expects(:get_model_provider).with("claude-3").returns(nil)

    # Create mock provider
    mock_provider = mock("openai_provider")
    mock_provider.stubs(:provider_name).returns("OpenAI")
    mock_provider.stubs(:supported_models_description).returns("models starting with: gpt-4, gpt-5, o1, o3")

    # Mock the registry to return the provider
    mock_registry = mock("registry")
    mock_registry.stubs(:providers).returns([ mock_provider ])
    @assistant.stubs(:registry).returns(mock_registry)

    # Update message to use unsupported model
    @message.update!(ai_model: "claude-3")

    @chat.expects(:add_error).with do |error|
      assert_includes error.message, "No LLM provider configured that supports model 'claude-3'"
      assert_includes error.message, "Available providers:"
      assert_includes error.message, "OpenAI: models starting with: gpt-4, gpt-5, o1, o3"
      assert_includes error.message, "Use a supported model from the list above"
      true
    end

    assert_no_difference "AssistantMessage.count" do
      @assistant.respond_to(@message)
    end
  end

  test "responds to basic prompt" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider)

    text_chunks = [
      provider_text_chunk("I do not "),
      provider_text_chunk("have the information "),
      provider_text_chunk("to answer that question")
    ]

    response_chunk = provider_response_chunk(
      id: "1",
      model: "gpt-4.1",
      messages: [ provider_message(id: "1", text: text_chunks.join) ],
      function_requests: []
    )

    response = provider_success_response(response_chunk.data)

    @provider.expects(:chat_response).with do |message, **options|
      assert_equal @expected_session_id, options[:session_id]
      assert_equal @expected_user_identifier, options[:user_identifier]
      assert_equal @expected_conversation_history, options[:messages]
      text_chunks.each do |text_chunk|
        options[:streamer].call(text_chunk)
      end

      options[:streamer].call(response_chunk)
      true
    end.returns(response)

    assert_difference "AssistantMessage.count", 1 do
      @assistant.respond_to(@message)
      message = @chat.messages.ordered.where(type: "AssistantMessage").last
      assert_equal "I do not have the information to answer that question", message.content
      assert_equal 0, message.tool_calls.size
    end
  end

  test "responds with tool function calls" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider).once

    Assistant::Function::GetAccounts.any_instance.stubs(:call).returns("test value").once

    call1_response_chunk = provider_response_chunk(
      id: "1",
      model: "gpt-4.1",
      messages: [],
      function_requests: [
        provider_function_request(id: "1", call_id: "1", function_name: "get_accounts", function_args: "{}")
      ]
    )

    call2_text_chunks = [
      provider_text_chunk("Your net worth is "),
      provider_text_chunk("$124,200")
    ]

    call2_response_chunk = provider_response_chunk(
      id: "2",
      model: "gpt-4.1",
      messages: [ provider_message(id: "1", text: call2_text_chunks.join) ],
      function_requests: []
    )

    expect_provider_rounds(
      [ call1_response_chunk ],
      [ *call2_text_chunks, call2_response_chunk ]
    )

    assert_difference "AssistantMessage.count", 1 do
      @assistant.respond_to(@message)
      message = @chat.messages.ordered.where(type: "AssistantMessage").last
      assert_equal "complete", message.status
      assert_equal "Your net worth is $124,200", message.content
      assert_equal 1, message.tool_calls.size
    end
  end

  test "persists reasoning for generic chat replies without tool calls" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider)
    response = Provider::Openai::GenericChatParser.new(
      "id" => "reasoned", "model" => "deepseek-flash",
      "choices" => [ { "message" => { "content" => "Your portfolio is balanced.",
                                     "reasoning_content" => "Reviewed allocation" } } ]
    ).parsed
    @provider.expects(:chat_response).with do |_prompt, **options|
      options[:streamer].call(provider_text_chunk("Your portfolio is balanced."))
      true
    end.returns(provider_success_response(response))

    @assistant.respond_to(@message)

    reply = @chat.messages.where(type: "AssistantMessage").ordered.last
    assert_equal "Your portfolio is balanced.", reply.content
    assert_equal [ { "call_ids" => [], "reasoning_content" => "Reviewed allocation" } ], reply.reload.tool_call_rounds
  end

  test "a compatible provider can select and run the holdings tool in a 2048 token window" do
    with_env_overrides("LLM_CONTEXT_WINDOW" => "2048", "LLM_MAX_RESPONSE_TOKENS" => "512", "ASSISTANT_MAX_TOOL_CALL_ITERATIONS" => "1") do
      account = @chat.user.family.accounts.create!(name: "Review portfolio", balance: 4000, currency: "USD", accountable: Investment.new, owner: @chat.user)
      40.times do |i|
        security = Security.create!(ticker: "POS#{i}", name: "Position #{i}")
        account.holdings.create!(security: security, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD")
      end
      filters = { "accounts" => [ account.name ] }
      source = @chat.messages.create!(type: "UserMessage", content: "评估投资组合", ai_model: "deepseek")
      pending = @chat.messages.find_by!(reply_to_id: source.id)
      assistant = Assistant::Builtin.for_chat(@chat)
      provider = Provider::Openai.new("test-token", uri_base: "https://example.test/v1", model: "deepseek")
      assistant.stubs(:get_model_provider).returns(provider)
      client = mock
      provider.stubs(:with_session_headers).returns(client)
      requests = []
      replies = [
        { "reasoning_content" => "choose holdings", "tool_calls" => [ { "id" => "select", "function" => { "name" => "select_tool", "arguments" => { name: "get_holdings" }.to_json } } ] },
        { "reasoning_content" => "read holdings", "tool_calls" => [ { "id" => "read", "function" => { "name" => "get_holdings", "arguments" => filters.merge(page: 1).to_json } } ] },
        { "content" => "组合查询完成。" }, { "content" => "继续查看。" }
      ]
      client.expects(:chat).times(4).with do |parameters:|
        requests << parameters
        assert_operator Assistant::TokenEstimator.estimate(parameters.slice(:messages, :tools)), :<=, 1536
        true
      end.returns(*replies.map { |reply| { "id" => "response", "choices" => [ { "message" => reply } ] } })

      assistant.respond_to(source, assistant_message: pending)

      assert_equal "组合查询完成。", pending.reload.content
      assert_equal [ "select_tool" ], requests[0][:tools].map { |tool| tool.dig(:function, :name) }
      names = requests[0][:tools].sole.dig(:function, :parameters, :properties, :name, :enum)
      assert_includes names, "get_holdings"
      assert_not_includes names, "get_bill_details"
      assert_equal [ "get_holdings" ], requests[1][:tools].map { |tool| tool.dig(:function, :name) }
      messages = requests.last.fetch(:messages)
      assert_equal %w[select read], messages.select { |m| m[:role] == "tool" }.pluck(:tool_call_id)
      assert_equal [ "choose holdings", "read holdings" ], messages.filter_map { |m| m[:reasoning_content] }
      result = JSON.parse(messages.last[:content])
      assert_equal "$4,000.00", result.fetch("total_value")
      visible = result.fetch("holdings")
      assert_predicate visible, :any?
      assert_equal 40, visible.size + result.dig("omitted_items", "holdings")
      stored = pending.tool_calls.find_by!(provider_call_id: "read").function_result.fetch("holdings")
      assert_equal stored.take(visible.size), visible
      continuation = Assistant::Function::GetHoldings.new(@chat.user).call(filters.merge(result.fetch("next_page")))
      assert_equal stored[visible.size].fetch("ticker"), continuation[:holdings].first.fetch(:ticker)
      assert_equal "none", requests.last[:tool_choice]

      followup = @chat.messages.create!(type: "UserMessage", content: "继续看下一页", ai_model: "deepseek")
      assistant.respond_to(followup, assistant_message: @chat.messages.find_by!(reply_to_id: followup.id))
      note = requests.last[:messages].find { |item| item[:role] == "assistant" && item[:content].include?("Next page tool arguments: ") }
      pages = JSON.parse(note.fetch(:content).split("Next page tool arguments: ").last)
      assert_equal({ "tool" => "get_holdings", "arguments" => filters.merge(result.fetch("next_page")) }, pages.sole)
    end
  end

  test "a small model assessing a portfolio can see a position bought in forty lots" do
    with_env_overrides("LLM_CONTEXT_WINDOW" => "2048", "LLM_MAX_RESPONSE_TOKENS" => "512") do
      account = @chat.user.family.accounts.create!(name: "Monthly investments", balance: 4000, currency: "USD",
        accountable: Investment.new, owner: @chat.user, cost_basis_method: "fifo")
      security = Security.create!(ticker: "MONTHLY", name: "Monthly fund")
      dates = (40.days.ago.to_date..Date.current)
      Security::Price.insert_all(dates.map { |date| { security_id: security.id, date: date, price: 100, currency: "USD" } })
      dates.take(40).each { |date| create_trade(security, account: account, qty: 1, price: 100, date: date) }
      Holding::Materializer.new(account.reload, strategy: :forward, security_ids: [ security.id ]).materialize_holdings

      source = @chat.messages.create!(type: "UserMessage", content: "评估投资组合", ai_model: "deepseek")
      pending = @chat.messages.find_by!(reply_to_id: source.id)
      provider = Provider::Openai.new("test", uri_base: "https://example.test/v1", model: "deepseek")
      @assistant.stubs(:get_model_provider).returns(provider)
      @chat.stubs(:assistant).returns(@assistant)
      client = mock
      provider.stubs(:with_session_headers).returns(client)
      args = { accounts: [ account.name ], page: 1, page_size: 1 }
      replies = [ { "tool_calls" => [ generic_tool_call("select", "select_tool", { name: "get_holdings" }) ] },
                  { "tool_calls" => [ generic_tool_call("read", "get_holdings", args) ] }, { "content" => "持仓评估完成。" } ]
      requests = []
      client.expects(:chat).times(3).with { |parameters:| requests << parameters }.returns(*replies.map { |reply| { "id" => "response", "choices" => [ { "message" => reply } ] } })
      @chat.ask_assistant(source, assistant_message: pending)

      assert_predicate pending.reload, :complete?, @chat.reload.technical_error_message
      assert_equal 40, pending.tool_calls.find_by!(provider_call_id: "read").function_result.fetch("holdings").sole.fetch("lots").size
      wire = requests.last
      assert_operator Assistant::TokenEstimator.estimate(wire.slice(:messages, :tools)), :<=, 1536
      page = JSON.parse(wire.fetch(:messages).last.fetch(:content))
      assert_equal [ "MONTHLY", 40, 4000, 40 ], page.fetch("holdings").sole.values_at("ticker", "quantity", "amount", "omitted_lots")
      assert_nil page["next_page"]
    end
  end

  test "a small model can execute three parallel tool selections over successive requests" do
    with_env_overrides("LLM_CONTEXT_WINDOW" => "2048", "LLM_MAX_RESPONSE_TOKENS" => "512") do
      account = @chat.user.family.accounts.create!(name: "Portfolio", balance: 4000, currency: "USD", accountable: Investment.new, owner: @chat.user)
      security = Security.create!(ticker: "FUND", name: "Monthly fund")
      account.holdings.create!(security: security, date: Date.current, qty: 40, price: 100, amount: 4000, currency: "USD")

      source = @chat.messages.create!(type: "UserMessage", content: "评估投资组合", ai_model: "deepseek")
      pending = @chat.messages.find_by!(reply_to_id: source.id)
      assistant = Assistant::Builtin.for_chat(@chat)
      provider = Provider::Openai.new("test-token", uri_base: "https://example.test/v1", model: source.ai_model)
      assistant.stubs(:get_model_provider).returns(provider)
      client = mock
      provider.stubs(:with_session_headers).returns(client)
      names = %w[get_holdings get_accounts get_balance_sheet]
      selections = names.map.with_index { |name, i| generic_tool_call("select#{i}", "select_tool", { name: name }) }
      replies = [ { "tool_calls" => selections } ]
      replies += names.map.with_index { |name, i| { "tool_calls" => [ generic_tool_call("read#{i}", name, i.zero? ? { page: 1 } : {}) ] } }
      replies << { "content" => "组合评估完成。" }
      requests = []
      client.expects(:chat).times(replies.size).with do |parameters:|
        requests << parameters
        assert_operator Assistant::TokenEstimator.estimate(parameters.slice(:messages, :tools)), :<=, 1536
        true
      end.returns(*replies.map { |reply| { "id" => "resp", "choices" => [ { "message" => reply } ] } })

      assistant.respond_to(source, assistant_message: pending)

      assert_predicate pending.reload, :complete?, @chat.reload.technical_error_message
      assert_equal "组合评估完成。", pending.content
      offered = requests.map { |request| request[:tools].map { |tool| tool.dig(:function, :name) } }
      assert_equal [ "select_tool" ], offered.first
      holdings = requests[2][:messages].find { |message| message[:tool_call_id] == "read0" }
      assert_includes JSON.parse(holdings.fetch(:content)).fetch("holdings").pluck("ticker"), "FUND"
      assert_operator offered[1].size, :<, names.size
      names.each_with_index { |name, i| assert_includes offered[i + 1], name }
      results = requests.last[:messages].select { |message| message[:role] == "tool" }
      assert_equal %w[select0 select1 select2 read0 read1 read2], results.pluck(:tool_call_id)
      results.last(3).each { |result| assert_not JSON.parse(result[:content]).key?("error") }
    end
  end

  test "revocation while waiting for a model slot cancels the request before it leaves the worker" do
    pending = pending_assistant_message
    @assistant.stubs(:get_model_provider).returns(@provider)
    pending.expects(:waited!).with do |_seconds|
      User.where(id: @chat.user_id).update_all(ai_enabled: false)
      true
    end
    @provider.expects(:chat_response).never

    @assistant.respond_to(@message, assistant_message: pending)

    assert_not Message.exists?(pending.id)
    assert_nil @chat.reload.error
  end

  test "revocation between the provider response and a tool round cancels the turn" do
    pending = pending_assistant_message
    request = provider_function_request(id: "read", call_id: "read", function_name: "get_accounts", function_args: "{}")
    response = provider_response_chunk(id: "first", model: "gpt-4.1", messages: [], function_requests: [ request ])
    @assistant.stubs(:get_model_provider).returns(@provider)
    @provider.expects(:chat_response).with do |*, **|
      User.where(id: @chat.user_id).update_all(ai_enabled: false)
      true
    end.returns(provider_success_response(response.data))
    Assistant::Function::GetAccounts.any_instance.expects(:call).never

    @assistant.respond_to(@message, assistant_message: pending)

    assert_not Message.exists?(pending.id)
    assert_nil @chat.reload.error
  end

  test "a tool request arriving after the watchdog expired cannot execute" do
    pending = pending_assistant_message
    @assistant.stubs(:get_model_provider).returns(@provider)
    request = provider_function_request(id: "w", call_id: "w", function_name: "create_transaction", function_args: "{}")
    response = provider_response_chunk(id: "late", model: @message.ai_model, messages: [], function_requests: [ request ])
    @provider.expects(:chat_response).with do |*, **|
      travel Chat.response_timeout + 1.second do
        assert @chat.handle_undelivered_response!(AssistantMessage.find(pending.id))
      end
      true
    end.returns(provider_success_response(response.data))
    Assistant::Function::CreateTransaction.any_instance.expects(:call).never

    @assistant.respond_to(@message, assistant_message: pending)

    assert_not Message.exists?(pending.id)
    assert_equal I18n.t("chat.errors.timed_out"), @chat.reload.presentable_error_message
  end

  test "uses the completed response when a provider delivers text without stream chunks" do
    pending = pending_assistant_message
    response = provider_response_chunk(id: "final", model: @message.ai_model, messages: [ provider_message(id: "m", text: "Complete answer") ], function_requests: [])
    @assistant.stubs(:get_model_provider).returns(@provider)
    @provider.expects(:chat_response).returns(provider_success_response(response.data))

    @assistant.respond_to(@message, assistant_message: pending)

    assert_predicate pending.reload, :complete?
    assert_equal "Complete answer", pending.content
  end

  test "out-of-order jobs use only the prompt's visible history and native response cursor" do
    earlier = @chat.messages.create!(type: "AssistantMessage", ai_model: @message.ai_model, content: "Older answer",
                                     provider_id: "resp_older", created_at: 2.minutes.ago, updated_at: 2.minutes.ago)
    later = @chat.messages.create!(type: "UserMessage", ai_model: @message.ai_model, content: "Later question")
    @chat.messages.find_by!(reply_to_id: later.id).update!(status: :complete, content: "Later answer", provider_id: "resp_later")
    @chat.update!(latest_assistant_response_id: "resp_later")
    @provider.stubs(:supports_responses_endpoint?).returns(true)
    @assistant.stubs(:get_model_provider).returns(@provider)
    response = provider_response_chunk(id: "resp_first", model: @message.ai_model, messages: [ provider_message(id: "a", text: "First answer") ], function_requests: [])
    @provider.expects(:chat_response).with do |prompt, **options|
      assert_equal @message.content, prompt
      assert_equal earlier.provider_id, options[:previous_response_id]
      assert_equal @message.content, options[:messages].last[:content]
      assert_not_includes options[:messages].pluck(:content), later.content
      assert_not_includes options[:conversation_history].map(&:content), "Later answer"
      assert_not_includes options[:conversation_history].map(&:id), @message.id
      options[:streamer].call(provider_text_chunk("First answer"))
      true
    end.returns(provider_success_response(response.data))

    @assistant.respond_to(@message, assistant_message: @chat.messages.find_by!(reply_to_id: @message.id))

    assert_equal "resp_first", @chat.messages.find_by!(reply_to_id: @message.id).provider_id
    assert_equal "resp_later", @chat.messages.find_by!(reply_to_id: later.id).provider_id
  end

  test "chat displays the server's reviewed changes before the next message can approve them" do
    @assistant.expects(:get_model_provider).returns(@provider)
    txn = transactions(:one)
    params = { "id" => txn.id, "name" => "Reviewed name", "confirmed" => false }
    request = provider_function_request(id: "preview", call_id: "preview", function_name: "update_transaction", function_args: params.to_json)
    tool = provider_response_chunk(id: "1", model: @message.ai_model, messages: [], function_requests: [ request ])
    text = provider_text_chunk("Here is the proposed update.")
    final = provider_response_chunk(id: "2", model: @message.ai_model, messages: [ provider_message(id: "2", text: text.data) ], function_requests: [])
    expect_provider_rounds([ tool ], [ text, final ])

    original_name = txn.entry.name
    @assistant.respond_to(@message, assistant_message: pending_assistant_message)
    reply = @chat.messages.where(type: "AssistantMessage").ordered.last
    review = reply.tool_calls.sole.function_result.fetch("transaction_proposal").fetch("review")
    assert_includes review, original_name
    assert_includes review, "Reviewed name"
    assert reply.content.end_with?(review)
    assert_equal original_name, txn.entry.reload.name

    approval = @chat.messages.create!(type: "UserMessage", content: "confirm", ai_model: @message.ai_model)
    context = { source_message: approval }
    update = Assistant::Function::UpdateTransaction.new(@chat.user, context: context)
    deletion = Assistant::Function::DeleteTransaction.new(@chat.user, context: context)
    assert_equal "confirmation_required", deletion.call("id" => txn.id, "confirmed" => true)[:error]
    assert_equal "confirmation_required", update.call(params.merge("confirmed" => true, "name" => "Different name"))[:error]
    assert update.call(params.merge("confirmed" => true))[:success]
    assert_equal "Reviewed name", txn.entry.reload.name
  end

  [ Assistant::Function::CreateTransaction, Assistant::Function::DeleteTransaction ].each do |function_class|
    test "returns a local receipt when #{function_class.name} succeeds but the summary fails" do
      @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider).once
      function_class.any_instance.stubs(:call).returns(
        success: true,
        duplicate: false,
        transaction: {
          id: SecureRandom.uuid,
          name: "Dinner",
          amount_formatted: "$42.50",
          account: { id: @chat.user.family.accounts.first.id, name: "Checking" }
        }
      )

      tool_response = provider_response_chunk(
        id: "write-1",
        model: "gpt-4.1",
        messages: [],
        function_requests: [
          provider_function_request(
            id: "write-1",
            call_id: "call-write-1",
            function_name: function_class.name,
            function_args: "{}"
          )
        ]
      )
      provider_failure = StandardError.new("upstream rejected final summary")

      @provider.expects(:chat_response).twice.returns(
        provider_success_response(tool_response.data),
        provider_error_response(provider_failure)
      )
      @chat.expects(:add_error).never

      pending = @chat.messages.where(type: "AssistantMessage", status: "pending").order(:created_at).last
      @assistant.respond_to(@message, assistant_message: pending)

      response = @chat.messages.where(type: "AssistantMessage").order(:created_at).last
      assert_equal "complete", response.status
      assert_includes response.content, "Dinner"
      assert_includes response.content, "Deleted" if function_class == Assistant::Function::DeleteTransaction
      assert_includes response.content, "do not retry"
      assert_equal 1, response.tool_calls.size
    end
  end

  test "confirmation applies a reviewed rename locally even when its notes exceed the model's window" do
    with_env_overrides("LLM_CONTEXT_WINDOW" => "2048", "LLM_MAX_RESPONSE_TOKENS" => "512") do
      txn = transactions(:one)
      txn.entry.update!(notes: "x" * 5000)
      args = { "id" => txn.id, "name" => "Renamed lunch", "confirmed" => false }
      assistant = Assistant::Builtin.new(@chat, instructions: "Review changes", functions: [ Assistant::Function::UpdateTransaction ])
      provider = Provider::Openai.new("test-token", uri_base: "https://example.test/v1", model: "small")
      assistant.stubs(:get_model_provider).returns(provider)
      client = mock
      provider.stubs(:with_session_headers).returns(client)
      replies = [
        { "tool_calls" => [ generic_tool_call("preview", "update_transaction", args) ] }, { "content" => "Please review." }
      ]
      requests = []
      client.expects(:chat).twice.with do |parameters:|
        requests << parameters
        true
      end.returns(*replies.map { |reply| { "id" => "resp", "choices" => [ { "message" => reply } ] } })

      assistant.respond_to(@message, assistant_message: pending_assistant_message)
      assert_not_equal args["name"], txn.entry.reload.name
      approval = @chat.messages.create!(type: "UserMessage", content: "confirm", ai_model: "small")
      assistant.respond_to(approval, assistant_message: pending_assistant_message)

      assert_equal args["name"], txn.entry.reload.name
      assert_equal 2, requests.size
      receipt = @chat.messages.find_by!(reply_to_id: approval.id)
      assert_includes receipt.content, args["name"]
      assert_not_includes receipt.content, "x" * 5000
      stored = receipt.tool_calls.sole.function_result
      assert_equal [ txn.id, args["name"] ], stored.fetch("transaction").values_at("id", "name")
      assert_equal "x" * 5000, stored.dig("transaction", "notes")
    end
  end

  test "native tool rounds can be replayed with their original preambles when a later cursor is lost" do
    @provider.stubs(:supports_responses_endpoint?).returns(true)
    @assistant.stubs(:get_model_provider).returns(@provider)
    tool_replies = %w[first second].map do |id|
      fn = provider_function_request(id: id, call_id: id, function_name: "get_accounts", function_args: "{}")
      provider_response_chunk(id: id, model: @message.ai_model, messages: [ provider_message(id: id, text: "Checking #{id}.") ], function_requests: [ fn ])
    end
    done = provider_response_chunk(id: "final", model: @message.ai_model, messages: [ provider_message(id: "finished", text: "Finished.") ], function_requests: [])
    @provider.expects(:chat_response).times(3).returns(*(tool_replies + [ done ]).map { |reply| provider_success_response(reply.data) })

    pending = pending_assistant_message
    @assistant.respond_to(@message, assistant_message: pending)
    assert_predicate pending.reload, :complete?
    items = Provider::Openai::ChatConfig.new.history_input([ pending ])
    assert_equal [ "Checking first.", "function_call", "function_call_output", "Checking second.", "function_call", "function_call_output", "Finished." ],
      items.map { |item| item[:content] || item[:type] }
    assert_equal %w[first first second second], items.filter_map { |item| item[:call_id] }
  end

  test "a rejected native cursor replays the visible transcript once and saves the replacement cursor" do
    prior_time = @message.created_at - 1.second
    prior = @chat.messages.create!(type: "AssistantMessage", content: "Earlier answer", ai_model: @message.ai_model, provider_id: "expired",
      created_at: prior_time, updated_at: prior_time)
    ledger = { transactions: Array.new(75) { |i| { name: "Purchase #{i}", notes: "Long invoice note. " * 20 } }, total_results: 75 }
    prior.tool_calls.create!(type: "ToolCall::Function", provider_id: "ledger", provider_call_id: "ledger",
      function_name: "get_transactions", function_arguments: { page: 1 }, function_result: ledger)
    provider = Provider::Openai.new("test-token", model: @message.ai_model)
    provider.stubs(:context_window).returns(2048)
    provider.stubs(:max_response_tokens).returns(512)
    @assistant.stubs(:get_model_provider).returns(provider)
    responses = mock
    provider.stubs(:with_session_headers).returns(stub(responses: responses))
    requests = []
    responses.expects(:create).twice.with do |parameters:|
      requests << parameters
      if requests.one?
        parameters[:stream].call({ "type" => "error", "error" => { "code" => "previous_response_not_found" } })
      else
        output = [ { "type" => "message", "id" => "msg", "content" => [ { "type" => "output_text", "text" => "New answer" } ] } ]
        parameters[:stream].call({ "type" => "response.completed", "response" => { "id" => "replacement", "model" => @message.ai_model, "output" => output } })
      end
      true
    end.returns(nil)

    pending = pending_assistant_message
    @assistant.respond_to(@message, assistant_message: pending)
    assert_equal [ "expired", nil ], requests.pluck(:previous_response_id)
    assert_not_includes requests.first.fetch(:input).pluck(:content), prior.content
    assert_includes requests.last.fetch(:input).pluck(:content), prior.content
    replay = requests.last.fetch(:input)
    assert_operator Assistant::TokenEstimator.estimate(requests.last.slice(:input, :instructions, :tools)), :<=, 1536
    assert_equal %w[function_call function_call_output], replay.select { |item| item[:call_id] == "ledger" }.pluck(:type)
    assert_equal 75, JSON.parse(replay.find { |item| item[:type] == "function_call_output" }.fetch(:output)).fetch("total_results")
    assert_equal ledger.as_json, prior.tool_calls.sole.function_result
    assert_predicate pending.reload, :complete?
    assert_equal "New answer", pending.content
    assert_equal "replacement", pending.provider_id
  end

  test "a duplicate delivery reaching its first tool after another worker committed cannot repeat the write" do
    pending = pending_assistant_message
    account = @chat.user.family.accounts.create!(name: "Travel savings", currency: "USD", balance: 2000, accountable: Depository.new, owner: @chat.user)
    args = { name: "Trip", target_amount: 300, linked_account_names: [ account.name ], earmarks: { account.name => 100 } }.stringify_keys
    request = provider_function_request(id: "second", call_id: "second", function_name: "create_goal", function_args: args.to_json)
    response = provider_response_chunk(id: "duplicate", model: @message.ai_model, messages: [], function_requests: [ request ])
    @assistant.stubs(:get_model_provider).returns(@provider)
    @provider.expects(:chat_response).once.with do |*, **|
      original = AssistantMessage.find(pending.id)
      original.with_active_response do
        result = Assistant::Function::CreateGoal.new(@chat.user).call(args)
        original.tool_calls.create!(type: "ToolCall::Function", provider_id: "first", provider_call_id: "first",
          function_name: "create_goal", function_arguments: args, function_result: result)
      end
      true
    end.returns(provider_success_response(response.data))

    assert_difference [ "Goal.count", "GoalAccount.count" ], 1 do
      @assistant.respond_to(@message, assistant_message: pending)
      assert_predicate pending.reload, :pending?
      assert_equal [ "first" ], pending.tool_calls.pluck(:provider_call_id)
      AssistantResponseJob.perform_now(@message, pending)
      assert_predicate pending.reload, :complete?
      assert_includes pending.content, "Trip"
    end
  end

  test "a goal survives a streamed preamble and failed summary without a second allocation on retry" do
    account = @chat.user.family.accounts.create!(name: "Goal checking", currency: "USD", balance: 2000, accountable: Depository.new, owner: @chat.user)
    args = { name: "Trip", target_amount: 300, linked_account_names: [ account.name ], earmarks: { account.name => 100 } }
    request = provider_function_request(id: "goal", call_id: "goal", function_name: "create_goal", function_args: args.to_json)
    first = provider_response_chunk(id: "one", model: @message.ai_model, messages: [ provider_message(id: "m", text: "Saving.") ], function_requests: [ request ])
    @assistant.stubs(:get_model_provider).returns(@provider)
    @provider.expects(:chat_response).twice.returns(provider_success_response(first.data), provider_error_response(StandardError.new("summary unavailable")))
    pending = pending_assistant_message

    assert_difference [ "Goal.count", "GoalAccount.count" ], 1 do
      @assistant.respond_to(@message, assistant_message: pending)
      assert_nil @chat.retry_last_message!
      AssistantResponseJob.perform_now(@message, pending)
    end

    assert_predicate pending.reload, :complete?
    goal = Goal.find(pending.tool_calls.sole.function_result.fetch("goal_id"))
    assert_equal 100, goal.goal_accounts.sole.allocated_amount
    assert_includes pending.content, "Saving."
    assert_includes pending.content, goal.name
    assert_includes pending.content, "do not retry"
  end

  test "a repeated tool ID in one batch or a later round allocates the goal once" do
    account = accounts(:depository)
    args = { name: "Travel", target_amount: 300, linked_account_names: [ account.name ], earmarks: { account.name => 100 } }
    request = provider_function_request(id: "goal", call_id: "goal", function_name: "create_goal", function_args: args.to_json)
    @assistant.stubs(:get_model_provider).returns(@provider)
    received = []
    @provider.expects(:chat_response).times(3).with do |*, **options|
      received << options[:function_results].map { |result| result.fetch(:output) }
      true
    end.returns(tool_reply(request, request), tool_reply(request), tool_reply(text: "Goal saved."))

    pending = pending_assistant_message
    assert_difference [ "Goal.count", "GoalAccount.count" ], 1 do
      @assistant.respond_to(@message, assistant_message: pending)
    end
    assert_predicate pending.reload, :complete?
    result = pending.tool_calls.sole.function_result
    assert_equal 100, Goal.find(result.fetch("goal_id")).goal_accounts.sole.allocated_amount
    assert_equal [ [], [ result ], [ result ] ], received
  end

  test "repeated bill calls and a lost summary leave one payment and one recoverable receipt" do
    @chat.user.update!(preferences: @chat.user.preferences.to_h.merge("preview_features_enabled" => true))
    @assistant = Assistant.for_chat(@chat)
    @assistant.stubs(:get_model_provider).returns(@provider)
    series = @chat.user.family.recurring_transactions.create!(
      name: "Internet bill", account: accounts(:depository), amount: 100, currency: "USD", manual: true,
      expected_day_of_month: Date.current.day, anchor_date: Date.current, last_occurrence_date: 1.month.ago.to_date,
      next_expected_date: Date.current, status: "active"
    )
    cycle = series.current_occurrence
    args = { bill_id: series.id, amount: 15 }
    calls = [ args, args.merge(occurrence_due_on: cycle.due_on.iso8601) ].map.with_index do |params, i|
      provider_function_request(id: "pay#{i}", call_id: "pay#{i}", function_name: "record_bill_payment", function_args: params.to_json)
    end
    @provider.expects(:chat_response).times(3).returns(tool_reply(calls.first), tool_reply(calls.last), provider_error_response(StandardError.new("Summary unavailable")))
    reply = pending_assistant_message
    assert_no_difference "Entry.count" do
      @assistant.respond_to(@message, assistant_message: reply)
      AssistantResponseJob.perform_now(@message, reply)
    end
    assert_equal 15, cycle.allocations.sole.allocated_amount
    assert_equal 85, cycle.reload.remaining_amount
    assert_predicate reply.reload, :complete?
    assert_equal 1, reply.content.scan("Internet bill").size
    assert_equal [ cycle.allocations.sole.id ], reply.tool_calls.map { |c| c.function_result["allocation_id"] }.uniq
  end

  test "a duplicate job between two write rounds leaves the active worker in charge" do
    @chat.stubs(:assistant).returns(@assistant)
    @assistant.stubs(:get_model_provider).returns(@provider)
    pending = pending_assistant_message
    requests = %w[Train Hotel].map do |name|
      provider_function_request(id: name, call_id: name, function_name: "create_tag", function_args: { name: name }.to_json)
    end
    @provider.expects(:chat_response).times(3).with do |*, **options|
      if options[:function_results].pluck(:call_id) == [ "Train" ]
        @chat.ask_assistant(@message, assistant_message: AssistantMessage.find(pending.id))
        assert_predicate pending.reload, :pending?
      end
      true
    end.returns(tool_reply(requests.first), tool_reply(requests.last), tool_reply(text: "Both tags saved."))

    assert_difference -> { @chat.user.family.tags.count }, 2 do
      @chat.ask_assistant(@message, assistant_message: pending)
    end
    assert_equal "Both tags saved.", pending.reload.content
    assert_predicate pending, :complete?
  end

  test "one instruction records two actual equal bill payments and a model retry returns the original receipt" do
    user = @chat.user
    user.update!(preferences: user.preferences.to_h.merge("preview_features_enabled" => true))
    @assistant = Assistant.for_chat(@chat)
    @assistant.stubs(:get_model_provider).returns(@provider)
    @message.update!(content: "I confirm two separate $15 payments today, one in the morning and one in the evening.")
    bill = user.family.recurring_transactions.create!(name: "Water bill", account: accounts(:depository), amount: 100, currency: "USD",
      manual: true, expected_day_of_month: Date.current.day, anchor_date: Date.current, last_occurrence_date: 1.month.ago.to_date,
      next_expected_date: Date.current, status: "active")
    cycle = bill.current_occurrence
    morning, evening = Array.new(2) { SecureRandom.uuid }
    requests = [ morning, evening, morning ].map.with_index do |key, i|
      provider_function_request(id: "pay#{i}", call_id: "pay#{i}", function_name: "record_bill_payment",
        function_args: { bill_id: bill.id, amount: 15, idempotency_key: key }.to_json)
    end
    @provider.expects(:chat_response).twice.returns(tool_reply(*requests), provider_error_response(StandardError.new("No summary")))
    reply = pending_assistant_message
    @assistant.respond_to(@message, assistant_message: reply)
    assert_equal [ 15, 15 ], cycle.allocations.pluck(:allocated_amount)
    assert_equal 70, cycle.reload.remaining_amount
    results = reply.reload.tool_calls.index_by(&:provider_call_id).transform_values(&:function_result)
    assert results.fetch("pay2")["duplicate"]
    assert_equal results.fetch("pay0")["payment_receipt_id"], results.fetch("pay2")["payment_receipt_id"]
    assert_equal 2, reply.content.scan("Water bill").size
  end

  test "redelivery after an abandoned read restarts the draft and its tool history together" do
    pending = pending_assistant_message
    pending.update!(content: "Your balance is ", tool_call_rounds: [ { "call_ids" => [ "old" ] } ])
    pending.tool_calls.create!(type: "ToolCall::Function", provider_id: "old", provider_call_id: "old",
      function_name: "get_accounts", function_arguments: "{}", function_result: { accounts: [] })
    @chat.stubs(:assistant).returns(@assistant)
    @assistant.stubs(:get_model_provider).returns(@provider)
    @provider.expects(:chat_response).once.returns(tool_reply(text: "Your balance is $100."))

    @chat.ask_assistant(@message, assistant_message: AssistantMessage.find(pending.id))
    assert_equal "Your balance is $100.", pending.reload.content
    assert_predicate pending, :complete?
    assert_empty pending.tool_calls
    assert_empty pending.tool_call_rounds
  end

  test "a confirmed batch on one account books distinct expenses once and reports a rejected expense" do
    account = accounts(:depository)
    args = { account_id: account.id, date: Date.current.iso8601, nature: "expense" }
    rail = args.merge(name: "Rail", amount: 30, source: "bank", external_id: "import-123")
    imported = Assistant::Function::CreateTransaction.new(@chat.user).call(rail.merge(name: "Imported fare", confirmed: true, idempotency_key: SecureRandom.uuid).stringify_keys)
    assert imported[:created]
    expenses = [ args.merge(name: "Lunch", amount: 12), args.merge(name: "Coffee", amount: 4), rail ]
    calls = expenses.map do |item|
      id = "review-#{item[:name]}"
      provider_function_request(id: id, call_id: id, function_name: "create_transaction",
        function_args: item.merge(confirmed: false, idempotency_key: SecureRandom.uuid).to_json)
    end
    @chat.stubs(:assistant).returns(@assistant)
    @assistant.stubs(:get_model_provider).returns(@provider)
    @provider.expects(:chat_response).twice.returns(tool_reply(*calls), tool_reply(text: "Please review."))

    review = pending_assistant_message
    assert_no_difference "Transaction.count" do
      @chat.ask_assistant(@message, assistant_message: review)
    end
    assert_equal 3, Assistant::TransactionConfirmation.proposals(review.reload.tool_calls).size
    expenses.each { |item| assert_includes review.content, item[:name] }
    confirmation = @chat.messages.create!(type: "UserMessage", ai_model: @message.ai_model, content: "确认")
    answer = @chat.messages.find_by!(reply_to_id: confirmation.id)
    assert_difference "Transaction.count", 2 do
      @chat.ask_assistant(confirmation, assistant_message: answer)
    end
    assert_predicate answer.reload, :complete?
    assert_nil @chat.retry_last_message!
    results = answer.tool_calls.index_by { |call| JSON.parse(call.function_arguments).fetch("name") }
    assert results.fetch("Lunch").function_result.fetch("created")
    assert results.fetch("Coffee").function_result.fetch("created")
    assert_equal "idempotency_conflict", results.fetch("Rail").function_result.fetch("error")
    completed, failed = answer.content.split(I18n.t("chat.write_recovery.failed_attempts"))
    assert_includes completed, "Lunch"
    assert_includes completed, "Coffee"
    assert_includes failed, "Rail"
    assert_not_includes completed, "Rail"
    assert_no_difference "Transaction.count" do
      function = Assistant::Function::CreateTransaction.new(@chat.user, context: { source_message: confirmation })
      expenses.first(2).reverse_each do |item|
        assert function.call(item.merge(confirmed: true, idempotency_key: SecureRandom.uuid).stringify_keys)[:duplicate]
      end
    end
  end

  test "two independently reviewed identical fares post twice and a redelivery posts neither again" do
    @chat.stubs(:assistant).returns(@assistant)
    @assistant.stubs(:get_model_provider).returns(@provider)
    account = accounts(:depository)
    fare = { account_id: account.id, date: Date.current.iso8601, nature: "expense", name: "Metro fare", amount: 3, confirmed: false }
    keys = [ SecureRandom.uuid, SecureRandom.uuid ]
    calls = [ keys.first, keys.last, keys.last ].each_with_index.map do |key, i|
      provider_function_request(id: "p#{i}", call_id: "p#{i}", function_name: "create_transaction",
        function_args: fare.merge(idempotency_key: key).to_json)
    end
    @provider.expects(:chat_response).twice.returns(tool_reply(*calls), tool_reply(text: "Please review."))

    review = pending_assistant_message
    @chat.ask_assistant(@message, assistant_message: review)
    assert_equal 2, review.reload.content.scan("Metro fare").size
    approval = @chat.messages.create!(type: "UserMessage", ai_model: @message.ai_model, content: "确认")
    reply = @chat.messages.find_by!(reply_to_id: approval.id)
    @chat.ask_assistant(approval, assistant_message: reply)
    @chat.ask_assistant(approval, assistant_message: reply)

    entries = account.entries.where(name: "Metro fare")
    assert_equal 2, entries.count
    assert_equal 6, entries.sum(:amount)
    assert_equal 2, entries.distinct.count(:idempotency_key)
    assert_equal 2, reply.reload.content.scan("Metro fare").size
    assert_nil @chat.retry_last_message!
  end

  test "a legacy review with two identical tool results displayed once authorizes only one fare" do
    @chat.stubs(:assistant).returns(@assistant)
    @assistant.expects(:get_model_provider).never
    fare = { "account_id" => accounts(:depository).id, "date" => Date.current.iso8601, "nature" => "expense", "name" => "Legacy metro", "amount" => 3 }
    fn = Assistant::Function::CreateTransaction.new(@chat.user, context: { source_message: @message })
    result = fn.call(fare).deep_stringify_keys
    result.fetch("transaction_proposal").delete("key")
    review = pending_assistant_message
    2.times do |i|
      review.tool_calls.create!(type: "ToolCall::Function", provider_id: "p#{i}", provider_call_id: "p#{i}", function_name: fn.name,
        function_arguments: fare.merge("idempotency_key" => SecureRandom.uuid), function_result: result)
    end
    review.complete_response!(content: result.dig("transaction_proposal", "review"))
    approval = @chat.messages.create!(type: "UserMessage", ai_model: @message.ai_model, content: "confirm")
    assert_difference "Transaction.count", 1 do
      @chat.ask_assistant(approval)
    end
    assert_equal 3, accounts(:depository).entries.where(name: "Legacy metro").sum(:amount)
  end

  test "a keyless retry adds no second purchase to the displayed or confirmed list" do
    fare = { account_id: accounts(:depository).id, date: Date.current.iso8601, nature: "expense", amount: 12, name: "Metro fare" }
    coffee = fare.merge(name: "Coffee break", amount: 4)
    review, receipt = review_and_confirm_expenses(@message, [ fare, coffee.merge(idempotency_key: SecureRandom.uuid), fare, coffee ])

    assert_equal 1, review.content.scan("Metro fare").size
    assert_equal 1, review.content.scan("Coffee break").size
    assert_equal 2, receipt.tool_calls.count
    assert_equal 12, accounts(:depository).entries.where(name: "Metro fare").sole.amount
    assert_equal 4, accounts(:depository).entries.where(name: "Coffee break").sole.amount
  end

  test "a reviewed key stays bound to one transaction across independent approvals" do
    key = SecureRandom.uuid
    fare = { account_id: accounts(:depository).id, date: Date.current.iso8601, nature: "expense", amount: 12, name: "Metro fare", idempotency_key: key }
    review, receipt = review_and_confirm_expenses(@message, [ fare ])
    entry = accounts(:depository).entries.find(receipt.tool_calls.sole.function_result.dig("transaction", "entry_id"))
    assert_equal key, entry.idempotency_key

    assert_no_difference "Transaction.count" do
      [ key, review.tool_calls.sole.id ].each do |stored_key|
        # Older workers used the proposal ID on the ledger.
        entry.update!(idempotency_key: stored_key)
        next_request = @chat.messages.create!(type: "UserMessage", ai_model: @message.ai_model, content: "Review this fare")
        _, response = review_and_confirm_expenses(next_request, [ fare.merge(idempotency_key: key.upcase) ])
        result = response.tool_calls.sole.function_result
        assert result["duplicate"], result.inspect
        assert_equal entry.id, result.dig("transaction", "entry_id")
      end
      next_request = @chat.messages.create!(type: "UserMessage", ai_model: @message.ai_model, content: "Change the amount")
      _, response = review_and_confirm_expenses(next_request, [ fare.merge(amount: 30) ])
      assert_equal "idempotency_conflict", response.tool_calls.sole.function_result["error"]
    end
  end

  test "one keyless purchase with blank and omitted notes is displayed and confirmed once" do
    fare = { account_id: accounts(:depository).id, date: Date.current.iso8601, nature: "expense", amount: 12, name: "Bus ticket" }
    review, receipt = review_and_confirm_expenses(@message, [ fare, fare.merge(notes: "") ])
    assert_equal 1, review.content.scan("Bus ticket").size
    assert receipt.tool_calls.sole.function_result["created"]
    assert_equal 12, accounts(:depository).entries.where(name: "Bus ticket").sole.amount
  end

  test "an already displayed review with blank and omitted notes still confirms one purchase" do
    @chat.stubs(:assistant).returns(@assistant)
    @assistant.expects(:get_model_provider).never
    fn = Assistant::Function::CreateTransaction.new(@chat.user, context: { source_message: @message })
    args = { "account_id" => accounts(:depository).id, "date" => Date.current.iso8601, "nature" => "expense", "amount" => 12, "name" => "Day ticket" }
    pending = pending_assistant_message
    normal = fn.call(args)
    blank = fn.call(args.merge("notes" => "legacy-note-placeholder"))
    blank[:transaction_proposal][:digest] = normal.dig(:transaction_proposal, :digest)
    blank[:transaction_proposal][:review] = blank.dig(:transaction_proposal, :review).sub("legacy-note-placeholder", "")
    keyed_args = args.merge("idempotency_key" => SecureRandom.uuid)
    [ [ args, normal ], [ keyed_args, fn.call(keyed_args) ], [ args.merge("notes" => ""), blank ] ].each_with_index do |(attributes, result), i|
      pending.tool_calls.create!(type: "ToolCall::Function", provider_id: "p#{i}", provider_call_id: "p#{i}", function_name: fn.name,
        function_arguments: attributes, function_result: result)
    end
    pending.complete_response!(content: [ normal, blank ].map { |r| r.dig(:transaction_proposal, :review) }.sort.join("\n\n"))
    approve = @chat.messages.create!(type: "UserMessage", ai_model: @message.ai_model, content: "确认")
    assert_difference "Entry.count", 1 do
      @chat.ask_assistant(approve)
    end
    assert_equal 12, accounts(:depository).entries.where(name: "Day ticket").sole.amount
  end

  test "a pending review rendered with generated keys applies each keyless purchase once" do
    @chat.stubs(:assistant).returns(@assistant)
    @assistant.expects(:get_model_provider).never
    builder = Assistant::Function::CreateTransaction.new(@chat.user, context: { source_message: @message })
    review = pending_assistant_message
    lines = %w[Bus Bus Lunch Lunch].map.with_index do |label, i|
      args = { "name" => label, "nature" => "expense", "account_id" => accounts(:depository).id, "date" => Date.current.iso8601, "amount" => 12 }
      result = builder.call(args)
      proposal = result.fetch(:transaction_proposal)
      proposal[:key] = SecureRandom.uuid
      review.tool_calls.create!(type: "ToolCall::Function", provider_id: "p#{i}", provider_call_id: "p#{i}", function_name: builder.name,
        function_arguments: args, function_result: result)
      proposal.fetch(:review)
    end
    review.complete_response!(content: lines.sort.join("\n\n"))
    approval = @chat.messages.create!(type: "UserMessage", ai_model: @message.ai_model, content: "确认")
    assert_difference "Transaction.count", 2 do
      @chat.ask_assistant(approval)
    end
    assert_equal 24, accounts(:depository).entries.where(name: %w[Bus Lunch], date: Date.current).sum(:amount)
  end

  test "recovery of an older partially executed approval lists only its unverified items" do
    @chat.stubs(:assistant).returns(@assistant)
    @assistant.expects(:get_model_provider).never
    base = { "account_id" => accounts(:depository).id, "date" => Date.current.iso8601, "nature" => "expense", "amount" => 12 }
    preview = Assistant::Function::CreateTransaction.new(@chat.user, context: { source_message: @message })
    review = pending_assistant_message
    items = %w[Lunch Rail].map { |name| base.merge("name" => name, "idempotency_key" => SecureRandom.uuid) }
    items.each do |args|
      review.tool_calls.create!(type: "ToolCall::Function", provider_id: args["name"], provider_call_id: args["name"],
        function_name: preview.name, function_arguments: args, function_result: preview.call(args))
    end
    review.complete_response!(content: Assistant::TransactionConfirmation.review(Assistant::TransactionConfirmation.proposals(review.tool_calls)))
    approval = @chat.messages.create!(type: "UserMessage", ai_model: @message.ai_model, content: "确认")
    pending = @chat.messages.find_by!(reply_to_id: approval.id)
    pending.update!(content: "Both transactions were saved.")
    args = items.first.merge("confirmed" => true)
    result = Assistant::Function::CreateTransaction.new(@chat.user, context: { source_message: approval }).call(args)
    pending.tool_calls.create!(type: "ToolCall::Function", provider_id: "done", provider_call_id: "done",
      function_name: preview.name, function_arguments: args.to_json, function_result: result)

    assert_no_difference "Transaction.count" do
      @chat.ask_assistant(approval, assistant_message: pending)
    end
    completed, missing = pending.reload.content.split(I18n.t("chat.write_recovery.unverified"))
    assert_includes completed, "Lunch"
    assert_not_includes completed, "Both transactions"
    assert_includes missing, "Rail"
    assert_not_includes missing, "Lunch"
  end

  test "budget errors roll back totals and bootstrapping within a chat tool round" do
    @chat.stubs(:assistant).returns(@assistant)
    @assistant.stubs(:get_model_provider).returns(@provider)
    budget = budgets(:one)
    original = budget.budgeted_spending
    earlier = budget.start_date << 2
    args = { budgeted_spending: 8123, categories: [ { category: "Unknown category", amount: 89 } ] }
    requests = [ budget.start_date, earlier ].map do |date|
      id = date.iso8601
      provider_function_request(id: id, call_id: id, function_name: "update_budget", function_args: args.merge(month: date.strftime("%Y-%m")).to_json)
    end
    requests << provider_function_request(id: "other", call_id: "other", function_name: "create_tag", function_args: { name: "Budget review" }.to_json)
    @provider.expects(:chat_response).twice.returns(tool_reply(*requests), provider_error_response(StandardError.new("Summary unavailable")))
    pending = pending_assistant_message
    @chat.ask_assistant(@message, assistant_message: pending)

    assert_equal %w[invalid_params invalid_params], pending.tool_calls.where(function_name: "update_budget").map { |call| call.function_result["error"] }
    assert_equal original, budget.reload.budgeted_spending
    assert_not @chat.user.family.budgets.exists?(start_date: earlier)
    assert_includes pending.reload.content, "Budget review"
  end

  test "fresh provider call ids for one goal return its existing reservation for this turn only" do
    @chat.stubs(:assistant).returns(@assistant)
    @assistant.stubs(:get_model_provider).returns(@provider)
    account = accounts(:depository)
    args = { name: "Travel reserve", target_amount: 300, linked_account_names: [ account.name ], earmarks: { account.name => 100 } }
    requests = %w[first again].map do |id|
      provider_function_request(id: id, call_id: id, function_name: "create_goal", function_args: args.to_json)
    end
    @provider.expects(:chat_response).times(5).returns(tool_reply(requests.first), tool_reply(requests.last),
      provider_error_response(StandardError.new("Summary unavailable")), tool_reply(requests.first), tool_reply(text: "Saved."))
    pending = pending_assistant_message
    @chat.ask_assistant(@message, assistant_message: pending)
    receipts = pending.tool_calls.map(&:function_result)
    assert_equal 1, receipts.pluck("goal_id").uniq.size
    assert_equal 100, Goal.find(receipts.first.fetch("goal_id")).goal_accounts.sole.allocated_amount
    assert_equal "The operation completed successfully.", pending.reload.content.lines.first.strip

    second = @chat.messages.create!(type: "UserMessage", content: "Create another travel goal.", ai_model: @message.ai_model)
    assert_difference "Goal.count", 1 do
      @chat.ask_assistant(second)
    end
  end

  test "a truncated compatible response neither finalizes partial text nor executes a complete tool in the truncated choice" do
    provider = Provider::Openai.new("test-token", uri_base: "https://example.test/v1", model: "deepseek")
    @assistant.stubs(:get_model_provider).returns(provider)
    @chat.stubs(:assistant).returns(@assistant)
    client = mock
    provider.stubs(:with_session_headers).returns(client)
    args = { name: "Travel", target_amount: 300, linked_account_names: [ accounts(:depository).name ] }
    raw = { "finish_reason" => "length", "message" => { "content" => "The answer is" } }
    client.expects(:chat).twice.returns(
      { "choices" => [ raw ] },
      { "choices" => [ raw.merge("message" => { "tool_calls" => [ generic_tool_call("partial", "create_goal", args) ] }) ] }
    )
    assert_no_difference [ "Goal.count", "GoalAccount.count" ] do
      [ @message, nil ].each do |source|
        source ||= @chat.messages.create!(type: "UserMessage", content: "One travel goal.", ai_model: "deepseek")
        @chat.ask_assistant(source)
        assert @chat.reload.needs_assistant_response?
        assert_equal I18n.t("chat.errors.output_limit"), @chat.presentable_error_message
        assert_not @chat.messages.complete.exists?(reply_to_id: source.id)
      end
    end
  end

  test "a write followed by an empty final response shows the receipt after the preamble" do
    request = provider_function_request(id: "tag", call_id: "tag", function_name: "create_tag", function_args: { name: "Groceries tag" }.to_json)
    preamble = provider_response_chunk(id: "first", model: @message.ai_model, messages: [ provider_message(id: "intro", text: "Saving.") ], function_requests: [ request ])
    empty = provider_response_chunk(id: "last", model: @message.ai_model, messages: [], function_requests: [])
    @assistant.stubs(:get_model_provider).returns(@provider)
    @provider.expects(:chat_response).twice.returns(provider_success_response(preamble.data), provider_success_response(empty.data))

    pending = pending_assistant_message
    @assistant.respond_to(@message, assistant_message: pending)
    assert_predicate pending.reload, :complete?
    assert_includes pending.content, "Saving."
    assert_includes pending.content, "Groceries tag"
    assert_nil @chat.retry_last_message!
  end

  test "recovering an older write leaves a newer provider error and its retry in place" do
    args = { name: "Food tag" }
    request = provider_function_request(id: "tag", call_id: "tag", function_name: "create_tag", function_args: args.to_json)
    first = provider_response_chunk(id: "one", model: @message.ai_model, messages: [], function_requests: [ request ])
    @assistant.stubs(:get_model_provider).returns(@provider)
    turns = sequence("overlapping questions")
    @provider.expects(:chat_response).in_sequence(turns).returns(provider_success_response(first.data))
    newer = nil
    @provider.expects(:chat_response).in_sequence(turns).with do |*, **|
      newer = @chat.messages.create!(type: "UserMessage", content: "Another question", ai_model: "test")
      @chat.messages.pending.find_by!(reply_to_id: newer.id).destroy!
      @chat.add_error(StandardError.new("Second request failed"), source_message: newer)
      true
    end.returns(provider_error_response(StandardError.new("First summary failed")))
    pending = pending_assistant_message
    @assistant.respond_to(@message, assistant_message: pending)

    assert_predicate pending.reload, :complete?
    assert_includes pending.content, "Food tag"
    assert_equal "Second request failed", @chat.reload.technical_error_message
    assert_equal newer, @chat.retry_last_message!.reply_to
  end

  test "responds after multiple rounds of tool calls" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider).once
    @provider.stubs(:supports_responses_endpoint?).returns(false)

    Assistant::Function::GetAccounts.any_instance.stubs(:call).returns("accounts").twice
    Assistant::Function::GetIncomeStatement.any_instance.stubs(:call).returns("income").once

    first_tools = provider_response_chunk(
      id: "1",
      model: "gpt-4.1",
      messages: [],
      function_requests: [
        provider_function_request(id: "1", call_id: "1", function_name: "get_accounts", function_args: "{}")
      ]
    )
    second_tools = provider_response_chunk(
      id: "2",
      model: "gpt-4.1",
      messages: [],
      function_requests: [
        provider_function_request(id: "2", call_id: "2", function_name: "get_income_statement", function_args: "{}"),
        provider_function_request(id: "2", call_id: "3", function_name: "get_accounts", function_args: "{}")
      ]
    )
    final_text = provider_text_chunk("Final answer.")
    final_response = provider_response_chunk(
      id: "3",
      model: "gpt-4.1",
      messages: [ provider_message(id: "3", text: final_text.data) ],
      function_requests: []
    )

    expect_provider_rounds(
      [ first_tools ],
      [ second_tools ],
      [ final_text, final_response ],
      expected_function_result_ids: [ [], [ "1" ], [ "1", "2", "3" ] ],
      expected_function_result_rounds: [ [], [ 1 ], [ 1, 2, 2 ] ]
    )

    assert_difference "AssistantMessage.count", 1 do
      @assistant.respond_to(@message)
    end

    response = @chat.messages.ordered.where(type: "AssistantMessage").last
    assert_equal "complete", response.status
    assert_equal "Final answer.", response.content
    assert_equal [ "get_accounts", "get_accounts", "get_income_statement" ],
                 response.tool_calls.map(&:function_name).sort
  end

  test "an empty final read leaves the streamed preamble visibly failed and retryable" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider).once
    Assistant::Function::GetAccounts.any_instance.stubs(:call).returns("accounts").once

    partial_text = provider_text_chunk("I found your accounts.")
    tools_with_text = provider_response_chunk(
      id: "1",
      model: "gpt-4.1",
      messages: [ provider_message(id: "1", text: partial_text.data) ],
      function_requests: [
        provider_function_request(id: "1", call_id: "1", function_name: "get_accounts", function_args: "{}")
      ]
    )
    empty_follow_up = provider_response_chunk(
      id: "2",
      model: "gpt-4.1",
      messages: [],
      function_requests: []
    )

    expect_provider_rounds(
      [ partial_text, tools_with_text ],
      [ empty_follow_up ]
    )

    @assistant.respond_to(@message, assistant_message: pending_assistant_message)

    response = @chat.messages.ordered.where(type: "AssistantMessage").last
    assert_predicate response, :failed?
    assert_equal "I found your accounts.", response.content
    assert_equal 1, response.tool_calls.size
    assert_equal @message, @chat.retry_last_message!.reply_to
  end

  test "cleans up the pending message when the tool-call limit is exceeded" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider).once
    Assistant::Function::GetAccounts.any_instance.stubs(:call).returns("accounts").once

    first_tools = provider_response_chunk(
      id: "1",
      model: "gpt-4.1",
      messages: [],
      function_requests: [
        provider_function_request(id: "1", call_id: "1", function_name: "get_accounts", function_args: "{}")
      ]
    )
    second_tools = provider_response_chunk(
      id: "2",
      model: "gpt-4.1",
      messages: [],
      function_requests: [
        provider_function_request(id: "2", call_id: "2", function_name: "get_accounts", function_args: "{}")
      ]
    )

    expect_provider_rounds([ first_tools ], [ second_tools ])
    pending = AssistantMessage.create!(chat: @chat, content: "", ai_model: @message.ai_model, status: :pending)

    with_env_overrides("ASSISTANT_MAX_TOOL_CALL_ITERATIONS" => "1") do
      @assistant.respond_to(@message, assistant_message: pending)
    end

    assert_not AssistantMessage.exists?(pending.id)
    assert_includes @chat.reload.technical_error_message, "tool-call limit"
  end

  test "cleans up the pending message when the model returns no text or tools" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider).once

    empty_response = provider_response_chunk(
      id: "1",
      model: "gpt-4.1",
      messages: [],
      function_requests: []
    )

    expect_provider_rounds([ empty_response ])
    pending = AssistantMessage.create!(chat: @chat, content: "", ai_model: @message.ai_model, status: :pending)

    @assistant.respond_to(@message, assistant_message: pending)

    assert_not AssistantMessage.exists?(pending.id)
    assert_includes @chat.reload.technical_error_message, "neither text nor tool calls"
  end

  test "for_chat returns Builtin by default" do
    assert_instance_of Assistant::Builtin, Assistant.for_chat(@chat)
  end

  test "available_types includes builtin and external" do
    assert_includes Assistant.available_types, "builtin"
    assert_includes Assistant.available_types, "external"
  end

  test "for_chat returns External when family assistant_type is external" do
    @chat.user.family.update!(assistant_type: "external")
    assert_instance_of Assistant::External, Assistant.for_chat(@chat)
  end

  test "ASSISTANT_TYPE env override forces external regardless of DB value" do
    assert_equal "builtin", @chat.user.family.assistant_type

    with_env_overrides("ASSISTANT_TYPE" => "external") do
      assert_instance_of Assistant::External, Assistant.for_chat(@chat)
    end

    assert_instance_of Assistant::Builtin, Assistant.for_chat(@chat)
  end

  test "external assistant responds with streamed text" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    sse_body = <<~SSE
      data: {"choices":[{"delta":{"content":"Your net worth"}}],"model":"ext-agent:main"}

      data: {"choices":[{"delta":{"content":" is $124,200."}}],"model":"ext-agent:main"}

      data: [DONE]

    SSE

    mock_external_sse_response(sse_body)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assistant_message = pending_assistant_message

      assert_no_difference "AssistantMessage.count" do
        assistant.respond_to(@message, assistant_message: assistant_message)
      end

      response_msg = assistant_message.reload
      assert_equal "Your net worth is $124,200.", response_msg.content
      assert_equal "ext-agent:main", response_msg.ai_model
    end
  end

  test "external assistant adds error when not configured" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => nil,
      "EXTERNAL_ASSISTANT_TOKEN" => nil,
      "EXTERNAL_ASSISTANT_MODEL" => nil
    ) do
      # Ensure Settings are also cleared to avoid test pollution from
      # other tests that may have set these values in the same process.
      Setting.external_assistant_url = nil
      Setting.external_assistant_token = nil
      Setting.clear_cache

      assert_no_difference "AssistantMessage.count" do
        assistant.respond_to(@message)
      end

      @chat.reload
      assert @chat.error.present?
      assert_includes @chat.error, "not configured"
    end
  ensure
    Setting.external_assistant_url = nil
    Setting.external_assistant_token = nil
  end

  test "external assistant adds error on connection failure" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    Net::HTTP.any_instance.stubs(:request).raises(Errno::ECONNREFUSED, "Connection refused")
    # Skip the real 1s/2s retry backoff sleeps
    Assistant::External::Client.any_instance.stubs(:sleep)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assert_no_difference "AssistantMessage.count" do
        assistant.respond_to(@message)
      end

      @chat.reload
      assert @chat.error.present?
    end
  end

  test "external assistant handles empty response gracefully" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    sse_body = <<~SSE
      data: {"choices":[{"delta":{"role":"assistant"}}],"model":"ext-agent:main"}

      data: {"choices":[{"delta":{}}],"model":"ext-agent:main"}

      data: [DONE]

    SSE

    mock_external_sse_response(sse_body)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assert_no_difference "AssistantMessage.count" do
        assistant.respond_to(@message)
      end

      @chat.reload
      assert @chat.error.present?
      assert_includes @chat.error, "empty response"
    end
  end

  test "an external stream ending on a partial answer leaves this question retryable" do
    @chat.user.family.update!(assistant_type: "external")
    mock_external_sse_response("data: " + { choices: [ { delta: { content: "Partial" }, finish_reason: nil } ] }.to_json + "\n\n")
    with_env_overrides("EXTERNAL_ASSISTANT_URL" => "http://example.test/v1/chat", "EXTERNAL_ASSISTANT_TOKEN" => "test-token", "EXTERNAL_ASSISTANT_MODEL" => "external") do
      pending = pending_assistant_message
      @chat.ask_assistant(@message, assistant_message: pending)
      assert_equal "Partial", pending.reload.content
      assert_predicate pending, :failed?
      assert_equal @message, @chat.retry_last_message!.reply_to
    end
  end

  test "external assistant sends conversation history" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    earlier = @chat.messages.create!(type: "AssistantMessage", content: "I can help with that.", ai_model: "external",
                                     created_at: @message.created_at - 1.minute, updated_at: @message.created_at - 1.minute)
    @chat.messages.create!(type: "UserMessage", content: "Later question", ai_model: "external")

    sse_body = "data: {\"choices\":[{\"delta\":{\"content\":\"Sure!\"}}],\"model\":\"m\"}\n\ndata: [DONE]\n\n"
    capture = mock_external_sse_response(sse_body)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assistant.respond_to(@message)

      body = JSON.parse(capture[0].body)
      messages = body["messages"]

      assert_equal [ earlier.content, @message.content ], messages.last(2).pluck("content")
      assert_not_includes messages.pluck("content"), "Later question"
    end
  end

  test "full external assistant flow: config check, stream, save, error recovery" do
    @chat.user.family.update!(assistant_type: "external")

    # Phase 1: Without config, errors gracefully
    with_env_overrides("EXTERNAL_ASSISTANT_URL" => nil, "EXTERNAL_ASSISTANT_TOKEN" => nil, "EXTERNAL_ASSISTANT_MODEL" => nil) do
      Setting.external_assistant_url = nil
      Setting.external_assistant_token = nil
      Setting.clear_cache

      assistant = Assistant::External.new(@chat)
      assistant.respond_to(@message)
      @chat.reload
      assert @chat.error.present?
    end

    # Phase 2: With config, streams response
    @chat.update!(error: nil)

    sse_body = <<~SSE
      data: {"choices":[{"delta":{"content":"Based on your accounts, "}}],"model":"ext-agent:main"}

      data: {"choices":[{"delta":{"content":"your net worth is $50,000."}}],"model":"ext-agent:main"}

      data: [DONE]

    SSE

    mock_external_sse_response(sse_body)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assistant = Assistant::External.new(@chat)
      assistant_message = pending_assistant_message
      assistant.respond_to(@message, assistant_message: assistant_message)

      @chat.reload
      assert_nil @chat.error

      response = assistant_message.reload
      assert_equal "Based on your accounts, your net worth is $50,000.", response.content
      assert_equal "ext-agent:main", response.ai_model
      assert_predicate response, :complete?
    end
  end

  test "ASSISTANT_TYPE env override with unknown value falls back to builtin" do
    with_env_overrides("ASSISTANT_TYPE" => "nonexistent") do
      assert_instance_of Assistant::Builtin, Assistant.for_chat(@chat)
    end
  end

  test "external assistant sets user identifier with family_id" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    sse_body = "data: {\"choices\":[{\"delta\":{\"content\":\"OK\"}}],\"model\":\"m\"}\n\ndata: [DONE]\n\n"
    capture = mock_external_sse_response(sse_body)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assistant.respond_to(@message)

      body = JSON.parse(capture[0].body)
      assert_equal "sure-family-#{@chat.user.family_id}", body["user"]
    end
  end

  test "external assistant updates ai_model from SSE response model field" do
    @chat.user.family.update!(assistant_type: "external")
    assistant = Assistant.for_chat(@chat)

    sse_body = "data: {\"choices\":[{\"delta\":{\"content\":\"Hi\"}}],\"model\":\"ext-agent:custom\"}\n\ndata: [DONE]\n\n"
    mock_external_sse_response(sse_body)

    with_env_overrides(
      "EXTERNAL_ASSISTANT_URL" => "http://localhost:18789/v1/chat",
      "EXTERNAL_ASSISTANT_TOKEN" => "test-token",
      "EXTERNAL_ASSISTANT_MODEL" => "openclaw/main"
    ) do
      assistant_message = pending_assistant_message
      assistant.respond_to(@message, assistant_message: assistant_message)

      response = assistant_message.reload
      assert_equal "ext-agent:custom", response.ai_model
    end
  end

  test "for_chat raises when chat is blank" do
    assert_raises(Assistant::Error) { Assistant.for_chat(nil) }
  end

  test "builtin demotes a partially-streamed assistant message to failed on error" do
    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider)

    boom = StandardError.new("boom mid-stream")

    @provider.expects(:chat_response).with do |_prompt, **options|
      # Simulate a partial text chunk landing before the error propagates.
      options[:streamer].call(provider_text_chunk("partial tokens "))
      true
    end.returns(provider_error_response(boom))

    @assistant.respond_to(@message)

    partial = @chat.messages.where(type: "AssistantMessage").order(:created_at).last
    assert partial.present?, "partial assistant message should be persisted"
    assert_equal "failed", partial.status
    assert_equal "partial tokens ", partial.content
  end

  test "conversation_history excludes failed and pending messages" do
    # Even an older partial answer is excluded.
    AssistantMessage.create!(
      chat: @chat,
      created_at: @message.created_at - 1.minute, updated_at: @message.created_at - 1.minute,
      content: "partial error response",
      ai_model: "gpt-4.1",
      status: "failed"
    )

    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider)

    captured_history = nil
    @provider.expects(:chat_response).with do |_prompt, **options|
      captured_history = options[:messages]
      options[:streamer].call(
        provider_response_chunk(id: "1", model: "gpt-4.1", messages: [ provider_message(id: "1", text: "ok") ], function_requests: [])
      )
      true
    end.returns(provider_success_response(
      provider_response_chunk(id: "1", model: "gpt-4.1", messages: [ provider_message(id: "1", text: "ok") ], function_requests: []).data
    ))

    @assistant.respond_to(@message)

    contents = captured_history.map { |m| m[:content] }
    assert_not_includes contents, "partial error response"
  end

  test "conversation_history serializes assistant tool_calls with paired tool result" do
    assistant_msg = AssistantMessage.create!(
      chat: @chat,
      created_at: @message.created_at - 1.minute, updated_at: @message.created_at - 1.minute,
      content: "Looking that up",
      ai_model: "gpt-4.1",
      status: "complete",
      tool_call_rounds: [ { "call_ids" => [ "call_abc" ], "reasoning_content" => "Checking net worth" } ]
    )

    ToolCall::Function.create!(
      message: assistant_msg,
      provider_id: "call_abc",
      provider_call_id: "call_abc",
      function_name: "get_net_worth",
      function_arguments: { foo: "bar" },
      function_result: { amount: 1000, currency: "USD" }
    )

    @assistant.expects(:get_model_provider).with("gpt-4.1").returns(@provider)

    captured_history = nil
    @provider.expects(:chat_response).with do |_prompt, **options|
      captured_history = options[:messages]
      options[:streamer].call(
        provider_response_chunk(id: "1", model: "gpt-4.1", messages: [ provider_message(id: "1", text: "ok") ], function_requests: [])
      )
      true
    end.returns(provider_success_response(
      provider_response_chunk(id: "1", model: "gpt-4.1", messages: [ provider_message(id: "1", text: "ok") ], function_requests: []).data
    ))

    @assistant.respond_to(@message)

    tool_call_entry = captured_history.find { |m| m[:role] == "assistant" && m[:tool_calls].present? }
    tool_result_entry = captured_history.find { |m| m[:role] == "tool" }

    assert_not_nil tool_call_entry, "tool_call message missing from history"
    assert_not_nil tool_result_entry, "tool_result message missing from history"
    assert_equal "call_abc", tool_call_entry[:tool_calls].first[:id]
    assert_equal "Checking net worth", tool_call_entry[:reasoning_content]
    assert_equal "call_abc", tool_result_entry[:tool_call_id]
    assert_not tool_result_entry.key?(:name), "tool messages must not carry the deprecated `name` field"
  end


  # Which built-in provider chat uses (Assistant.builtin_provider), over Provider::Registry's factories.
  test "Assistant.builtin_provider returns openai by default" do
    openai = mock("openai")
    Provider::Registry.stubs(:openai).returns(openai)
    Provider::Registry.stubs(:anthropic).returns(mock("anthropic"))
    Setting.stubs(:llm_provider).returns("openai")

    assert_same openai, Assistant.builtin_provider
  end

  test "Assistant.builtin_provider returns anthropic when selected" do
    anthropic = mock("anthropic")
    Provider::Registry.stubs(:openai).returns(mock("openai"))
    Provider::Registry.stubs(:anthropic).returns(anthropic)
    Setting.stubs(:llm_provider).returns("anthropic")

    assert_same anthropic, Assistant.builtin_provider
  end

  test "Assistant.builtin_provider falls back to the configured provider when the selected one is unconfigured" do
    openai = mock("openai")
    Provider::Registry.stubs(:openai).returns(openai)
    Provider::Registry.stubs(:anthropic).returns(nil)
    Setting.stubs(:llm_provider).returns("anthropic")

    assert_same openai, Assistant.builtin_provider
  end

  test "Assistant.builtin_provider follows LLM_PROVIDER over a stored choice" do
    original = Setting.raw_llm_provider
    Setting.llm_provider = "openai"
    anthropic = mock("anthropic")
    Provider::Registry.stubs(:openai).returns(mock("openai"))
    Provider::Registry.stubs(:anthropic).returns(anthropic)

    with_env_overrides("LLM_PROVIDER" => "anthropic") do
      assert_same anthropic, Assistant.builtin_provider
    end
  ensure
    Setting.llm_provider = original
  end

  test "Assistant.builtin_provider returns nil when no provider is configured" do
    Provider::Registry.stubs(:openai).returns(nil)
    Provider::Registry.stubs(:anthropic).returns(nil)
    Setting.stubs(:llm_provider).returns("openai")

    assert_nil Assistant.builtin_provider
  end

  private

    def mock_external_sse_response(sse_body)
      capture = []
      mock_response = stub("response")
      mock_response.stubs(:code).returns("200")
      mock_response.stubs(:is_a?).with(Net::HTTPSuccess).returns(true)
      mock_response.stubs(:read_body).yields(sse_body)

      mock_http = stub("http")
      mock_http.stubs(:use_ssl=)
      mock_http.stubs(:open_timeout=)
      mock_http.stubs(:read_timeout=)
      mock_http.stubs(:request).with do |req|
        capture[0] = req
        true
      end.yields(mock_response)

      Net::HTTP.stubs(:new).returns(mock_http)
      capture
    end

    def generic_tool_call(id, name, args)
      { "id" => id, "function" => { "name" => name, "arguments" => args.to_json } }
    end

    def pending_assistant_message
      @chat.messages.where(type: "AssistantMessage", status: "pending").order(:created_at).last
    end

    def review_and_confirm_expenses(source, items)
      @chat.stubs(:assistant).returns(@assistant)
      @assistant.stubs(:get_model_provider).returns(@provider)
      rounds = items.map do |args|
        id = SecureRandom.uuid
        tool_reply(provider_function_request(id: id, call_id: id, function_name: "create_transaction", function_args: args.merge(confirmed: false).to_json))
      end
      @provider.expects(:chat_response).times(rounds.size + 1).returns(*rounds, tool_reply(text: "Please review."))
      review = @chat.messages.find_by!(reply_to_id: source.id)
      @chat.ask_assistant(source, assistant_message: review)
      confirmation = @chat.messages.create!(type: "UserMessage", ai_model: source.ai_model, content: "确认")
      receipt = @chat.messages.find_by!(reply_to_id: confirmation.id)
      @chat.ask_assistant(confirmation, assistant_message: receipt)
      [ review.reload, receipt.reload ]
    end

    def provider_function_request(id:, call_id:, function_name:, function_args:)
      Provider::LlmConcept::ChatFunctionRequest.new(
        id: id,
        call_id: call_id,
        function_name: function_name,
        function_args: function_args
      )
    end

    def provider_message(id:, text:)
      Provider::LlmConcept::ChatMessage.new(id: id, output_text: text)
    end

    def tool_reply(*requests, text: nil)
      messages = text ? [ provider_message(id: "text", text: text) ] : []
      provider_success_response(provider_response_chunk(id: "reply", model: @message.ai_model, messages: messages, function_requests: requests).data)
    end

    def provider_text_chunk(text)
      Provider::LlmConcept::ChatStreamChunk.new(type: "output_text", data: text, usage: nil)
    end

    def provider_response_chunk(id:, model:, messages:, function_requests:, usage: nil)
      Provider::LlmConcept::ChatStreamChunk.new(
        type: "response",
        data: Provider::LlmConcept::ChatResponse.new(
          id: id,
          model: model,
          messages: messages,
          function_requests: function_requests
        ),
        usage: usage
      )
    end

    def expect_provider_rounds(*rounds, expected_function_result_ids: nil, expected_function_result_rounds: nil)
      queued_rounds = rounds.dup
      queued_result_ids = expected_function_result_ids&.dup
      queued_result_rounds = expected_function_result_rounds&.dup
      responses = rounds.map do |chunks|
        response_chunk = chunks.find { |chunk| chunk.type == "response" }
        provider_success_response(response_chunk.data)
      end

      @provider.expects(:chat_response).times(rounds.length).with do |_message, **options|
        assert_equal @expected_session_id, options[:session_id]
        assert_equal @expected_user_identifier, options[:user_identifier]
        assert_equal @expected_conversation_history, options[:messages]
        if queued_result_ids
          assert_equal queued_result_ids.shift, options[:function_results].map { |result| result[:call_id] }
        end
        if queued_result_rounds
          assert_equal queued_result_rounds.shift, options[:function_results].map { |result| result[:round] }
        end
        chunks = queued_rounds.shift
        chunks.each { |chunk| options[:streamer].call(chunk) }
        true
      end.returns(*responses)
    end
end
