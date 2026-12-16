defmodule AtMcp.ServerNotice do
  @moduledoc """
  A notice a server attaches to its answer, read where the answer arrives:
  `AtMcp.HTTPPool` for every request at_mcp makes, and `AtMcp.Spaces.Helper`
  for the Spaces helper's, which hands back the raw values of the headers
  named here (`header_names/0`) and nothing else.

  A server says a route is going away with `Deprecation` (RFC 9745: a
  structured-field date, `@<seconds>`), `Sunset` (RFC 8594: an HTTP date),
  `Link: <url>; rel="deprecation"` (RFC 9745; `rel="sunset"`, RFC 8594, is
  read too), and Delvetown's own `Delvetown-Notice`, a plain sentence with a
  link. An answer carries a notice when it has any of `Deprecation`, `Sunset`
  or `Delvetown-Notice`; `Link` alone is not one. No date is assumed:
  whatever the server sends is what the agent is shown.

  The header names live only here (`@headers`), so the Spaces helper is
  handed them at `init` and keeps no copy. Once the cutoff passes, the server
  refuses the old route and words the notice in the refusal's XRPC `message`,
  which at_mcp already shows as the server words it, so a refusal's body is
  not read here.

  What a server sends is shown to an agent, so its text is kept to one line
  of printable characters, at most #{500} of them, and a link only when it is
  `https`, or `http` (a local test network).
  """

  # The one place the header names are written (lowercase, as HTTP/2 and Req
  # give them). Delvetown's name is to be confirmed by the PDS that sends it.
  @headers %{
    deprecation: "deprecation",
    sunset: "sunset",
    notice: "delvetown-notice",
    link: "link"
  }

  import AtMcp.Reading.Text

  @max_text 500
  @max_link 2_000

  @enforce_keys [:key]
  defstruct [:key, :text, :link, :deprecation, :sunset, :deprecated, :host, :nsid]

  @type t :: %__MODULE__{
          key: term(),
          text: String.t() | nil,
          link: String.t() | nil,
          deprecation: DateTime.t() | nil,
          sunset: DateTime.t() | nil,
          deprecated: boolean(),
          host: String.t() | nil,
          nsid: String.t() | nil
        }

  @doc "The header names read, by role."
  def headers, do: @headers

  @doc "The header names read, as a list (what the Spaces helper is handed)."
  def header_names, do: Map.values(@headers)

  @doc """
  The notice an answer from `url` carries, or nil. `headers` is a map from
  a lowercase name to a value or a list of values (Req's), or a list of
  `{name, value}` pairs.
  """
  def from_headers(url, headers) do
    get = fn role -> value(headers, @headers[role]) end

    deprecation = get.(:deprecation)
    sunset = get.(:sunset)
    text = text(get.(:notice))

    if is_nil(deprecation) and is_nil(sunset) and is_nil(text) do
      nil
    else
      deprecation_at = if deprecation, do: date(deprecation)
      sunset_at = if sunset, do: http_date(sunset)
      link = link(get.(:link))
      {host, nsid} = where(url)

      %__MODULE__{
        key: {host, nsid, text, link, deprecation_at, sunset_at, not is_nil(deprecation)},
        text: text,
        link: link,
        deprecation: deprecation_at,
        sunset: sunset_at,
        deprecated: not is_nil(deprecation),
        host: host,
        nsid: nsid
      }
    end
  rescue
    # A header at_mcp can't read is no notice; it never fails the answer.
    _ -> nil
  end

  @doc "Whether the notice is still in force at `now`: no Sunset, or one not yet past."
  def in_force?(%__MODULE__{sunset: nil}, _now), do: true
  def in_force?(%__MODULE__{sunset: sunset}, now), do: DateTime.compare(sunset, now) == :gt

  @doc """
  The notice as one sentence for the agent, appended to a tool's result:
  at_mcp's own words, with the server's text as one quoted literal and its
  link as a URL (`AtMcp.Reading.Text`), so nothing a server sends can pass
  for at_mcp's words.
  """
  def sentence(%__MODULE__{} = n), do: n |> piece() |> to_text()

  @doc false
  # The sentence as a `AtMcp.Reading.Text` piece.
  def piece(%__MODULE__{} = n) do
    cat([
      ~L"Server notice",
      if(n.host, do: cat([~L" from ", ident(n.host)])),
      if(n.host && n.nsid, do: cat([~L" (", ident(n.nsid), ~L")"])),
      ~L":",
      if(n.text, do: cat([~L" ", literal(n.text)])),
      case Enum.reject(
             [
               cond do
                 n.deprecation -> cat([~L"deprecated as of ", time(stamp(n.deprecation))])
                 n.deprecated -> ~L"deprecated"
                 true -> nil
               end,
               if(n.sunset, do: cat([~L"stops working after ", time(stamp(n.sunset))])),
               if(n.link, do: cat([~L"more: ", url(n.link)]))
             ],
             &is_nil/1
           ) do
        [] -> nil
        facts -> cat([~L" (", join(facts, :semi), ~L")"])
      end
    ])
  end

  # The notice as data, declared once: `to_map/1` gives these keys and
  # `schema/0` describes them.
  @fields [
    text: {["string", "null"], "The server's notice, as it words it"},
    link: {["string", "null"], "Where the server says more"},
    deprecated: {"boolean", "Whether the server said the route is deprecated"},
    deprecation: {["string", "null"], "When the route is deprecated as of"},
    sunset: {["string", "null"], "When the route stops working"},
    host: {["string", "null"], "The server that said it"},
    nsid: {["string", "null"], "The method whose answer carried it"}
  ]

  @doc "The JSON schema of `to_map/1`'s map, for `get_account_context`'s output."
  def schema do
    %{
      "type" => "object",
      "properties" =>
        Map.new(@fields, fn {key, {type, description}} ->
          {to_string(key), %{"type" => type, "description" => description}}
        end)
    }
  end

  @doc "The notice as data, for `get_account_context`."
  def to_map(%__MODULE__{} = n) do
    Map.new(@fields, fn {key, _} ->
      {key,
       case Map.fetch!(n, key) do
         %DateTime{} = at -> DateTime.to_iso8601(at)
         value -> value
       end}
    end)
  end

  defp stamp(%DateTime{} = t), do: DateTime.to_iso8601(t)

  defp value(headers, name) when is_map(headers) do
    case Map.get(headers, name) do
      [v | _] when is_binary(v) -> present(v)
      v when is_binary(v) -> present(v)
      _ -> nil
    end
  end

  defp value(headers, name) when is_list(headers) do
    Enum.find_value(headers, fn
      {k, v} when is_binary(v) -> if String.downcase(to_string(k)) == name, do: present(v)
      _ -> nil
    end)
  end

  defp value(_, _), do: nil

  defp present(v) do
    case String.trim(v) do
      "" -> nil
      v -> v
    end
  end

  # One line of printable text: control characters and invalid bytes go.
  defp text(nil), do: nil

  defp text(v) do
    v =
      if String.valid?(v),
        do: v,
        else: for(<<c <- v>>, c in 0x20..0x7E, into: "", do: <<c>>)

    v
    |> String.replace(~r/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]+/u, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.slice(0, @max_text)
    |> case do
      "" -> nil
      t -> t
    end
  end

  # RFC 9745: `@<seconds>`. An HTTP date (as drafts had it) is read too; any
  # other value still says the route is deprecated, with no date.
  defp date("@" <> seconds) do
    case Integer.parse(seconds) do
      {n, ""} -> DateTime.from_unix!(n)
      _ -> nil
    end
  end

  defp date(other), do: http_date(other)

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  # RFC 9110's IMF-fixdate, `Sun, 06 Nov 1994 08:49:37 GMT`, which RFC 8594
  # gives Sunset.
  defp http_date(v) do
    case Regex.run(
           ~r/^[A-Za-z]{3}, (\d{2}) ([A-Za-z]{3}) (\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT$/,
           v
         ) do
      [_, d, mon, y, h, mi, s] ->
        with m when is_integer(m) <- Enum.find_index(@months, &(&1 == mon)),
             {:ok, date} <-
               Date.new(String.to_integer(y), m + 1, String.to_integer(d)),
             {:ok, time} <-
               Time.new(String.to_integer(h), String.to_integer(mi), String.to_integer(s)),
             {:ok, at} <- DateTime.new(date, time) do
          at
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # `<url>; rel="deprecation"` among a Link header's links; `rel="sunset"`
  # if there is none.
  defp link(nil), do: nil

  defp link(v) do
    links =
      for [_, url, params] <- Regex.scan(~r/<([^>]*)>([^,<]*)/, v),
          [_, rels] <- [Regex.run(~r/rel\s*=\s*"?([^";]+)"?/i, params) || [nil, ""]],
          rel <- String.split(String.downcase(rels)),
          do: {rel, url}

    url =
      Enum.find_value(links, fn {rel, url} -> if rel == "deprecation", do: url end) ||
        Enum.find_value(links, fn {rel, url} -> if rel == "sunset", do: url end)

    with url when is_binary(url) <- url,
         true <- byte_size(url) <= @max_link and String.printable?(url),
         %URI{scheme: scheme, host: host} when scheme in ["https", "http"] and is_binary(host) <-
           URI.parse(url) do
      url
    else
      _ -> nil
    end
  end

  @doc "A URL's host as notices name it: with its port unless it is the scheme's own."
  def host_of(url) when is_binary(url), do: host_of(URI.parse(url))

  def host_of(%URI{host: host, port: port, scheme: scheme}) when is_binary(host) do
    if {scheme, port} in [{"https", 443}, {"http", 80}] or is_nil(port),
      do: String.downcase(host),
      else: "#{String.downcase(host)}:#{port}"
  end

  def host_of(_), do: nil

  defp where(url) when is_binary(url), do: where(URI.parse(url))

  defp where(%URI{path: path} = uri) do
    host = host_of(uri)

    nsid =
      case path do
        "/xrpc/" <> rest -> rest |> String.split("/") |> hd()
        _ -> nil
      end

    {host, nsid}
  end

  defp where(_), do: {nil, nil}
end
