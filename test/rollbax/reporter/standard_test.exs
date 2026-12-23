defmodule Rollbax.Reporter.StandardTest do
  use ExUnit.Case, async: true

  alias Rollbax.Reporter.Standard

  @format '** Task ~p terminating~n** Started from ~p~n** When function  == ~p~n**      arguments == ~p~n** Reason for termination == ~n** ~p~n'
  @reason {%RuntimeError{message: "oops"}, []}

  defp task_crash(args), do: {self(), @format, args ++ [fn -> :ok end, [], @reason]}

  for tag <- [:error, :error_msg] do
    describe "#{tag} events" do
      test "a task crash is reported with the task as name, arguments in the stated order" do
        starter = spawn(fn -> :ok end)

        assert %Rollbax.Exception{custom: custom} =
                 Standard.handle_event(unquote(tag), task_crash([self(), starter]))

        assert custom["name"] == inspect(self())
        assert custom["started_from"] == inspect(starter)
      end

      test "a task crash is reported the same way when the arguments are [starter, task]" do
        starter = spawn(fn -> :ok end)

        assert %Rollbax.Exception{custom: custom} =
                 Standard.handle_event(unquote(tag), task_crash([starter, self()]))

        assert custom["name"] == inspect(self())
        assert custom["started_from"] == inspect(starter)
      end

      test "a task that started itself is not mixed up" do
        assert %Rollbax.Exception{custom: custom} =
                 Standard.handle_event(unquote(tag), task_crash([self(), self()]))

        assert custom["name"] == inspect(self())
        assert custom["started_from"] == inspect(self())
      end
    end
  end

  test "other event types are skipped" do
    assert Standard.handle_event(:info_report, {self(), :std_info, []}) == :next
  end
end
