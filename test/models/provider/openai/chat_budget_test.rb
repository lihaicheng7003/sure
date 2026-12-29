require "test_helper"

class Provider::Openai::ChatBudgetTest < ActiveSupport::TestCase
  test "each dashboard tool can be selected with its real parameter schema at the default context size" do
    with_env_overrides("LLM_CONTEXT_WINDOW" => "2048") do
      chat = chats(:one)
      config = Assistant.config_for(chat)
      functions = config[:functions].map { |klass| klass.new(chat.user) }
      catalog = Assistant::Function::SelectTool.new(functions.map(&:name))
      provider = Provider::Openai.new("test-token", uri_base: "https://example.test/v1", model: "small")
      tools = provider.send(:build_generic_tools, (functions + [ catalog ]).map(&:to_definition))
      budget = Provider::Openai::ChatBudget.new(1536)

      functions.each do |function|
        result = { call_id: "choice", name: catalog.name, arguments: { name: function.name }, output: { selected: function.name } }
        messages = provider.send(:build_generic_messages, prompt: "Help", instructions: config[:instructions], function_results: [ result ])
        fitted, selected = budget.fit(messages, tools, [ result ], nil)
        assert_equal function.name, selected.sole.dig(:function, :name)
        assert_equal function.params_schema, selected.sole.dig(:function, :parameters)
        assert_operator Assistant::TokenEstimator.estimate({ messages: fitted, tools: selected }), :<=, 1536
      end
    end
  end

  test "large in-flight results retain complete rows, totals, reasoning and all call ids" do
    rows = 100.times.map { |i| { ticker: "股票#{i}", value: i } }
    messages = [
      { role: "system", content: "Custom family instructions" },
      { role: "user", content: "Old question" * 500 },
      { role: "user", content: "评估投资组合" },
      { role: "assistant", reasoning_content: "Check positions", tool_calls: [ { id: "holdings" } ] },
      { role: "tool", tool_call_id: "holdings", content: { holdings: rows, total_value: "$4,950", total_results: 100 }.to_json }
    ]

    fitted, tools = Provider::Openai::ChatBudget.new(450).fit(messages, [], [], nil)

    assert_operator Assistant::TokenEstimator.estimate({ messages: fitted, tools: tools }), :<=, 450
    assert_equal [ "Custom family instructions", "评估投资组合" ], fitted.first(2).pluck(:content)
    assert_equal "Check positions", fitted[-2][:reasoning_content]
    assert_equal "holdings", fitted.last[:tool_call_id]
    result = JSON.parse(fitted.last[:content])
    assert_equal [ "$4,950", 100 ], result.values_at("total_value", "total_results")
    assert result["holdings"].any?
    assert_equal rows.first.stringify_keys, result["holdings"].first
    assert_equal 100, result["holdings"].size + result.dig("omitted_items", "holdings")
    assert_equal 100, JSON.parse(messages.last[:content])["holdings"].size
  end

  test "a portfolio page keeps the largest fitting prefix and gives a gap-free continuation" do
    rows = 40.times.map { |i| { ticker: "A#{i}", name: 'A "quoted" holding', account: "Savings", amount: 100,
                               lots: [ { quantity: 10, unit_cost: 9 } ] } }
    payload = { holdings: rows, total_results: 80, page: 2, page_size: 40, total_value: "$8,000", unconverted_currencies: [] }
    turn = [ { role: "user", content: "Portfolio" }, { role: "assistant", tool_calls: [ { id: "read" } ] },
             { role: "tool", tool_call_id: "read", content: payload.to_json } ]
    # Exactly five rows plus the metadata fit the serialized provider request.
    five = payload.merge(holdings: rows.take(5), omitted_items: { holdings: 35 }, next_page: { page: 10, page_size: 5 })
    limit = Assistant::TokenEstimator.estimate({ messages: [ *turn.take(2), turn.last.merge(content: five.to_json) ], tools: [] })
    fitted, = Provider::Openai::ChatBudget.new(limit).fit(turn, [], [], nil)
    page = JSON.parse(fitted.last[:content])
    assert_equal rows.take(5).as_json, page["holdings"]
    assert_equal 35, page.dig("omitted_items", "holdings")
    after = page.fetch("next_page")
    assert_equal 45, (after.fetch("page") - 1) * after.fetch("page_size")
    assert_equal "$8,000", page["total_value"]
  end

  test "shortening financial results preserves all currencies omitted from totals and history" do
    warnings = {
      unconverted_currencies: %w[EUR GBP JPY],
      missing_exchange_rates: { currencies: %w[EUR GBP], note: "Totals are incomplete." },
      history_missing_exchange_rates: { currencies: %w[EUR JPY], note: "History is incomplete." }
    }
    payload = warnings.merge(transactions: [ { name: "Large" * 500 } ], total_expenses: "$1.00")
    turn = [
      { role: "user", content: "Summary" },
      { role: "assistant", tool_calls: [ { id: "read" } ] },
      { role: "tool", tool_call_id: "read", content: payload.to_json }
    ]

    fitted, = Provider::Openai::ChatBudget.new(250).fit(turn, [], [], nil)
    result = JSON.parse(fitted.last.fetch(:content))
    assert_equal warnings.as_json, result.slice(*warnings.keys.map(&:to_s))
    assert_equal({ "transactions" => 1 }, result["omitted_items"])
    assert_equal "$1.00", result["total_expenses"]
  end

  test "positions with forty acquisition lots retain their value and a useful page" do
    lots = 40.times.map { |i| { "quantity" => 1, "unit_cost" => 100, "acquired_on" => i.days.ago.to_date.iso8601 } }
    position = { "ticker" => "FUND", "quantity" => 40, "amount" => 4000, "currency" => "USD", "portfolio_weight" => 100, "lots" => lots }
    payload = { holdings: [ position ], total_value: "$4,000.00", total_results: 1, page: 1, page_size: 1 }
    turn = [ { role: "user", content: "评估投资组合" }, { role: "assistant", tool_calls: [ { id: "read" } ] },
             { role: "tool", tool_call_id: "read", content: payload.to_json } ]
    fitted, = Provider::Openai::ChatBudget.new(300).fit(turn, [], [], nil)
    page = JSON.parse(fitted.last[:content])
    assert_equal position.except("lots").merge("omitted_lots" => 40), page.fetch("holdings").sole
    assert_equal "$4,000.00", page["total_value"]
    assert_nil page["next_page"]
    assert_equal 40, JSON.parse(turn.last[:content]).dig("holdings", 0, "lots").size

    position["name"] = "Oversized core field " * 500
    turn.last[:content] = payload.to_json
    fitted, = Provider::Openai::ChatBudget.new(300).fit(turn, [], [], nil)
    page = JSON.parse(fitted.last[:content])
    assert_empty page.fetch("holdings")
    assert_nil page["next_page"]
    assert_predicate page.fetch("hint"), :present?
  end

  test "history uses the final compact prompt budget and honors an explicit smaller cap" do
    with_env_overrides("LLM_CONTEXT_WINDOW" => "2048", "LLM_MAX_HISTORY_TOKENS" => nil) do
      chat = chats(:one)
      config = Assistant.config_for(chat)
      functions = config[:functions].map { |klass| klass.new(chat.user) }
      provider = Provider::Openai.new("test-token", uri_base: "https://example.test/v1", model: "small")
      functions << Assistant::Function::SelectTool.new(functions.map(&:name))
      tools = provider.send(:build_generic_tools, functions.map(&:to_definition))
      original_cap = provider.max_history_tokens(instructions: config[:instructions])
      prior = { role: "assistant", content: "Earlier holdings. " * (original_cap / 5 + 3) }
      prompt = { role: "user", content: "Explain the second one" }
      conversation = [ { role: "user", content: "Portfolio" }, prior, prompt ]
      messages = provider.send(:build_generic_messages, prompt: prompt[:content], instructions: config[:instructions], messages: conversation)
      budget = Provider::Openai::ChatBudget.new(1536)
      fitted, offered = budget.fit(messages, tools, [], nil)
      assert_operator Assistant::TokenEstimator.estimate(prior), :>, original_cap
      assert_equal conversation, fitted.drop(1)
      assert_operator Assistant::TokenEstimator.estimate({ messages: fitted, tools: offered }), :<=, 1536

      with_env_overrides("LLM_MAX_HISTORY_TOKENS" => "100") do
        capped = Provider::Openai::ChatBudget.new(1536, history_limit: provider.explicit_history_tokens)
        fitted, = capped.fit(messages, tools, [], nil)
        assert_equal [ prompt ], fitted.drop(1)
      end
    end
  end

  test "an oversized current prompt yields an actionable local error" do
    messages = [ { role: "user", content: "组合分析" * 1000 } ]
    error = assert_raises(Provider::Openai::Error) { Provider::Openai::ChatBudget.new(512).fit(messages, [], [], nil) }
    chat = chats(:one)
    chat.add_error(error)
    assert_equal I18n.t("chat.errors.context_window"), chat.presentable_error_message
  end
end
