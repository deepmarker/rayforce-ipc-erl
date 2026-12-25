-module(rayforce_ipc_value).
-export([encode/1, decode/1]).
-export_type([value/0]).

-type scalar_type() ::
    bool
    | u8
    | i16
    | i32
    | i64
    | f32
    | f64
    | date
    | time
    | timestamp
    | guid
    | sym
    | str
    | timespan.
-type scalar() :: integer() | float() | boolean() | binary() | {bits, non_neg_integer()}.
-type value() ::
    null
    | boolean()
    | integer()
    | float()
    | binary()
    | {scalar_type(), scalar()}
    | {atom_flags, 1..255, value()}
    | {vector, scalar_type(), [scalar()]}
    | {bytes, binary()}
    | {list, [value()]}
    | {dict, value(), value()}
    | {table, [{binary(), value()}]}
    | {error, binary(), binary()}.

-define(MAX_DEPTH, 64).

-spec encode(value()) -> {ok, iolist()} | {error, term()}.
encode(Value) ->
    try
        {ok, encode_value(Value, ?MAX_DEPTH)}
    catch
        throw:{value, Reason} -> {error, Reason};
        error:badarg -> {error, invalid_value}
    end.

-spec decode(binary()) -> {ok, value()} | {error, term()}.
decode(Bytes) ->
    try
        case decode_value(Bytes, ?MAX_DEPTH) of
            {Value, <<>>} -> {ok, Value};
            {_, _} -> {error, trailing_bytes}
        end
    catch
        throw:{value, Reason} -> {error, Reason}
    end.

invalid(Reason) -> throw({value, Reason}).

encode_value(_, 0) ->
    invalid(nesting_limit);
encode_value(null, _) ->
    <<126>>;
encode_value(Value, Depth) when is_boolean(Value) -> encode_value({bool, Value}, Depth);
encode_value(Value, Depth) when is_integer(Value) -> encode_value({i64, Value}, Depth);
encode_value(Value, Depth) when is_float(Value) -> encode_value({f64, Value}, Depth);
encode_value(Value, Depth) when is_binary(Value) -> encode_value({str, Value}, Depth);
encode_value({atom_flags, Flags, {Type, Scalar}}, _) when
    is_integer(Flags), Flags band 255 =:= Flags
->
    atom_value(Type, Scalar, Flags);
encode_value({error, Code, Message}, _) when
    is_binary(Code), byte_size(Code) =< 7, is_binary(Message)
->
    Size = min(byte_size(Message), 255),
    Pad = (7 - byte_size(Code)) * 8,
    [<<127, Code/binary, 0:Pad, 0, Size>>, binary:part(Message, 0, Size)];
encode_value({list, Values}, Depth) when is_list(Values) ->
    [header(0, 0, length(Values)), [encode_value(V, Depth - 1) || V <- Values]];
encode_value({bytes, Bytes}, _) when is_binary(Bytes) ->
    [header(2, 0, byte_size(Bytes)), Bytes];
encode_value({vector, Type, Values}, _) when is_list(Values) ->
    vector(Type, Values);
encode_value({dict, Keys, Values}, Depth) ->
    [<<99, 0>>, encode_value(Keys, Depth - 1), encode_value(Values, Depth - 1)];
encode_value({table, Columns}, Depth) when is_list(Columns) ->
    case
        lists:all(
            fun
                ({Name, _}) -> is_binary(Name);
                (_) -> false
            end,
            Columns
        )
    of
        true -> ok;
        false -> invalid(invalid_table_columns)
    end,
    {Names, Values} = lists:unzip(Columns),
    validate_columns(Names, Values),
    [<<98, 0>>, vector(sym, Names), encode_value({list, Values}, Depth - 1)];
encode_value({Type, Scalar}, _) ->
    atom_value(Type, Scalar, 0);
encode_value(_, _) ->
    invalid(invalid_value).

header(Tag, Attrs, Length) -> <<Tag, Attrs, Length:64/little-unsigned>>.

