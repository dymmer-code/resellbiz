defmodule Resellbiz.BillingTest do
  use Resellbiz.Case

  describe "reseller_balance" do
    test "returns the available and the locked balance of the reseller account" do
      stub(fn conn ->
        assert {conn.method, conn.request_path} == {"GET", "/api/billing/reseller-balance.json"}

        assert conn.query_params == %{
                 "auth-userid" => "12345678",
                 "api-key" => "abcdefg",
                 "reseller-id" => "12345678"
               }

        response(conn, 200, %{
          "sellingcurrencybalance" => 96.99,
          "sellingcurrencylockedbalance" => 1.5,
          "sellingcurrencysymbol" => "EUR"
        })
      end)

      assert {:ok, balance} = Resellbiz.Billing.reseller_balance()
      assert balance.currency == "EUR"
      assert Decimal.equal?(balance.available, Decimal.new("96.99"))
      assert Decimal.equal?(balance.locked, Decimal.new("1.5"))
    end

    test "accepts amounts that the registrar sends as strings" do
      stub(fn conn ->
        response(conn, 200, %{
          "sellingcurrencybalance" => "0.00",
          "sellingcurrencylockedbalance" => "0.00",
          "sellingcurrencysymbol" => "EUR"
        })
      end)

      assert {:ok, %{available: available}} = Resellbiz.Billing.reseller_balance()
      assert Decimal.equal?(available, Decimal.new(0))
    end

    test "returns the message of an error answer" do
      stub(fn conn ->
        response(conn, 200, %{"status" => "ERROR", "message" => "Invalid credentials"})
      end)

      assert {:error, "Invalid credentials"} = Resellbiz.Billing.reseller_balance()
    end

    test "does not raise on an answer it does not know" do
      stub(fn conn -> response(conn, 200, %{"unexpected" => true}) end)

      assert {:error, _} = Resellbiz.Billing.reseller_balance()
    end
  end
end
