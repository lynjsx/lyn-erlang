-module(lyn_dev_json).

%% What a call to Studio's or the Admin Console's API sends, and values as their pages can show them
%% (docs/studio-api.md, the same in every port).
%%
%% A body is a JSON object, read by field. A field of the wrong type is a 422 that names it, never a conversion of it:
%% `"allowWrite": "false"` must not allow writes, and an id in a list is nobody's id. Refusals are thrown as
%% `{bad_request, Status, Message}`.

-export([body/1, body/2, has/2, text/2, trimmed/2, id/1, id/2, row_id/1, row_id/2, number/5, flag/2, texts/2, row_ids/2]).
-export([same_id/2, cell/1, row/1, refuse/2, address/1]).

-include("lyn.hrl").

-define(MAX_DEPTH, 64).
%% The largest whole number that JavaScript keeps exactly: 2^53 - 1
-define(MAX_NUMBER, 9007199254740991).

-spec refuse(400..499, binary()) -> no_return().
refuse(Status, Message) -> throw({bad_request, Status, Message}).

%% The request's body; an empty one has no fields (`required`: then it is refused too)
-spec body(#lyn_req{}) -> map().
body(Req) -> body(Req, optional).

-spec body(#lyn_req{}, optional | required) -> map().
body(#lyn_req{body = Raw}, Need) ->
    case lyn_bytes:trim(Raw) of
        <<>> when Need =:= optional -> #{};
        Text ->
            case lyn_json:within_depth(Text, ?MAX_DEPTH) andalso lyn_json:decode_safe(Text) of
                {ok, Fields} when is_map(Fields) -> Fields;
                _ -> refuse(400, <<"Send a JSON object">>)
            end
    end.

%% An address that a page may link to: a path of this site or http(s), without control characters or a backslash
%% (browsers read `/\other.example` as another site); else null
-spec address(binary()) -> binary() | null.
address(Url) ->
    case re:run(Url, <<"^(?:https?://(?=[^/?#])|/(?!/))[^\\x00-\\x20\\x7f\\\\]*\\z">>, [caseless, {capture, none}]) of
        match -> Url;
        nomatch -> null
    end.

has(Key, Body) -> maps:get(Key, Body, null) =/= null.

%% Text (or a number, as text); <<>> when it is missing or null
-spec text(binary(), map()) -> binary().
text(Key, Body) ->
    case maps:get(Key, Body, null) of
        null -> <<>>;
        V when is_binary(V) -> V;
        V when is_integer(V) -> integer_to_binary(V);
        V when is_float(V) -> float_to_binary(V, [short]);
        _ -> refuse(422, <<"\"", Key/binary, "\" must be text">>)
    end.

trimmed(Key, Body) -> string:trim(text(Key, Body)).

%% An id as it was sent, a number or text. `null` when it is missing, null or empty.
id(Body) -> id(<<"id">>, Body).

-spec id(binary(), map()) -> integer() | binary() | null.
id(Key, Body) ->
    case maps:get(Key, Body, null) of
        null -> null;
        V when is_integer(V) -> V;
        V when is_binary(V) -> case string:trim(V) of <<>> -> null; _ -> V end;
        _ -> refuse(422, <<"\"", Key/binary, "\" must be an id: a whole number or text">>)
    end.

%% The id of a row whose ids count up from 1. `null` when it is missing, null, empty or 0.
row_id(Body) -> row_id(<<"id">>, Body).

-spec row_id(binary(), map()) -> pos_integer() | null.
row_id(Key, Body) ->
    case id(Key, Body) of
        null -> null;
        0 -> null;
        V ->
            case whole(V) of
                N when is_integer(N), N >= 1, N =< 16#7FFFFFFFFFFFFFFF -> N;
                _ -> refuse(422, <<"\"", Key/binary, "\" must be a whole number, 1 or more">>)
            end
    end.

%% A whole number, brought into Min..Max
-spec number(binary(), map(), integer(), integer(), integer()) -> integer().
number(Key, Body, Default, Min, Max) ->
    case maps:get(Key, Body, null) of
        null -> Default;
        V ->
            case whole(V) of
                N when is_integer(N) -> max(Min, min(Max, N));
                _ -> refuse(422, <<"\"", Key/binary, "\" must be a whole number">>)
            end
    end.

whole(V) when is_integer(V) -> V;
whole(V) when is_binary(V) ->
    case re:run(V, <<"^\\s*(-?\\d{1,40})\\s*\\z">>, [{capture, [1], binary}]) of
        {match, [Digits]} -> binary_to_integer(Digits);
        nomatch -> error
    end;
whole(_) -> error.

%% On only for true (also 1 and "1"): a field that switches something on must not do so by its type
-spec flag(binary(), map()) -> boolean().
flag(Key, Body) ->
    case maps:get(Key, Body, null) of
        V when V =:= true; V =:= 1; V =:= <<"1">> -> true;
        V when V =:= false; V =:= null; V =:= 0; V =:= <<"0">>; V =:= <<>> -> false;
        _ -> refuse(422, <<"\"", Key/binary, "\" must be true or false">>)
    end.

%% A list of texts or whole numbers, as text; [] when it is missing or null
-spec texts(binary(), map()) -> [binary()].
texts(Key, Body) ->
    case maps:get(Key, Body, null) of
        null -> [];
        List when is_list(List) ->
            [case V of
                 _ when is_binary(V) -> V;
                 _ when is_integer(V) -> integer_to_binary(V);
                 _ -> refuse(422, <<"\"", Key/binary, "\" must hold only texts and whole numbers">>)
             end || V <- List];
        _ -> refuse(422, <<"\"", Key/binary, "\" must be a list">>)
    end.

%% A list of row ids (see row_id/2)
-spec row_ids(binary(), map()) -> [pos_integer()].
row_ids(Key, Body) ->
    [case row_id(Key, #{Key => V}) of
         null -> refuse(422, <<"\"", Key/binary, "\" must hold ids">>);
         N -> N
     end || V <- texts(Key, Body)].

%% Ids are compared as texts: 7 and "7" are the same row's, "7x" isn't 7
-spec same_id(term(), term()) -> boolean().
same_id(A, B) -> id_text(A) =/= error andalso id_text(A) =:= id_text(B).

id_text(V) when is_binary(V) -> V;
id_text(V) when is_integer(V) -> integer_to_binary(V);
id_text(_) -> error.

%% ---------------------------------------------------------------------------------------------

%% A database value as the page can show it: bytes as a text that says so, and a whole number that JavaScript would
%% round (past 2^53) as text. The same for what a map or a list holds.
-spec cell(term()) -> term().
cell(V) when is_integer(V), abs(V) > ?MAX_NUMBER -> integer_to_binary(V);
cell(V) when is_binary(V) ->
    case unicode:characters_to_binary(V) of
        V -> V;
        _ ->
            Size = byte_size(V),
            Hex = binary:encode_hex(binary:part(V, 0, min(32, Size)), lowercase),
            <<"binary, ", (thousands(Size))/binary, " bytes: 0x", Hex/binary, (case Size > 32 of true -> <<"...">>; false -> <<>> end)/binary>>
    end;
cell(V) when is_map(V) -> row(V);
cell(V) when is_list(V) -> [cell(X) || X <- V];
cell(V) -> V.

-spec row(map()) -> map().
row(Row) -> maps:map(fun(_, V) -> cell(V) end, Row).

%% 1234567 as "1,234,567"
thousands(N) ->
    re:replace(integer_to_binary(N), <<"(?<=\\d)(?=(?:\\d{3})+$)">>, <<",">>, [global, {return, binary}]).
