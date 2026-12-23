defmodule AtMcp.Test.ServiceToken do
  @moduledoc """
  A service token as a PDS issues one (`com.atproto.server.getServiceAuth`):
  issued by `iss`, for the `aud`, `lxm` and `exp` of the request's `query`.
  `claims` replaces some of them, nil leaving one out. The signature is a stand-in: at_mcp
  leaves it to the service the token is for.
  """
  def issue(iss, query, claims \\ %{}) do
    exp = if e = query["exp"], do: String.to_integer(e), else: System.system_time(:second) + 60

    payload =
      %{"iss" => iss, "aud" => query["aud"], "lxm" => query["lxm"], "exp" => exp}
      |> Map.merge(claims)
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    Enum.map_join([%{"typ" => "JWT", "alg" => "ES256K"}, payload], ".", fn part ->
      part |> Jason.encode!() |> Base.url_encode64(padding: false)
    end) <> ".c2ln"
  end

  @doc "The claims of a token."
  def claims(token) do
    [_, payload, _] = String.split(token, ".")
    payload |> Base.url_decode64!(padding: false) |> Jason.decode!()
  end
end
