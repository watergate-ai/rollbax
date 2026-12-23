defmodule Rollbax.Client do
  @moduledoc false

  # This GenServer keeps a pre-built bare-bones version of an exception (a
  # "draft") to be reported to Rollbar, which is then filled with the data
  # related to each specific exception when such exception is being
  # reported. This GenServer also owns the Rollbar API conversation, but the
  # requests themselves run in short-lived tasks: hackney connects and sends
  # synchronously in the calling process, which would otherwise block this
  # GenServer for the connect/checkout timeout whenever the API is slow or down.

  use GenServer

  require Logger

  alias Rollbax.Item

  @name __MODULE__
  @hackney_pool __MODULE__
  @headers [{"content-type", "application/json"}]

  # Requests in flight at once. Reports beyond that are dropped, so an error storm during an
  # outage cannot grow memory without bound.
  @max_in_flight 200

  # A task gives up on a response that has not completed within this time.
  @response_timeout 30_000

  ## GenServer state

  defstruct [
    :draft,
    :url,
    :enabled,
    :hackney_opts,
    :task_supervisor,
    dropped: 0,
    rate_limited?: false
  ]

  ## Public API

  def start_link(config) do
    state = %__MODULE__{
      draft: Item.draft(config[:access_token], config[:environment], config[:custom]),
      url: config[:api_endpoint],
      enabled: config[:enabled],
      hackney_opts: build_hackney_opts(config)
    }

    GenServer.start_link(__MODULE__, state, name: @name)
  end

  defp build_hackney_opts(config) do
    hackney_extra_opts =
      if proxy = config[:proxy] do
        [proxy: proxy]
      else
        []
      end

    [:async, pool: @hackney_pool] ++ hackney_extra_opts
  end

  def emit(level, timestamp, body, custom, occurrence_data)
      when is_atom(level) and is_integer(timestamp) and timestamp > 0 and is_map(body) and
             is_map(custom) and is_map(occurrence_data) do
    if pid = Process.whereis(@name) do
      event = {Atom.to_string(level), timestamp, body, custom, occurrence_data}
      GenServer.cast(pid, {:emit, event})
    else
      Logger.warn(
        "(Rollbax) Trying to report an exception but the :rollbax application has not been started",
        rollbax: false
      )
    end
  end

  ## GenServer callbacks

  def init(state) do
    Logger.metadata(rollbax: false)
    :ok = :hackney_pool.start_pool(@hackney_pool, max_connections: 20)
    {:ok, task_supervisor} = Task.Supervisor.start_link(max_children: @max_in_flight)
    {:ok, %{state | task_supervisor: task_supervisor}}
  end

  def terminate(_reason, _state) do
    :ok = :hackney_pool.stop_pool(@hackney_pool)
  end

  def handle_cast({:emit, _event}, %{rate_limited?: true} = state) do
    Logger.info("(Rollbax) ignored report due to rate limiting")
    {:noreply, state}
  end

  def handle_cast({:emit, _event}, %{enabled: false} = state) do
    {:noreply, state}
  end

  def handle_cast({:emit, event}, %{enabled: :log} = state) do
    Logger.info(["(Rollbax) registered report.\n", event_to_chardata(event)])
    {:noreply, state}
  end

  def handle_cast({:emit, event}, %{enabled: true} = state) do
    case compose_json(state.draft, event) do
      {:ok, payload} ->
        {:noreply, send_report(state, payload)}

      {:error, exception} ->
        # Only the kind of failure and of report: the report itself carries application data.
        {level, _timestamp, body, _custom, _occurrence_data} = event

        Logger.error(
          "(Rollbax) failed to encode report " <>
            "(#{inspect(exception.__struct__)}, level: #{level}, body keys: #{body_keys(body)})"
        )

        {:noreply, state}
    end
  end

  def handle_info({:report_result, result}, state) do
    {:noreply, handle_report_result(result, state)}
  end

  def handle_info(:lift_rate_limiting, state) do
    {:noreply, %{state | rate_limited?: false}}
  end

  def handle_info(message, state) do
    Logger.info("(Rollbax) unexpected message: #{inspect(message)}")
    {:noreply, state}
  end

  ## Helper functions

  defp compose_json(draft, event) do
    draft
    |> Item.compose(event)
    |> Jason.encode_to_iodata()
  end

  defp body_keys(body), do: body |> Map.keys() |> Enum.map_join(", ", &to_string/1)

  defp event_to_chardata({level, timestamp, body, custom, occurrence_data}) do
    [
      inspect(body),
      "\nLevel: ",
      level,
      "\nTimestamp: ",
      Integer.to_string(timestamp),
      "\nCustom data: ",
      inspect(custom),
      "\nOccurrence data: ",
      inspect(occurrence_data)
    ]
  end

  defp send_report(state, payload) do
    client = self()

    task = fn -> post_report(client, state.url, payload, state.hackney_opts) end

    case Task.Supervisor.start_child(state.task_supervisor, task) do
      {:ok, _pid} ->
        state

      {:error, :max_children} ->
        dropped = state.dropped + 1

        # Logged on the first drop and then every hundredth, not once per report.
        if dropped == 1 or rem(dropped, 100) == 0 do
          Logger.error("(Rollbax) too many requests in flight, dropped #{dropped} report(s)")
        end

        %{state | dropped: dropped}
    end
  end

  # Runs in a task: the hackney request is owned by the process that makes it, so this process
  # stays alive until the streamed response is complete and then hands the result to the client.
  defp post_report(client, url, payload, hackney_opts) do
    # Like the client itself: whatever this task logs or crashes with must not be reported
    # back through Rollbax.
    Logger.metadata(rollbax: false)

    result =
      case :hackney.post(url, @headers, payload, hackney_opts) do
        {:ok, ref} -> collect_response(ref, {nil, [], []})
        {:error, reason} -> {:error, reason}
      end

    send(client, {:report_result, result})
  rescue
    # A crash here would be a crash report, which Rollbax would try to report again. Only the
    # kind of failure is passed on: the exception can carry the URL or the payload.
    exception -> send(client, {:report_result, {:error, {:request_failed, exception.__struct__}}})
  catch
    kind, _reason -> send(client, {:report_result, {:error, {:request_failed, kind}}})
  end

  defp collect_response(ref, {status, headers, body} = acc) do
    receive do
      {:hackney_response, ^ref, {:status, code, description}} ->
        collect_response(ref, {{code, description}, headers, body})

      {:hackney_response, ^ref, {:headers, new_headers}} ->
        collect_response(ref, {status, new_headers, body})

      {:hackney_response, ^ref, :done} ->
        {:ok, status, headers, IO.iodata_to_binary(Enum.reverse(body))}

      {:hackney_response, ^ref, {:error, reason}} ->
        {:error, reason}

      {:hackney_response, ^ref, chunk} when is_binary(chunk) ->
        collect_response(ref, {status, headers, [chunk | body]})

      {:hackney_response, ^ref, _other} ->
        collect_response(ref, acc)
    after
      @response_timeout ->
        :hackney.close(ref)
        {:error, :timeout}
    end
  end

  defp handle_report_result({:error, reason}, state) do
    Logger.error("(Rollbax) connection error: #{inspect(reason)}")
    state
  end

  defp handle_report_result({:ok, status, headers, body}, state) do
    case status do
      {code, description} when code != 200 ->
        Logger.error("(Rollbax) unexpected API status: #{code}/#{description}")

      _ ->
        :ok
    end

    log_response_body(body)
    Logger.debug("(Rollbax) API headers: #{inspect(headers)}")

    # It is possible that we receive multiple rate limited responses.
    # Ideally, we should schedule rate limit lifting only once.
    with {429, _description} <- status,
         :ok <- schedule_rate_limit_lifting(headers) do
      %{state | rate_limited?: true}
    else
      _other -> state
    end
  end

  defp log_response_body(body) do
    case Jason.decode(body) do
      {:ok, %{"err" => 1, "message" => message}} when is_binary(message) ->
        Logger.error("(Rollbax) API returned an error: #{inspect(message)}")

      {:ok, response} ->
        Logger.debug("(Rollbax) API response: #{inspect(response)}")

      {:error, _} ->
        Logger.error("(Rollbax) API returned malformed JSON: #{inspect(body)}")
    end
  end

  defp schedule_rate_limit_lifting(headers) do
    with {_, remaining_seconds} when remaining_seconds != nil <-
           List.keyfind(headers, "X-Rate-Limit-Remaining-Seconds", 0),
         {remaining_seconds, ""} <- Integer.parse(remaining_seconds) do
      Process.send_after(self(), :lift_rate_limiting, remaining_seconds * 1_000)
      :ok
    else
      _other -> :error
    end
  end
end
