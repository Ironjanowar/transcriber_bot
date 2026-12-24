defmodule TranscriptorBot.GuestTelegramTest do
  use ExUnit.Case, async: false
  use ExGram.Test

  alias ExGram.Model.SentGuestMessage
  alias TranscriptorBot.Telegram

  # Guest Mode Telegram adapter contract (ExGram 0.71):
  # - `Telegram.answer_guest_query(client, guest_query_id, html)` calls API method
  #   `answerGuestQuery` with the guest_query_id and an `article` InlineQueryResult
  #   whose `InputTextMessageContent` is `html` with parse_mode "HTML"; it returns
  #   `{:ok, %{inline_message_id: id}}` from `SentGuestMessage`.
  # - The adapter request body must be the cleaned plain-map ExGram form (no
  #   nested ExGram structs) so Req/Jason can encode it; it must go through the
  #   generated ExGram method path so normal request telemetry is emitted.
  # - `Telegram.edit_html(client, inline_message_id, html)` calls API method
  #   `editMessageText` with only `inline_message_id`, `text: html` and
  #   parse_mode "HTML" (no chat_id/message_id), returning the API result tuple.
  #   Telegram's "message is not modified" edit response is an idempotent success.

  @not_modified_message "Bad Request: message is not modified: specified new message content and reply markup are exactly the same as a current content and reply markup of the message"

  defp client(opts \\ []) do
    Telegram.client(Keyword.merge([token: "test_token", base_url: "http://127.0.0.1:8081"], opts))
  end

  describe "answer_guest_query/3" do
    test "answers with a cleaned HTML article map and returns the sent inline message id" do
      ExGram.Test.expect(:answer_guest_query, fn body ->
        assert body[:guest_query_id] == "guest-query-42"

        result = body[:result]
        refute is_struct(result)

        assert %{
                 type: "article",
                 id: id,
                 title: title,
                 input_message_content:
                   %{
                     message_text: "Transcribiendo…",
                     parse_mode: "HTML"
                   } = input_message_content
               } = result

        refute is_struct(input_message_content)
        assert Map.keys(result) |> Enum.sort() == [:id, :input_message_content, :title, :type]
        assert is_binary(id)
        assert byte_size(id) in 1..64
        assert is_binary(title) and title != ""

        {:ok, %SentGuestMessage{inline_message_id: "inline-encoded-42"}}
      end)

      assert {:ok, %{inline_message_id: "inline-encoded-42"}} =
               Telegram.answer_guest_query(client(), "guest-query-42", "Transcribiendo…")
    end

    test "goes through the generated ExGram path and emits request telemetry" do
      handler = "guest-answer-telemetry-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach(
        handler,
        [:ex_gram, :request, :stop],
        fn event, measurements, metadata, _config ->
          if metadata[:method] == "answerGuestQuery" do
            send(test_pid, {:guest_answer_telemetry, event, measurements, metadata})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      ExGram.Test.expect(:answer_guest_query, fn body ->
        assert body[:guest_query_id] == "guest-query-telemetry"
        {:ok, %SentGuestMessage{inline_message_id: "inline-telemetry"}}
      end)

      assert {:ok, %{inline_message_id: "inline-telemetry"}} =
               Telegram.answer_guest_query(
                 client(),
                 "guest-query-telemetry",
                 "Transcribiendo…"
               )

      assert_receive {:guest_answer_telemetry, [:ex_gram, :request, :stop], measurements,
                      metadata},
                     1_000

      assert is_integer(measurements.duration)
      assert metadata.method == "answerGuestQuery"
      assert metadata.body[:guest_query_id] == "guest-query-telemetry"

      assert match?(
               {:ok, %SentGuestMessage{inline_message_id: "inline-telemetry"}},
               metadata.result
             )
    end

    test "payload serializes through real Req JSON encoding under a Req test fixture" do
      test_pid = self()
      stub = TranscriptorBot.GuestAnswerReqStub
      req_path = "/botsecret-test-token/answerGuestQuery"

      Req.Test.stub(stub, fn conn ->
        {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:req_capture, raw_body, conn.request_path})

        Req.Test.json(conn, %{
          "ok" => true,
          "result" => %{"inline_message_id" => "inline-req-result"}
        })
      end)

      ExGram.Test.expect(:answer_guest_query, fn body ->
        send(test_pid, {:adapter_payload, body})
        {:ok, %SentGuestMessage{inline_message_id: "inline-req-captured"}}
      end)

      assert {:ok, %{inline_message_id: "inline-req-captured"}} =
               Telegram.answer_guest_query(
                 client(),
                 "guest-query-json",
                 "Transcribiendo…"
               )

      assert_receive {:adapter_payload, payload}, 1_000

      request =
        Req.new(
          method: :post,
          url: "http://127.0.0.1:8081" <> req_path,
          json: payload,
          plug: {Req.Test, stub},
          retry: false
        )

      assert {:ok, %Req.Response{status: 200}} = Req.request(request)
      assert_receive {:req_capture, raw_body, ^req_path}, 1_000

      decoded = Jason.decode!(raw_body)
      assert decoded["guest_query_id"] == "guest-query-json"

      assert %{
               "type" => "article",
               "id" => id,
               "title" => title,
               "input_message_content" => %{
                 "message_text" => "Transcribiendo…",
                 "parse_mode" => "HTML"
               }
             } = decoded["result"]

      assert is_binary(id) and id != ""
      assert is_binary(title) and title != ""
    end

    test "propagates API errors" do
      ExGram.Test.stub(:answer_guest_query, {:error, %ExGram.Error{message: "guest denied"}})

      assert {:error, %ExGram.Error{message: "guest denied"}} =
               Telegram.answer_guest_query(client(), "guest-query-43", "Transcribiendo…")
    end
  end

  describe "edit_html/3" do
    test "edits the inline message by id with HTML and no chat/message ids" do
      ExGram.Test.expect(:edit_message_text, fn body ->
        assert body[:inline_message_id] == "inline-encoded-42"
        assert body[:text] == "<blockquote expandable>Hola mundo.</blockquote>"
        assert body[:parse_mode] == "HTML"
        refute Map.has_key?(body, :chat_id)
        refute Map.has_key?(body, :message_id)
        {:ok, true}
      end)

      assert {:ok, true} =
               Telegram.edit_html(
                 client(),
                 "inline-encoded-42",
                 "<blockquote expandable>Hola mundo.</blockquote>"
               )
    end

    test "treats Telegram 'message is not modified' as an idempotent success" do
      ExGram.Test.stub(
        :edit_message_text,
        {:error, %ExGram.Error{code: 400, message: @not_modified_message}}
      )

      assert {:ok, _result} =
               Telegram.edit_html(
                 client(),
                 "inline-encoded-42",
                 "<blockquote expandable>Hola mundo.</blockquote>"
               )
    end

    test "propagates edit API errors" do
      ExGram.Test.stub(:edit_message_text, {:error, %ExGram.Error{message: "message expired"}})

      assert {:error, %ExGram.Error{message: "message expired"}} =
               Telegram.edit_html(client(), "inline-encoded-42", "texto")
    end
  end
end
