defmodule Resellbiz.ClientTest do
  use Resellbiz.Case

  test "an operation of the registrar may take a while: the wait for the answer is long by default" do
    assert Resellbiz.Client.new("/api/domains").options.receive_timeout >= 60_000
  end

  test "the wait for the answer can be set with the req options" do
    previous = Application.get_env(:resellbiz, :req_options)
    Application.put_env(:resellbiz, :req_options, Keyword.put(previous, :receive_timeout, 1_000))
    on_exit(fn -> Application.put_env(:resellbiz, :req_options, previous) end)

    assert Resellbiz.Client.new("/api/domains").options.receive_timeout == 1_000
  end
end