vector(Type, Values) ->
    {Tag, _, _} = type(Type),
    Attrs =
        case Type of
            sym -> 3;
            _ -> 0
        end,
    [header(Tag, Attrs, length(Values)), [encode_scalar(Type, V) || V <- Values]].

atom_value(Type, Scalar, Flags) ->
    {Tag, _, _} = type(Type),
    [<<(-Tag):8/signed, Flags>>, encode_scalar(Type, Scalar)].

encode_scalar(bool, true) ->
    <<1>>;
encode_scalar(bool, false) ->
    <<0>>;
encode_scalar(sym, Name) when is_binary(Name) ->
    case binary:match(Name, <<0>>) of
        nomatch -> [Name, <<0>>];
        _ -> invalid(symbol_contains_nul)
    end;
encode_scalar(str, Value) when is_binary(Value) ->
    [<<(byte_size(Value)):64/little-unsigned>>, Value];
encode_scalar(guid, <<_:128>> = Value) ->
    Value;
encode_scalar(Type, Value) ->
    case type(Type) of
        {_, Bytes, integer} when is_integer(Value) ->
            Bits = Bytes * 8,
            Bound = (1 bsl (Bits - 1)),
            case Value >= -Bound andalso Value < Bound of
                true -> <<Value:Bits/little-signed>>;
                false -> invalid({out_of_range, Type})
            end;
        {_, 1, unsigned} when is_integer(Value), Value band 255 =:= Value -> <<Value>>;
        {_, Bytes, float} when is_float(Value) -> <<Value:(Bytes * 8)/little-float>>;
        {_, Bytes, float} when is_tuple(Value) ->
            Bits = Bytes * 8,
            case Value of
                {bits, N} when is_integer(N), N >= 0, N < (1 bsl Bits) ->
                    <<N:Bits/little-unsigned>>;
                _ ->
                    invalid({invalid_scalar, Type})
            end;
        _ ->
            invalid({invalid_scalar, Type})
    end.

decode_value(_, 0) ->
    invalid(nesting_limit);
decode_value(<<126, Rest/binary>>, _) ->
    {null, Rest};
decode_value(<<127, Code:7/binary, 0, Len, Text:Len/binary, Rest/binary>>, _) ->
    {Name, _} = cstring(<<Code/binary, 0>>),
    {{error, Name, Text}, Rest};
decode_value(<<127, _/binary>>, _) ->
    invalid(unsupported_or_truncated_error);
decode_value(<<Tag:8/signed, Flags, Rest/binary>>, _) when Tag < 0 ->
    Type = type_name(-Tag),
    {Value, Tail} = decode_scalar(Type, Rest),
    Atom = {Type, Value},
    case Flags of
        0 -> {Atom, Tail};
        _ -> {{atom_flags, Flags, Atom}, Tail}
    end;
decode_value(<<99, _Attrs, Rest/binary>>, Depth) ->
    {Keys, More} = decode_value(Rest, Depth - 1),
    {Values, Tail} = decode_value(More, Depth - 1),
    {{dict, Keys, Values}, Tail};
decode_value(<<98, _Attrs, Rest/binary>>, Depth) ->
    case decode_value(Rest, Depth - 1) of
        {{vector, sym, Names}, More} ->
            case decode_value(More, Depth - 1) of
                {{list, Values}, Tail} ->
                    validate_columns(Names, Values),
                    {{table, lists:zip(Names, Values)}, Tail};
                _ ->
                    invalid(invalid_table_columns)
            end;
        _ ->
            invalid(invalid_table_schema)
    end;
decode_value(<<Tag, _Attrs, Count:64/little-unsigned, Rest/binary>>, Depth) ->
    case Tag of
        0 ->
            {Values, Tail} = decode_items(Count, Rest, 1, fun(B) -> decode_value(B, Depth - 1) end),
            {{list, Values}, Tail};
        2 ->
            {Value, Tail} = take_bytes(Count, Rest),
            {{bytes, Value}, Tail};
        _ ->
            Type = type_name(Tag),
            {_, MinSize, _} = type(Type),
            {Values, Tail} = decode_items(Count, Rest, MinSize, fun(B) -> decode_scalar(Type, B) end),
            {{vector, Type, Values}, Tail}
    end;
