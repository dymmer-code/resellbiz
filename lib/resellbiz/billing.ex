defmodule Resellbiz.Billing do
  @moduledoc """
  The funds of the reseller account, which is where the registrations and renewals are charged to.
  """

  defp client, do: Resellbiz.Client.new("/api/billing")

  @doc """
  The available and the locked balance of the reseller account (`reseller-id` is the one that authenticates), in the
  selling currency of the account.

  The customer balance (`customer-balance.json`) is a different thing: the account of a customer of the reseller, which
  does not hold the funds that pay the registrar.
  """
  @spec reseller_balance() ::
          {:ok, %{currency: String.t(), available: Decimal.t(), locked: Decimal.t()}}
          | {:error, term()}
  def reseller_balance do
    reseller_id = Application.get_env(:resellbiz, :reseller_id)

    case Req.get(client(), url: "/reseller-balance.json", params: ["reseller-id": reseller_id]) do
      {:ok, %{status: 200, body: body}} -> normalize(body)
      {:ok, response} -> {:error, {:http_status, response.status}}
      {:error, _} = error -> error
    end
  end

  defp normalize(%{"status" => "ERROR"} = body),
    do: {:error, Map.get(body, "message", "unknown error")}

  defp normalize(%{
         "sellingcurrencybalance" => available,
         "sellingcurrencylockedbalance" => locked,
         "sellingcurrencysymbol" => currency
       })
       when is_binary(currency) do
    with {:ok, available} <- to_decimal(available),
         {:ok, locked} <- to_decimal(locked) do
      {:ok, %{currency: currency, available: available, locked: locked}}
    end
  end

  defp normalize(body), do: {:error, {:unexpected_answer, body}}

  defp to_decimal(value) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> {:ok, decimal}
      _ -> {:error, {:invalid_amount, value}}
    end
  end

  defp to_decimal(value) when is_integer(value), do: {:ok, Decimal.new(value)}
  defp to_decimal(value) when is_float(value), do: {:ok, Decimal.from_float(value)}
  defp to_decimal(value), do: {:error, {:invalid_amount, value}}
end
