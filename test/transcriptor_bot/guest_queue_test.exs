defmodule TranscriptorBot.GuestQueueTest do
  use ExUnit.Case, async: true

  alias TranscriptorBot.{FakeWorker, Queue, Store}

  # Guest Mode reuses the existing global persisted FIFO queue. Guest jobs are
  # ordinary persisted jobs with guest_query_id and inline_message_id attached,
  # so they run in global FIFO order with regular jobs and keep their guest
  # delivery fields across completion.

  setup do
    dir = Path.join(System.tmp_dir!(), "guest_queue_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "db.sqlite3")
    store = start_supervised!({Store, database_path: path})
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, store: store, path: path}
  end

  defp start_queue(store, opts) do
    start_supervised!(
      {Queue,
       Keyword.merge(
         [
           store: store,
           worker: FakeWorker,
           worker_opts: [test: self()],
           retry_delays_ms: [10, 20]
         ],
         opts
       )}
    )
  end

  defp job_attrs(attrs \\ []) do
    Enum.into(attrs, %{
      update_id: System.unique_integer([:positive]),
      chat_id: -100,
      message_id: System.unique_integer([:positive]),
      file_id: "file",
      file_unique_id: "unique",
      kind: "voice",
      mime_type: "audio/ogg",
      file_name: nil,
      requested_by: 500,
      duration_ms: 1_000
    })
  end

  defp eventually(fun, attempts \\ 100) do
    Enum.reduce_while(1..attempts, nil, fn _i, _acc ->
      case fun.() do
        true -> {:halt, true}
        false -> Process.sleep(10) && {:cont, false}
      end
    end)
  end

  test "guest jobs run in the same global FIFO order as regular jobs", %{store: store} do
    queue =
      start_queue(store,
        worker_opts: [test: self(), fun: fn _ -> receive do: (:continue -> :ok) end]
      )

    {:ok, first} = Queue.enqueue(queue, job_attrs())

    {:ok, guest} =
      Queue.enqueue(
        queue,
        job_attrs(
          chat_id: -777,
          guest_query_id: "guest-queued",
          inline_message_id: "inline-queued"
        )
      )

    {:ok, last} = Queue.enqueue(queue, job_attrs())

    assert_receive {:performing, first_id, first_pid}, 500
    assert first_id == first.id
    refute_receive {:performing, _, _}, 100
    send(first_pid, :continue)

    assert_receive {:performing, guest_id, guest_pid}, 500
    assert guest_id == guest.id
    send(guest_pid, :continue)

    assert_receive {:performing, last_id, last_pid}, 500
    assert last_id == last.id
    send(last_pid, :continue)

    assert eventually(fn -> Store.get_job(store, guest.id).status == "completed" end)

    persisted = Store.get_job(store, guest.id)
    assert persisted.guest_query_id == "guest-queued"
    assert persisted.inline_message_id == "inline-queued"
    assert persisted.chat_id == -777
  end

  test "guest jobs keep existing retries and delivery fields across attempts", %{store: store} do
    counter = :counters.new(1, [])
    queue = start_queue(store, worker_opts: [test: self(), fun: retry_fun(counter, 2)])

    {:ok, guest} =
      Queue.enqueue(
        queue,
        job_attrs(
          chat_id: -777,
          guest_query_id: "guest-retry",
          inline_message_id: "inline-retry"
        )
      )

    assert_receive {:performing, _, _}, 500
    assert_receive {:performing, _, _}, 500
    assert_receive {:performing, _, _}, 500

    assert eventually(fn -> Store.get_job(store, guest.id).status == "completed" end)
    persisted = Store.get_job(store, guest.id)
    assert persisted.attempts == 2
    assert persisted.guest_query_id == "guest-retry"
    assert persisted.inline_message_id == "inline-retry"
  end

  test "recovers a running guest job after a queue restart", %{store: store} do
    {:ok, guest} =
      Store.enqueue(
        store,
        job_attrs(
          chat_id: -777,
          guest_query_id: "guest-recover",
          inline_message_id: "inline-recover"
        )
      )

    {:ok, _running} = Store.claim_next(store)

    _queue = start_queue(store, worker_opts: [test: self(), fun: fn _ -> :ok end])

    assert_receive {:performing, guest_id, _}, 500
    assert guest_id == guest.id
    assert eventually(fn -> Store.get_job(store, guest.id).status == "completed" end)

    persisted = Store.get_job(store, guest.id)
    assert persisted.guest_query_id == "guest-recover"
    assert persisted.inline_message_id == "inline-recover"
  end

  test "guest jobs share the global capacity and queue_full persists no extra job", %{
    store: store
  } do
    queue =
      start_queue(store,
        worker_opts: [test: self(), fun: fn _ -> receive do: (:continue -> :ok) end]
      )

    jobs =
      for index <- 1..25 do
        case Queue.enqueue(
               queue,
               job_attrs(
                 update_id: 9_000 + index,
                 chat_id: if(rem(index, 2) == 0, do: -777, else: -100),
                 message_id: index,
                 guest_query_id: "guest-fill-#{index}",
                 inline_message_id: "inline-fill-#{index}"
               )
             ) do
          {:ok, job} -> job
          other -> flunk("unexpected enqueue result #{inspect(other)}")
        end
      end

    assert length(jobs) == 25

    assert {:error, :queue_full} =
             Queue.enqueue(
               queue,
               job_attrs(
                 update_id: 9_100,
                 chat_id: -777,
                 guest_query_id: "guest-overflow",
                 inline_message_id: "inline-overflow"
               )
             )

    assert Store.pending_count(store) == 25
    refute Store.find_guest_job(store, "guest-overflow")

    assert_receive {:performing, _first_id, first_pid}, 500
    send(first_pid, :continue)
  end

  defp retry_fun(counter, failures) do
    fn _job ->
      :counters.add(counter, 1, 1)

      if :counters.get(counter, 1) <= failures do
        {:error, :transient, :retryable}
      else
        :ok
      end
    end
  end
end
