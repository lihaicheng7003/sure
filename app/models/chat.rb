class Chat < ApplicationRecord
  include Debuggable

  ResponseCancelled = Class.new(StandardError)

  RATE_LIMIT_PATTERNS = [
    /\b429\b/i,
    /rate limit/i,
    /too many requests/i,
    /quota exceeded/i
  ].freeze

  TEMPORARY_PROVIDER_PATTERNS = [
    /\b5\d\d\b/i,
    /service unavailable/i,
    /temporarily unavailable/i,
    /gateway timeout/i,
    /bad gateway/i,
    /overloaded/i,
    /time(?:out|d?\s*out)/i,
    /connection reset/i
  ].freeze

  AUTH_CONFIGURATION_PATTERNS = [
    /unauthorized/i,
    /authentication/i,
    /invalid api key/i,
    /incorrect api key/i,
    /access token/i
  ].freeze

  belongs_to :user

  has_one :viewer, class_name: "User", foreign_key: :last_viewed_chat_id, dependent: :nullify # "Last chat user has viewed"
  has_many :messages, dependent: :destroy

  validates :title, presence: true

  scope :ordered, -> { order(created_at: :desc) }

  class << self
    def start!(prompt, model:)
      # Ensure we have a valid model by using the default if none provided
      effective_model = model.presence || default_model

      create!(
        title: generate_title(prompt),
        messages: [ UserMessage.new(content: prompt, ai_model: effective_model) ]
      )
    end

    def generate_title(prompt)
      prompt.first(80)
    end

    # Returns the default AI model to use for chats.
    # Resolved from the configured llm_provider so installs that swap providers
    # don't have to manually update every chat default. Falls through to a
    # provider that actually has credentials configured, otherwise the chosen
    # provider's classes would later raise "no LLM provider supports model …"
    # even when the other provider is configured.
    def default_model
      prefers_anthropic = Setting.llm_provider == "anthropic"

      if prefers_anthropic && Provider::Anthropic.configured?
        Provider::Anthropic.effective_model.presence || Setting.anthropic_model
      elsif Provider::Openai.configured?
        Provider::Openai.effective_model.presence || Setting.openai_model
      elsif Provider::Anthropic.configured?
        Provider::Anthropic.effective_model.presence || Setting.anthropic_model
      else
        Provider::Openai.effective_model.presence || Setting.openai_model
      end
    end
  end

  def needs_assistant_response?
    retryable_user_message.present?
  end

  def retry_last_message!
    with_lock do
      message = retryable_user_message
      next unless message
      attempt = last_attempt_for(message)
      if attempt&.failed? && attempt.restore_write_receipt!(include_failed: true)
        clear_error if error.present?
        next attempt
      end
      ask_assistant_later(message)
    end
  end

  # An answer that arrived after the user sent the prompt was not part of the
  # conversation they saw. Leave ambiguous equal-time rows out of this snapshot.
  def history_before(message)
    conversation_messages.complete.where("messages.created_at < ?", message.created_at)
      .where("messages.type = 'UserMessage' OR messages.updated_at <= ?", message.created_at).ordered
  end

  def add_error(e, source_message: nil)
    publish_response_error(build_error_payload(e), source_message)
  end

  def presentable_error_message
    return nil if error.blank?
    parsed_error_payload["message"].presence || classify_error_message(error)
  end

  def technical_error_message
    parsed_error_payload["technical_message"].presence || parsed_legacy_error_message || error
  end

  def clear_error
    update! error: nil
    broadcast_remove target: error_target
  end

  def conversation_messages
    messages.where(type: [ "UserMessage", "AssistantMessage" ])
  end

  def messages_target
    ActionView::RecordIdentifier.dom_id(self, :messages)
  end

  def error_target
    ActionView::RecordIdentifier.dom_id(self, :chat_error)
  end

  def ask_assistant_later(message)
    clear_error
    pending = messages.create!(type: "AssistantMessage", reply_to: message, content: "", ai_model: message.ai_model, status: :pending)
    AssistantResponseJob.perform_later(message, pending)
    pending
  end

  def ask_assistant(message, assistant_message: nil)
    return unless message.chat_id == id
    assistant_message ||= message.with_lock do
      messages.where(type: "AssistantMessage", reply_to_id: message.id).ordered.last ||
        messages.create!(type: "AssistantMessage", reply_to: message, content: "", ai_model: message.ai_model, status: :pending)
    end
    return unless messages.pending.where(reply_to_id: [ nil, message.id ]).exists?(assistant_message.id)

    assistant_message.with_delivery do
      status = pending_status(assistant_message)
      next unless assistant_message.prepare_delivery!
      check_assistant_consent!
      broadcast_pending_status(assistant_message, status)
      assistant.respond_to(message, assistant_message: assistant_message)
    rescue ResponseCancelled
      assistant_message.discard_partial_response!
    end
  end

  def check_assistant_consent!
    owner = user.reload
    family = owner.family
    raise ResponseCancelled if !family.assistant_enabled? || Ai::Consent.denial(:chat, user: owner, family: family)
  end

  # What a pending bubble says: whether other interactive requests are ahead of the reply at its
  # local model host. Broadcast when its job starts, and as each of its requests does.
  def pending_status(assistant_message)
    gate = model_gate
    in_line = gate && (assistant_message.started? ? gate.behind_interactive?(assistant_message.gate_id) : gate.interactive?)
    I18n.t(in_line ? "chats.waiting_in_line" : "chats.thinking")
  end

  def broadcast_pending_status(assistant_message, status = pending_status(assistant_message))
    broadcast_update target: ActionView::RecordIdentifier.dom_id(assistant_message, :status), html: status
  end

  # The id its tools' AI requests carry (Ai::CallContext.job).
  def correlation_id = "chat:#{id}"

  # How long a pending "Thinking…" bubble may wait before the browser watchdog
  # reports it as undelivered. Configurable because a local model on slow
  # hardware can legitimately take minutes to produce its first token, and the
  # custom OpenAI-compatible provider path is non-streaming — so nothing renders
  # until the whole generation finishes.
  DEFAULT_RESPONSE_TIMEOUT = 90.seconds

  # Floor on the configured value. Below this the watchdog would fire during
  # normal cloud-model latency and kill healthy responses.
  MIN_RESPONSE_TIMEOUT = 30.seconds

  # How far *below* the client timeout the server's own floor sits, so a client
  # whose clock runs modestly ahead is not refused on its first report. This is
  # only an optimisation to keep retries rare: correctness for arbitrary skew
  # comes from `MessagesController#report_timeout` answering non-OK when it
  # declines, which leaves the watchdog free to try again on its next tick.
  SERVER_TIMEOUT_GRACE = 10.seconds

  class << self
    # Client-side watchdog timeout. Precedence: ENV > Setting > default, with
    # non-positive values treated as unset (a 0-second timeout is never meant).
    def response_timeout
      configured = ENV["AI_RESPONSE_TIMEOUT"].to_s.strip.to_i
      configured = Setting.ai_response_timeout.to_i unless configured.positive?
      return DEFAULT_RESPONSE_TIMEOUT unless configured.positive?

      [ configured.seconds, MIN_RESPONSE_TIMEOUT ].max
    end

    # Same value in milliseconds, for the Stimulus `responseTimeout` value.
    def response_timeout_ms
      response_timeout.to_i * 1000
    end

    # Minimum age before the server will treat a still-pending response as
    # undelivered. The client clock is untrusted, so the server enforces its own
    # floor — kept just under the client's so a genuine report is never refused.
    def undelivered_response_timeout
      response_timeout - SERVER_TIMEOUT_GRACE
    end
  end

  # Report an idle reply. A job holds the bubble lock while committing a tool
  # round, so a browser polling during that work can return immediately.
  def handle_undelivered_response!(assistant_message)
    return false unless assistant_message.is_a?(AssistantMessage)

    if assistant_message.pending? && in_line?(assistant_message)
      broadcast_pending_status(assistant_message, I18n.t("chats.waiting_in_line"))
      return false
    end

    last_activity = nil
    resolved = Message.transaction do
      assistant_message = messages.pending.where(updated_at: ..self.class.undelivered_response_timeout.ago)
        .lock("FOR UPDATE SKIP LOCKED").find_by(id: assistant_message.id)
      next false unless assistant_message
      last_activity = assistant_message.updated_at
      next :recovered if assistant_message.restore_write_receipt!

      if assistant_message.content.blank?
        assistant_message.destroy!
      else
        # Demote partially-streamed turns to `failed` so history builders exclude them.
        assistant_message.update!(status: :failed)
      end
      true
    end

    return false unless resolved

    capture_undelivered_response!(assistant_message, last_activity)
    return true if resolved == :recovered

    publish_response_error(undelivered_error_payload(assistant_message), assistant_message.reply_to)
    true
  end

  private

    def publish_response_error(payload, source)
      latest = with_lock do
        if source && messages.where(type: "UserMessage").ordered.last != source
          # The chat-wide Retry button belongs to the latest question. Keep
          # an older failure visible without replacing a newer turn's error.
          unless messages.exists?(reply_to_id: source.id, status: [ :complete, :failed ])
            messages.create!(type: "AssistantMessage", reply_to: source, ai_model: source.ai_model, status: :failed, content: payload[:message])
          end
          next false
        end
        update!(error: payload.merge(source_message_id: source&.id).compact.to_json)
      end
      broadcast_append target: messages_target, partial: "chats/error", locals: { chat: self } if latest
    end

    def retryable_user_message
      source = messages.where(type: "UserMessage").ordered.last
      return unless source

      last_attempt = last_attempt_for(source)
      return source if last_attempt&.failed?
      return if last_attempt || error.blank?

      failed_source = parsed_error_payload["source_message_id"]
      source if failed_source.nil? || failed_source == source.id
    end

    def last_attempt_for(source)
      # Old replies have no parent id. Only an unlinked reply following this
      # question can represent its previous attempt.
      answers = messages.where(type: "AssistantMessage")
      answers.where(reply_to_id: source.id)
        .or(answers.where(reply_to_id: nil).where("created_at >= ?", source.created_at)).ordered.last
    end

    def model_gate = BackgroundJobHealth.model_gate(Ai::Sequencer.chat_endpoint(user))

    # Its job is queued, or its request waits for a place at its local model host's gate.
    def in_line?(assistant_message)
      return BackgroundJobHealth.reply_queued?(assistant_message) unless assistant_message.started?

      model_gate&.waiting?(assistant_message.gate_id) || false
    end

    # A reply whose job started took too long; one whose job never did was lost, or no worker runs it.
    def undelivered_error_payload(assistant_message)
      reason = if assistant_message.started?
        "AssistantResponseJob started and didn't answer within #{self.class.response_timeout.inspect}"
      else
        "The background worker did not process AssistantResponseJob"
      end

      {
        message: I18n.t(assistant_message.started? ? "chat.errors.timed_out" : "chat.errors.no_response"),
        technical_message: "Assistant response was never delivered. #{reason} " \
          "for message ##{assistant_message.id} (model #{assistant_message.ai_model}). #{BackgroundJobHealth.summary}",
        type: "DeliveryTimeout"
      }
    end

    def capture_undelivered_response!(assistant_message, last_activity)
      DebugLogEntry.capture(
        category: "assistant",
        level: "error",
        message: assistant_message.started? ? "Assistant response not delivered in time" : "Assistant response not delivered — background worker likely down or not polling the AI queues",
        source: "chat.delivery_timeout",
        metadata: {
          chat_id: id,
          message_id: assistant_message.id,
          ai_model: assistant_message.ai_model,
          waited_seconds: (Time.current - last_activity).round,
          background_jobs: BackgroundJobHealth.snapshot
        },
        family: user&.family
      )
    end

    def build_error_payload(error)
      technical_message = error_message_for(error)
      message = case error.try(:failure_code)
      when :context_window_exceeded then I18n.t("chat.errors.context_window")
      when :output_limit then I18n.t("chat.errors.output_limit")
      else classify_error_message(technical_message)
      end

      {
        message: message,
        technical_message: technical_message,
        type: error.class.name
      }
    end

    def classify_error_message(message)
      normalized_message = message.to_s.strip
      return I18n.t("chat.errors.default") if normalized_message.blank?

      if RATE_LIMIT_PATTERNS.any? { |pattern| normalized_message.match?(pattern) }
        I18n.t("chat.errors.rate_limited")
      elsif TEMPORARY_PROVIDER_PATTERNS.any? { |pattern| normalized_message.match?(pattern) }
        I18n.t("chat.errors.temporarily_unavailable")
      elsif AUTH_CONFIGURATION_PATTERNS.any? { |pattern| normalized_message.match?(pattern) }
        I18n.t("chat.errors.misconfigured")
      else
        I18n.t("chat.errors.default")
      end
    end

    def parsed_error_payload
      return {} if error.blank?
      return error if error.is_a?(Hash)

      parsed = JSON.parse(error)
      parsed.is_a?(Hash) ? parsed : {}
    rescue JSON::ParserError, TypeError
      {}
    end

    def error_message_for(error)
      error.respond_to?(:message) ? error.message.to_s : error.to_s
    rescue StandardError
      ""
    end

    def parsed_legacy_error_message
      parsed = JSON.parse(error)
      parsed.is_a?(String) ? parsed : nil
    rescue JSON::ParserError, TypeError
      nil
    end

    def assistant
      @assistant ||= Assistant.for_chat(self)
    end
end
