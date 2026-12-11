defmodule Rollbax.ClientFailingRequestTest do
  use ExUnit.RollbaxCase

  alias Rollbax.Client

  # An endpoint hackney cannot even parse makes the request raise inside the task.
  setup_all do
    {:ok, pid} = start_rollbax_client("token1", "test", %{}, nil)
    on_exit(fn -> ensure_rollbax_client_down(pid) end)
  end

  test "a request that raises is reported as a connection error, without a crash report" do
    handler_id = :"collector_#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :logger.add_handler(handler_id, __MODULE__.Collector, %{config: %{pid: test_pid}})

    on_exit(fn -> :logger.remove_handler(handler_id) end)

    log =
      capture_log(fn ->
        :ok = Client.emit(:error, System.system_time(:second), %{"message" => %{}}, %{}, %{})
        Process.sleep(300)
      end)

    assert log =~ "(Rollbax) connection error: {:request_failed, "

    # The task did not crash: no error report was produced for it.
    refute_received {:crash_report, _}
    assert Process.alive?(Process.whereis(Client))
  end

  defmodule Collector do
    @moduledoc false

    # Forwards logged crash reports (the `error_logger` style ones) to the test process.
    def log(%{msg: {:report, %{label: {:proc_lib, :crash}} = report}}, %{config: %{pid: pid}}),
      do: send(pid, {:crash_report, report})

    def log(_event, _config), do: :ok
  end
end
