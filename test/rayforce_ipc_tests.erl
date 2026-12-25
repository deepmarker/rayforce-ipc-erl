-module(rayforce_ipc_tests).
-include_lib("eunit/include/eunit.hrl").

table() ->
    {table, [
        {<<"ts">>, {vector, timestamp, [0, 1000000000]}},
        {<<"close">>, {vector, f64, [12.5, 14.0]}},
        {<<"symbol">>, {vector, sym, [<<"BTC">>, <<"ETH">>]}}
    ]}.

codec_round_trip_test() ->
    Value =
        {dict, {vector, sym, [<<"bars">>, <<"status">>]}, {list, [table(), {str, <<"ready", 0>>}]}},
    {ok, Data} = rayforce_ipc_value:encode(Value),
    ?assertEqual({ok, Value}, rayforce_ipc_value:decode(iolist_to_binary(Data))),
    Flagged = {atom_flags, 1, {sym, <<"BTC">>}},
    {ok, Symbol} = rayforce_ipc_value:encode(Flagged),
    ?assertEqual({ok, Flagged}, rayforce_ipc_value:decode(iolist_to_binary(Symbol))),
    NaN = {f64, {bits, 16#7FF8000000000000}},
    {ok, Null} = rayforce_ipc_value:encode(NaN),
    ?assertEqual({ok, NaN}, rayforce_ipc_value:decode(iolist_to_binary(Null))),
    ?assertMatch({error, {out_of_range, i64}}, rayforce_ipc_value:encode(1 bsl 64)),
    ?assertMatch(
        {error, truncated_vector},
        rayforce_ipc_value:decode(<<0, 0, 999999999:64/little>>)
    ),
    ?assertMatch({error, trailing_bytes}, rayforce_ipc_value:decode(<<126, 126>>)).

erlang_server_test() ->
    Test = self(),
    Handler = fun
        (sync, {sym, <<"history">>}) ->
            table();
        (sync, _) ->
            {error, <<"domain">>, <<"unknown call">>};
        (async, Value) ->
            Test ! {delivered, Value},
            null
    end,
    {ok, Server} = rayforce_ipc_server:start_link(#{}, Handler),
    try
        {ok, Socket} = rayforce_ipc:connect({127, 0, 0, 1}, rayforce_ipc_server:port(Server), 1000),
        try
            ?assertEqual({ok, table()}, rayforce_ipc:request(Socket, {sym, <<"history">>}, 1000)),
            ?assertEqual(
                {error, {remote, <<"domain">>, <<"unknown call">>}},
                rayforce_ipc:request(Socket, null, 1000)
            ),
            ok = rayforce_ipc:send_async(Socket, {i64, 42}),
            receive
                {delivered, Value} -> ?assertEqual({i64, 42}, Value)
            after 1000 -> error(async_not_delivered)
            end
        after
            rayforce_ipc:close(Socket)
        end
    after
        rayforce_ipc_server:stop(Server)
    end.

%% Construct a compressed frame with a literal and a run. Passive reads must
%% reassemble the frame even when its header arrives in multiple TCP writes.
compressed_frame_test() ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Listen),
    Client = spawn_link(fun() ->
        {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 1000),
        ok = gen_tcp:send(Socket, <<16#CEFADEFA:32/little, 4, 1>>),
        ok = gen_tcp:send(Socket, <<0, 2, 9:64/little, 10:32/little, -2:8/signed, 251, 5, 8, 0>>),
        gen_tcp:close(Socket)
    end),
    try
        {ok, Socket} = gen_tcp:accept(Listen, 1000),
        try
            ?assertEqual({ok, response, {i64, 0}}, rayforce_ipc:recv(Socket, 1000))
        after
            gen_tcp:close(Socket)
        end
    after
        unlink(Client),
        gen_tcp:close(Listen)
    end.

live_rayforce_test_() ->
    case os:find_executable("rayforce") of
        false ->
            [];
        Executable ->
            [
                {timeout, 15, fun() -> live_round_trip(Executable) end},
                {timeout, 15, fun() -> live_rayforce_client(Executable) end}
            ]
    end.

live_round_trip(Executable) ->
    {ok, Reservation} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Reservation),
    ok = gen_tcp:close(Reservation),
    Process = open_port(
        {spawn_executable, Executable},
        [
            {args, ["-c", "1", "-p", "127.0.0.1:" ++ integer_to_list(Port)]},
            exit_status,
            binary,
            stderr_to_stdout
        ]
    ),
    try
        {ok, Socket} = wait_for_rayforce(Port, 50),
        try
            Call = rayforce_ipc:call(<<"+">>, [20, 22]),
            ?assertEqual({ok, {i64, 42}}, rayforce_ipc:request(Socket, Call, 1000)),
            ?assertEqual(
                {ok, table()},
                rayforce_ipc:request(Socket, rayforce_ipc:quote(table()), 1000)
            ),
            ?assertMatch(
                {error, {remote, _, _}},
                rayforce_ipc:request(
                    Socket, rayforce_ipc:call(<<"missing_test_function">>, []), 1000
                )
            )
        after
            rayforce_ipc:close(Socket)
        end
    after
        stop_process(Process)
    end.

live_rayforce_client(Executable) ->
    Handler = fun(sync, {list, [Name, Ref, Resolution, Limit]}) ->
        ?assertEqual({sym, <<"front_history">>}, bare_atom(Name)),
        ?assertMatch({dict, _, _}, Ref),
        ?assertEqual({timespan, 300000000000}, bare_atom(Resolution)),
        ?assertEqual({i64, 2}, bare_atom(Limit)),
        {dict, {vector, sym, [<<"bars">>]}, {list, [table()]}}
    end,
    {ok, Server} = rayforce_ipc_server:start_link(#{}, Handler),
    try
        Port = rayforce_ipc_server:port(Server),
        Process = open_port(
            {spawn_executable, Executable},
            [{args, ["-c", "1"]}, exit_status, binary, stderr_to_stdout]
        ),
        Script = io_lib:format(
            "(set s (.ipc.open \"127.0.0.1:~B\" 1000))~n"
            "(set ref (dict [venue symbol] (list 'BIN 'BTCUSDT)))~n"
            "(set r (.ipc.send s (list 'front_history ref 0D00:05:00 2)))~n"
            "(set b (at r 'bars))~n"
            "(if (and (== (count b) 2) (== (last (at b 'close)) 14.0)) "
            "(exit 0) (exit 1))~n",
            [Port]
        ),
        try
            true = port_command(Process, Script),
            ?assertEqual({0, <<>>}, collect_port(Process, []))
        after
            stop_process(Process)
        end
    after
        rayforce_ipc_server:stop(Server)
    end.

stop_process(Process) ->
    case erlang:port_info(Process, os_pid) of
        {os_pid, OsPid} when is_integer(OsPid) ->
            _ = os:cmd("kill -TERM " ++ integer_to_list(OsPid)),
            ok;
        _ ->
            ok
    end,
    try erlang:port_close(Process) of
        true -> ok
    catch
        error:badarg -> ok
    end.

bare_atom({atom_flags, _, Value}) -> Value;
bare_atom(Value) -> Value.

collect_port(Process, Acc) ->
    receive
        {Process, {data, Bytes}} -> collect_port(Process, [Bytes | Acc]);
        {Process, {exit_status, 0}} -> {0, <<>>};
        {Process, {exit_status, Status}} -> {Status, iolist_to_binary(lists:reverse(Acc))}
    after 5000 -> {timeout, iolist_to_binary(lists:reverse(Acc))}
    end.

wait_for_rayforce(_, 0) ->
    {error, startup_timeout};
wait_for_rayforce(Port, Attempts) ->
    case rayforce_ipc:connect({127, 0, 0, 1}, Port, 100) of
        {ok, _} = Connection ->
            Connection;
        {error, econnrefused} ->
            timer:sleep(20),
            wait_for_rayforce(Port, Attempts - 1);
        Error ->
            Error
    end.
