defmodule Resellbiz.Action do
  @moduledoc """
  The actions the registrar carries out on an order (registration, renewal,
  restoration, transfer...). Every request that changes a domain opens one, and the
  list tells whether a request that got no answer (a timeout) reached the registrar,
  and whether it is still pending.

  An action that has just finished is in the current list and moves to the archived
  one later, so `search/2` asks both (an action may be in both for a while and is
  returned once).
  """
  alias Resellbiz.Domain.Action
  alias Resellbiz.EctoHelpers

  @records 50
  @no_record "No record found"

  defp client, do: Resellbiz.Client.new("/api/actions")

  @doc """
  Lists the actions of the order `order_id`, newest first.

  Options:

  - `:type` keeps one kind of action (`:renew_domain`, `:add_new_domain`...).
  - `:status` keeps one status (`:pending`, `:success`, `:failed`...).
  - `:since` keeps what was added at that `DateTime` or later.

  It looks at the last #{@records} actions of each list. An order without any gives an
  empty list, not an error.
  """
  @spec search(integer(), keyword()) :: {:ok, [Action.t()]} | {:error, term()}
  def search(order_id, opts \\ []) when is_integer(order_id) do
    params = query(order_id, opts)

    with {:ok, current} <- fetch("/search-current.json", params),
         {:ok, archived} <- fetch("/search-archived.json", params) do
      actions =
        (current ++ archived)
        |> Enum.uniq_by(& &1.eaqid)
        |> since(Keyword.get(opts, :since))
        |> Enum.sort_by(&DateTime.to_unix(&1.added_at), :desc)

      {:ok, actions}
    end
  end

  defp query(order_id, opts) do
    [
      "order-id": order_id,
      "no-of-records": @records,
      "page-no": 1
    ]
    |> put_filter(:"action-type", :action_type, Keyword.get(opts, :type))
    |> put_filter(:"action-status", :action_status, Keyword.get(opts, :status))
  end

  defp put_filter(params, _name, _field, nil), do: params

  defp put_filter(params, name, field, value) do
    Keyword.put(params, name, Action |> Ecto.Enum.mappings(field) |> Keyword.fetch!(value))
  end

  defp since(actions, nil), do: actions

  defp since(actions, %DateTime{} = moment),
    do: Enum.filter(actions, &(DateTime.compare(&1.added_at, moment) != :lt))

  # No retries: "No record found" comes as an error status and the answer would
  # not change.
  defp fetch(uri, params) do
    case Req.get(client(), url: uri, params: params, retry: false) do
      {:ok, %{body: %{"status" => "ERROR", "message" => @no_record}}} -> {:ok, []}
      {:ok, %{body: %{"status" => "ERROR", "message" => message}}} -> {:error, message}
      {:ok, %{status: 200, body: body}} when is_map(body) -> {:ok, actions(body)}
      {:ok, %{status: status}} -> {:error, {:unexpected_status, status}}
      {:error, _reason} = error -> error
    end
  end

  defp actions(body) do
    for {_position, item} <- body, is_map(item), do: cast(item)
  end

  # The numbers and the dates (epoch seconds) of this answer come as strings.
  defp cast(item) do
    item
    |> Map.new(fn
      {key, value} when key in ~w[eaqid entityid] ->
        {key, to_integer(value)}

      {key, value} when key in ~w[actionadded actionstarted actioncompleted] ->
        {key, to_datetime(value)}

      pair ->
        pair
    end)
    |> then(&EctoHelpers.drop_unknown_enum_values(Action, &1))
    |> Action.normalize()
  end

  defp to_integer(value) when is_binary(value), do: value |> String.to_integer()
  defp to_integer(value), do: value

  defp to_datetime(value) when is_binary(value),
    do: value |> String.to_integer() |> DateTime.from_unix!()

  defp to_datetime(value), do: value
end
