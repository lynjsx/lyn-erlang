-module(lyn_redact).

%% Takes secrets out of what the profiler keeps for Studio (lyn_profiler).
%%
%% A value is a secret when its name says so (`password`, `apiKey`, `reset_token`, `authorization` ...): the name of a
%% request field, of a server function's parameter, of the column that an SQL binding goes to. Text that can't be parsed
%% (JSON that is cut off, a form, a page) is searched for such names. A secret found in one place is also taken out
%% wherever else the request repeats it: its URL, a header, an SQL statement, an error message.

-export([mask/0, sensitive/1, secrets/1, secrets/2, value/2, text/2, forget/2, headers/2, statement/2, bindings/3, cut/2, queries/1]).

-define(MASK, <<"••••••••"/utf8>>).
-define(HEADERS, [<<"cookie">>, <<"set-cookie">>, <<"authorization">>, <<"x-csrf-token">>, <<"x-api-key">>, <<"proxy-authorization">>]).
%% Parts of names, compared without their `_`, `-` and capitals
-define(NAMES, [<<"password">>, <<"passwd">>, <<"pwd">>, <<"passphrase">>, <<"secret">>, <<"token">>, <<"apikey">>, <<"privatekey">>,
                <<"credential">>, <<"authorization">>, <<"creditcard">>, <<"cardnumber">>, <<"cvv">>]).
