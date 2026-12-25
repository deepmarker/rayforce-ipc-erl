-module(rayforce_ipc).
-export([
    connect/3,
    close/1,
    request/3,
    send_async/2,
    recv/2,
    call/2,
    quote/1,
    timestamp_from_unix_ns/1,
    timestamp_to_unix_ns/1
]).

-define(UNIX_EPOCH_OFFSET_NS, 946684800000000000).

-spec connect(inet:socket_address() | inet:hostname(), inet:port_number(), timeout()) ->
    {ok, gen_tcp:socket()} | {error, term()}.
connect(Host, Port, Timeout) ->
    Deadline = rayforce_ipc_wire:deadline(Timeout),
    Options = [
        binary,
        {active, false},
        {nodelay, true},
        {send_timeout, Timeout},
        {send_timeout_close, true}
    ],
    case gen_tcp:connect(Host, Port, Options, rayforce_ipc_wire:remaining(Deadline)) of
        {ok, Socket} ->
            case handshake(Socket, Deadline) of
                ok ->
                    {ok, Socket};
                Error ->
                    gen_tcp:close(Socket),
                    Error
            end;
        Error ->
            Error
    end.

handshake(Socket, Deadline) ->
    case gen_tcp:send(Socket, <<4, 0>>) of
        ok ->
            case gen_tcp:recv(Socket, 2, rayforce_ipc_wire:remaining(Deadline)) of
                {ok, <<4, Mode>>} when (Mode band 15) =:= 0 -> ok;
                {ok, <<4, _>>} -> {error, authentication_required};
                {ok, <<Version, _>>} -> {error, {wire_version, Version}};
                Error -> Error
            end;
        Error ->
            Error
    end.

close(Socket) -> gen_tcp:close(Socket).

%% A passive socket belongs to one process. A failed receive closes the
%% connection because a v4 response has no request ID for resynchronizing.
request(Socket, Value, Timeout) ->
    Deadline = rayforce_ipc_wire:deadline(Timeout),
    case rayforce_ipc_wire:send(Socket, sync, Value) of
        ok -> await_response(Socket, Deadline);
        Error -> Error
    end.

await_response(Socket, Deadline) ->
    case rayforce_ipc_wire:recv(Socket, Deadline) of
        {ok, response, {error, Code, Message}} ->
            {error, {remote, Code, Message}};
        {ok, response, Value} ->
            {ok, Value};
        {ok, async, Value} ->
            self() ! {rayforce_ipc, Socket, Value},
            await_response(Socket, Deadline);
        {ok, sync, _} ->
            close(Socket),
            {error, unexpected_sync_request};
        Error ->
            close(Socket),
            Error
    end.

send_async(Socket, Value) -> rayforce_ipc_wire:send(Socket, async, Value).

recv(Socket, Timeout) ->
    case rayforce_ipc_wire:recv(Socket, rayforce_ipc_wire:deadline(Timeout)) of
        {ok, _, _} = Message ->
            Message;
        Error ->
            close(Socket),
            Error
    end.

call(Name, Args) -> {list, [{sym, Name} | Args]}.
quote(Value) -> call(<<"quote">>, [Value]).

timestamp_from_unix_ns(UnixNs) when is_integer(UnixNs) ->
    {timestamp, UnixNs - ?UNIX_EPOCH_OFFSET_NS}.
timestamp_to_unix_ns({timestamp, Ns}) when is_integer(Ns), abs(Ns) < (1 bsl 63) ->
    Ns + ?UNIX_EPOCH_OFFSET_NS.
