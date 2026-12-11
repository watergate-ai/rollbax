defmodule Rollbax.ClientUnresponsiveTest do
  use ExUnit.RollbaxCase

  alias Rollbax.Client

  # An API that accepts connections and never answers.
  setup_all do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, backlog: 1024, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    acceptor = spawn_link(fn -> accept_forever(listener, []) end)

    {:ok, pid} = start_rollbax_client("token1", "test", %{}, "http://127.0.0.1:#{port}")

    on_exit(fn ->
      ensure_rollbax_client_down(pid)
      Process.unlink(acceptor)
      Process.exit(acceptor, :kill)
      :gen_tcp.close(listener)
    end)
  end

  defp accept_forever(listener, sockets) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} -> accept_forever(listener, [socket | sockets])
      {:error, _} -> :ok
    end
  end

  test "the client keeps serving while requests are stuck, and drops reports beyond its limit" do
    body = %{"message" => %{"body" => "pass"}}

    log =
      capture_log(fn ->
        Enum.each(1..400, fn _ ->
          :ok = Client.emit(:error, System.system_time(:second), body, %{}, %{})
        end)

        # With the request made inside the GenServer, it would be stuck behind the hackney pool.
        {micros, state} = :timer.tc(fn -> :sys.get_state(Client, 2_000) end)

        assert micros < 1_000_000
        assert state.dropped > 0
        assert {:message_queue_len, 0} = Process.info(Process.whereis(Client), :message_queue_len)
      end)

    assert log =~ "(Rollbax) too many requests in flight, dropped 1 report(s)"
  end
end