-define(MAX_DEPTH, 6).
%% A name and its value in the query of an address, wherever this stands in a text
-define(QUERY, <<"[?&;]([^=&;?#\\s\"'<>]{1,200})=([^&;#\\s\"'<>]+)">>).
%% ...and all of them, also those in a value of another: /login?next=/reset?token=
-define(QUERIES, <<"[?&;]([^=&;?#\\s\"'<>]{1,200})=(?=([^&;#\\s\"'<>]{1,1024}))">>).
%% How often an address in an address is encoded, at most
-define(MAX_ENCODED, 4).
%% (the patterns below take time that grows with the square of a text's length)
-define(MAX_SEARCHED, 16384).
-define(MAX_ENTRIES, 100).
-define(MAX_STATEMENT, 100000).
-define(MAX_TEXT, 1024).
%% A shorter secret is in every text, so only its own place is masked
-define(MIN_SECRET, 4).

-type secrets() :: [binary()].

-spec mask() -> binary().
mask() -> ?MASK.

-spec sensitive(term()) -> boolean().
sensitive(Name0) ->
    Name = name(Name0),
    Letters = << <<(if C >= $A, C =< $Z -> C + 32; true -> C end)>>
                 || <<C>> <= Name, C >= $a andalso C =< $z orelse C >= $A andalso C =< $Z orelse C >= $0 andalso C =< $9 >>,
    lists:any(fun(P) -> binary:match(Letters, P) =/= nomatch end, ?NAMES)
        %% (not `className`)
        orelse re:run(Name, <<"(?<![A-Za-z])ssn(?![a-z])">>, [caseless, {capture, none}]) =:= match.

%% ---------------------------------------------------------------------------------------------
%% What the secrets are

%% The values under sensitive names in these terms
-spec secrets(term()) -> secrets().
secrets(Term) -> secrets(undefined, Term).

%% ...of a value whose own name is given
-spec secrets(term(), term()) -> secrets().
secrets(Name, Term) -> lists:usort(collect(Term, Name =/= undefined andalso sensitive(Name), 0, [])).

collect(_, _, Depth, Acc) when Depth > ?MAX_DEPTH -> Acc;
collect(M, Secret, Depth, Acc) when is_map(M) ->
    maps:fold(fun(K, V, A) -> collect(V, Secret orelse sensitive(K), Depth + 1, A) end, Acc, M);
collect(L, Secret, Depth, Acc) when is_list(L) ->
    lists:foldl(fun(V, A) -> collect(V, Secret, Depth + 1, A) end, Acc, L);
collect(V, true, _, Acc) when is_binary(V), V =/= <<>> -> [V | Acc];
collect(V, true, _, Acc) when is_number(V) ->
    case number(V) of T when byte_size(T) >= ?MIN_SECRET -> [T | Acc]; _ -> Acc end;
%% (an address in a field may have a secret of its own: next=/reset?token=)
collect(V, false, _, Acc) when is_binary(V), byte_size(V) =< ?MAX_SEARCHED -> try nested(V, 0, Acc) catch throw:gave_up -> Acc end;
collect(_, _, _, Acc) -> Acc.

%% ---------------------------------------------------------------------------------------------
%% Values

%% A term as JSON can carry it, small enough to keep, with every secret masked
-spec value(term(), secrets()) -> term().
value(V, Secrets) -> value(V, Secrets, 0).

value(_, _, Depth) when Depth > ?MAX_DEPTH -> <<"…"/utf8>>;
value(M, Secrets, Depth) when is_map(M) ->
    Kept = lists:sublist(maps:to_list(M), ?MAX_ENTRIES),
    More = map_size(M) - length(Kept),
    maps:from_list([{name(K), case sensitive(K) of true -> ?MASK; false -> value(V, Secrets, Depth + 1) end} || {K, V} <- Kept]
                   ++ [{<<"…"/utf8>>, more(More)} || More > 0]);
value(L, Secrets, Depth) when is_list(L) ->
    case L =/= [] andalso io_lib:printable_unicode_list(L) of
        true -> value(unicode:characters_to_binary(L), Secrets, Depth);
        false ->
            Kept = list_head(L, ?MAX_ENTRIES),
            More = safe_length(L) - length(Kept),
            [value(V, Secrets, Depth + 1) || V <- Kept] ++ [more(More) || More > 0]
    end;
value(B, Secrets, _) when is_binary(B) ->
    case is_utf8(B) of
        false -> <<"(", (integer_to_binary(byte_size(B)))/binary, " bytes)">>;
        true ->
            Text = address(forget(cut(B, ?MAX_SEARCHED), Secrets)),
            case byte_size(Text) > ?MAX_TEXT of
                true -> <<(cut(Text, ?MAX_TEXT))/binary, "…"/utf8>>;
                false -> Text
            end
    end;
value(N, Secrets, _) when is_number(N) ->
    case lists:member(number(N), Secrets) of
        true -> ?MASK;
        false -> lyn_dev_json:cell(N)
    end;
value(V, _, _) when is_boolean(V); V =:= null -> V;
value(undefined, _, _) -> null;
value(A, _, _) when is_atom(A) -> atom_to_binary(A, utf8);
value(V, Secrets, Depth) -> value(unicode:characters_to_binary(io_lib:format("~0tp", [V])), Secrets, Depth).

more(N) -> <<"(", (integer_to_binary(N))/binary, " more)">>.

%% (a list may be improper)
list_head([H | T], N) when N > 0 -> [H | list_head(T, N - 1)];
list_head(_, _) -> [].

safe_length([_ | T]) -> 1 + safe_length(T);
safe_length(_) -> 0.

%% Headers: those that sign somebody in, and any with a sensitive name; the others are text (Referer and Location
%% have URLs in them)
-spec headers(map(), secrets()) -> #{binary() => binary()}.
headers(Headers, Secrets) ->
    maps:from_list([begin
                        Name = name(K),
                        Secret = lists:member(lyn_bytes:lowercase(Name), ?HEADERS) orelse sensitive(Name),
                        {Name, case Secret of true -> ?MASK; false -> text(header_text(V), Secrets) end}
                    end || {K, V} <- maps:to_list(Headers)]).

header_text(V) when is_binary(V) -> utf8(V);
header_text(V) when is_number(V) -> number(V);
header_text(V) -> try utf8(iolist_to_binary(V)) catch error:_ -> <<>> end.

%% ---------------------------------------------------------------------------------------------
%% Text

%% Masks the values of sensitive names in text that isn't parsed: JSON that is cut off or broken, a form or a URL's
%% query, the parts of a multipart body, the fields of a page; and tokens and password hashes anywhere
-spec text(binary(), secrets()) -> binary().
text(Text, Secrets) ->
    case forget(Text, Secrets) of
        Long when byte_size(Long) > ?MAX_SEARCHED -> <<(masked(cut(Long, ?MAX_SEARCHED)))/binary, "… (truncated)"/utf8>>;
        Known -> masked(Known)
    end.

masked(Text) ->
    try
        %% "password": "abc, the end may be missing
        T1 = mask_named(Text, <<"(\"((?:[^\"\\\\]|\\\\.)*+)\"\\s*:\\s*)(?:\"(?:[^\"\\\\]|\\\\.)*+\"?|[^\\s,}\\]\"\\[{]+)">>),
        T2 = mask_open_list(T1),
        T3 = mask_named(T2, <<"((?:^|[?&;\\s])([^=&?;\\s\"<>]{1,200})=)[^&;\\s\"<>]+">>),
        T31 = mask_queries(T3),
        T4 = mask_named(T31, <<"(\\bname=\"([^\"]*)\"[^\\r\\n]*(?:\\r?\\n[^\\r\\n]+)*\\r?\\n\\r?\\n)(?:(?!\\r?\\n--).)+">>),
        T5 = mask_named(T4, <<"(\\bname=\"([^\"]*)\"[^<>]*?\\s(?:value|content)=\")[^\"]+">>),
        T6 = lyn_mask:urls(T5),
        mask_matches(T6, <<"\\$(?:2[abxy]|argon2id?)\\$[^\\s\"'<>&]+|pbkdf2_sha256\\$[^\\s\"'<>&]+|\\beyJ[\\w-]+\\.[\\w-]+\\.[\\w-]*">>)
    catch
        %% A pattern that gives up on a text says nothing about it
        throw:gave_up -> ?MASK
    end.

find(Text, Pattern, Groups) ->
    case re:run(Text, Pattern, [global, dotall, report_errors, {capture, Groups, index}]) of
        {match, Found} -> Found;
        nomatch -> [];
        {error, _} -> throw(gave_up)
    end.

%% Group 1 is what comes before the value, group 2 the name
mask_named(Text, Pattern) ->
    replace(Text, [{BS + BL, S + L - BS - BL} || [{S, L}, {BS, BL}, {NS, NL}] <- find(Text, Pattern, [0, 1, 2]),
                                                 sensitive(uri_decoded(binary:part(Text, NS, NL)))]).

mask_matches(Text, Pattern) -> replace(Text, [At || [At] <- find(Text, Pattern, [0])]).

%% The text without the values that the queries of the addresses in it have under a secret name (`/reset?token=`), and
%% those that are an address with such a query themselves (`/login?next=/reset?token=`, encoded once or several times)
-spec queries(binary()) -> binary().
queries(Text) ->
    try mask_queries(Text) catch throw:gave_up -> ?MASK end.

mask_queries(Text) ->
    case binary:match(Text, <<"=">>) of
        nomatch -> Text;
        _ -> replace(Text, [{S, L} || [{NS, NL}, {S, L}] <- find(Text, ?QUERY, [1, 2]),
                                      sensitive(uri_decoded(binary:part(Text, NS, NL))) orelse holds_secret(binary:part(Text, S, L))])
    end.

%% A value that may be an address as a whole, encoded or not
address(Text) ->
    try
        Plain = mask_queries(Text),
        case holds_secret(Plain) of
            true -> ?MASK;
            false -> Plain
        end
    catch throw:gave_up -> ?MASK
    end.

%% Is this an address with a secret in its query, however often it is encoded? (More often than any program encodes it:
%% what it says isn't known.)
holds_secret(Value) -> holds_secret(Value, 0).

holds_secret(_, ?MAX_ENCODED) -> true;
holds_secret(Value, Times) ->
    secret_in_query(Value) =/= [] orelse
        case unescaped(Value) of
            Value -> false;
            Plain -> holds_secret(Plain, Times + 1)
        end.

%% The values under secret names in the queries of an address, and of those encoded in it
nested(_, ?MAX_ENCODED, Acc) -> Acc;
nested(Value, Times, Acc) ->
    Found = [uri_decoded(V) || V <- secret_in_query(Value)] ++ Acc,
    case unescaped(Value) of
        Value -> Found;
        Plain -> nested(Plain, Times + 1, Found)
    end.

secret_in_query(Text) ->
    case binary:match(Text, <<"=">>) of
        nomatch -> [];
        _ ->
            [V || [N, V] <- find_texts(Text, ?QUERIES), V =/= ?MASK, sensitive(uri_decoded(N))]
    end.

%% (one escape that isn't one doesn't hide the others)
unescaped(Text) ->
    case binary:match(Text, <<"%">>) of nomatch -> Text; _ -> unescaped(Text, <<>>) end.

unescaped(<<$%, A, B, Rest/binary>>, Acc) ->
    case hex(A) =/= none andalso hex(B) =/= none of
        true -> unescaped(Rest, <<Acc/binary, (hex(A) * 16 + hex(B))>>);
        false -> unescaped(<<A, B, Rest/binary>>, <<Acc/binary, $%>>)
    end;
unescaped(<<C, Rest/binary>>, Acc) -> unescaped(Rest, <<Acc/binary, C>>);
unescaped(<<>>, Acc) -> Acc.

hex(C) when C >= $0, C =< $9 -> C - $0;
hex(C) when C >= $a, C =< $f -> C - $a + 10;
hex(C) when C >= $A, C =< $F -> C - $A + 10;
hex(_) -> none.

find_texts(Text, Pattern) -> [[binary:part(Text, At) || At <- Groups] || Groups <- find(Text, Pattern, [1, 2])].

%% "tokens": [... or "args": [...: where it ends isn't known here, and arguments go by position. All that follows goes.
mask_open_list(Text) ->
    Open = [S + L || [{S, L}, {NS, NL}] <- find(Text, <<"\"((?:[^\"\\\\]|\\\\.)*+)\"\\s*:\\s*[\\[{]">>, [0, 1]),
                     Name <- [binary:part(Text, NS, NL)], Name =:= <<"args">> orelse sensitive(Name)],
    case Open of
        [At | _] -> <<(binary:part(Text, 0, At))/binary, ?MASK/binary>>;
        [] -> Text
    end.

replace(Text, Places) -> iolist_to_binary(replace(Text, 0, Places)).

replace(Text, From, []) -> [binary:part(Text, From, byte_size(Text) - From)];
replace(Text, From, [{S, L} | Rest]) -> [binary:part(Text, From, S - From), ?MASK | replace(Text, S + L, Rest)].

uri_decoded(Name) ->
    lyn_bytes:percent_decode(Name).

%% Takes out the values masked elsewhere, also as a URL, JSON or a page would write them
-spec forget(binary(), secrets()) -> binary().
forget(Text, Secrets) ->
    case lists:usort([F || S <- Secrets, byte_size(S) >= ?MIN_SECRET, F <- forms(S), F =/= <<>>]) of
        [] -> Text;
        %% (at the same place, the longest)
        Forms -> binary:replace(Text, Forms, ?MASK, [global])
    end.

forms(S) ->
    Json = lyn_json:encode(S),
    Quoted = percent_encoded(S),
    [S, Quoted, binary:replace(Quoted, <<"%20">>, <<"+">>, [global]), binary:part(Json, 1, byte_size(Json) - 2), lyn_html:escape(utf8(S))].

percent_encoded(S) ->
    << <<(if C >= $a, C =< $z; C >= $A, C =< $Z; C >= $0, C =< $9; C =:= $-; C =:= $.; C =:= $_; C =:= $~ -> <<C>>;
            true -> <<$%, (binary:encode_hex(<<C>>))/binary>> end)/binary>> || <<C>> <= S >>.

%% The first bytes of a text, without half a character at the end
-spec cut(binary(), non_neg_integer()) -> binary().
cut(Text, Bytes) when byte_size(Text) =< Bytes -> Text;
cut(Text, Bytes) ->
    Part = binary:part(Text, 0, Bytes),
    case unicode:characters_to_binary(Part) of
        {incomplete, Whole, _} -> Whole;
        _ -> Part
    end.

%% ---------------------------------------------------------------------------------------------
%% SQL

%% (of a statement with a file in it, the start; a secret that the end of that cuts in two is gone before)
-spec statement(binary(), secrets()) -> binary().
statement(Sql, Secrets) ->
    %% (a character has at most four bytes)
    Whole = forget(utf8(cut(Sql, 4 * ?MAX_STATEMENT + 4096)), Secrets),
    case lyn_mask:cut(Whole, ?MAX_STATEMENT) of
        Whole when byte_size(Sql) =< 4 * ?MAX_STATEMENT + 4096 -> Whole;
        Whole -> <<Whole/binary, "… (cut at 100,000 characters)"/utf8>>;
        Start -> <<Start/binary, " (cut at 100,000 characters)">>
    end.

%% The bindings of a statement: masked when they are stored in or compared with a sensitive column, repeat a secret of
%% the request, or are a password hash; and texts whose column the statement doesn't tell (`INSERT INTO users VALUES (?)`)
-spec bindings(binary(), [term()], secrets()) -> [term()].
bindings(Sql, Bindings, Secrets) ->
    Read = lyn_sql_columns:of_placeholders(Sql, length(Bindings)),
    [begin
         Columns = case Read of #{N := Cs} -> Cs; _ -> [unknown] end,
         Hidden = lists:any(fun(unknown) -> not (is_number(V) orelse is_boolean(V) orelse V =:= null orelse V =:= undefined);
                               (C) -> sensitive(C) end, Columns),
         case Hidden orelse secret_value(V, Secrets) of
             true -> ?MASK;
             false -> value(V, Secrets, 1)
         end
     end || {N, V} <- lists:enumerate(Bindings)].

secret_value(V, Secrets) when is_binary(V) -> lists:member(V, Secrets) orelse password_hash(V);
secret_value(V, Secrets) when is_number(V) -> lists:member(number(V), Secrets);
secret_value(_, _) -> false.

password_hash(V) ->
    re:run(V, <<"^(?:pbkdf2_sha256|\\$(?:2[abxy]|argon2id?))\\$">>, [{capture, none}]) =:= match.

%% ---------------------------------------------------------------------------------------------

name(K) when is_binary(K) -> utf8(K);
name(K) when is_atom(K) -> atom_to_binary(K, utf8);
name(K) when is_list(K) ->
    case (try unicode:characters_to_binary(K) catch error:_ -> error end) of B when is_binary(B) -> B; _ -> name({list, K}) end;
name(K) -> unicode:characters_to_binary(io_lib:format("~0tp", [K])).

number(N) when is_integer(N) -> integer_to_binary(N);
number(F) when is_float(F) -> float_to_binary(F, [short]).

is_utf8(B) -> is_binary(unicode:characters_to_binary(B)).

utf8(B) -> lyn_json:sanitize_utf8(B).
