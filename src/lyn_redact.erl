-module(lyn_redact).

%% Takes secrets out of what the profiler keeps for Studio (lyn_profiler).
%%
%% A value is a secret when its name says so (`password`, `apiKey`, `reset_token`, `authorization` ...): the name of a
%% request field, of a server function's parameter, of the column that an SQL binding goes to. Text that can't be parsed
%% (JSON that is cut off, a form, a page) is searched for such names. A secret found in one place is also taken out
%% wherever else the request repeats it: its URL, a header, an SQL statement, an error message.

-export([mask/0, sensitive/1, secrets/1, secrets/2, value/2, text/2, forget/2, headers/2, statement/2, bindings/3, cut/2]).

-define(MASK, <<"••••••••"/utf8>>).
-define(HEADERS, [<<"cookie">>, <<"set-cookie">>, <<"authorization">>, <<"x-csrf-token">>, <<"x-api-key">>, <<"proxy-authorization">>]).
%% Parts of names, compared without their `_`, `-` and capitals
-define(NAMES, [<<"password">>, <<"passwd">>, <<"pwd">>, <<"passphrase">>, <<"secret">>, <<"token">>, <<"apikey">>, <<"privatekey">>,
                <<"credential">>, <<"authorization">>, <<"creditcard">>, <<"cardnumber">>, <<"cvv">>]).
-define(MAX_DEPTH, 6).
%% (the patterns below take time that grows with the square of a text's length)
-define(MAX_SEARCHED, 16384).
-define(MAX_ENTRIES, 100).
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
            Text = forget(B, Secrets),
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
        T4 = mask_named(T3, <<"(\\bname=\"([^\"]*)\"[^\\r\\n]*(?:\\r?\\n[^\\r\\n]+)*\\r?\\n\\r?\\n)(?:(?!\\r?\\n--).)+">>),
        T5 = mask_named(T4, <<"(\\bname=\"([^\"]*)\"[^<>]*?\\s(?:value|content)=\")[^\"]+">>),
        mask_matches(T5, <<"\\$(?:2[abxy]|argon2id?)\\$[^\\s\"'<>&]+|pbkdf2_sha256\\$[^\\s\"'<>&]+|\\beyJ[\\w-]+\\.[\\w-]+\\.[\\w-]*">>)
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

-spec statement(binary(), secrets()) -> binary().
statement(Sql, Secrets) -> forget(utf8(Sql), Secrets).

%% The bindings of a statement: masked when they go to a sensitive column (`password = ?`, the column list of an
%% INSERT), repeat a secret of the request, or are a password hash
-spec bindings(binary(), [term()], secrets()) -> [term()].
bindings(Sql, Bindings, Secrets) ->
    Columns = columns(Sql),
    [case (Column =/= undefined andalso sensitive(Column)) orelse secret_value(V, Secrets) of
         true -> ?MASK;
         false -> value(V, Secrets, 1)
     end || {N, V} <- lists:enumerate(Bindings), Column <- [maps:get(N, Columns, undefined)]].

secret_value(V, Secrets) when is_binary(V) -> lists:member(V, Secrets) orelse password_hash(V);
secret_value(V, Secrets) when is_number(V) -> lists:member(number(V), Secrets);
secret_value(_, _) -> false.

password_hash(V) ->
    re:run(V, <<"^(?:pbkdf2_sha256|\\$(?:2[abxy]|argon2id?))\\$">>, [{capture, none}]) =:= match.

%% #{the number of a placeholder => the column it is compared with or written to}
columns(Sql) ->
    %% Without texts and comments, so that a `?` in one isn't counted
    Plain = re:replace(Sql, <<"'(?:[^']|'')*+'|--[^\\n]*|/\\*.*?\\*/">>, <<"''">>, [global, dotall, {return, binary}]),
    {Insert, From} = case re:run(Plain, <<"^\\s*(?:INSERT(?:\\s+OR\\s+\\w+)?|REPLACE)\\s+INTO\\s+[^\\s(]+(?:\\s+AS\\s+\\w+)?\\s*\\(([^)]*)\\)\\s*VALUES">>,
                                      [caseless, {capture, [1, 0], index}]) of
        {match, [{S, L}, {S0, L0}]} -> {[unquoted(C) || C <- binary:split(binary:part(Plain, S, L), <<",">>, [global])], S0 + L0};
        nomatch -> {[], byte_size(Plain)}
    end,
    %% The rows of an INSERT end where this starts
    End = case re:run(Plain, <<"\\b(?:ON\\s+CONFLICT|RETURNING)\\b">>, [caseless, {capture, first, index}, {offset, min(From, byte_size(Plain))}]) of
        {match, [{E, _}]} -> E;
        nomatch -> byte_size(Plain)
    end,
    {_, Found} = case re:run(Plain, <<"\\?(\\d*)">>, [global, {capture, [0, 1], index}]) of
        {match, Ms} ->
            lists:foldl(fun([{At, _}, {DS, DL}], {Last, Acc}) ->
                N = case DL of 0 -> Last + 1; _ -> binary_to_integer(binary:part(Plain, DS, min(DL, 9))) end,
                Column = case At >= From andalso At < End of
                    true -> nth(row_position(binary:part(Plain, From, At - From), 0, 0), Insert);
                    false -> compared(binary:part(Plain, 0, At))
                end,
                {max(N, Last), Acc#{N => Column}}
            end, {0, #{}}, Ms);
        nomatch -> {0, #{}}
    end,
    Found.

unquoted(Column) -> lyn_bytes:trim(Column, " \t\r\n\"`[]").

nth(I, List) when I < length(List) -> lists:nth(I + 1, List);
nth(_, _) -> undefined.

%% How many values of the row that is open at the end of this text came before: VALUES (1, lower(?), ?
row_position(<<>>, _, N) -> N;
row_position(<<"(", R/binary>>, 0, _) -> row_position(R, 1, 0);
row_position(<<"(", R/binary>>, D, N) -> row_position(R, D + 1, N);
row_position(<<")", R/binary>>, D, N) -> row_position(R, max(0, D - 1), N);
row_position(<<",", R/binary>>, 1, N) -> row_position(R, 1, N + 1);
row_position(<<_, R/binary>>, D, N) -> row_position(R, D, N).

compared(Before) ->
    Tail = binary:part(Before, byte_size(Before), -min(200, byte_size(Before))),
    case re:run(Tail, <<"([A-Za-z_][A-Za-z0-9_]*)[\"`\\]]?\\s*(?:=|==|<>|!=|<=|>=|<|>|\\bLIKE|\\bGLOB|\\bIS(?:\\s+NOT)?|\\bIN\\s*\\((?:\\s*\\?\\d*\\s*,)*)\\s*(?:\\w+\\s*\\(\\s*)?$">>,
                [caseless, {capture, [1], binary}]) of
        {match, [Column]} -> Column;
        nomatch -> undefined
    end.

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
