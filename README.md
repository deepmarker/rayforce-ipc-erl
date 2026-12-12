# rayforce-ipc-erl

An OTP client and server for Rayforce IPC wire version 4. It uses
`gen_tcp` and Erlang binaries and has no runtime dependencies beyond OTP.
It is intended as the transport for a Terminal front.

## Client

Add the library as a rebar3 dependency from `https://github.com/deepmarker/rayforce-ipc-erl.git`, or use
the local checkout with rebar3's checkout dependencies. In an Erlang shell
with the application on the code path:

```erlang
{ok, Socket} = rayforce_ipc:connect("127.0.0.1", 5017, 5000),
Call = rayforce_ipc:call(<<"front_listings">>, [null, 100]),
{ok, Listings} = rayforce_ipc:request(Socket, Call, 5000),
ok = rayforce_ipc:close(Socket).
```

A socket is owned by one Erlang process. Run requests serially on it.
Use `send_async/2` and `recv/2` for one-way frames. Async messages received
while waiting for a response are delivered to the owner's mailbox as
`{rayforce_ipc, Socket, Value}`. A receive failure closes the connection.
The connection timeout also sets the socket's write timeout.

The helper `call/2` builds an IPC list. When calling the Rayforce evaluator,
wrap symbol arguments that should be treated as data with `quote/1`.

## Server

```erlang
Handler = fun
    (sync, {list, [{sym, <<"ping">>}]}) -> {str, <<"pong">>};
    (sync, _) -> {error, <<"domain">>, <<"unknown call">>};
    (async, _) -> null
end,
{ok, Server} = rayforce_ipc_server:start_link(#{port => 5017}, Handler).
```

The listener binds to loopback by default. Set `ip` and `port` in the
options map to choose an address. Port zero selects a free port, available
through `rayforce_ipc_server:port/1`. The handler receives decoded requests.
Its return value is the reply to a synchronous request. A connection handles
one request at a time, and independent connections can run concurrently.
Stop the listener and connections with `rayforce_ipc_server:stop/1`.

## Values and wire support

- Symbols and strings are `{sym, Binary}` and `{str, Binary}`. Incoming
  names are binaries, and the codec creates no Erlang atoms from the wire.
- Scalars use type tags such as `{i64, 42}` and `{f64, 1.5}`. An integer,
  float, boolean or binary can also be encoded directly as an I64, F64,
  B8 or STR. Nonzero scalar flags are preserved in
  `{atom_flags, Flags, Scalar}`. Non-finite floats retain their IEEE bits.
- Typed columns use `{vector, Type, Values}`. Byte vectors decode as
  `{bytes, Binary}`. Lists use `{list, Values}`, dictionaries
  `{dict, Keys, Values}`, and tables `{table, [{ColumnName, ColumnValue}]}`.
  For example, a bar reply can contain
  `{table, [{<<"close">>, {vector, f64, [12.5, 14.0]}}]}`.
- Timestamps count nanoseconds from 2000-01-01 UTC. Timespans count
  signed nanoseconds. Use the timestamp helpers for Unix nanoseconds.
- Remote errors return `{error, {remote, Code, Message}}` from `request/3`.
- Frames are little-endian. The library reads compressed frames and writes
  uncompressed frames. The frame and expanded payload limit is 16 MiB.
  This first version supports the unauthenticated handshake and basic
  error records. Authentication, negotiated error traces, and serialized
  evaluator functions are outside its scope.

## Tests

Run `rebar3 eunit`. With `rayforce` on PATH, the suite also tests Erlang
calls to a real Rayforce server and a Rayforce history request to the
Erlang server.

### ELP pre-commit checks

Install Erlang Language Platform (`elp`) and enable the tracked hook once
per clone:

```sh
git config --local core.hooksPath .githooks
```

The hook checks the staged snapshot with ELP, including Erlang compiler
and Eqwalizer diagnostics. Warnings and errors block the commit.

## License

[ISC](LICENSE).
