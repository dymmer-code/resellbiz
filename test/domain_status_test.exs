defmodule Resellbiz.DomainStatusTest do
  use Resellbiz.Case

  alias Resellbiz.Domain
  alias Resellbiz.Domain.Check

  test "a name is checked in many TLDs with only one call" do
    test = self()

    stub(fn conn ->
      assert {"GET", "/api/domains/available.json"} = {conn.method, conn.request_path}
      send(test, {:query, conn.query_string})

      response(conn, 200, %{
        "example.com" => %{"status" => "regthroughothers", "classkey" => "domcno"},
        "example.net" => %{"status" => "available", "classkey" => "dotnet"},
        "example.org" => %{"status" => "unknown", "classkey" => "domorg"}
      })
    end)

    assert [%Check{} | _] = checks = Domain.domain_status("example", ["com", "net", "org"])

    assert Enum.sort_by(checks, & &1.domain) |> Enum.map(&{&1.domain, &1.status}) == [
             {"example.com", :registered_through_others},
             {"example.net", :available},
             {"example.org", :unknown}
           ]

    assert_received {:query, query}
    assert %{"domain-name" => "example"} = URI.decode_query(query)

    assert query
           |> String.split("&")
           |> Enum.filter(&String.starts_with?(&1, "tlds="))
           |> Enum.sort() ==
             ["tlds=com", "tlds=net", "tlds=org"]

    refute_received {:query, _}
  end

  test "a failure comes back as an error" do
    # Without retries, so the test does not wait for them.
    Application.put_env(:resellbiz, :req_options, plug: {Req.Test, Resellbiz.Case}, retry: false)
    stub(fn conn -> response(conn, 500, %{"message" => "boom"}) end)

    assert {:error, _} =
             Domain.domain_status("example", ["com"])
             |> then(&if is_list(&1), do: {:error, &1}, else: &1)
  end
end
