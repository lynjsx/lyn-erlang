-module(lyn_mask).

%% The one place that takes secrets out of the messages that Lyn Studio and the Admin Console show or keep: the errors of
%% a driver or a mail server can repeat the address they were given, password included. (What the profiler keeps of a
%% request goes through lyn_redact, by the names of its fields and columns.)
%%
%% A text of any size and origin goes in: only its start is ever looked at.

-export([message/1, secrets/1, urls/1, reason/1, reason/2, stack/1, start/2, cut/2]).

-include("lyn.hrl").

-define(MESSAGE_CHARS, 1000).
%% More of a message than this isn't even looked at
-define(MESSAGE_BYTES, 65536).
-define(MIN_SECRET, 4).

%% What secrets/1 leaves of a message, at most 1,000 characters of it
-spec message(iodata()) -> binary().
message(Text) ->
    {Start, _} = start(Text, ?MESSAGE_BYTES),
    cut(secrets(Start), ?MESSAGE_CHARS).

%% The message of something that failed, for Studio: a text as it is, a database's own words, else the term
-spec reason(term()) -> binary().
reason({sql_error, _Code, Message, _Sql}) when is_binary(Message) -> message(Message);
reason({tx_begin_failed, {_Code, Message}}) when is_binary(Message) -> message(Message);
reason({migration_failed, Name, compile, Text}) -> message([<<"Migration ">>, Name, <<" failed: ">>, Text]);
reason({migration_failed, Name, Class, Reason}) -> message([<<"Migration ">>, Name, <<" failed: ">>, reason(Class, Reason)]);
reason(Text) when is_binary(Text), Text =/= <<>> -> message(Text);
%% (`~P`: a term of many megabytes isn't written out whole)
reason(Term) -> message(unicode:characters_to_binary(io_lib:format("~0tP", [without_arguments(Term, 6), 200]))).

%% ...with the class of an exception before it: `error:badarg`
-spec reason(error | exit | throw, term()) -> binary().
reason(_, {sql_error, _, _, _} = Reason) -> reason(Reason);
reason(_, {tx_begin_failed, _} = Reason) -> reason(Reason);
reason(_, {invalid_schedule, Why}) -> message(Why);
reason(_, {migration_failed, _, _, _} = Reason) -> reason(Reason);
%% (the class is no user and what follows no password, so it comes after the masking)
reason(Class, Reason) -> cut(<<(atom_to_binary(Class))/binary, $:, (reason(Reason))/binary>>, ?MESSAGE_CHARS).

%% Where something failed, for a log: the stack holds the arguments of the call that failed, and a password may be among
%% them. How many there were is enough.
-spec stack([tuple()]) -> [tuple()].
stack(Stack) -> [{M, F, case A of _ when is_list(A) -> length(A); _ -> A end, L} || {M, F, A, L} <- Stack].

%% The reason of a process that ended may have a stack in it, or the call that failed: {noproc, {gen_server, call, [...]}}
without_arguments({M, F, A}, _) when is_atom(M), is_atom(F), is_list(A) -> {M, F, length_of(A)};
without_arguments({M, F, A, L}, _) when is_atom(M), is_atom(F), is_list(A), is_list(L) -> {M, F, length_of(A), L};
without_arguments(T, Depth) when is_tuple(T), Depth > 0 -> list_to_tuple([without_arguments(E, Depth - 1) || E <- tuple_to_list(T)]);
without_arguments([{M, F, _, _} | _] = Stack, _) when is_atom(M), is_atom(F) -> [without_arguments(E, 0) || E <- Stack];
without_arguments(Term, _) -> Term.

length_of(A) -> try length(A) catch error:badarg -> A end.

%% The text without the values of secret settings, the user and password of an address (also of one that can't be parsed,
%% or has no scheme), and the values of `password=` and the like
-spec secrets(binary()) -> binary().
secrets(Text0) ->
    Text1 = lyn_redact:forget(lyn_json:sanitize_utf8(Text0), known()),
    Text2 = addresses(lyn_redact:queries(Text1)),
    re:replace(Text2,
               <<"\\b(password|passwd|pwd)(\"?(?:>>)?\\s*=>?\\s*|\"?(?:>>)?\\s*[,:]\\s*(?=<<\"|\"))"
                 "(?:<<\"[^\"]*\"?(?:/utf8)?(?:>>)?|\"[^\"]*\"?|'[^']*'?|[^\\s;,&)}\\]]+)">>,
               <<"\\1\\2", (lyn_redact:mask())/binary>>, [global, caseless, {return, binary}]).

%% The secrets this app was given: those of .env by their names, and those in lyn.json
known() ->
    Env = [V || K <- lyn_config:dotenv_keys(), secret_name(K), V <- [lyn_config:dotenv_value(K)], is_binary(V), not is_folder(V)],
    Config = case lyn_project:current() of
        #{config := #lyn_config{secret = S, service_secret = Service, mercure_jwt = Jwt, mail = Mail, storage = Storage, oauth = OAuth}} ->
            [V || V <- [S, Service, Jwt], is_binary(V)]
                ++ lists:append([lyn_redact:secrets(M) || M <- [Mail, Storage, OAuth], is_map(M)]);
        _ -> []
    end,
    [V || V <- lists:usort(Env ++ Config), byte_size(V) >= ?MIN_SECRET].

%% A folder is no secret, whatever the name of the setting: the app's own is in the message of each error in its files
is_folder(<<C, _/binary>> = Value) when C =:= $/; C =:= $\\ -> filelib:is_dir(Value);
is_folder(<<_, $:, C, _/binary>> = Value) when C =:= $/; C =:= $\\ -> filelib:is_dir(Value);
is_folder(_) -> false.

%% (what a shell sets to a path)
secret_name(Name) when Name =:= <<"PWD">>; Name =:= <<"OLDPWD">>; Name =:= <<"SSH_AUTH_SOCK">> -> false;
secret_name(Name) ->
    lyn_redact:sensitive(Name)
        orelse re:run(Name, <<"(?:^|_)(?:KEY|SALT|PASS|PW|AUTH|PRIVATE|SIGNATURE)(?:_|$)">>, [caseless, {capture, none}]) =:= match.

%% From the start of the user to the last `@` of a word: S3cr/et@1 is a password that somebody has.
%% (By hand: a pattern would try every `:` of a long word against every `@`.)
addresses(Text) ->
    case binary:match(Text, <<"@">>) of
        nomatch -> Text;
        _ -> iolist_to_binary([address(W) || W <- re:split(Text, <<"(\\s+)">>, [unicode])])
    end.

%% Only addresses with a scheme, a user and a password: for texts that aren't messages, such as headers and pages, where
%% `mailto:ann@x.example` and `https://x.example/@ann` stay
-spec urls(binary()) -> binary().
urls(Text) ->
    case binary:match(Text, <<"://">>) =/= nomatch andalso binary:match(Text, <<"@">>) =/= nomatch of
        false -> Text;
        true -> iolist_to_binary([url(W) || W <- re:split(Text, <<"([\\s\"'<>]+)">>)])
    end.

url(Word) ->
    case {binary:match(Word, <<"://">>), binary:matches(Word, <<"@">>)} of
        {{S, 3}, [_ | _] = Ats} ->
            {At, 1} = lists:last(Ats),
            case At > S andalso binary:match(Word, <<":">>, [{scope, {S + 3, max(0, At - S - 3)}}]) =/= nomatch of
                true -> <<(binary:part(Word, 0, S + 3))/binary, (lyn_redact:mask())/binary, (binary:part(Word, At, byte_size(Word) - At))/binary>>;
                false -> Word
            end;
        _ -> Word
    end.

address(Word) ->
    case binary:matches(Word, <<"@">>) of
        [] -> Word;
        Ats ->
            {Last, 1} = lists:last(Ats),
            <<Before:Last/binary, Rest/binary>> = Word,
            {First, 1} = hd(Ats),
            case user_start(Before, First) of
                none -> Word;
                At -> <<(binary:part(Before, 0, At))/binary, (lyn_redact:mask())/binary, Rest/binary>>
            end
    end.

%% Where the user and password start: after `scheme://`, or after what can't be a user's name before the first `:`
user_start(Before, FirstAt) ->
    Scheme = case re:run(Before, <<"[a-z][a-z0-9+.-]*://">>, [caseless, {capture, first, index}]) of
        {match, [{S, L}]} -> {S, S + L};
        nomatch -> none
    end,
    Plain = plain_colon(Before, 0),
    case {Scheme, Plain} of
        {none, none} -> none;
        {none, P} -> name_start(Before, P);
        %% (`a:b@one,redis://c:d@two`: both)
        {{S1, _}, P} when is_integer(P), P < S1, FirstAt < S1 -> name_start(Before, P);
        {{_, E}, _} -> E
    end.

%% The first `:` with something after it: not `::`, and not those of {"id":7,"to":"ann@x.example"}
plain_colon(Text, From) when From >= byte_size(Text) -> none;
plain_colon(Text, From) ->
    case binary:match(Text, <<":">>, [{scope, {From, byte_size(Text) - From}}]) of
        nomatch -> none;
        {At, 1} when At + 1 =:= byte_size(Text) -> none;
        {At, 1} ->
            case {At > 0 andalso binary:at(Text, At - 1) =:= $", binary:at(Text, At + 1)} of
                {_, $:} -> plain_colon(Text, At + 2);
                {true, C} when C =:= $"; C =:= ${; C =:= $[ -> plain_colon(Text, At + 1);
                {true, _} ->
                    Next = binary:part(Text, At + 1, min(40, byte_size(Text) - At - 1)),
                    case re:run(Next, <<"^(?:-?[0-9][0-9.eE+-]*|true|false|null)[,}\\]]">>, [{capture, none}]) of
                        match -> plain_colon(Text, At + 1);
                        nomatch -> At
                    end;
                _ -> At
            end
    end.

name_start(Text, At) ->
    case binary:matches(binary:part(Text, 0, At), [<<C>> || C <- "\"'`(<[{=,;:"]) of
        [] -> 0;
        Found -> {S, L} = lists:last(Found), S + L
    end.

%% The start of a text: valid UTF-8, at most this many bytes of it, then … when there was more (`true`). The rest is
%% never looked at, so a mail of many megabytes costs no more than what is kept of it.
-spec start(iodata(), pos_integer()) -> {binary(), boolean()}.
start(Text0, Limit) ->
    Text = case is_binary(Text0) of true -> Text0; false -> iolist_to_binary(Text0) end,
    %% (a character that is cut off there is behind the limit)
    Head = lyn_json:sanitize_utf8(binary:copy(binary:part(Text, 0, min(byte_size(Text), Limit + 4)))),
    case byte_size(Text) > Limit orelse byte_size(Head) > Limit of
        true -> {<<(lyn_redact:cut(Head, Limit))/binary, "…"/utf8>>, true};
        false -> {Head, false}
    end.

%% At most this many characters of a UTF-8 text, then … when there was more
-spec cut(binary(), non_neg_integer()) -> binary().
cut(Text, Chars) when byte_size(Text) =< Chars -> Text;
cut(Text, Chars) ->
    case characters(Text, Chars, 0) of
        all -> Text;
        Bytes -> <<(binary:part(Text, 0, Bytes))/binary, "…"/utf8>>
    end.

characters(Text, _, Bytes) when Bytes >= byte_size(Text) -> all;
characters(_, 0, Bytes) -> Bytes;
characters(Text, Left, Bytes) ->
    <<_:Bytes/binary, C/utf8, _/binary>> = Text,
    characters(Text, Left - 1, Bytes + byte_size(<<C/utf8>>)).
