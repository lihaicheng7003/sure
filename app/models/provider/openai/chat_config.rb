class Provider::Openai::ChatConfig
  def initialize(functions: [], function_results: [])
    @functions = functions
    @function_results = function_results
  end

  def tools
    functions.map do |fn|
      {
        type: "function",
        name: fn[:name],
        description: fn[:description],
        parameters: fn[:params_schema],
        strict: fn[:strict]
      }
    end
  end

  def build_input(prompt: nil)
    input_messages = prompt.present? ? [ { role: "user", content: prompt } ] : []

    input_messages + function_results.map { |result| function_output(result) }
  end

  def request_input(prompt:, instructions:, history:, input_limit:, history_limit:, tool_choice:)
    input = build_input(prompt: prompt)
    catalog, available = tools.partition { |tool| tool[:name] == Assistant::Function::SelectTool.name }
    cost = -> { Assistant::TokenEstimator.estimate({ instructions: instructions, tools: available, input: input }) }
    if cost.call > input_limit && catalog.any?
      if instructions.to_s.start_with?(Assistant::Configurable::STATIC_INSTRUCTIONS)
        instructions = Assistant::Configurable::COMPACT_INSTRUCTIONS + instructions.delete_prefix(Assistant::Configurable::STATIC_INSTRUCTIONS)
      end
      selected = function_results.filter_map do |result|
        result[:output].with_indifferent_access[:selected] if result[:name] == Assistant::Function::SelectTool.name && result[:output].is_a?(Hash)
      end
      by_name = available.index_by { |tool| tool[:name] }
      available = selected.uniq.filter_map { |name| by_name[name] }
      available = catalog if available.empty? || tool_choice == :none
      available.pop while available.many? && cost.call > input_limit
    end
    compact_results!(input) { cost.call <= input_limit } if cost.call > input_limit
    remaining = input_limit - cost.call
    if remaining.negative?
      raise Provider::Openai::Error.new("The current message and required tools exceed the model context window.", failure_code: :context_window_exceeded)
    end
    remaining = [ remaining, history_limit ].min if history_limit
    [ history_input(history, max_tokens: remaining) + input, instructions, available ]
  end

  def history_input(records, max_tokens: nil)
    kept = []
    Array(records).reverse_each do |message|
      break if max_tokens && max_tokens <= 0
      history_groups(message).reverse_each do |group|
        if max_tokens
          cost = Assistant::TokenEstimator.estimate(group.to_json)
          if cost > max_tokens
            group = compact_history_group(group)
            cost = Assistant::TokenEstimator.estimate(group.to_json)
          end
          next if cost > max_tokens
          max_tokens -= cost
        end
        kept << group
      end
    end
    kept.reverse.flatten(1)
  end

  private
    def compact_results!(input)
      results = function_results.index_by { |result| result[:call_id] }
      outputs = input.filter_map do |item|
        next unless item[:type] == "function_call_output"
        output = Provider::Openai::ChatBudget::ToolOutput.new(item[:output], results.dig(item[:call_id], :name))
        item[:output] = output.minimum
        [ item, output ]
      end
      outputs.reverse_each do |item, output|
        item[:output] = output.largest_fitting do |candidate|
          item[:output] = candidate
          yield
        end
      end
    end

    def compact_history_group(group)
      calls = group.select { |item| item[:type] == "function_call" }.index_by { |item| item[:call_id] }
      group.map do |item|
        next item unless item[:type] == "function_call_output"
        output = Provider::Openai::ChatBudget::ToolOutput.new(item[:output], calls.dig(item[:call_id], :name))
        item.merge(output: output.minimum)
      end
    end

    def history_groups(message)
      groups = []
      preamble = +""
      if message.is_a?(AssistantMessage)
        message.each_tool_round do |round, calls|
          items = []
          text = round["assistant_content"]
          if text.present?
            preamble << text
            items << { role: "assistant", content: text }
          end
          calls = calls.select { |call| call.provider_call_id.present? && !call.function_result.nil? }
          calls.each do |call|
            items << { type: "function_call", call_id: call.provider_call_id, name: call.function_name,
                       arguments: ToolCall::Function.serialize_arguments(call.function_arguments) }
          end
          items.concat(calls.map { |call| function_output(call.to_result) })
          groups << items if items.any?
        end
      end
      content = message.content.to_s.delete_prefix(preamble)
      groups << [ { role: message.role, content: content } ] if content.present?
      groups
    end

    def function_output(result)
      output = result[:output]
      { type: "function_call_output", call_id: result[:call_id], output: output.nil? || output.is_a?(String) ? output.to_s : output.to_json }
    end

    attr_reader :functions, :function_results
end
