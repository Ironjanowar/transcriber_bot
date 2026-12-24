defmodule TranscriptorBot.GuestWorkerTest do
  use ExUnit.Case, async: true

  alias TranscriptorBot.{
    FakeMedia,
    FakeTelegram,
    FakeTranscriber,
    Formatting,
    Queue,
    Store,
    Worker
  }

  # Guest Mode contract for Worker:
  # - Guest jobs use the existing download/size/duration/normalization/transcription
  #   pipeline and classify failures exactly like regular jobs.
  # - Delivery for guests only edits the persisted inline placeholder through
  #   `Telegram.edit_html(deps.telegram, job.inline_message_id, html)`.
  # - Guest delivery never calls send_html, react, or remove_reaction, and never
  #   keys any Telegram call by the (colliding) guest chat id.
  # - Success edits once with Formatting.render_guest/1 (truncated with the explicit
  #   Spanish incomplete notice when needed); empty transcripts edit with the
  #   existing Spanish empty message; final failures edit with the existing short
  #   Spanish failure message; retryable failures leave the placeholder untouched
  #   until the final failure notification.
  # - An identical edit reported by Telegram as "message is not modified" is an
  #   idempotent success, so a recovered/restarted guest job completes instead of
  #   overwriting an already-successful transcript with a failure message.

  @notice "Transcripción incompleta: el texto es demasiado largo para mostrarse completo."

  @not_modified_error %ExGram.Error{
    code: 400,
    message:
      "Bad Request: message is not modified: specified new message content and reply markup are exactly the same as a current content and reply markup of the message"
  }

  setup do
    dir = Path.join(System.tmp_dir!(), "guest_worker_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    telegram = FakeTelegram.client()

    deps =
      [
        telegram: telegram,
        media: FakeMedia,
        transcriber: FakeTranscriber,
        media_opts: [test: self()],
        transcriber_opts: [test: self()],
        work_dir: dir,
        max_file_bytes: 500 * 1024 * 1024,
        max_duration_ms: 3_600_000,
        reaction_emoji: "👀",
        send_interval_ms: 0
      ]

    {:ok, dir: dir, telegram: telegram, deps: deps}
  end

  defp guest_job(attrs \\ []) do
    attrs =
      Enum.into(attrs, %{
        id: System.unique_integer([:positive]),
        update_id: System.unique_integer([:positive]),
        chat_id: -777,
        message_id: 900,
        file_id: "guest-voice-file",
        file_unique_id: "guest-voice-unique",
        kind: "voice",
        mime_type: "audio/ogg",
        file_name: nil,
        requested_by: 500,
        duration_ms: 3_000,
        guest_query_id: "guest-query-1",
        inline_message_id: "inline-message-1",
        status: "running"
      })

    base = %Store.Job{
      id: attrs.id,
      update_id: attrs.update_id,
      chat_id: attrs.chat_id,
      message_id: attrs.message_id,
      file_id: attrs.file_id,
      file_unique_id: attrs.file_unique_id,
      kind: attrs.kind,
      mime_type: attrs.mime_type,
      file_name: attrs.file_name,
      requested_by: attrs.requested_by,
      duration_ms: attrs.duration_ms,
      status: attrs.status
    }

    # Keep guest-only fields in the map even before Store.Job declares them so
    # Worker behavior (not just a missing struct key) is exercised during RED.
    Map.merge(base, attrs)
  end

  test "success edits the persisted placeholder in place without sendMessage or reactions", %{
    deps: deps,
    telegram: telegram
  } do
    assert :ok = Worker.perform(guest_job(), deps)

    assert FakeTelegram.edits(telegram) == [
             {"inline-message-1", "<blockquote expandable>Hola mundo.</blockquote>"}
           ]

    assert FakeTelegram.sent_html(telegram) == []
    assert FakeTelegram.reactions(telegram) == []

    assert Enum.map(FakeTelegram.calls(telegram), &elem(&1, 0)) == [
             :get_file,
             :download_file,
             :edit_html
           ]
  end

  test "empty transcript edits the placeholder with the Spanish empty message", %{
    deps: deps,
    telegram: telegram
  } do
    deps = Keyword.put(deps, :transcriber_opts, fun: fn _, _ -> {:ok, "   "} end)

    assert :ok = Worker.perform(guest_job(), deps)

    assert FakeTelegram.edits(telegram) == [
             {"inline-message-1", "No se detectó voz en el audio."}
           ]

    assert FakeTelegram.sent_html(telegram) == []
    assert FakeTelegram.reactions(telegram) == []
  end

  test "long transcript edits one safe truncated message with the incomplete notice", %{
    deps: deps,
    telegram: telegram
  } do
    transcript = String.duplicate("Frase larga para truncar en un solo mensaje. ", 300)
    deps = Keyword.put(deps, :transcriber_opts, fun: fn _, _ -> {:ok, transcript} end)

    assert :ok = Worker.perform(guest_job(), deps)

    assert [{"inline-message-1", html}] = FakeTelegram.edits(telegram)
    assert byte_size(html) <= Formatting.telegram_limit()
    assert String.starts_with?(html, "<blockquote expandable>")
    assert String.ends_with?(html, @notice <> "</blockquote>")
    assert String.valid?(html)
    assert FakeTelegram.sent_html(telegram) == []
    assert FakeTelegram.reactions(telegram) == []
  end

  test "permanent media failure edits the placeholder with the short Spanish error", %{
    deps: deps,
    telegram: telegram
  } do
    deps = Keyword.put(deps, :max_file_bytes, 5)

    assert {:error, :too_large, :permanent} = Worker.perform(guest_job(), deps)

    assert FakeTelegram.edits(telegram) == [
             {"inline-message-1",
              "No se pudo transcribir el audio. Inténtalo de nuevo más tarde."}
           ]

    assert FakeTelegram.sent_html(telegram) == []
    assert FakeTelegram.reactions(telegram) == []
  end

  test "too-long media failure edits the placeholder and does not normalize", %{
    deps: deps,
    telegram: telegram
  } do
    deps = Keyword.put(deps, :media_opts, test: self(), probe: fn _ -> {:ok, 3_600_001} end)

    assert {:error, :too_long, :permanent} = Worker.perform(guest_job(), deps)

    refute_received {:normalize, _, _}
    assert [{"inline-message-1", html}] = FakeTelegram.edits(telegram)
    assert html == "No se pudo transcribir el audio. Inténtalo de nuevo más tarde."
    assert FakeTelegram.sent_html(telegram) == []
    assert FakeTelegram.reactions(telegram) == []
  end

  test "retryable failure leaves the guest placeholder untouched", %{
    deps: deps,
    telegram: telegram
  } do
    FakeTelegram.put(telegram, :download, {:error, :timeout})

    assert {:error, :timeout, :retryable} = Worker.perform(guest_job(), deps)

    assert FakeTelegram.edits(telegram) == []
    assert FakeTelegram.sent_html(telegram) == []
    assert FakeTelegram.reactions(telegram) == []
  end

  test "edit failure is retryable and does not send or react", %{deps: deps, telegram: telegram} do
    FakeTelegram.put(telegram, :edit_html, {:error, :telegram_down})

    assert {:error, :send_failed, :retryable} = Worker.perform(guest_job(), deps)

    assert FakeTelegram.edits(telegram) == [
             {"inline-message-1", "<blockquote expandable>Hola mundo.</blockquote>"}
           ]

    assert FakeTelegram.sent_html(telegram) == []
    assert FakeTelegram.reactions(telegram) == []
  end

  test "an identical edit reported as 'message is not modified' counts as success", %{
    deps: deps,
    telegram: telegram
  } do
    FakeTelegram.put(telegram, :edit_html, {:error, @not_modified_error})

    assert :ok = Worker.perform(guest_job(), deps)

    assert FakeTelegram.edits(telegram) == [
             {"inline-message-1", "<blockquote expandable>Hola mundo.</blockquote>"}
           ]

    assert FakeTelegram.sent_html(telegram) == []
    assert FakeTelegram.reactions(telegram) == []
  end

  test "a recovered guest job with an identical edit completes through the queue", %{
    deps: deps,
    dir: dir
  } do
    telegram = FakeTelegram.client()
    FakeTelegram.put(telegram, :edit_html, {:error, @not_modified_error})

    path = Path.join(dir, "restart_not_modified.sqlite3")
    store = start_supervised!({Store, database_path: path})

    assert {:ok, job} =
             Store.enqueue(store, %{
               update_id: System.unique_integer([:positive]),
               chat_id: -777,
               message_id: 900,
               file_id: "guest-voice-file",
               file_unique_id: "guest-voice-unique",
               kind: "voice",
               mime_type: "audio/ogg",
               file_name: nil,
               requested_by: 500,
               duration_ms: 3_000,
               guest_query_id: "guest-restart-idempotent",
               inline_message_id: "inline-restart-idempotent"
             })

    assert {:ok, _running} = Store.claim_next(store)

    worker_opts =
      deps
      |> Keyword.put(:store, store)
      |> Keyword.put(:telegram, telegram)

    _queue =
      start_supervised!(
        {Queue,
         [
           store: store,
           worker: Worker,
           worker_opts: worker_opts,
           retry_delays_ms: [10, 20]
         ]}
      )

    assert eventually(fn ->
             Store.get_job(store, job.id).status in ["completed", "failed"]
           end)

    persisted = Store.get_job(store, job.id)
    assert persisted.status == "completed"
    assert persisted.attempts == 0

    assert FakeTelegram.edits(telegram) == [
             {"inline-restart-idempotent", "<blockquote expandable>Hola mundo.</blockquote>"}
           ]

    assert FakeTelegram.sent_html(telegram) == []
    assert FakeTelegram.reactions(telegram) == []
  end

  test "final failure edits the placeholder and does not send or react", %{
    deps: deps,
    telegram: telegram
  } do
    assert :ok = Worker.notify_final_failure(guest_job(), deps)

    assert FakeTelegram.edits(telegram) == [
             {"inline-message-1",
              "No se pudo transcribir el audio. Inténtalo de nuevo más tarde."}
           ]

    assert FakeTelegram.sent_html(telegram) == []
    assert FakeTelegram.reactions(telegram) == []
  end

  test "final failure edit errors are observable", %{deps: deps, telegram: telegram} do
    FakeTelegram.put(telegram, :edit_html, {:error, :telegram_down})

    assert {:error, :send_failed} = Worker.notify_final_failure(guest_job(), deps)
    assert FakeTelegram.sent_html(telegram) == []
    assert FakeTelegram.reactions(telegram) == []
  end

  test "a running guest job recovered from an existing store edits its persisted inline id", %{
    deps: deps,
    telegram: telegram,
    dir: dir
  } do
    path = Path.join(dir, "restart.sqlite3")
    store = start_supervised!({Store, database_path: path})

    assert {:ok, enqueued} =
             Store.enqueue(store, %{
               update_id: System.unique_integer([:positive]),
               chat_id: -777,
               message_id: 900,
               file_id: "guest-voice-file",
               file_unique_id: "guest-voice-unique",
               kind: "voice",
               mime_type: "audio/ogg",
               file_name: nil,
               requested_by: 500,
               duration_ms: 3_000,
               guest_query_id: "guest-restart",
               inline_message_id: "inline-restart"
             })

    assert {:ok, _running} = Store.claim_next(store)
    stop_supervised(Store)
    store = start_supervised!({Store, database_path: path})

    assert Store.recover(store) == 1
    recovered = Store.get_job(store, enqueued.id)
    assert recovered.guest_query_id == "guest-restart"
    assert recovered.inline_message_id == "inline-restart"

    assert :ok = Worker.perform(recovered, Keyword.put(deps, :store, store))

    assert FakeTelegram.edits(telegram) == [
             {"inline-restart", "<blockquote expandable>Hola mundo.</blockquote>"}
           ]

    assert FakeTelegram.sent_html(telegram) == []
    assert FakeTelegram.reactions(telegram) == []
  end

  defp eventually(fun, attempts \\ 100) do
    Enum.reduce_while(1..attempts, nil, fn _i, _acc ->
      case fun.() do
        true -> {:halt, true}
        false -> Process.sleep(10) && {:cont, false}
      end
    end)
  end
end