decode_value(_, _) ->
    invalid(truncated_value).

decode_items(Count, Bytes, MinSize, Decode) when Count =< byte_size(Bytes) div MinSize ->
    collect_items(Count, Bytes, Decode, []);
decode_items(_, _, _, _) ->
    invalid(truncated_vector).

collect_items(0, Bytes, _, Acc) ->
    {lists:reverse(Acc), Bytes};
collect_items(Count, Bytes, Decode, Acc) ->
    {Value, Rest} = Decode(Bytes),
    collect_items(Count - 1, Rest, Decode, [Value | Acc]).

decode_scalar(sym, Bytes) ->
    cstring(Bytes);
decode_scalar(str, <<Size:64/little-unsigned, Rest/binary>>) ->
    take_bytes(Size, Rest);
decode_scalar(guid, Bytes) ->
    take_bytes(16, Bytes);
decode_scalar(bool, <<Value, Rest/binary>>) ->
    {Value =/= 0, Rest};
decode_scalar(Type, Bytes) ->
    {_, Size, Kind} = type(Type),
    Bits = Size * 8,
    case Bytes of
        <<Value:Bits/little-signed, Rest/binary>> when Kind =:= integer -> {Value, Rest};
        <<Value, Rest/binary>> when Kind =:= unsigned -> {Value, Rest};
        <<Value:Bits/little-float, Rest/binary>> when Kind =:= float -> {Value, Rest};
        <<Value:Bits/little-unsigned, Rest/binary>> when Kind =:= float -> {{bits, Value}, Rest};
        _ -> invalid(truncated_scalar)
    end.

take_bytes(Size, Bytes) ->
    case Bytes of
        <<Value:Size/binary, Rest/binary>> -> {Value, Rest};
        _ -> invalid(truncated_bytes)
    end.

cstring(Bytes) ->
    case binary:match(Bytes, <<0>>) of
        {Size, 1} ->
            <<Value:Size/binary, 0, Rest/binary>> = Bytes,
            {Value, Rest};
        nomatch ->
            invalid(unterminated_symbol)
    end.

validate_columns(Names, Values) ->
    case
        length(Names) =:= length(Values) andalso
            length(lists:usort(Names)) =:= length(Names) andalso
            length(lists:usort([column_length(V) || V <- Values])) =< 1
    of
        true -> ok;
        false -> invalid(invalid_table_columns)
    end.

column_length({vector, _, Values}) -> length(Values);
column_length({list, Values}) -> length(Values);
column_length({bytes, Bytes}) -> byte_size(Bytes);
column_length(_) -> invalid(expected_column_vector).

type(bool) -> {1, 1, boolean};
type(u8) -> {2, 1, unsigned};
type(i16) -> {3, 2, integer};
type(i32) -> {4, 4, integer};
type(i64) -> {5, 8, integer};
type(f32) -> {6, 4, float};
type(f64) -> {7, 8, float};
type(date) -> {8, 4, integer};
type(time) -> {9, 4, integer};
type(timestamp) -> {10, 8, integer};
type(guid) -> {11, 16, bytes};
type(sym) -> {12, 1, cstring};
type(str) -> {13, 8, string};
type(timespan) -> {16, 8, integer};
type(Type) -> invalid({unsupported_type, Type}).

type_name(1) -> bool;
type_name(2) -> u8;
type_name(3) -> i16;
type_name(4) -> i32;
type_name(5) -> i64;
type_name(6) -> f32;
type_name(7) -> f64;
type_name(8) -> date;
type_name(9) -> time;
type_name(10) -> timestamp;
type_name(11) -> guid;
type_name(12) -> sym;
type_name(13) -> str;
type_name(16) -> timespan;
type_name(Tag) -> invalid({unsupported_type_tag, Tag}).
