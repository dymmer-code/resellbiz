defmodule Resellbiz.Domain do
  @moduledoc """
  The `Resellbiz.Domain` module is responsible for interacting with the
  Resellbiz API to check the status of a domain, register a domain,
  transfer a domain, delete a domain, and retrieve the price of a domain.
  """
  require Logger
  alias Resellbiz.Domain.Action
  alias Resellbiz.Domain.Check
  alias Resellbiz.Domain.Info
  alias Resellbiz.Domain.Register
  alias Resellbiz.Domain.Renew
  alias Resellbiz.Domain.Restore
  alias Resellbiz.Domain.Transfer
  alias Resellbiz.Product.Cache, as: ProductCache

  @default_no_of_records 25

  defp client, do: Resellbiz.Client.new("/api/domains")

  defp get(uri, opts), do: Req.get(client(), request_opts(uri, opts))

  defp post(uri, body, opts),
    do: Req.post(client(), Keyword.put(request_opts(uri, opts), :body, body))

  # Every call site in this module passes its extra query params as `query:`
  # (the Tesla-era name) -- translated here to Req's `params:` option so none
  # of them needed to change when this module moved off Tesla.
  defp request_opts(uri, opts) do
    {query, opts} = Keyword.pop(opts, :query, [])
    Keyword.merge(opts, url: uri, params: query)
  end

  defp domain_to_query(domain) do
    [basename, tld] = String.split(domain, ".", parts: 2)
    ["domain-name": basename, tlds: tld]
  end

  @doc """
  Retrieve the status of a domain. The status could be one of the following:

  - `:available` if the domain is available for registration.
  - `:registered_through_us` if the domain is registered through but belongs
    to another user.
  - `:registered_through_others` if the domain is registered through another
    registrar.
  - `:unknown` if the status of the domain is unknown. This could happen if
    the service is unable to connect to the TLDs to determine the status of
    the domain.
  """
  def domain_status(domain) when is_binary(domain) do
    domain
    |> domain_to_query()
    |> domain_status()
  end

  def domain_status(domain_query) when is_list(domain_query),
    do: fetch_status("/available.json", domain_query)

  # Req keeps only one value for each name in `params`, so the TLDs (the name
  # is repeated, one for each) go in the query string of the URI.
  defp fetch_status(uri, query) do
    case get(uri, query: query) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) -> checks(body)
      {:ok, %Req.Response{status: status, body: body}} -> {:error, {status, body}}
      {:error, _} = error -> error
    end
  end

  # The body of a check is a map of domain => status. Anything else (an error
  # of the API in a successful response) is returned as an error.
  defp checks(body) do
    if Enum.all?(body, fn {_domain, value} -> is_map(value) end) do
      body
      |> Enum.map(fn {key, value} -> Map.put(value, "domain", key) end)
      |> Enum.map(&Check.normalize/1)
    else
      {:error, body}
    end
  end

  @doc """
  Retrieve the status of a name in several TLDs with one call (`available.json`
  takes a `domain-name` and many `tlds`), instead of one call per TLD. The API
  asks for a reasonable use, so this is the way to offer a name under many
  extensions. Returns the list of `Resellbiz.Domain.Check` (one for each
  `name.tld`), or `{:error, reason}`.

      Resellbiz.Domain.domain_status("example", ["com", "net", "org"])
  """
  def domain_status(basename, tlds) when is_binary(basename) and is_list(tlds) do
    tlds_query = URI.encode_query(Enum.map(tlds, &{"tlds", &1}))
    fetch_status("/available.json?" <> tlds_query, "domain-name": basename)
  end

  @doc """
  Returns a list of Aftermarket Premium domain names based on the specified keyword.
  This method only returns names available on the secondary market, and not those
  premium names that are offered directly by any Registry for new registration.

  Parameters:
  - `key-word` (required): word or phrase (without spaces) for which premium search
    is requested.
  - `tlds` (required): domain name extensions (TLDs) you want to search in.
  - `price-high`: max price for which domain names must be suggested.
  - `price-low`: min price for which domain names must be suggested.
  - `no-of-results`: number of results to be returned.
  """
  def search_premium(query) when is_list(query) do
    case get("/premium/available.json", query: query) do
      {:ok, response} ->
        Map.new(response.body, fn {domain, value} ->
          {domain, Decimal.new(value)}
        end)

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Check if a domain is available for registration.
  """
  def available?(domain) when is_binary(domain) do
    case domain_status(domain) do
      [%Check{domain: ^domain, status: :available} = response] ->
        Logger.debug("response (ok) => #{inspect(response)}")
        true

      [%Check{domain: ^domain} = response] ->
        Logger.debug("response (ok) => #{inspect(response)}")
        false

      {:error, _} = error ->
        Logger.debug("response (error) => #{inspect(error)}")
        false
    end
  end

  @doc """
  Perform the transfer of a domain. It requires the following parameters:

  - `domain_name` is the name of the domain to be transferred.
  - `authcode` is the code needed for most of the domains to be transferred.
  - `years` is the number of years we add for domain transfer.
  - `ns` is the list of name servers to use.
  - `contacts` is the list of contacts to be in use as owner, admin, tech,
    and billing.
  - `opts` accepts `purchase_privacy: true` to buy WHOIS Privacy
    Protection together with the transfer.
  """
  def transfer(domain_name, authcode, ns, contacts, opts \\ [])

  def transfer(_domain_name, _authcode, _ns, contacts, _opts)
      when not is_list(contacts) or length(contacts) != 4 do
    {:error, :invalid_contacts}
  end

  def transfer(domain_name, authcode, ns, [owner, admin, tech, billing] = _contacts, opts) do
    with [_base_domain, tld] <- String.split(domain_name, ".", parts: 2),
         {:ok, details} <- ProductCache.get_details_by_tld(tld) do
      %{
        name: domain_name,
        authcode: authcode,
        ns: ns,
        customer_id: Application.get_env(:resellbiz, :customer_id),
        owner_contact_id: owner,
        admin_contact_id: admin,
        tech_contact_id: tech,
        billing_contact_id: billing,
        purchase_privacy?: Keyword.get(opts, :purchase_privacy, false)
      }
      |> Transfer.changeset(details)
      |> case do
        {:ok, query_params} ->
          do_transfer(query_params)

        {:error, _} = error ->
          error
      end
    else
      _ -> {:error, :invalid_domain_name}
    end
  end

  defp do_transfer(query_params) do
    case post("/transfer.json", "", query: query_params) do
      {:ok, %_{status: 200, body: %{"actionstatus" => _}} = response} ->
        {:ok, Action.normalize(response.body)}

      {:ok, %_{body: %{"status" => "ERROR", "message" => message}}} ->
        {:error, message}

      {:ok, %_{body: %{"status" => "error", "error" => message}}} ->
        {:error, message}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Lock the domain for ensuring it's not been able to be transferred
  or theft.
  """
  def lock(domain_name) when is_binary(domain_name) do
    with {:ok, order_id} <- get_order_id_by_domain(domain_name) do
      lock(order_id)
    end
  end

  def lock(order_id) when is_integer(order_id) do
    do_lock("order-id": order_id)
  end

  defp do_lock(query_params) when is_list(query_params) do
    case post("/enable-theft-protection.json", "", query: query_params) do
      {:ok, %_{status: 200, body: %{"eaqid" => _}} = response} ->
        {:ok, Action.normalize(response.body)}

      {:ok, %_{body: %{"status" => "Failed"}}} ->
        {:error, "Domain not found or unknown error happened."}

      {:ok, %_{body: %{"status" => "ERROR", "message" => message}}} ->
        {:error, message}

      {:ok, %_{body: %{"status" => "error", "error" => message}}} ->
        {:error, message}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Unlock the domain to let us transfer it to a new provider.
  """
  def unlock(domain_name) when is_binary(domain_name) do
    with {:ok, order_id} <- get_order_id_by_domain(domain_name) do
      unlock(order_id)
    end
  end

  def unlock(order_id) when is_integer(order_id) do
    do_unlock("order-id": order_id)
  end

  defp do_unlock(query_params) when is_list(query_params) do
    case post("/disable-theft-protection.json", "", query: query_params) do
      {:ok, %_{status: 200, body: %{"eaqid" => _}} = response} ->
        {:ok, Action.normalize(response.body)}

      {:ok, %_{body: %{"status" => "Failed"}}} ->
        {:error, "Domain not found or unknown error happened."}

      {:ok, %_{body: %{"status" => "ERROR", "message" => message}}} ->
        {:error, message}

      {:ok, %_{body: %{"status" => "error", "error" => message}}} ->
        {:error, message}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Enable or disable WHOIS Privacy Protection for the domain. Not supported
  for every TLD -- see `Resellbiz.Product.Details.privacy_protection_allowed?`
  before exposing this to a customer.

  Raises a (possibly zero-priced, depending on the reseller's own price list
  for Privacy Protection on that TLD) invoice every time it's called, per
  https://cp.us2.net/kb/answer/778 -- same as `restore/1` already does, the
  resulting `Resellbiz.Domain.Action` carries `invoice_id`/`selling_price`
  for that invoice.
  """
  def set_privacy(domain_name, enabled, reason \\ "Domain owner request")

  def set_privacy(domain_name, enabled, reason)
      when is_binary(domain_name) and is_boolean(enabled) do
    with {:ok, order_id} <- get_order_id_by_domain(domain_name) do
      set_privacy(order_id, enabled, reason)
    end
  end

  def set_privacy(order_id, enabled, reason)
      when is_integer(order_id) and is_boolean(enabled) do
    do_set_privacy("order-id": order_id, "protect-privacy": enabled, reason: reason)
  end

  defp do_set_privacy(query_params) when is_list(query_params) do
    case post("/modify-privacy-protection.json", "", query: query_params) do
      {:ok, %_{status: 200, body: %{"eaqid" => _}} = response} ->
        {:ok, Action.normalize(response.body)}

      {:ok, %_{body: %{"status" => "Failed"}}} ->
        {:error, "Domain not found or unknown error happened."}

      {:ok, %_{body: %{"status" => "ERROR", "message" => message}}} ->
        {:error, message}

      {:ok, %_{body: %{"status" => "error", "error" => message}}} ->
        {:error, message}

      {:error, _} = error ->
        error
    end
  end

  def modify_ns(domain_name, ns) when is_binary(domain_name) and is_list(ns) do
    with {:ok, order_id} <- get_order_id_by_domain(domain_name) do
      modify_ns(order_id, ns)
    end
  end

  def modify_ns(order_id, ns_list) when is_integer(order_id) and is_list(ns_list) do
    ns = for nserver <- ns_list, do: {:ns, nserver}
    modify_ns([{:"order-id", order_id} | ns])
  end

  defp modify_ns(query_params) do
    case post("/modify-ns.json", "", query: query_params) do
      {:ok, %_{status: 200, body: %{"eaqid" => _}} = response} ->
        {:ok, Action.normalize(response.body)}

      {:ok, %_{body: %{"status" => "ERROR", "message" => message}}} ->
        {:error, message}

      {:ok, %_{body: %{"status" => "error", "error" => message}}} ->
        {:error, message}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Re-points a domain's registrant/admin/tech/billing contacts at new
  contact ids (each already created via `Resellbiz.Contact.add/1`).

  ResellerClub/Resell.biz (the platform this client talks to) doesn't
  support editing a contact's fields in place -- deprecated per ICANN's
  IRTP policy. The documented way to change a domain's contact details is
  this: create a brand new contact record, then re-point the domain's
  order at it via this endpoint. `contacts` must be exactly 4 contact ids,
  in the same [owner, admin, tech, billing] order `register/4` uses --
  the registrant slot is named `reg-contact-id` here (not
  `owner-contact-id` as in `register.json`), a naming quirk of this
  specific endpoint, not a typo.
  """
  def modify_contact(_domain, contacts) when not is_list(contacts) or length(contacts) != 4 do
    {:error, :invalid_contacts}
  end

  def modify_contact(domain_name, contacts) when is_binary(domain_name) do
    with {:ok, order_id} <- get_order_id_by_domain(domain_name) do
      modify_contact(order_id, contacts)
    end
  end

  def modify_contact(order_id, [owner, admin, tech, billing]) when is_integer(order_id) do
    do_modify_contact(
      "order-id": order_id,
      "reg-contact-id": owner,
      "admin-contact-id": admin,
      "tech-contact-id": tech,
      "billing-contact-id": billing
    )
  end

  defp do_modify_contact(query_params) do
    case post("/modify-contact.json", "", query: query_params) do
      {:ok, %_{status: 200, body: %{"eaqid" => _}} = response} ->
        {:ok, Action.normalize(response.body)}

      {:ok, %_{body: %{"status" => "ERROR", "message" => message}}} ->
        {:error, message}

      {:ok, %_{body: %{"status" => "error", "error" => message}}} ->
        {:error, message}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Register a domain. The domain name should be in the format `name.tld`.
  The years should be the number of years the domain should be registered for,
  depending on the TLD the number of the years could be between 1 and 10 or it
  could required 2 or more years as minimum registration period.

  The NS should be a list of nameservers in the format `["ns1.example.com",
  "ns2.example.com"]`. Most of the TLD require at least 2 nameservers.

  The contacts should be a list of 4 contacts in the following order:

  - Owner. The owner of the domain.
  - Admin. The administrative contact for the domain.
  - Tech. The technical contact for the domain.
  - Billing. The contact for billing purposes.

  `opts` accepts `purchase_privacy: true` to buy WHOIS Privacy Protection
  together with the registration.
  """
  def register(name, years, ns, contacts, opts \\ [])

  def register(_name, _years, _ns, contacts, _opts)
      when not is_list(contacts) or length(contacts) != 4 do
    {:error, :invalid_contacts}
  end

  def register(name, years, ns, [owner, admin, tech, billing] = _contacts, opts) do
    with [_base_domain, tld] <- String.split(name, ".", parts: 2),
         {:ok, details} <- ProductCache.get_details_by_tld(tld) do
      %{
        name: name,
        years: years,
        ns: ns,
        customer_id: Application.get_env(:resellbiz, :customer_id),
        owner_contact_id: owner,
        admin_contact_id: admin,
        tech_contact_id: tech,
        billing_contact_id: billing,
        purchase_privacy?: Keyword.get(opts, :purchase_privacy, false)
      }
      |> Register.changeset(details)
      |> case do
        {:ok, query_params} ->
          do_register(query_params)

        {:error, _} = error ->
          error
      end
    else
      _ -> {:error, :invalid_domain_name}
    end
  end

  defp do_register(query_params) do
    case post("/register.json", "", query: query_params) do
      {:ok, %_{status: 200, body: %{"actionstatus" => _}} = response} ->
        {:ok, Action.normalize(response.body)}

      {:ok, %_{body: %{"status" => "ERROR", "message" => message}}} ->
        {:error, message}

      {:ok, %_{body: %{"status" => "error", "error" => message}}} ->
        {:error, message}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Perform the renovation of the domain. It requires the domain_name, the number
  of years, and the expiration date and time for the domain.

  Note that using the `info/1` you can retrieve the `expiration_datetime`.

  `opts` accepts `purchase_privacy: true` to renew WHOIS Privacy Protection
  together with the domain.
  """
  def renew(domain_name, years, expiration_datetime, opts \\ []) when is_binary(domain_name) do
    with [_base_domain, tld] <- String.split(domain_name, ".", parts: 2),
         {:ok, tld_details} <- ProductCache.get_details_by_tld(tld),
         {:ok, order_id} <- get_order_id_by_domain(domain_name) do
      do_renew(order_id, years, expiration_datetime, tld_details, opts)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_domain_name}
    end
  end

  defp do_renew(order_id, years, expiration_datetime, tld_details, opts) do
    params =
      %{
        order_id: order_id,
        years: years,
        expiration_datetime: expiration_datetime,
        purchase_privacy?: Keyword.get(opts, :purchase_privacy, false)
      }

    with {:ok, query_params} <- Renew.changeset(params, tld_details),
         {:ok, %_{status: 200, body: %{"actionstatus" => _}} = response} <-
           post("/renew.json", "", query: query_params) do
      {:ok, Action.normalize(response.body)}
    else
      {:ok, %_{body: %{"status" => "ERROR", "message" => message}}} ->
        {:error, message}

      {:ok, %_{body: %{"status" => "error", "error" => message}}} ->
        {:error, message}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Restore a domain. It could be done to domains in TLDs where this action
  is supported and during the quarantine time.
  """
  def restore(domain_name) do
    with {:ok, order_id} <- get_order_id_by_domain(domain_name),
         {:ok, query_params} <- Restore.changeset(%{order_id: order_id}),
         {:ok, %_{status: 200, body: %{"actionstatus" => _}} = response} <-
           post("/restore.json", "", query: query_params) do
      {:ok, Action.normalize(response.body)}
    else
      {:ok, %_{body: %{"status" => "ERROR", "message" => message}}} ->
        {:error, message}

      {:ok, %_{body: %{"status" => "error", "error" => message}}} ->
        {:error, message}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Search domains registered or transferred by the reseller. The search results
  are paginated and the default number of records per page is 25. The page
  number is 0-based.

  The possible query parameters are:

  - `no-of-records`. The number of records per page.
  - `page-no`. The page number to retrieve.
  - `order-by`. The field to order the results by. The possible values are:
    - `orderid` (default)
    - `endtime` the expiry date of the product (domain mainly).
    - `timestamp` the date the product was updated.
    - `entitytypeid` the type of the product.
    - `creationtime` the date the product was created.
    - `creationdt` the date and time when the product was created.
  - `order-id`. A list of order IDs to list the details of.
  - `reseller-id`. A list of reseller IDs for retrieving products of them.
  - `customer-id`. A list of customer IDs for retrieving products of them.
  - `show-child-orders`. A boolean value to show child orders.
  - `product-key`. A list of product keys to list the details of.
  - `status`. A list of statuses to filter the results by. The possible values
    are:
    - `InActive`
    - `Active`
    - `Suspended`
    - `Pending Deleted Restorable`
    - `Deleted` - to be used for searching orders deleted in the last 30 days.
    - `Archived` - to be used for searching orders deleted more than
      30 days ago.
    - `Pending Verification` - to be used for searching orders which the
      registrant contact email address verification is pending.
    - `Failed Verification` - to be used for searching orders which has been
      deactivated due to non-verification of the registrant contact email
      address.
  - `domain-name`. The domain name to search for.
  - `privacy-enabled`. Filter the results by the privacy status of the domain.
    The possible values are:
    - `true`
    - `false`
    - `na` (not allowed)
  - `creation-data-start`. The start date to filter the results by the creation
    date.
  - `creation-data-end`. The end date to filter the results by the creation
    date.
  - `expiry-date-start`. The start date to filter the results by the expiry
    date.
  - `expiry-date-end`. The end date to filter the results by the expiry date.
  """
  def search(query_params \\ []) when is_list(query_params) do
    query_params =
      query_params
      |> Keyword.put_new(:"no-of-records", @default_no_of_records)
      |> Keyword.put_new(:"page-no", 0)

    case get("/search.json", query: query_params) do
      {:ok, response} -> response.body
      {:error, _} = error -> error
    end
  end

  @doc """
  Get the order ID for a domain. The order ID is the entity ID returned by the
  `register` function.
  """
  def get_order_id_by_domain(domain_name) do
    case get("/orderid.json", query: ["domain-name": domain_name]) do
      {:ok, %_{status: 200, body: order_id}} when is_integer(order_id) ->
        {:ok, order_id}

      {:ok, %_{body: %{"status" => "ERROR", "message" => message}}} ->
        {:error, message}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  The information retrieved could be consulted in `Resellbiz.Domain.Info`.
  The possible options are the following ones:

  - `All` retrieve all of the options.
  - `OrderDetails` it gets only the information relative to the domain.
  - `ContactIds` it gets only the information about the contacts.
  - `RegistrantContactDetails` only the information related to the owner.
  - `AdminContactDetails` only the information related to the admin.
  - `TechContactDetails` only the information related to the tech contact.
  - `BillingContactDetails` only the information related to the billing contact.
  - `NsDetails` retrieve information about the name servers.
  - `DomainStatus` retrieve only the domain status.
  - `DNSSECDetails` only the information about DNSSEC.
  """
  def info(domain_name, options \\ "All") when is_binary(domain_name) and is_binary(options) do
    case get("/details-by-name.json", query: ["domain-name": domain_name, options: options]) do
      {:ok, %_{status: 200, body: info}} -> {:ok, Info.normalize(info)}
      {:ok, %_{body: error}} -> {:error, error["message"]}
      {:error, _} = error -> error
    end
  end

  @doc """
  Delete a registered domain. The order_id is the entity ID returned by the
  `register` function. If you need an order_id for a domain, you can use the
  `get_order_id_by_domain` function.
  """
  def delete(domain_name) when is_binary(domain_name) do
    with {:ok, order_id} <- get_order_id_by_domain(domain_name) do
      delete(order_id)
    end
  end

  def delete(order_id) when is_integer(order_id) do
    case post("/delete.json", "", query: ["order-id": order_id]) do
      {:ok, %_{status: 200, body: %{"eaqid" => _}} = response} ->
        {:ok, Action.normalize(response.body)}

      {:ok, %_{body: %{"status" => "ERROR", "message" => message}}} ->
        {:error, message}

      {:ok, %_{body: %{"status" => "error", "error" => message}}} ->
        {:error, message}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Cancel the transfer of a domain. It is possible to be done if the
  transfer is still pending.
  """
  def cancel_transfer(domain_name) when is_binary(domain_name) do
    with {:ok, order_id} <- get_order_id_by_domain(domain_name) do
      cancel_transfer(order_id)
    end
  end

  def cancel_transfer(order_id) when is_integer(order_id) do
    case post("/cancel-transfer.json", "", query: ["order-id": order_id]) do
      {:ok, %_{status: 200, body: "Success"}} ->
        :ok

      {:ok, %_{body: %{"status" => "ERROR", "message" => message}}} ->
        {:error, message}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  When a transfer is requesting a valid authcode it's possible to continue
  the transfer for certain domains so, we can use this function for providing
  to a transfer process the correct authcode.
  """
  def submit_authcode(domain_name, authcode) when is_binary(domain_name) do
    with {:ok, order_id} <- get_order_id_by_domain(domain_name) do
      submit_authcode(order_id, authcode)
    end
  end

  def submit_authcode(order_id, authcode) when is_integer(order_id) do
    submit_authcode("order-id": order_id, "auth-code": authcode)
  end

  defp submit_authcode(query_params) when is_list(query_params) do
    case post("/transfer/submit-auth-code.json", "", query: query_params) do
      {:ok, %_{status: 200, body: "Success"}} ->
        :ok

      {:ok, %_{body: %{"Error" => message}}} ->
        {:error, message}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Check if the transfer is still valid. We can check a pending transfer
  to get the information about if the transfer is valid.
  """
  def transfer_valid?(domain_name) when is_binary(domain_name) do
    case get("/validate-transfer.json", query: ["domain-name": domain_name]) do
      {:ok, %_{status: 200, body: result}} when is_boolean(result) ->
        result

      {:ok, %_{body: %{"status" => "ERROR", "message" => message}}} ->
        Logger.error("transfer isn't placed: #{inspect(message)}")
        false

      {:error, reason} ->
        Logger.error("cannot validate transfer for #{domain_name}: #{inspect(reason)}")
        false
    end
  end
end
