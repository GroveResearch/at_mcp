# A session's access token and DPoP key never print: a crash report or a
# log line that inspects a session (a one-off session for deleteAgent
# among them) shows whose it is and nothing it could be used with.
defimpl Inspect, for: ProtoRune.Atproto.OAuth.Session do
  def inspect(session, opts) do
    Inspect.Algebra.concat([
      "#ProtoRune.Atproto.OAuth.Session<did: ",
      Inspect.inspect(session.did, opts),
      ", scope: ",
      Inspect.inspect(session.scope, opts),
      ", tokens redacted>"
    ])
  end
end
