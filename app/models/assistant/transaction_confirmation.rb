module Assistant::TransactionConfirmation
  TOOLS = %w[create_transaction update_transaction delete_transaction split_transaction unsplit_transaction unmatch_transfer review_transfer].freeze
  AFFIRMATIVE = /\A(?:确认(?:以上|上述)?(?:创建|记录|交易|调整|执行|修改|更新|删除)?|同意|执行|可以|好的?|是的?|yes|confirm|proceed|do it)[。！!.\s]*\z/i

  def self.proposals(tool_calls)
    tool_calls.select { |call| proposal_for(call) }
  end

  def self.proposal_for(call)
    return unless TOOLS.include?(call.function_name) && call.function_result.is_a?(Hash)

    proposal = call.function_result["transaction_proposal"]
    proposal if proposal.is_a?(Hash) && proposal["review"].present?
  end

  def self.review(calls)
    review_text(reviewed_calls(calls))
  end

  def self.review_text(calls)
    calls.map { |call| proposal_for(call).fetch("review") }.sort.join("\n\n")
  end

  def self.request_key(call)
    key = request_arguments(call)&.dig("idempotency_key").to_s.downcase
    key if UuidFormat.valid?(key)
  end

  def self.request_arguments(call)
    args = JSON.parse(ToolCall::Function.serialize_arguments(call.function_arguments))
    args if args.is_a?(Hash)
  rescue JSON::ParserError
    nil
  end

  def self.reviewed_calls(calls, by_digest: true)
    groups = calls.group_by do |call|
      proposal = proposal_for(call)
      identity = proposal["digest"] if by_digest && call.function_name == "create_transaction"
      [ call.function_name, identity || proposal.fetch("review") ]
    end
    groups.values.flat_map do |group|
      # A keyless repeat cannot distinguish another identical purchase. Older
      # reviews sometimes stored a generated key the provider never supplied.
      keyed = group.select do |call|
        key = proposal_for(call)["key"]
        key.present? && key == request_key(call)
      end
      keyed.empty? ? group.take(1) : keyed.uniq { |call| proposal_for(call)["key"] }
    end
  end

  def self.approved_calls(message, user)
    return [] unless message.is_a?(UserMessage) && message.chat.user_id == user.id && AFFIRMATIVE.match?(message.content.to_s.strip)

    previous = message.chat.conversation_messages.where("created_at < ?", message.created_at).ordered.last
    return [] unless previous.is_a?(AssistantMessage) && previous.complete? && previous.updated_at <= message.created_at

    proposed = proposals(previous.tool_calls.order(:created_at, :id))
    return [] if proposed.empty?

    calls = reviewed_calls(proposed)
    return calls if previous.content.end_with?(review_text(calls))
    return calls if previous.content.end_with?(review_text(reviewed_calls(proposed, by_digest: false)))

    # A pending review rendered before keyless retries were merged may show
    # the same line twice. Verify that exact list before applying it once.
    legacy = proposed.uniq { |call| [ call.function_name, proposal_for(call).values_at("review", "key") ] }
    previous.content.end_with?(review_text(legacy)) ? calls : []
  end

  # Older workers delegated approved batches to the provider. Its receipts
  # can cover only part of the review, even after a successful write.
  def self.unverified_reviews(approved, calls)
    return [] if approved.empty?

    attempted = calls.reject { |call| proposal_for(call) }.filter_map { |call| signature(call) }.tally
    approved.filter_map do |call|
      key = signature(call)
      if attempted.fetch(key, 0).positive?
        attempted[key] -= 1
        next
      end
      details = proposal_for(call).fetch("review").lines.select { |line| line.start_with?("    ") }.join.rstrip
      details.presence || call.function_name
    end
  end

  def self.signature(call)
    args = request_arguments(call)
    [ call.function_name, args.except("confirmed", "idempotency_key") ] if args
  end
  private_class_method :reviewed_calls, :review_text, :signature

  private
    def transaction_confirmation(params, digest)
      if params["confirmed"] == true
        return unless source_message
        @approved_call = matching_proposal(params, digest)
        return if @approved_call
      end

      result = error("confirmation_required", "Present the proposed transaction and wait for explicit confirmation in a separate message.")
      return result unless source_message

      review = confirmation_review { yield }
      proposal = { digest: digest, review: review }
      if name == "create_transaction"
        key = params["idempotency_key"].to_s.downcase
        proposal[:key] = key if valid_uuid?(key)
      end
      result.merge(transaction_proposal: proposal)
    end

    def confirmation_review
      I18n.with_locale(user.locale.presence || I18n.default_locale) do
        lines = yield.map do |key, value|
          value = I18n.t("transactions.categorizes.show.type_#{value}") if key == :nature || key == :new_nature
          value = I18n.t("chat.transaction_confirmation.cleared") if value.nil? || value == []
          # Keep multiline notes inside the literal Markdown block.
          display = value.is_a?(Array) ? JSON.generate(value) : value.to_s.gsub(/\R/, "\n      ")
          "    #{I18n.t("chat.transaction_confirmation.fields.#{key}")}  #{display}"
        end
        sections = [ I18n.t("chat.transaction_confirmation.#{name}"), lines.join("\n") ]
        sections << I18n.t("chat.transaction_confirmation.reply") if source_message
        sections.join("\n\n")
      end
    end

    def matching_proposal(params, digest)
      approved = context[:approved_calls] || Assistant::TransactionConfirmation.approved_calls(source_message, user)
      matches = approved.select { |call| call.function_name == name && call.function_result.dig("transaction_proposal", "digest") == digest }
      return matches.first if matches.one?

      matches.find { |call| call.function_result.dig("transaction_proposal", "key") == params["idempotency_key"].to_s.downcase }
    end

    def transaction_digest(fields)
      Digest::SHA256.hexdigest(JSON.generate(fields))
    end

    def target_details(transaction)
      entry = transaction.entry
      {
        transaction: transaction.id, account: "#{entry.account.name} (#{entry.account_id})",
        name: entry.name, date: entry.date.iso8601, amount: entry.amount.abs.to_s("F"), currency: entry.currency,
        nature: entry.amount.negative? ? "income" : "expense"
      }
    end
end
