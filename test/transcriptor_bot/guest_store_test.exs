defmodule TranscriptorBot.GuestStoreTest do
  use ExUnit.Case, async: true

  alias Exqlite.Sqlite3
  alias TranscriptorBot.Store

  # Guest Mode contract for the persisted job store:
  # - A guest job carries `guest_query_id` and `inline_message_id`.
  # - Guest source deduplication is isolated by `guest_query_id`: it must not
  #   collide with a regular job sharing update_id/chat_id/message_id, and a
  #   redelivered guest query deduplicates even if Telegram changes update_id.
  # - Regular jobs keep deduplicating by update_id.
  # - Both guest fields survive a store restart.
  # - Guest jobs share the global pending capacity; duplicate redelivery at
  #   capacity still returns the existing job instead of `queue_full`.
  # - A pre-Guest-Mode database migrates in place: legacy jobs survive without
  #   guest fields, the old update_id unique index is replaced by isolated
  #   regular/guest indexes, and both kinds coexist with the same update_id.

  setup do
    dir = Path.join(System.tmp_dir!(), "guest_store_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "test.sqlite3")
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, path: path}
  end

  defp start_store(path, opts \\ []) do
    start_supervised!({Store, Keyword.merge([database_path: path, max_pending: 25], opts)})
  end

  defp job_attrs(attrs) do
    Enum.into(attrs, %{
      update_id: System.unique_integer([:positive]),
      chat_id: -100,
      message_id: 10,
      file_id: "voice-file",
      file_unique_id: "voice-unique",
      kind: "voice",
      mime_type: "audio/ogg",
      file_name: nil,
      requested_by: 500,
      duration_ms: 3_000
    })
  end

  defp guest_attrs(attrs) do
    job_attrs(
      Enum.into(attrs, %{
        guest_query_id: "guest-query-1",
        inline_message_id: "inline-message-1"
      })
    )
  end

  test "persists guest identity and inline message id across a restart", %{path: path} do
    store = start_store(path)

    assert {:ok, job} =
             Store.enqueue(
               store,
               guest_attrs(
                 update_id: 701,
                 guest_query_id: "guest-persisted",
                 inline_message_id: "inline-persisted"
               )
             )

    assert job.guest_query_id == "guest-persisted"
    assert job.inline_message_id == "inline-persisted"

    stop_supervised(Store)
    store = start_store(path)

    persisted = Store.get_job(store, job.id)
    assert persisted.guest_query_id == "guest-persisted"
    assert persisted.inline_message_id == "inline-persisted"
    assert persisted.requested_by == 500
    assert persisted.file_id == "voice-file"
  end

  test "isolates guest source dedup from regular jobs sharing update and message ids", %{
    path: path
  } do
    store = start_store(path)

    assert {:ok, regular} =
             Store.enqueue(store, job_attrs(update_id: 4242, chat_id: -100, message_id: 7))

    assert {:ok, guest} =
             Store.enqueue(
               store,
               guest_attrs(
                 update_id: 4242,
                 chat_id: -100,
                 message_id: 7,
                 guest_query_id: "guest-collides",
                 inline_message_id: "inline-guest"
               )
             )

    refute guest.id == regular.id
    assert guest.update_id == 4242
    assert guest.chat_id == -100
    assert guest.message_id == 7
    assert guest.guest_query_id == "guest-collides"
    assert guest.inline_message_id == "inline-guest"
    assert Store.pending_count(store) == 2
  end

  test "deduplicates a redelivered guest query by guest identity even with a new update id", %{
    path: path
  } do
    store = start_store(path)

    assert {:ok, first} =
             Store.enqueue(
               store,
               guest_attrs(
                 update_id: 1001,
                 guest_query_id: "guest-stable",
                 inline_message_id: "inline-first"
               )
             )

    assert {:ok, duplicate} =
             Store.enqueue(
               store,
               guest_attrs(
                 update_id: 1002,
                 guest_query_id: "guest-stable",
                 inline_message_id: "inline-second"
               )
             )

    assert duplicate.id == first.id
    assert duplicate.inline_message_id == "inline-first"
    assert Store.pending_count(store) == 1
  end

  test "different guest queries sharing chat and message ids stay distinct", %{path: path} do
    store = start_store(path)

    assert {:ok, first} =
             Store.enqueue(
               store,
               guest_attrs(
                 update_id: 2001,
                 chat_id: -777,
                 message_id: 9,
                 guest_query_id: "guest-a",
                 inline_message_id: "inline-a"
               )
             )

    assert {:ok, second} =
             Store.enqueue(
               store,
               guest_attrs(
                 update_id: 2002,
                 chat_id: -777,
                 message_id: 9,
                 guest_query_id: "guest-b",
                 inline_message_id: "inline-b"
               )
             )

    refute second.id == first.id
    assert Store.pending_count(store) == 2
  end

  test "regular jobs still deduplicate by update_id", %{path: path} do
    store = start_store(path)

    assert {:ok, first} = Store.enqueue(store, job_attrs(update_id: 3001, file_id: "first"))
    assert {:ok, duplicate} = Store.enqueue(store, job_attrs(update_id: 3001, file_id: "second"))

    assert duplicate.id == first.id
    assert duplicate.file_id == "first"
    assert Store.pending_count(store) == 1
  end

  test "guest jobs share global capacity and duplicate redelivery still succeeds when full", %{
    path: path
  } do
    store = start_store(path, max_pending: 2)

    assert {:ok, guest} =
             Store.enqueue(
               store,
               guest_attrs(
                 update_id: 7101,
                 guest_query_id: "guest-capacity-1",
                 inline_message_id: "inline-capacity-1"
               )
             )

    assert {:ok, _regular} = Store.enqueue(store, job_attrs(update_id: 7102))
    assert Store.pending_count(store) == 2

    assert {:error, :queue_full} =
             Store.enqueue(
               store,
               guest_attrs(
                 update_id: 7103,
                 guest_query_id: "guest-capacity-2",
                 inline_message_id: "inline-capacity-2"
               )
             )

    assert {:ok, duplicate} =
             Store.enqueue(
               store,
               guest_attrs(
                 update_id: 7104,
                 guest_query_id: "guest-capacity-1",
                 inline_message_id: "inline-capacity-changed"
               )
             )

    assert duplicate.id == guest.id
    assert duplicate.inline_message_id == "inline-capacity-1"
    assert Store.pending_count(store) == 2
  end

  test "migrates a pre-Guest-Mode database without losing legacy jobs or deduplication", %{
    path: path
  } do
    create_legacy_database(path)
    store = start_store(path)

    legacy = Store.get_job(store, 1)
    assert legacy.status == "completed"
    assert legacy.update_id == 5000
    assert legacy.file_id == "legacy-file"
    assert legacy.requested_by == 42
    assert legacy.guest_query_id == nil
    assert legacy.inline_message_id == nil

    assert {:ok, guest} =
             Store.enqueue(
               store,
               guest_attrs(
                 update_id: 5000,
                 chat_id: -100,
                 message_id: 8,
                 guest_query_id: "legacy-guest",
                 inline_message_id: "inline-legacy-guest"
               )
             )

    assert guest.id != legacy.id
    assert guest.guest_query_id == "legacy-guest"
    assert guest.inline_message_id == "inline-legacy-guest"
    assert Store.pending_count(store) == 1
    assert Store.find_guest_job(store, "legacy-guest").id == guest.id

    assert {:ok, legacy_duplicate} =
             Store.enqueue(store, job_attrs(update_id: 5000, message_id: 9))

    assert legacy_duplicate.id == legacy.id
    assert legacy_duplicate.file_id == "legacy-file"

    assert {:ok, regular} =
             Store.enqueue(
               store,
               job_attrs(update_id: 5001, chat_id: -200, message_id: 10, file_id: "new-file")
             )

    assert regular.id != guest.id
    assert Store.pending_count(store) == 2

    stop_supervised(Store)
    store = start_store(path)

    persisted = Store.get_job(store, guest.id)
    assert persisted.guest_query_id == "legacy-guest"
    assert persisted.inline_message_id == "inline-legacy-guest"
    assert Store.get_job(store, legacy.id).file_id == "legacy-file"
  end

  defp create_legacy_database(path) do
    {:ok, conn} = Sqlite3.open(path)

    statements = [
      """
      CREATE TABLE jobs (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        update_id INTEGER,
        chat_id INTEGER NOT NULL,
        message_id INTEGER NOT NULL,
        file_id TEXT NOT NULL,
        file_unique_id TEXT,
        kind TEXT NOT NULL,
        mime_type TEXT,
        file_name TEXT,
        requested_by INTEGER NOT NULL,
        duration_ms INTEGER,
        delivered_parts INTEGER NOT NULL DEFAULT 0,
        status TEXT NOT NULL,
        attempts INTEGER NOT NULL DEFAULT 0,
        next_attempt_at INTEGER,
        created_at INTEGER NOT NULL,
        started_at INTEGER,
        finished_at INTEGER,
        error TEXT
      )
      """,
      "CREATE INDEX jobs_status_idx ON jobs (status, id)",
      "CREATE INDEX jobs_next_attempt_idx ON jobs (status, next_attempt_at)",
      "CREATE UNIQUE INDEX jobs_update_id_idx ON jobs (update_id)",
      """
      INSERT INTO jobs
        (update_id, chat_id, message_id, file_id, file_unique_id, kind, mime_type,
         file_name, requested_by, duration_ms, delivered_parts, status, attempts,
         created_at, finished_at)
      VALUES
        (5000, -100, 7, 'legacy-file', 'legacy-unique', 'voice', 'audio/ogg',
         NULL, 42, 1000, 0, 'completed', 0, 100, 100)
      """
    ]

    Enum.each(statements, fn sql ->
      {:ok, statement} = Sqlite3.prepare(conn, sql)
      :done = Sqlite3.step(conn, statement)
      :ok = Sqlite3.release(conn, statement)
    end)

    :ok = Sqlite3.close(conn)
  end
end
