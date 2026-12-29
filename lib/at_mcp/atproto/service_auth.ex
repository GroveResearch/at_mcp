defmodule AtMcp.ATProto.ServiceAuth do
  @moduledoc """
  Opt-in direct application GETs using a fresh, method-bound service token.

  The home session authorizes issuance only. The AppView receives only the
  returned service token, at the fixed endpoint paired with Network's audience.
  Tokens are not persisted or reused. Procedures never enter this module.
  This does not prove that an arbitrary provider permits token issuance.
  """
  alias AtMcp.Effects.Failure
  alias AtMcp.Network
  alias ProtoRune.Session
  alias ProtoRune.XRPC.Query

  def query(session, method, schema, params) do
    query = Query.new(method, from: schema, base_url: Network.appview_url())

    with {:ok, query} <- Query.add_params(query, params) do
      execute(session, query)
    end
  end

  @doc false
  def execute(session, query) do
    with {:ok, body} <- execute_as_sent(session, query),
         do: {:ok, ProtoRune.Case.snakelize_enum(body)}
  end

  @doc false
  # `execute/2`, with every key as the service sent it.
  def execute_as_sent(session, query) do
    query = %{query | base_url: Network.appview_url()}

    labelers = AtMcp.ATProto.accept_labelers(session, query.method, "GET", false)

    with {:ok, token} <- issue(session, query.method) do
      get(
        to_string(query),
        Map.put(labelers, "authorization", "Bearer " <> token),
        :appview
      )
    end
  end

  defp issue(session, method), do: issue_for(session, Network.appview_service(), method)

  @doc """
  A service token from the account's own PDS (`com.atproto.server.getServiceAuth`),
  for `aud` and bound to the method `lxm`, good for 60 seconds. Not kept or
  reused.

  Its claims are checked before anyone gets it: this account's (`iss`), for
  `aud` and `lxm` as asked, and over within #{5} minutes. A server that
  answers with something else, the account's own refresh token or its browser
  sign-in's access token among them, has it refused here
  (`:service_token_not_as_asked`), so it is never sent on. The signature is
  the receiving service's to check.
  """
  def issue_for(session, aud, lxm) do
    url = Path.join(AtMcp.ATProto.base_url(session), "com.atproto.server.getServiceAuth")
    params = %{aud: aud, lxm: lxm, exp: System.system_time(:second) + 60}

    with {:ok, headers, _session} <- Session.authorization_headers(session, "GET", url),
         {:ok, body} <- home_get(session, url, params, headers) do
      case body do
        %{"token" => token} when is_binary(token) ->
          case wrong_claim(token, Session.did(session), aud, lxm) do
            nil ->
              {:ok, token}

            wrong ->
              not_as_asked(
                "Nothing was sent to the service it was for: this account's own server answered with something that isn't the token asked for (#{wrong})."
              )
          end

        _ ->
          not_as_asked(
            "Nothing was sent to the service it was for: this account's own server answered without a service token."
          )
      end
    end
  end

  # How far off a token's end may be: it was asked for 60 seconds, and the two
  # clocks can differ.
  @longest_s 300

  # What isn't as asked for, never with a value of the token's; nil when all is.
  defp wrong_claim(token, did, aud, lxm) do
    with true <- byte_size(token) <= 16_384,
         true <- Regex.match?(~r/\A[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\z/, token),
         [_, payload, _] <- String.split(token, "."),
         {:ok, json} <- Base.url_decode64(payload, padding: false),
         {:ok, %{} = claims} <- Jason.decode(json) do
      cond do
        not is_binary(did) or claims["iss"] != did ->
          "it isn't issued by this account"

        claims["aud"] != aud ->
          "it is for another service"

        claims["lxm"] != lxm ->
          "it isn't bound to this method"

        not is_number(claims["exp"]) or
            claims["exp"] > System.system_time(:second) + @longest_s ->
          "it doesn't end within minutes"

        true ->
          nil
      end
    else
      _ -> "it can't be read as one"
    end
  end

  # An OAuth session's proof must carry the PDS's current DPoP nonce, which
  # the first answer may ask for (`use_dpop_nonce`): proto_rune's client
  # retries once with it, so an OAuth session asks through it.
  defp home_get(%ProtoRune.Atproto.OAuth.Session{} = session, _url, params, _headers) do
    case AtMcp.ATProto.pds_get(session, "com.atproto.server.getServiceAuth", params) do
      {:ok, %{token: token}} -> {:ok, %{"token" => token}}
      {:ok, %{"token" => _} = body} -> {:ok, body}
      {:ok, _other} -> {:ok, %{}}
      {:error, %ProtoRune.XRPC.Error{} = e} -> {:error, oauth_failure(e)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp home_get(_session, url, params, headers),
    do: get(url <> "?" <> URI.encode_query(params), headers)

  defp oauth_failure(%ProtoRune.XRPC.Error{http_status: status} = e) do
    kind =
      cond do
        status == 401 -> :auth_refused
        is_integer(status) and status < 500 -> :refused
        true -> :indeterminate
      end

    Failure.new(kind,
      status: status,
      message: "Home PDS service-token issuance failed: " <> to_string(e.message || e.reason),
      detail: %{service_auth_error: e.reason}
    )
  end

  # XRPC.Client cannot disable redirects per request, and HTTPClient consumes
  # :retry before passing options to Req. Use the existing Req dependency here
  # so neither credential can follow a redirect or trigger an implicit retry.
  defp get(url, headers, destination \\ :home) do
    options = [url: url, headers: headers, redirect: false, retry: false]

    case Req.get(options) do
      {:ok, %{status: 200, body: body}} when is_map(body) ->
        {:ok, body}

      {:ok, %{status: status}} when status in 300..399 ->
        refused("Service-auth routing refused a redirect; no redirected request was sent.")

      {:ok, %{status: status} = response} when status >= 400 ->
        http_failure(response, destination, headers)

      {:ok, _} ->
        refused("Service-auth routing received an invalid response.")

      {:error, error} ->
        {:error, error}
    end
  end

  # Do not use XRPC.Error.from here: proto_rune assumes both error fields are
  # strings, and 0.5.3 interned arbitrary remote error names as atoms. Classify
  # this new boundary finitely; raw error names are bounded private evidence.
  # Use `XRPC.Error.from` once it accepts any JSON value in both fields.
  defp http_failure(response, destination, headers) do
    body = if is_map(response.body), do: response.body, else: %{}
    code = safe_text(body["error"], headers, 256)
    message = safe_text(body["message"], headers, 1024)
    status = response.status

    kind =
      cond do
        destination == :home and
            (status == 401 or code in ["ExpiredToken", "InvalidToken", "TokenRequired"]) ->
          :auth_refused

        status < 500 ->
          :refused

        true ->
          :indeterminate
      end

    context =
      if destination == :home,
        do: "Home PDS service-token issuance failed",
        else: "Direct AppView read failed"

    {:error,
     Failure.new(kind,
       status: status,
       message: context <> if(message, do: ": " <> message, else: "."),
       detail: %{service_auth_error: code}
     )}
  end

  defp safe_text(value, headers, limit) when is_binary(value) do
    # A malformed service may echo the submitted credential in its error.
    redacted =
      Enum.reduce(headers, value, fn {key, credential}, text ->
        if String.downcase(to_string(key)) == "authorization" do
          secret = String.replace_prefix(credential, "Bearer ", "")
          String.replace(text, secret, "[redacted]")
        else
          text
        end
      end)

    String.slice(redacted, 0, limit)
  end

  defp safe_text(_, _, _), do: nil

  defp not_as_asked(message),
    do: {:error, Failure.new(:refused, detail: :service_token_not_as_asked, message: message)}

  defp refused(message), do: {:error, Failure.new(:refused, message: message)}
end
