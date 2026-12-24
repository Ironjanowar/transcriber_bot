defmodule TranscriptorBot.GuestRouterTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias ExGram.Model.{Audio, Chat, Document, Message, Update, User, Voice}
  alias TranscriptorBot.{FakeQueue, FakeTelegram, Router, Store}

  # Guest Mode contract for Router (Telegram Bot API semantics):
  # - Input is `%Update{guest_message: msg}` where `msg.guest_query_id` is the
  #   invocation query and `msg.reply_to_message` is an already-sent voice,
  #   audio, or audio document.
  # - The authenticated caller is the real sender `%User{}` in `msg.from`.
  #   Reject `<nil>` from, bot senders (`is_bot: true`), and anything carrying
  #   `sender_chat` (anonymous administrators and chat identities). Only the
  #   immutable owner or a current bot admin may invoke Guest Mode; the guest
  #   chat need not be allowed/enabled.
  # - `guest_bot_caller_user`, `guest_bot_caller_chat`, and the sender of the
  #   audio reply describe other messages and never confer privileges.
  # - Authorized requests call
  #   `Telegram.answer_guest_query(deps.telegram, guest_query_id, "Transcribiendo…")`
  #   once and then enqueue one job carrying `guest_query_id` and the returned
  #   `inline_message_id`, plus audio metadata from `reply_to_message`, with
  #   `requested_by == msg.from.id`.
  # - Unauthorized requests are ignored: no placeholder, no enqueue, no message
  #   or reaction keyed by the guest chat id.
  # - A placeholder failure prevents enqueue and is not retried.
  # - After a successful placeholder, any enqueue failure (`queue_full`, raised
  #   exception, or exit) must compensate by editing the placeholder with a
  #   short Spanish failure message and return `:ignored`. Compensation edit
  #   failures are logged without secrets (for example bot tokens) and never
  #   crash.
  # - Duplicate guest redelivery never enqueues twice. If a redelivery loses an
  #   enqueue race after answering a new placeholder, the new placeholder is
  #   edited with the existing job state notice.

  @owner 14_977_303
  @admin 500
  @member 900
  @guest_chat -777

  @failure_message "No se pudo transcribir el audio. Inténtalo de nuevo más tarde."
  @queue_full_message "La cola está llena. Inténtalo de nuevo más tarde."

  setup do
    dir = Path.join(System.tmp_dir!(), "guest_router_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = start_supervised!({Store, database_path: Path.join(dir, "db.sqlite3")})
    :ok = Store.ensure_owner(store, @owner)
    :ok = Store.add_admin(store, @admin)
    queue = start_supervised!({FakeQueue, []})
    telegram = FakeTelegram.client()
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, deps: %{store: store, queue: queue, telegram: telegram, owner_id: @owner}, store: store}
  end

  defp user(id), do: %User{id: id, is_bot: false, first_name: "User #{id}"}

  defp base_message(chat_id, chat_type, from_id, attrs) do
    %Message{
      message_id: Keyword.get(attrs, :message_id, 10),
      date: DateTime.utc_now(),
      chat: %Chat{id: chat_id, type: chat_type, title: "Chat"},
      from: if(is_nil(from_id), do: nil, else: user(from_id)),
      sender_chat: Keyword.get(attrs, :sender_chat),
      text: Keyword.get(attrs, :text),
      voice: Keyword.get(attrs, :voice),
      audio: Keyword.get(attrs, :audio),
      document: Keyword.get(attrs, :document),
      reply_to_message: Keyword.get(attrs, :reply_to_message)
    }
  end

  defp voice_message(chat_id, chat_type, from_id, attrs \\ []) do
    voice = %Voice{
      file_id: "guest-voice-file",
      file_unique_id: "guest-voice-unique",
      duration: 3,
      mime_type: "audio/ogg",
      file_size: 1_000
    }

    base_message(chat_id, chat_type, from_id, Keyword.put(attrs, :voice, voice))
  end

  defp audio_message(chat_id, chat_type, from_id, attrs) do
    audio = %Audio{
      file_id: "guest-audio-file",
      file_unique_id: "guest-audio-unique",
      duration: 5,
      mime_type: "audio/mpeg",
      file_name: "song.mp3"
    }

    base_message(chat_id, chat_type, from_id, Keyword.put(attrs, :audio, audio))
  end

  defp document_message(chat_id, chat_type, from_id, attrs) do
    document = %Document{
      file_id: "guest-doc-file",
      file_unique_id: "guest-doc-unique",
      file_name: "recording.mp3",
      mime_type: "audio/mpeg",
      file_size: 2_000
    }

    base_message(chat_id, chat_type, from_id, Keyword.put(attrs, :document, document))
  end

  defp guest_update(attrs) do
    chat_id = Keyword.get(attrs, :chat_id, @guest_chat)
    chat_type = Keyword.get(attrs, :chat_type, "supergroup")
    audio_sender = Keyword.get(attrs, :audio_sender, @member)
    reply = Keyword.get(attrs, :reply_to_message)

    reply =
      cond do
        Keyword.has_key?(attrs, :reply_to_message) ->
          reply

        Keyword.get(attrs, :kind, :voice) == :voice ->
          voice_message(chat_id, chat_type, audio_sender,
            message_id: Keyword.get(attrs, :audio_message_id, 70)
          )

        Keyword.get(attrs, :kind) == :audio ->
          audio_message(chat_id, chat_type, audio_sender,
            message_id: Keyword.get(attrs, :audio_message_id, 70)
          )

        Keyword.get(attrs, :kind) == :document ->
          document_message(chat_id, chat_type, audio_sender,
            message_id: Keyword.get(attrs, :audio_message_id, 70)
          )

        true ->
          nil
      end

    from =
      case Keyword.fetch(attrs, :from) do
        {:ok, value} -> value
        :error -> user(@admin)
      end

    guest_bot_caller_user =
      case Keyword.fetch(attrs, :guest_bot_caller_user) do
        {:ok, value} -> value
        :error -> nil
      end

    invocation =
      %Message{
        message_id: Keyword.get(attrs, :message_id, 900),
        date: DateTime.utc_now(),
        chat: %Chat{
          id: chat_id,
          type: chat_type,
          title: "Guest group"
        },
        from: from,
        sender_chat: Keyword.get(attrs, :sender_chat),
        text: Keyword.get(attrs, :text, "@transcriptor_bot"),
        guest_query_id: Keyword.get(attrs, :guest_query_id, "guest-query-1"),
        guest_bot_caller_user: guest_bot_caller_user,
        guest_bot_caller_chat: %Chat{id: chat_id, type: chat_type, title: "Guest group"},
        reply_to_message: reply
      }

    %Update{
      update_id: Keyword.get(attrs, :update_id, System.unique_integer([:positive])),
      guest_message: invocation
    }
  end

  defp set_inline_id(telegram, inline_message_id) do
    FakeTelegram.put(
      telegram,
      :answer_guest_query,
      {:ok, %{inline_message_id: inline_message_id}}
    )
  end

  # Captures genuine Router crashes so the assertion fails as a behavior
  # mismatch (the contract requires `:ignored`) rather than killing ExUnit.
  defp safe_handle(update, deps) do
    Router.handle(update, deps)
  rescue
    error -> {:raised, error}
  catch
    :exit, reason -> {:exited, reason}
  end

  # Authorized caller helper for tests whose subject is not authorization.
  # Both fields carry an admin so old and new implementations can reach the
  # behavior under test; caller semantics itself is covered separately below.
  defp authorized_guest_update(attrs) do
    attrs
    |> Keyword.put_new(:from, user(@admin))
    |> Keyword.put(:guest_bot_caller_user, user(@admin))
    |> guest_update()
  end

  test "routes a guest reply to voice through one placeholder and one queued job", %{deps: deps} do
    set_inline_id(deps.telegram, "inline-voice-1")
    update = guest_update(update_id: 51_001, message_id: 900, audio_message_id: 70)

    assert :ok = Router.handle(update, deps)

    assert FakeTelegram.answer_guest_queries(deps.telegram) == [
             {"guest-query-1", "Transcribiendo…"}
           ]

    assert [job] = FakeQueue.enqueued(deps.queue)
    assert job.update_id == 51_001
    assert job.chat_id == @guest_chat
    assert job.message_id == 900
    assert job.guest_query_id == "guest-query-1"
    assert job.inline_message_id == "inline-voice-1"
    assert job.requested_by == @admin
    assert job.file_id == "guest-voice-file"
    assert job.file_unique_id == "guest-voice-unique"
    assert job.kind == "voice"
    assert job.mime_type == "audio/ogg"
    assert job.duration_ms == 3_000
    assert job.status == "queued"

    assert FakeTelegram.sent_html(deps.telegram) == []
    assert FakeTelegram.reactions(deps.telegram) == []
  end

  test "accepts guest audio replies", %{deps: deps} do
    set_inline_id(deps.telegram, "inline-audio-1")

    assert :ok = Router.handle(guest_update(kind: :audio), deps)

    assert [job] = FakeQueue.enqueued(deps.queue)
    assert job.kind == "audio"
    assert job.file_id == "guest-audio-file"
    assert job.mime_type == "audio/mpeg"
    assert job.file_name == "song.mp3"
    assert job.duration_ms == 5_000
    assert job.inline_message_id == "inline-audio-1"
  end

  test "accepts guest audio document replies", %{deps: deps} do
    set_inline_id(deps.telegram, "inline-doc-1")

    assert :ok = Router.handle(guest_update(kind: :document), deps)

    assert [job] = FakeQueue.enqueued(deps.queue)
    assert job.kind == "document"
    assert job.file_id == "guest-doc-file"
    assert job.mime_type == "audio/mpeg"
    assert job.file_name == "recording.mp3"
    assert job.duration_ms == nil
    assert job.inline_message_id == "inline-doc-1"
  end

  test "the immutable owner can use guest mode", %{deps: deps} do
    assert :ok = Router.handle(guest_update(from: user(@owner)), deps)

    assert [job] = FakeQueue.enqueued(deps.queue)
    assert job.requested_by == @owner
  end

  test "a current admin can use guest mode in a denied and disabled group", %{
    deps: deps,
    store: store
  } do
    :ok = Store.allow(store, @guest_chat)
    :ok = Store.disable(store, @guest_chat)
    :ok = Store.deny(store, @guest_chat)

    assert :ok = Router.handle(guest_update(from: user(@admin)), deps)

    assert [job] = FakeQueue.enqueued(deps.queue)
    assert job.requested_by == @admin
    assert job.inline_message_id
  end

  test "a current admin can use guest mode in a private chat", %{deps: deps} do
    set_inline_id(deps.telegram, "inline-private-1")

    assert :ok =
             Router.handle(
               guest_update(chat_id: 555, chat_type: "private", from: user(@admin)),
               deps
             )

    assert [job] = FakeQueue.enqueued(deps.queue)
    assert job.chat_id == 555
    assert job.requested_by == @admin
    assert job.inline_message_id == "inline-private-1"

    assert FakeTelegram.answer_guest_queries(deps.telegram) == [
             {"guest-query-1", "Transcribiendo…"}
           ]

    assert FakeTelegram.sent_html(deps.telegram) == []
    assert FakeTelegram.reactions(deps.telegram) == []
  end

  test "rejects a non-admin even when guest_bot_caller_user and the audio sender are the owner",
       %{
         deps: deps
       } do
    update =
      guest_update(
        from: user(@member),
        guest_bot_caller_user: user(@owner),
        audio_sender: @owner
      )

    assert :ignored = Router.handle(update, deps)

    assert FakeTelegram.answer_guest_queries(deps.telegram) == []
    assert FakeQueue.enqueued(deps.queue) == []
    assert FakeTelegram.sent_html(deps.telegram) == []
    assert FakeTelegram.reactions(deps.telegram) == []
  end

  test "accepts an admin even when guest_bot_caller_user and the audio sender are non-admins", %{
    deps: deps
  } do
    update =
      guest_update(
        from: user(@admin),
        guest_bot_caller_user: user(@member),
        audio_sender: @member
      )

    assert :ok = Router.handle(update, deps)

    assert [job] = FakeQueue.enqueued(deps.queue)
    assert job.requested_by == @admin
    assert job.inline_message_id
  end

  test "accepts an admin invocation with no guest_bot_caller_user field", %{deps: deps} do
    update = guest_update(from: user(@admin), guest_bot_caller_user: nil)

    assert :ok = Router.handle(update, deps)

    assert [job] = FakeQueue.enqueued(deps.queue)
    assert job.requested_by == @admin
  end

  test "rejects a nil from even when guest_bot_caller_user and the audio sender are the owner", %{
    deps: deps
  } do
    update =
      guest_update(
        from: nil,
        guest_bot_caller_user: user(@owner),
        audio_sender: @owner
      )

    assert :ignored = Router.handle(update, deps)

    assert FakeTelegram.answer_guest_queries(deps.telegram) == []
    assert FakeQueue.enqueued(deps.queue) == []
    assert FakeTelegram.sent_html(deps.telegram) == []
    assert FakeTelegram.reactions(deps.telegram) == []
  end

  test "rejects a bot sender even when guest_bot_caller_user is an owner", %{deps: deps} do
    bot_sender = %User{id: @admin, is_bot: true, first_name: "Bot"}

    update =
      guest_update(
        from: bot_sender,
        guest_bot_caller_user: user(@owner),
        audio_sender: @owner
      )

    assert :ignored = Router.handle(update, deps)

    assert FakeTelegram.answer_guest_queries(deps.telegram) == []
    assert FakeQueue.enqueued(deps.queue) == []
    assert FakeTelegram.sent_html(deps.telegram) == []
    assert FakeTelegram.reactions(deps.telegram) == []
  end

  test "rejects an anonymous sender_chat identity even when from is an admin", %{deps: deps} do
    update =
      guest_update(
        from: user(@admin),
        guest_bot_caller_user: user(@admin),
        sender_chat: %Chat{id: @guest_chat, type: "supergroup", title: "Guest group"}
      )

    assert :ignored = Router.handle(update, deps)

    assert FakeTelegram.answer_guest_queries(deps.telegram) == []
    assert FakeQueue.enqueued(deps.queue) == []
    assert FakeTelegram.sent_html(deps.telegram) == []
    assert FakeTelegram.reactions(deps.telegram) == []
  end

  test "rejects a removed administrator immediately", %{deps: deps, store: store} do
    :ok = Store.remove_admin(store, @admin)

    assert :ignored = Router.handle(guest_update(from: user(@admin)), deps)

    assert FakeTelegram.answer_guest_queries(deps.telegram) == []
    assert FakeQueue.enqueued(deps.queue) == []
  end

  test "one-time placeholder failure prevents enqueue and is not retried", %{deps: deps} do
    FakeTelegram.put(deps.telegram, :answer_guest_query, {:error, :telegram_down})

    assert :ignored =
             Router.handle(guest_update(guest_query_id: "guest-fail-placeholder"), deps)

    assert FakeTelegram.answer_guest_queries(deps.telegram) == [
             {"guest-fail-placeholder", "Transcribiendo…"}
           ]

    assert FakeQueue.enqueued(deps.queue) == []
    assert FakeTelegram.sent_html(deps.telegram) == []
    assert FakeTelegram.reactions(deps.telegram) == []
  end

  test "queue_full edits the placeholder with the queue-full message and enqueues nothing", %{
    deps: deps
  } do
    set_inline_id(deps.telegram, "inline-full-1")
    FakeQueue.set_full(deps.queue, true)

    assert :ignored =
             Router.handle(
               authorized_guest_update(guest_query_id: "guest-full"),
               deps
             )

    assert FakeTelegram.answer_guest_queries(deps.telegram) == [
             {"guest-full", "Transcribiendo…"}
           ]

    assert FakeTelegram.edits(deps.telegram) == [
             {"inline-full-1", @queue_full_message}
           ]

    assert FakeQueue.enqueued(deps.queue) == []
    assert FakeTelegram.sent_html(deps.telegram) == []
    assert FakeTelegram.reactions(deps.telegram) == []
  end

  test "queue_full compensation edit failure is logged without secrets and never crashes", %{
    deps: deps
  } do
    secret = "SECRET-BOT-TOKEN-987"
    set_inline_id(deps.telegram, "inline-full-edit-fail")
    FakeQueue.set_full(deps.queue, true)

    FakeTelegram.put(
      deps.telegram,
      :edit_html,
      {:error,
       %ExGram.Error{
         code: 400,
         message: "request to /bot#{secret}/answerGuestQuery failed"
       }}
    )

    log =
      capture_log(fn ->
        assert :ignored =
                 Router.handle(
                   authorized_guest_update(guest_query_id: "guest-full-edit-fail"),
                   deps
                 )
      end)

    assert FakeTelegram.answer_guest_queries(deps.telegram) == [
             {"guest-full-edit-fail", "Transcribiendo…"}
           ]

    assert FakeTelegram.edits(deps.telegram) == [
             {"inline-full-edit-fail", @queue_full_message}
           ]

    assert FakeQueue.enqueued(deps.queue) == []
    assert String.trim(log) != ""
    refute log =~ secret
  end

  test "raises from enqueue after placeholder success are compensated on the placeholder", %{
    deps: deps
  } do
    set_inline_id(deps.telegram, "inline-enqueue-raise")
    queue = deps.queue
    deps = %{deps | queue: {:invalid_queue_server}}
    update = authorized_guest_update(guest_query_id: "guest-enqueue-raise")

    assert :ignored = safe_handle(update, deps)

    assert FakeTelegram.answer_guest_queries(deps.telegram) == [
             {"guest-enqueue-raise", "Transcribiendo…"}
           ]

    assert FakeTelegram.edits(deps.telegram) == [
             {"inline-enqueue-raise", @failure_message}
           ]

    assert FakeQueue.enqueued(queue) == []
    assert FakeTelegram.sent_html(deps.telegram) == []
    assert FakeTelegram.reactions(deps.telegram) == []
  end

  test "exits from enqueue after placeholder success are compensated on the placeholder", %{
    deps: deps
  } do
    set_inline_id(deps.telegram, "inline-enqueue-exit")
    queue = deps.queue
    deps = %{deps | queue: nil}
    update = authorized_guest_update(guest_query_id: "guest-enqueue-exit")

    assert :ignored = safe_handle(update, deps)

    assert FakeTelegram.answer_guest_queries(deps.telegram) == [
             {"guest-enqueue-exit", "Transcribiendo…"}
           ]

    assert FakeTelegram.edits(deps.telegram) == [
             {"inline-enqueue-exit", @failure_message}
           ]

    assert FakeQueue.enqueued(queue) == []
    assert FakeTelegram.sent_html(deps.telegram) == []
    assert FakeTelegram.reactions(deps.telegram) == []
  end

  test "ignores a redelivered guest query already persisted without a second placeholder", %{
    deps: deps
  } do
    assert {:ok, existing} =
             Store.enqueue(deps.store, %{
               update_id: 77_700,
               chat_id: @guest_chat,
               message_id: 900,
               file_id: "guest-voice-file",
               file_unique_id: "guest-voice-unique",
               kind: "voice",
               mime_type: "audio/ogg",
               file_name: nil,
               requested_by: @admin,
               duration_ms: 3_000,
               guest_query_id: "guest-existing",
               inline_message_id: "inline-existing"
             })

    assert :ignored =
             Router.handle(
               authorized_guest_update(
                 update_id: 77_701,
                 guest_query_id: "guest-existing"
               ),
               deps
             )

    assert Store.get_job(deps.store, existing.id).inline_message_id == "inline-existing"
    assert FakeTelegram.answer_guest_queries(deps.telegram) == []
    assert FakeTelegram.edits(deps.telegram) == []
    assert FakeQueue.enqueued(deps.queue) == []
  end

  test "a queued duplicate that loses the enqueue race updates its new placeholder", %{
    deps: deps
  } do
    set_inline_id(deps.telegram, "inline-duplicate-new")

    existing = %Store.Job{
      id: 99,
      status: "running",
      guest_query_id: "guest-race",
      inline_message_id: "inline-duplicate-old"
    }

    FakeQueue.set_enqueue_result(deps.queue, {:ok, existing})

    assert :ok =
             Router.handle(
               authorized_guest_update(guest_query_id: "guest-race"),
               deps
             )

    assert FakeTelegram.answer_guest_queries(deps.telegram) == [
             {"guest-race", "Transcribiendo…"}
           ]

    assert FakeTelegram.edits(deps.telegram) == [
             {"inline-duplicate-new", "Esta consulta ya está en la cola."}
           ]

    assert FakeQueue.enqueued(deps.queue) == []
    assert FakeTelegram.sent_html(deps.telegram) == []
    assert FakeTelegram.reactions(deps.telegram) == []
  end

  test "a completed duplicate that loses the enqueue race says it was already processed", %{
    deps: deps
  } do
    set_inline_id(deps.telegram, "inline-duplicate-new")

    existing = %Store.Job{
      id: 100,
      status: "completed",
      guest_query_id: "guest-race-done",
      inline_message_id: "inline-duplicate-old"
    }

    FakeQueue.set_enqueue_result(deps.queue, {:ok, existing})

    assert :ok =
             Router.handle(
               authorized_guest_update(guest_query_id: "guest-race-done"),
               deps
             )

    assert FakeTelegram.edits(deps.telegram) == [
             {"inline-duplicate-new", "Esta consulta ya fue procesada."}
           ]

    assert FakeQueue.enqueued(deps.queue) == []
  end

  test "ignores a guest message that does not reply to audio", %{deps: deps} do
    text_reply = base_message(@guest_chat, "supergroup", @member, text: "hola")
    update = guest_update(reply_to_message: text_reply)

    assert :ignored = Router.handle(update, deps)
    assert FakeTelegram.answer_guest_queries(deps.telegram) == []
    assert FakeQueue.enqueued(deps.queue) == []
  end

  test "ignores a guest message with direct audio instead of an audio reply", %{deps: deps} do
    direct_voice = voice_message(@guest_chat, "supergroup", @member)
    update = guest_update(reply_to_message: nil, text: "@transcriptor_bot")
    update = %{update | guest_message: %{update.guest_message | voice: direct_voice.voice}}

    assert :ignored = Router.handle(update, deps)
    assert FakeTelegram.answer_guest_queries(deps.telegram) == []
    assert FakeQueue.enqueued(deps.queue) == []
  end

  test "ignores a guest message replying to a non-audio document", %{deps: deps} do
    pdf = %Document{
      file_id: "pdf-file",
      file_unique_id: "pdf-unique",
      file_name: "notes.pdf",
      mime_type: "application/pdf",
      file_size: 1_000
    }

    reply = base_message(@guest_chat, "supergroup", @member, document: pdf)
    update = guest_update(reply_to_message: reply)

    assert :ignored = Router.handle(update, deps)
    assert FakeTelegram.answer_guest_queries(deps.telegram) == []
    assert FakeQueue.enqueued(deps.queue) == []
  end
end
