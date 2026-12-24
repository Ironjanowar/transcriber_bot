defmodule TranscriptorBot.GuestBotTest do
  use ExUnit.Case, async: false
  use ExGram.Test

  alias ExGram.Model.{Chat, Document, Message, Update, User, Voice}
  alias TranscriptorBot.{Bot, FakeQueue, FakeTelegram, Store}

  # ExGram 0.71 exposes Update.guest_message, but its dispatcher classifies a
  # guest update as `{:update, %Update{guest_message: ...}}` (not as a normal
  # message). Bot must dispatch that update to Router so guest mode works through
  # the real ExGram test adapter/update pipeline.
  # The authenticated caller is `guest_message.from`; `guest_bot_caller_user`
  # describes an outgoing guest-bot message and is deliberately contradictory
  # here to prove it never grants or removes access.

  @owner 14_977_303
  @admin 500
  @member 900

  setup context do
    dir = Path.join(System.tmp_dir!(), "guest_bot_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    store = start_supervised!({Store, database_path: Path.join(dir, "db.sqlite3")})
    :ok = Store.ensure_owner(store, @owner)
    :ok = Store.add_admin(store, @admin)
    queue = start_supervised!({FakeQueue, []})
    telegram = FakeTelegram.client()
    FakeTelegram.put(telegram, :answer_guest_query, {:ok, %{inline_message_id: "inline-bot-1"}})

    previous = Application.get_env(:transcriptor_bot, :router_deps)

    Application.put_env(:transcriptor_bot, :router_deps, %{
      store: store,
      queue: queue,
      telegram: telegram,
      owner_id: @owner
    })

    {bot_name, _} = ExGram.Test.start_bot(context, Bot)

    on_exit(fn ->
      if previous do
        Application.put_env(:transcriptor_bot, :router_deps, previous)
      else
        Application.delete_env(:transcriptor_bot, :router_deps)
      end

      File.rm_rf!(dir)
    end)

    {:ok, bot_name: bot_name, telegram: telegram, queue: queue}
  end

  defp user(id), do: %User{id: id, is_bot: false, first_name: "User #{id}"}

  defp guest_update do
    voice = %Voice{
      file_id: "guest-voice-file",
      file_unique_id: "guest-voice-unique",
      duration: 3,
      mime_type: "audio/ogg",
      file_size: 1_000
    }

    audio =
      %Message{
        message_id: 70,
        date: DateTime.utc_now(),
        chat: %Chat{id: -777, type: "supergroup", title: "Guest group"},
        from: user(@member),
        voice: voice
      }

    guest =
      %Message{
        message_id: 900,
        date: DateTime.utc_now(),
        chat: %Chat{id: -777, type: "supergroup", title: "Guest group"},
        from: user(@admin),
        text: "@transcriptor_bot",
        guest_query_id: "guest-bot-query",
        guest_bot_caller_user: user(@member),
        guest_bot_caller_chat: %Chat{id: -777, type: "supergroup", title: "Guest group"},
        reply_to_message: audio
      }

    %Update{update_id: System.unique_integer([:positive]), guest_message: guest}
  end

  test "dispatches Update.guest_message through ExGram to the guest router path", %{
    bot_name: bot,
    telegram: telegram,
    queue: queue
  } do
    ExGram.Test.push_update(bot, guest_update())

    assert FakeTelegram.answer_guest_queries(telegram) == [
             {"guest-bot-query", "Transcribiendo…"}
           ]

    assert [job] = FakeQueue.enqueued(queue)
    assert job.guest_query_id == "guest-bot-query"
    assert job.inline_message_id == "inline-bot-1"
    assert job.requested_by == @admin
    assert job.file_id == "guest-voice-file"
    assert job.chat_id == -777
    assert FakeTelegram.sent_html(telegram) == []
    assert FakeTelegram.reactions(telegram) == []
  end

  test "a guest reply to an audio document is dispatched too", %{
    bot_name: bot,
    telegram: telegram,
    queue: queue
  } do
    update = guest_update()

    document = %Document{
      file_id: "guest-doc-file",
      file_unique_id: "guest-doc-unique",
      file_name: "recording.mp3",
      mime_type: "audio/mpeg",
      file_size: 2_000
    }

    guest = update.guest_message

    reply = %{
      guest.reply_to_message
      | voice: nil,
        document: document
    }

    update = %{update | guest_message: %{guest | reply_to_message: reply}}

    ExGram.Test.push_update(bot, update)

    assert [job] = FakeQueue.enqueued(queue)
    assert job.kind == "document"
    assert job.file_id == "guest-doc-file"
    assert job.guest_query_id == "guest-bot-query"
    assert job.inline_message_id == "inline-bot-1"
    assert job.requested_by == @admin
    assert FakeTelegram.sent_html(telegram) == []
  end
end
