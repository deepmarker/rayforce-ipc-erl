-module(rayforce_ipc_wire).
-export([send/3, recv/2, deadline/1, remaining/1]).
-export_type([message_type/0]).

-define(PREFIX, 16#CEFADEFA).
-define(MAX_PAYLOAD, (16 * 1024 * 1024)).
-type message_type() :: async | sync | response.

send(Socket, Type, Value) ->
    case rayforce_ipc_value:encode(Value) of
        {ok, Payload} ->
            Size = iolist_size(Payload),
            case Size =< ?MAX_PAYLOAD of
                true ->
                    Header = <<?PREFIX:32/little, 4, 0, 0, (tag(Type)), Size:64/little>>,
                    gen_tcp:send(Socket, [Header, Payload]);
                false ->
                    {error, payload_too_large}
            end;
        Error ->
            Error
    end.

recv(Socket, Deadline) ->
    case gen_tcp:recv(Socket, 16, remaining(Deadline)) of
        {ok, <<?PREFIX:32/little, 4, Flags, 0, Tag, Size:64/little>>} when
            Flags =< 1, Tag =< 2, Size > 0, Size =< ?MAX_PAYLOAD
        ->
            case gen_tcp:recv(Socket, Size, remaining(Deadline)) of
                {ok, Payload} -> decode_payload(Tag, Flags, Payload);
                Error -> Error
            end;
        {ok, _} ->
            {error, invalid_frame_header};
        Error ->
            Error
    end.

deadline(infinity) ->
    infinity;
deadline(Timeout) when is_integer(Timeout), Timeout >= 0 ->
    erlang:monotonic_time(millisecond) + Timeout.

remaining(infinity) -> infinity;
remaining(Deadline) -> max(0, Deadline - erlang:monotonic_time(millisecond)).

decode_payload(Tag, 0, Payload) ->
    case rayforce_ipc_value:decode(Payload) of
        {ok, Value} -> {ok, tag(Tag), Value};
        Error -> Error
    end;
decode_payload(Tag, 1, <<Size:32/little, Rest/binary>>) when
    Size > 0, Size =< ?MAX_PAYLOAD
->
    case expand(Rest, Size, 0, []) of
        {ok, Payload} -> decode_payload(Tag, 0, Payload);
        Error -> Error
    end;
decode_payload(_, 1, _) ->
    {error, invalid_compression_size}.

%% RLE stores deltas, with the first output byte relative to zero.
expand(<<>>, 0, _, Acc) ->
    {ok, iolist_to_binary(lists:reverse(Acc))};
expand(<<Count:8/signed, Delta, Rest/binary>>, Left, Prev, Acc) when
    Count > 0, Count =< Left
->
    {Chunk, Last} = undelta(binary:copy(<<Delta>>, Count), Prev, []),
    expand(Rest, Left - Count, Last, [Chunk | Acc]);
expand(<<Count:8/signed, Rest/binary>>, Left, Prev, Acc) when
    Count < 0, -Count =< Left, -Count =< byte_size(Rest)
->
    Size = -Count,
    <<Deltas:Size/binary, Tail/binary>> = Rest,
    {Chunk, Last} = undelta(Deltas, Prev, []),
    expand(Tail, Left - Size, Last, [Chunk | Acc]);
expand(_, _, _, _) ->
    {error, invalid_compressed_payload}.

undelta(<<>>, Prev, Acc) ->
    {list_to_binary(lists:reverse(Acc)), Prev};
undelta(<<Delta, Rest/binary>>, Prev, Acc) ->
    Byte = (Prev + Delta) band 255,
    undelta(Rest, Byte, [Byte | Acc]).

tag(async) -> 0;
tag(sync) -> 1;
tag(response) -> 2;
tag(0) -> async;
tag(1) -> sync;
tag(2) -> response.
