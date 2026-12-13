defmodule Resellbiz.ActionTest do
  use Resellbiz.Case

  alias Resellbiz.Action
  alias Resellbiz.Domain.Action, as: DomainAction

  @order_id 127_974_137
  @current "/api/actions/search-current.json"
  @archived "/api/actions/search-archived.json"

  # What the API answers: numbers and dates come as strings (epoch seconds).
  defp action_item(eaqid, type, status, added) do
    %{
      "eaqid" => "#{eaqid}",
      "entityid" => "#{@order_id}",
      "entitytypeid" => "3",
      "actiontype" => type,
      "actiontypedesc" => "#{type} of the domain",
      "actionstatus" => status,
      "actionstatusdesc" => "#{status} description",
      "actionadded" => "#{added}",
      "actionstarted" => "#{added}",
      "actioncompleted" => "#{added + 2}",
      "priority" => "1"
    }
  end

  defp listing(items) do
    items
    |> Enum.with_index(1)
    |> Map.new(fn {item, index} -> {"#{index}", item} end)
    |> Map.merge(%{"recsonpage" => "#{length(items)}", "recsindb" => "#{length(items)}"})
  end

  defp no_record(conn),
    do: response(conn, 500, %{"status" => "ERROR", "message" => "No record found"})

  test "search reads the actions of an order with their dates and numbers" do
    stub(fn
      %{request_path: @current} = conn ->
        response(conn, 200, listing([action_item(15, "RenewDomain", "Success", 1_797_176_992)]))

      %{request_path: @archived} = conn ->
        no_record(conn)
    end)

    assert {:ok, [%DomainAction{} = action]} = Action.search(@order_id)
    assert action.eaqid == 15
    assert action.entity_id == @order_id
    assert action.action_type == :renew_domain
    assert action.action_status == :success
    assert action.added_at == ~U[2026-12-13 15:49:52Z]
    assert action.completed_at == ~U[2026-12-13 15:49:54Z]
  end

  test "search sends the order and the filters it was given" do
    test_pid = self()

    stub(fn conn ->
      send(test_pid, {:query, conn.request_path, conn.query_params})
      no_record(conn)
    end)

    assert {:ok, []} = Action.search(@order_id, type: :renew_domain, status: :pending)

    for path <- [@current, @archived] do
      assert_received {:query, ^path, query}
      assert query["order-id"] == "#{@order_id}"
      assert query["action-type"] == "RenewDomain"
      assert query["action-status"] == "Pending"
    end
  end

  test "an answer of 'No record found' is an empty list and is not retried" do
    test_pid = self()

    stub(fn conn ->
      send(test_pid, :asked)
      no_record(conn)
    end)

    assert {:ok, []} = Action.search(@order_id)
    assert_received :asked
    assert_received :asked
    refute_received :asked
  end

  test "search joins the current and the archived actions, newest first" do
    stub(fn
      %{request_path: @current} = conn ->
        response(conn, 200, listing([action_item(20, "RenewDomain", "Pending", 1_797_300_000)]))

      %{request_path: @archived} = conn ->
        response(conn, 200, listing([action_item(10, "AddNewDomain", "Success", 1_797_000_000)]))
    end)

    assert {:ok, [newest, oldest]} = Action.search(@order_id)
    assert {newest.eaqid, oldest.eaqid} == {20, 10}
  end

  test "an action that is in both lists is returned once" do
    both = listing([action_item(20, "RenewDomain", "Success", 1_797_300_000)])
    stub(fn conn -> response(conn, 200, both) end)

    assert {:ok, [%DomainAction{eaqid: 20}]} = Action.search(@order_id)
  end

  test "since leaves out what was added before that moment" do
    stub(fn
      %{request_path: @current} = conn ->
        response(
          conn,
          200,
          listing([
            action_item(20, "RenewDomain", "Success", 1_797_300_000),
            action_item(10, "RenewDomain", "Success", 1_797_000_000)
          ])
        )

      %{request_path: @archived} = conn ->
        no_record(conn)
    end)

    assert {:ok, [%DomainAction{eaqid: 20}]} =
             Action.search(@order_id, since: ~U[2026-12-15 00:00:00Z])
  end

  test "another kind of error is returned as it is" do
    stub(fn conn -> response(conn, 200, %{"status" => "ERROR", "message" => "Invalid order"}) end)
    assert {:error, "Invalid order"} = Action.search(@order_id)
  end
end
