require "application_system_test_case"

class ChatsTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    login_as(@user)
  end

  test "clicking the icon sends the text of the suggested question" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      visit new_chat_path
      button = find("#main button[data-chat-question-param]", match: :first)
      question = button["data-chat-question-param"]
      button.find("svg").click
      assert_selector "#main [id^='user_message_']", exact_text: question
      assert_equal question, @user.chats.ordered.first.messages.where(type: "UserMessage").sole.content
    end
  end

  test "Enter commits an IME candidate and a subsequent Enter sends the message" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      chat = chats(:one)
      visit chat_path(chat)
      input = find("#main #chat-form textarea")
      input.set("评估投资组合")
      [ { isComposing: true }, { keyCode: 229 } ].each do |composition|
        accepted = input.evaluate_script(<<~JS, composition)
          this.dispatchEvent(new KeyboardEvent("keydown", {
            key: "Enter", bubbles: true, cancelable: true, ...arguments[0]
          }))
        JS
        assert accepted, "the IME must receive its Enter key"
      end
      input.send_keys(:enter)
      assert_text "评估投资组合"
      assert_equal 1, chat.messages.where(type: "UserMessage", content: "评估投资组合").count
    end
  end

  test "keeps the chat input focused after sending another message" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      chat = @user.chats.first
      @user.update!(ai_enabled: true, last_viewed_chat: chat)

      visit root_url

      Chat.any_instance.expects(:ask_assistant_later).once

      within "#chat-container" do
        fill_in "message[content]", with: "What changed this month?"
        find("#chat-form textarea").send_keys(:enter)

        assert_text "What changed this month?"
        assert_selector "#chat-form textarea:focus"
        page.driver.browser.action.send_keys("My next question").perform
        assert_selector "turbo-cable-stream-source[connected]", visible: :all
        chat.messages.create!(type: "AssistantMessage", content: "Here is the monthly summary.", ai_model: "gpt-4.1")
        assert_text "Here is the monthly summary."
        assert_selector "#chat-form textarea:focus"
        assert_field "message[content]", with: "My next question"
      end
    end
  end

  test "keeps the mobile composer in view when a long chat is opened directly" do
    assert_mobile_composer_stays_in_view { |chat| visit chat_path(chat) }
  end

  test "keeps the mobile composer in view when a long chat is opened from the list" do
    assert_mobile_composer_stays_in_view do |chat|
      visit chats_path
      within("#main") { click_link chat.title }
    end
  end

  test "keeps the send button in view when a short chat is opened directly on desktop" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      page.current_window.resize_to(1440, 900)
      visit chat_path(chats(:one))

      button = find("#main #chat-form button[type='submit']")
      assert_operator button.evaluate_script("this.getBoundingClientRect().bottom"), :<=, page.evaluate_script("window.innerHeight")
    end
  end

  test "sidebar shows consent if ai is disabled for user" do
    @user.update!(ai_enabled: false)

    visit root_path

    within "#chat-container" do
      assert_selector "h3", text: "Enable AI Chats"
    end
  end

  # Regression test: the mobile bottom-nav "Assistant" item links straight to
  # `/chats`, which has no sidebar to gate. Before this fix that page rendered
  # the compose form unconditionally, letting a user without AI consent send
  # one message (via the unguarded ChatsController#create) before every
  # follow-up message silently 403'd.
  test "chats page shows consent instead of compose form when ai is disabled" do
    @user.update!(ai_enabled: false)
    @user.chats.destroy_all

    visit chats_path

    assert_selector "h3", text: "Enable AI Chats"
    assert_no_selector "textarea[name='chat[content]']"
    assert_no_selector "[data-action='chat#submitSampleQuestion']"
  end

  test "sidebar shows index when enabled and chats are empty" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      @user.update!(ai_enabled: true)
      @user.chats.destroy_all

      visit root_url

      within "#chat-container" do
        assert_selector "h1", text: "Chats"
      end
    end
  end

  test "the message box shows three lines before it scrolls" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      chat = @user.chats.first
      @user.update!(ai_enabled: true, last_viewed_chat: chat)

      visit root_url

      within "#chat-container" do
        input = find("#chat-form textarea")
        input.send_keys("One")
        one_line = input.evaluate_script("this.clientHeight")
        input.send_keys([ :shift, :enter ], "Two", [ :shift, :enter ], "Three")
        assert_equal "hidden", input.evaluate_script("getComputedStyle(this).overflowY")
        assert_equal input.evaluate_script("this.scrollHeight"), input.evaluate_script("this.clientHeight")

        three_lines = input.evaluate_script("this.clientHeight")
        assert_operator three_lines, :>, one_line, "the box grows with its lines rather than starting at the cap"
        input.send_keys([ :shift, :enter ], "Four")
        assert_equal "auto", input.evaluate_script("getComputedStyle(this).overflowY")
        assert_equal three_lines, input.evaluate_script("this.clientHeight")
        assert_operator input.evaluate_script("this.scrollHeight"), :>, input.evaluate_script("this.clientHeight")
      end
    end
  end

  test "the message box sizes its three lines from its own line height" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      chat = @user.chats.first
      @user.update!(ai_enabled: true, last_viewed_chat: chat)

      visit root_url

      within "#chat-container" do
        input = find("#chat-form textarea")
        input.execute_script("this.style.lineHeight = '30px'")
        input.send_keys("One")
        one_line = input.evaluate_script("this.clientHeight")
        input.send_keys([ :shift, :enter ], "Two", [ :shift, :enter ], "Three")
        assert_equal "hidden", input.evaluate_script("getComputedStyle(this).overflowY")
        assert_equal input.evaluate_script("this.scrollHeight"), input.evaluate_script("this.clientHeight")

        three_lines = input.evaluate_script("this.clientHeight")
        assert_operator three_lines, :>, one_line
        input.send_keys([ :shift, :enter ], "Four")
        assert_equal three_lines, input.evaluate_script("this.clientHeight")
        assert_operator input.evaluate_script("this.scrollHeight"), :>, input.evaluate_script("this.clientHeight")
      end
    end
  end

  test "the message box counts its own padding toward the three-line height" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      chat = @user.chats.first
      @user.update!(ai_enabled: true, last_viewed_chat: chat)

      visit root_url

      within "#chat-container" do
        input = find("#chat-form textarea")
        input.execute_script("this.style.paddingTop = '20px'; this.style.paddingBottom = '20px'")
        input.send_keys("One", [ :shift, :enter ], "Two", [ :shift, :enter ], "Three")
        assert_equal "hidden", input.evaluate_script("getComputedStyle(this).overflowY")
        assert_equal input.evaluate_script("this.scrollHeight"), input.evaluate_script("this.clientHeight")

        three_lines = input.evaluate_script("this.clientHeight")
        input.send_keys([ :shift, :enter ], "Four")
        assert_equal three_lines, input.evaluate_script("this.clientHeight")
        assert_operator input.evaluate_script("this.scrollHeight"), :>, input.evaluate_script("this.clientHeight")
      end
    end
  end

  test "chat follows the latest message on navigation unless the reader scrolled up" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      chat = @user.chats.first
      10.times do |i|
        chat.messages.create!(type: "AssistantMessage", content: "Answer #{i} #{'details ' * 40}", ai_model: "gpt-4.1")
      end
      @user.update!(ai_enabled: true, last_viewed_chat: chat)

      visit root_url
      messages = find("#chat-container [data-chat-target='messages']")
      gap = "this.scrollHeight - this.clientHeight - this.scrollTop"
      wait_until { messages.evaluate_script(gap) <= 1 }
      assert_in_delta 0, messages.evaluate_script(gap), 1
      assert_operator messages.evaluate_script("this.scrollTop"), :>, 300

      messages.execute_script("this.scrollTop = 150")
      click_on "Transactions"
      assert_current_path transactions_path
      assert_selector "h1", text: "Transactions"
      assert_in_delta 150, messages.evaluate_script("this.scrollTop"), 1

      messages.execute_script("this.scrollTop = this.scrollHeight - this.clientHeight - 50")
      click_link "Home", href: root_path, match: :first
      assert_current_path root_path
      wait_until { messages.evaluate_script(gap) <= 1 }
      assert_in_delta 0, messages.evaluate_script(gap), 1
    end
  end

  test "sidebar shows last viewed chat" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      chat = @user.chats.first
      @user.update!(ai_enabled: true, last_viewed_chat: chat)

      visit root_url

      within "#chat-container" do
        assert_selector "h1", text: chat.title
      end
    end
  end

  test "create chat and navigate chats sidebar" do
    with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
      @user.chats.destroy_all

      visit root_url

      Chat.any_instance.expects(:ask_assistant_later).once

      within "#chat-form" do
        fill_in "chat[content]", with: "Can you help with my finances?"
        find("button[type='submit']").click
      end

      assert_text "Can you help with my finances?"
      assert_selector "#chat-form textarea:focus"

      find("#chat-nav-back").click

      assert_selector "h1", text: "Chats"

      click_on @user.chats.reload.first.title

      assert_text "Can you help with my finances?"
    end
  end

  %w[gpt-6-sol gpt-6.1-sol].each do |model|
    test "create chat with an opted-in #{model} model" do
      with_env_overrides(
        OPENAI_ACCESS_TOKEN: "test-token",
        OPENAI_MODEL: model,
        OPENAI_URI_BASE: nil,
        ASSISTANT_TYPE: "builtin"
      ) do
        Setting.stubs(:openai_uri_base).returns(nil)
        @user.update!(ai_enabled: true)
        @user.chats.destroy_all

        visit root_url
        Chat.any_instance.expects(:ask_assistant_later).once

        within "#chat-form" do
          fill_in "chat[content]", with: "Help me understand my spending"
          find("button[type='submit']").click
        end

        assert_text "Help me understand my spending"
        chat = @user.chats.reload.first
        assert_equal model, chat.messages.where(type: "UserMessage").first.ai_model
        assert_instance_of Assistant::Builtin, Assistant.for_chat(chat)
      end
    end
  end

  private
    def assert_mobile_composer_stays_in_view
      with_env_overrides OPENAI_ACCESS_TOKEN: "test-token" do
        chat = chats(:one)
        messages(:chat1_assistant_response).update!(content: "Earlier spending details. " * 120)
        page.current_window.resize_to(390, 844)
        yield chat

        within "#main" do
          find("#chat-form textarea").send_keys("Explain my spending", :enter)
          assert_selector "[data-chat-target='pendingResponse']"
          assert_field "message[content]", with: "", focused: true
          assert_selector "turbo-cable-stream-source[connected]", visible: :all
          fill_in "message[content]", with: "My follow-up question"

          form = find("#chat-form form")
          top = form.evaluate_script("this.getBoundingClientRect().top")
          history = find("##{chat.messages_target}")
          history.scroll_to(:center)
          assert_operator history.evaluate_script("this.scrollTop"), :>, 0, "the message history should scroll independently"
          assert_in_delta top, form.evaluate_script("this.getBoundingClientRect().top"), 1

          reply = chat.messages.find_by!(status: :pending)
          reply.append_text!("Here is your spending summary.")
          assert_text "Here is your spending summary."
          assert_selector "[data-chat-target='pendingResponse']"
          reply.complete_response!
          assert_no_selector "[data-chat-target='pendingResponse']"
          assert_text "Here is your spending summary."
          assert form.evaluate_script(<<~JS), "the composer should be fully inside the visible viewport after the reply"
            (() => {
              const rect = this.getBoundingClientRect();
              const viewport = window.visualViewport;
              return rect.top >= viewport.offsetTop && rect.bottom <= viewport.offsetTop + viewport.height;
            })()
          JS
          page.driver.browser.action.send_keys("?").perform
          assert_field "message[content]", with: "My follow-up question?", focused: true
        end
      end
    end
end
