-module(rayforce_ipc_server).
-behaviour(gen_server).

-export([start_link/2, port/1, stop/1]).
-export([init/1, handle_call/3, handle_cast/2, terminate/2]).

-type handler() :: fun(
    (rayforce_ipc_wire:message_type(), rayforce_ipc_value:value()) -> rayforce_ipc_value:value()
).

-spec start_link(map(), handler()) -> gen_server:start_ret().
start_link(Options, Handler) when is_map(Options), is_function(Handler, 2) ->
    gen_server:start_link(?MODULE, {Options, Handler}, []).

port(Server) -> gen_server:call(Server, port).
stop(Server) -> gen_server:stop(Server).

init({Options, Handler}) ->
    Ip = maps:get(ip, Options, {127, 0, 0, 1}),
    Port = maps:get(port, Options, 0),
    ListenOptions = [
        binary,
        {active, false},
        {ip, Ip},
        {reuseaddr, true},
        {nodelay, true},
        {send_timeout, 5000},
        {send_timeout_close, true}
    ],
    case gen_tcp:listen(Port, ListenOptions) of
        {ok, Listen} ->
            {ok, BoundPort} = inet:port(Listen),
            Acceptor = spawn_link(fun() -> accept(Listen, Handler) end),
            {ok, {Listen, BoundPort, Acceptor}};
        {error, Reason} ->
            {stop, Reason}
    end.

handle_call(port, _From, State = {_, Port, _}) -> {reply, Port, State};
handle_call(_, _From, State) -> {reply, {error, unknown_call}, State}.
handle_cast(_, State) -> {noreply, State}.

terminate(_, {Listen, _, Acceptor}) ->
    unlink(Acceptor),
    exit(Acceptor, shutdown),
    gen_tcp:close(Listen).

accept(Listen, Handler) ->
    case gen_tcp:accept(Listen) of
        {ok, Socket} ->
            Peer = spawn_link(fun() -> await_socket(Handler) end),
            case gen_tcp:controlling_process(Socket, Peer) of
                ok ->
                    Peer ! {accepted, Socket};
                {error, _} ->
                    Peer ! close,
                    gen_tcp:close(Socket)
            end,
            accept(Listen, Handler);
        {error, closed} ->
            ok;
        {error, Reason} ->
            exit({accept, Reason})
    end.

await_socket(Handler) ->
    receive
        {accepted, Socket} ->
            try
                case gen_tcp:recv(Socket, 2, 5000) of
                    {ok, <<Version, _>>} ->
                        case gen_tcp:send(Socket, <<4, 0>>) of
                            ok when Version =:= 4 -> serve(Socket, Handler);
                            _ -> ok
                        end;
                    _ ->
                        ok
                end
            after
                gen_tcp:close(Socket)
            end;
        close ->
            ok
    end.

serve(Socket, Handler) ->
    case rayforce_ipc_wire:recv(Socket, infinity) of
        {ok, sync, Value} ->
            Reply = invoke(Handler, sync, Value),
            case rayforce_ipc_wire:send(Socket, response, Reply) of
                ok -> serve(Socket, Handler);
                {error, _} -> ok
            end;
        {ok, async, Value} ->
            _ = invoke(Handler, async, Value),
            serve(Socket, Handler);
        _ ->
            ok
    end.

invoke(Handler, Type, Value) ->
    try
        Handler(Type, Value)
    catch
        Class:Reason:Stack ->
            logger:error("Rayforce handler failed: ~p:~p ~p", [Class, Reason, Stack]),
            {error, <<"domain">>, <<"request handler failed">>}
    end.
