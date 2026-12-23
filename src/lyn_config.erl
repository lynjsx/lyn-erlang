-module(lyn_config).

-include("lyn.hrl").

-export([
    load/1,
    load_file/1,
    load_dotenv/1,
    env/1, env/2,
    resolve_path/2, names_database/1,
    is_prod/1,
    secret_for/1,
    key_for/2,
    service_key/1,
    check_production/1,
    dotenv_keys/0, dotenv_value/1, env_masked/0,
    notice/1
]).

-define(MIN_SECRET, 32).
-define(WRONG_KEYS, {?MODULE, wrong_keys}).

-spec load(binary() | string()) -> #lyn_config{}.
load(Dir) ->
    load_file(Dir).

-spec load_file(binary() | string()) -> #lyn_config{}.
load_file(Dir0) ->
    erase(?WRONG_KEYS),
    Dir = filename:absname(to_list(Dir0)),
    RootBin = unicode:characters_to_binary(Dir),
    load_dotenv(filename:join(Dir, ".env")),
    Raw = read_json(filename:join(Dir, "lyn.json")),
    EnvJson = case maps:get(<<"env">>, Raw, null) of
        null -> <<"dev">>;
        E when is_binary(E), E =/= <<>> -> E;
        %% (not "the default is used": that is development, with Studio open, on a server that meant production)
        _ -> stop_key(<<"env">>, <<"\"dev\" or \"production\"">>)
    end,
    %% APP_ENV is what `lyne new` writes into .env, as in every port. It can only make the app more careful: "dev"
    %% there, left from the start, doesn't undo a lyn.json that says production.
    AppEnv = string:lowercase(string:trim(env(<<"APP_ENV">>, <<>>))),
    EnvName = string:lowercase(string:trim(env(<<"LYN_ENV">>, case is_prod_name(AppEnv) of true -> AppEnv; false -> EnvJson end))),
    IsProd = is_prod_name(EnvName),
    %% (LYN_ENV decides alone where it is set)
    [unknown_name(Key, V) || {Key, V} <- case string:trim(env(<<"LYN_ENV">>, <<>>)) of
        <<>> -> [{<<"APP_ENV">>, env(<<"APP_ENV">>, <<>>)}, {<<"\"env\" in lyn.json: ">>, EnvJson}];
        LynEnv -> [{<<"LYN_ENV">>, LynEnv}]
    end],
    %% (lyn.json is checked whole, also where production ignores it)
    DevDefault = not IsProd,
    [DebugJson, HotJson, StudioJson, AdminJson] =
        [bool_key(<<"debug">>, Raw, DevDefault),
         bool_key(<<"hotReload">>, Raw, bool_key(<<"hot_reload">>, Raw, DevDefault)),
         bool_key(<<"studio">>, Raw, DevDefault),
         bool_key(<<"admin">>, Raw, DevDefault)],
    %% Production never shows debug output, reloads code or opens Studio, whatever the variables or lyn.json say
    Debug = (not IsProd) andalso parse_bool(env(<<"LYN_DEBUG">>), DebugJson),
    Hot = (not IsProd) andalso parse_bool(env(<<"LYN_HOT">>), HotJson),
    Studio = (not IsProd) andalso parse_bool(env(<<"LYN_STUDIO">>), StudioJson),
    %% The admin console is off in production until the app asks for it
    Admin = parse_bool(env(<<"LYN_ADMIN">>), AdminJson),
    %% `sources`: a list of folders, or (as in ports with namespaces) an object whose keys are the folders
    Sources = case maps:get(<<"sources">>, Raw, null) of
        null -> [<<"ui">>];
        SM when is_map(SM) -> lists:sort(maps:keys(SM));
        SL when is_list(SL) ->
            case lists:all(fun(S) -> is_binary(S) andalso S =/= <<>> end, SL) of
                true -> SL;
                false -> stop_key(<<"sources">>, <<"a list of folders, like [\"ui\"]">>)
            end;
        S1 when is_binary(S1), S1 =/= <<>> -> [S1];
        _ -> stop_key(<<"sources">>, <<"a list of folders, like [\"ui\"]">>)
    end,
    Name = case maps:get(<<"name">>, Raw, undefined) of
        undefined ->
            case maps:get(<<"title">>, Raw, null) of
                null -> undefined;
                T ->
                    notice(<<"lyn.json: \"title\" is now \"name\"">>),
                    name_value(<<"title">>, T)
            end;
        null -> undefined;
        N -> name_value(<<"name">>, N)
    end,
    Components = text_key(<<"components">>, Raw, <<"ui/components">>),
    Pages = text_key(<<"pages">>, Raw, <<"ui/pages">>),
    [Usual | _] = lyn_source_file:extensions(),
    Extension = case maps:get(<<"extension">>, Raw, null) of
        null -> Usual;
        Ext -> case lists:member(Ext, lyn_source_file:extensions()) of
                   true -> Ext;
                   false -> wrong_key(<<"extension">>, <<"\"lyne\" or \"lerl\"">>, Usual)
               end
    end,
    PublicDir = text_key(<<"public">>, Raw, <<"public">>),
    CacheDir = text_key(<<"cache">>, Raw, <<".lyn-cache">>),
    StorageDir = text_key(<<"storageDir">>, Raw, text_key(<<"storage_dir">>, Raw, <<"storage">>)),
    MigDir = text_key(<<"migrations">>, Raw, <<"database/migrations">>),
    DbPath = database_file(Dir, env(<<"LYN_DB_PATH">>, text_key(<<"database">>, Raw, <<"database/app.sqlite">>))),
    Nav = case text_key(<<"navigation">>, Raw, <<"spa">>) of
        Mode when Mode =:= <<"spa">>; Mode =:= <<"mpa">>; Mode =:= <<"ssr">> -> Mode;
        _ -> wrong_key(<<"navigation">>, <<"\"spa\" or \"mpa\"">>, <<"spa">>)
    end,
    Bootstrap = case maps:get(<<"bootstrap">>, Raw, undefined) of
        undefined ->
            %% The standard place, also when lyn.json doesn't name it
            case filelib:is_regular(filename:join([Dir, "app", "bootstrap.erl"])) of
                true -> <<"app/bootstrap.erl">>;
                false -> undefined
            end;
        null -> undefined;
        <<"app/", _/binary>> = B -> B;
        B when is_binary(B), B =/= <<>> ->
            notice(<<"lyn.json: the bootstrap file now goes in app/ (\"bootstrap\": \"app/bootstrap.erl\")">>),
            B;
        _ -> stop_key(<<"bootstrap">>, <<"the path of an Erlang file, like \"app/bootstrap.erl\"">>)
    end,
    Host = env(<<"HOST">>, text_key(<<"host">>, Raw, <<"127.0.0.1">>)),
    Port = parse_int(env(<<"PORT">>), port_key(Raw)),
    %% (`lyn new` writes APP_KEY, as in every Lyn port; LYN_SECRET is the older name)
    Secret0 = env(<<"LYN_SECRET">>, opt_key(<<"secret">>, Raw, env(<<"APP_KEY">>, <<>>))),
    Secret = case Secret0 of
        <<>> -> ensure_secret(Dir, IsProd);
        S -> S
    end,
    ServiceSecret = env(<<"LYN_SERVICE_SECRET">>, opt_key(<<"serviceSecret">>, Raw, <<>>)),
    SessDriver = env(<<"LYN_SESSION_DRIVER">>, text_key(<<"sessionDriver">>, Raw, <<"file">>)),
    SessDir = text_key(<<"sessionDir">>, Raw, <<".lyn-cache/sessions">>),
    SessCookie = text_key(<<"sessionCookie">>, Raw, <<"lyn_session">>),
    SessTtl = case maps:get(<<"sessionTtl">>, Raw, null) of
        null -> 86400;
        Ttl -> case parse_int(Ttl, 0) of
                   TtlN when TtlN > 0 -> TtlN;
                   _ -> wrong_key(<<"sessionTtl">>, <<"a number of seconds">>, 86400)
               end
    end,
    CacheDriver = env(<<"LYN_CACHE_DRIVER">>, text_key(<<"cacheDriver">>, Raw, <<"ets">>)),
    CacheFileDir = text_key(<<"cacheFileDir">>, Raw, <<".lyn-cache/cache">>),
    RedisUrl = env(<<"REDIS_URL">>, opt_key(<<"redisUrl">>, Raw, undefined)),
    MercureUrl = env(<<"MERCURE_URL">>, opt_key(<<"mercureUrl">>, Raw, undefined)),
    MercureJwt = env(<<"MERCURE_JWT">>, opt_key(<<"mercureJwt">>, Raw, undefined)),
    [Mail, Storage, OAuth, Services, _Limits] =
        [object_key(K, Raw) || K <- [<<"mail">>, <<"storage">>, <<"oauth">>, <<"services">>, <<"limits">>]],
    Proxies = case maps:get(<<"trustedProxies">>, Raw, null) of
        null -> [];
        PL when is_list(PL) ->
            case lists:all(fun(P) -> is_binary(P) andalso P =/= <<>> end, PL) of
                true -> PL;
                false -> wrong_key(<<"trustedProxies">>, <<"a list of addresses">>, [])
            end;
        _ -> wrong_key(<<"trustedProxies">>, <<"a list of addresses">>, [])
    end,
    Csp = opt_key(<<"csp">>, Raw, undefined),
    Wrong = lists:reverse(case erase(?WRONG_KEYS) of undefined -> []; W -> W end),
    [notice(<<"lyn.json: ", Problem/binary, " (the default is used)">>) || Problem <- Wrong],
    [notice(<<"lyn.json: \"", K/binary, "\" isn't one of Lyn's settings: did you mean \"", Meant/binary, "\"?">>)
     || {K, Meant} <- misspelled(maps:keys(Raw))],
    #lyn_config{
        root = RootBin,
        sources = Sources,
        pages = Pages,
        public_dir = PublicDir,
        cache_dir = CacheDir,
        storage_dir = StorageDir,
        migrations_dir = MigDir,
        db_path = DbPath,
        navigation = Nav,
        bootstrap = Bootstrap,
        host = Host,
        port = Port,
        env = EnvName,
        debug = Debug,
        hot_reload = Hot,
        studio = Studio,
        admin = Admin,
        secret = Secret,
        session_driver = SessDriver,
        session_dir = SessDir,
        session_cookie = SessCookie,
        session_ttl = SessTtl,
        cache_driver = CacheDriver,
        cache_file_dir = CacheFileDir,
        redis_url = RedisUrl,
        mercure_url = MercureUrl,
        mercure_jwt = MercureJwt,
        mail = Mail,
        storage = Storage,
        oauth = OAuth,
        services = Services,
        service_secret = ServiceSecret,
        trusted_proxies = Proxies,
        csp = Csp,
        extra = maps:without([K || <<"\"", Rest/binary>> <- Wrong, [K | _] <- [binary:split(Rest, <<"\"">>)]], Raw),
        name = Name,
        components = Components,
        extension = Extension,
        problems = [<<"lyn.json: ", Problem/binary>> || Problem <- Wrong]
    }.

%% Does the app say where its database is: "database" in lyn.json, or LYN_DB_PATH?
-spec names_database(#lyn_config{}) -> boolean().
names_database(#lyn_config{extra = Raw}) -> maps:is_key(<<"database">>, Raw) orelse env(<<"LYN_DB_PATH">>) =/= undefined.

%% The file of "database", which may be written as an address: sqlite:database/app.sqlite, sqlite:///var/app.sqlite. A new,
%% empty file with that name would look like an app without data and accounts. (Version 0.2 made one: it stays in use.)
database_file(Dir, Given) ->
    Pattern = <<"^(?:(?:sqlite3?|file):(?://)?([^?]+)(?:\\?.*)?|(?:sqlite3?|file):.*|[a-z][a-z0-9+.-]+://.*)\\z">>,
    case filelib:is_regular(filename:join(Dir, unicode:characters_to_list(Given)))
        orelse re:run(Given, Pattern, [caseless, dotall, {capture, all_but_first, binary}]) of
        {match, [File]} -> File;
        {match, []} -> stop_key(<<"database">>, <<"no path of an SQLite file, such as \"database/app.sqlite\" (LYN_DB_PATH counts before it)">>);
        _ -> Given
    end.

%% Keys that are nearly one of Lyn's, and that one. (Any other key is the app's own; it may be near, too: only said.)
misspelled(Keys) ->
    Known = [<<"name">>, <<"title">>, <<"env">>, <<"debug">>, <<"hotReload">>, <<"hot_reload">>, <<"studio">>, <<"admin">>, <<"sources">>,
             <<"components">>, <<"extension">>, <<"pages">>, <<"public">>, <<"cache">>, <<"storageDir">>, <<"storage_dir">>, <<"migrations">>, <<"database">>,
             <<"navigation">>, <<"bootstrap">>, <<"host">>, <<"port">>, <<"secret">>, <<"serviceSecret">>, <<"sessionDriver">>,
             <<"sessionDir">>, <<"sessionCookie">>, <<"sessionTtl">>, <<"sessionSecure">>, <<"cacheDriver">>, <<"cacheFileDir">>,
             <<"redisUrl">>, <<"mercureUrl">>, <<"mercureJwt">>, <<"mail">>, <<"storage">>, <<"oauth">>, <<"services">>, <<"limits">>,
             <<"trustedProxies">>, <<"csp">>],
    Letters = fun(K) -> lists:sort(string:to_graphemes(string:lowercase(K))) end,
    lists:append([lists:sublist([{K, N} || N <- Known, Letters(K) =:= Letters(N) orelse string:jaro_similarity(string:lowercase(K), string:lowercase(N)) > 0.9], 1)
                  || K <- Keys, not lists:member(K, Known)]).

%% Says once (per Erlang node) that a project uses an older key or folder
notice(Text) ->
    case persistent_term:get({?MODULE, notice, Text}, false) of
        true -> ok;
        false ->
            persistent_term:put({?MODULE, notice, Text}, true),
            io:format(standard_error, "~ts~n", [Text])
    end.

%% lyn.json's settings: none when there is no lyn.json; an error naming the file when it isn't a JSON object
read_json(Path) ->
    case file:read_file(Path) of
        {ok, Bin} ->
            %% (Windows editors may start the file with a byte order mark)
            Text = case Bin of <<16#EF, 16#BB, 16#BF, Rest/binary>> -> Rest; _ -> Bin end,
            case lyn_json:decode_safe(Text) of
                {ok, M} when is_map(M) -> M;
                _ ->
                    error({lyn_config_error, iolist_to_binary(
                        [unicode:characters_to_binary(Path),
                         <<" is not a JSON object. Fix it, or remove it to use the defaults (see docs/project-structure.md)">>])})
            end;
        {error, enoent} -> #{};
        {error, Why} ->
            error({lyn_config_error, iolist_to_binary(
                [<<"can't read ">>, unicode:characters_to_binary(Path), <<": ">>, file:format_error(Why)])})
    end.

%% A key that names a folder, a file or a word: a string. Left out or null, it is the default.
text_key(Key, Raw, Default) ->
    case maps:get(Key, Raw, null) of
        null -> Default;
        V when is_binary(V), V =/= <<>> -> V;
        _ -> wrong_key(Key, <<"a string">>, Default)
    end.

%% A key whose empty string means "none": a secret, a URL
opt_key(Key, Raw, Default) ->
    case maps:get(Key, Raw, null) of
        <<>> -> Default;
        _ -> text_key(Key, Raw, Default)
    end.

bool_key(Key, Raw, Default) ->
    case maps:get(Key, Raw, null) of
        null -> Default;
        V -> case parse_bool(V, undefined) of
                 undefined -> wrong_key(Key, <<"true or false">>, Default);
                 B -> B
             end
    end.

object_key(Key, Raw) ->
    case maps:get(Key, Raw, null) of
        null -> #{};
        M when is_map(M) -> M;
        _ -> wrong_key(Key, <<"an object">>, #{})
    end.

port_key(Raw) ->
    case parse_int(case maps:get(<<"port">>, Raw, null) of null -> 8080; V -> V end, -1) of
        %% (0: any free port, which tests use)
        P when P >= 0, P =< 65535 -> P;
        _ -> wrong_key(<<"port">>, <<"a port number (1-65535)">>, 8080)
    end.

name_value(Key, V) ->
    case is_binary(V) andalso string:trim(V) =/= <<>> of
        true -> V;
        false -> wrong_key(Key, <<"the app's name, a string">>, undefined)
    end.

%% A key with a wrong value: named once where the app starts, and by `lyne check`, `lyne build` and Studio's
%% diagnostics until it is right. The other keys still count.
wrong_key(Key, What, Default) ->
    Problem = <<"\"", Key/binary, "\" is ", What/binary>>,
    Wrong = case get(?WRONG_KEYS) of undefined -> []; W -> W end,
    put(?WRONG_KEYS, [Problem | lists:delete(Problem, Wrong)]),
    Default.

%% One without which the app must not start: no source folders, no app; no bootstrap, no sign-in and access rules
stop_key(Key, What) ->
    error({lyn_config_error, <<"lyn.json: \"", Key/binary, "\" is ", What/binary>>}).

load_dotenv(Path) ->
    case file:read_file(Path) of
        %% (UTF-16, as some Windows editors save it: no line of it would count)
        {ok, <<A, B, _/binary>>} when A =:= 16#FF, B =:= 16#FE; A =:= 16#FE, B =:= 16#FF ->
            error({lyn_config_error, <<"can't read ", (unicode:characters_to_binary(Path))/binary, ": it isn't saved as UTF-8 text">>});
        {ok, Bin} ->
            %% (a byte order mark isn't part of the first name)
            Text = case Bin of <<16#EF, 16#BB, 16#BF, Rest/binary>> -> Rest; _ -> Bin end,
            lists:foreach(fun parse_env_line/1, binary:split(Text, [<<"\r\n">>, <<"\n">>, <<"\r">>], [global])),
            ok;
        {error, enoent} ->
            ok;
        %% (without its settings an app may be another one: in development instead of production)
        {error, Why} ->
            error({lyn_config_error, iolist_to_binary([<<"can't read ">>, unicode:characters_to_binary(Path), <<": ">>, file:format_error(Why)])})
    end.

parse_env_line(Line0) ->
    %% .env is UTF-8 text; a line that isn't is read as Latin-1
    Line = string:trim(case unicode:characters_to_binary(Line0) of
                           Utf8 when is_binary(Utf8) -> Utf8;
                           _ -> unicode:characters_to_binary(Line0, latin1)
                       end),
    case Line of
        <<>> -> ok;
        <<"#", _/binary>> -> ok;
        _ ->
            Line1 = case Line of
                <<"export", C, Rest/binary>> when C =:= $\s; C =:= $\t -> string:trim(Rest);
                _ -> Line
            end,
            case binary:split(Line1, <<"=">>) of
                [K0, V0] ->
                    Name = string:trim(K0),
                    Value = env_value(V0),
                    %% (a variable can't be called "" or "A B", nor have a NUL in it)
                    case re:run(Name, <<"^[A-Za-z_][A-Za-z0-9_.]*\\z">>, [{capture, none}]) =:= match andalso binary:match(Value, <<0>>) =:= nomatch of
                        true -> set_dotenv(Name, Value);
                        false -> ok
                    end;
                _ ->
                    ok
            end
    end.

%% (what the process already has wins)
set_dotenv(Name, Value) ->
    K = binary_to_list(Name),
    os:getenv(K) =/= false orelse os:putenv(K, unicode:characters_to_list(Value)),
    persistent_term:put({?MODULE, dotenv_keys}, lists:usort([Name | persistent_term:get({?MODULE, dotenv_keys}, [])])).

%% What stands in the quotes, else everything up to a comment, which has a blank before it: `a#b` and `#fff` are values.
%% (A quote that isn't closed is a part of the value.)
env_value(Given) ->
    case re:run(Given, <<"^[ \\t]*([\"'])(.*?)\\1[ \\t]*(?:#.*)?\\z">>, [dotall, {capture, [2], binary}]) of
        {match, [Inner]} -> Inner;
        nomatch -> string:trim(hd(binary:split(Given, [<<" #">>, <<"\t#">>])))
    end.

%% The variables that .env files set (Studio's Environment section)
dotenv_keys() ->
    persistent_term:get({?MODULE, dotenv_keys}, []).

%% A variable's full value, if a .env file set it
dotenv_value(Key) when is_binary(Key) ->
    case lists:member(Key, dotenv_keys()) of
        true -> case os:getenv(binary_to_list(Key)) of false -> undefined; V -> unicode:characters_to_binary(V) end;
        false -> undefined
    end;
dotenv_value(_) -> undefined.

%% Every .env variable with the middle of its value hidden: `base••••••••21f3`. A value of fewer than 8 characters is
%% hidden whole, so that the ends never give most of it away, nor its length.
env_masked() ->
    [#{<<"key">> => K, <<"value">> => mask_middle(V), <<"masked">> => V =/= <<>>} || K <- dotenv_keys(), V <- [dotenv_value(K)], is_binary(V)].

mask_middle(<<>>) -> <<>>;
mask_middle(V) ->
    Dots = <<"••••••••"/utf8>>,
    case string:length(V) of
        Len when Len < 8 -> Dots;
        Len ->
            Keep = case Len >= 16 of true -> 4; false -> 2 end,
            iolist_to_binary([string:slice(V, 0, Keep), Dots, string:slice(V, Len - Keep)])
    end.

env(Key) ->
    env(Key, undefined).

env(Key, Default) ->
    K = to_list(Key),
    case os:getenv(K) of
        false -> Default;
        "" -> Default;
        Val -> unicode:characters_to_binary(Val)
    end.

resolve_path(#lyn_config{root = Root}, Rel) ->
    RelStr = to_list(Rel),
    case filename:pathtype(RelStr) of
        absolute -> unicode:characters_to_binary(RelStr);
        _ -> unicode:characters_to_binary(filename:absname(RelStr, to_list(Root)))
    end.

is_prod(#lyn_config{env = Env}) -> is_prod_name(Env).

%% A name nobody knows ("staging", a typo) must not open the development tools, so it counts as production.
is_prod_name(Env0) ->
    Env = string:lowercase(string:trim(Env0)),
    Env =/= <<>> andalso not lists:member(Env, [<<"development">>, <<"dev">>, <<"local">>, <<"test">>, <<"testing">>]).

unknown_name(Key, Given) ->
    Name = string:trim(Given),
    case is_prod_name(Name) andalso not lists:member(string:lowercase(Name), [<<"prod">>, <<"production">>]) of
        true ->
            Eq = case Key of <<"\"env\"", _/binary>> -> <<>>; _ -> <<"=">> end,
            Shown = re:replace(string:slice(Name, 0, 64), <<"[\\x00-\\x1f\\x7f-\\x9f]">>, <<" ">>, [global, unicode, {return, binary}]),
            notice(<<Key/binary, Eq/binary, Shown/binary, " counts as production. Where you develop, write local, development or test">>);
        false -> ok
    end.

%% The app's secret. Development makes one per project (`.lyn-cache/dev.secret`); production refuses to run
%% without its own, so this raises there instead of inventing a key that changes at every start.
secret_for(#lyn_config{secret = S, root = Root} = Cfg) ->
    case is_prod(Cfg) of
        true when byte_size(S) >= ?MIN_SECRET -> S;
        true -> error({lyn_config_error, secret_problem(S)});
        false when byte_size(S) >= 16 -> S;
        false -> ensure_secret(to_list(Root), false)
    end.

%% One key per use, so that something signed for one purpose is never valid for another.
%% Uses: session, access-token, file-url, live, service, admin.
-spec key_for(#lyn_config{}, binary()) -> binary().
key_for(#lyn_config{} = Cfg, Use) when is_binary(Use) ->
    crypto:mac(hmac, sha256, secret_for(Cfg), <<"lyn-key:", Use/binary>>).

%% Key for signed calls between services: LYN_SERVICE_SECRET, which all services share. Without it, development
%% derives one from the app's secret (services started from one project have that in common); production has
%% none, and then no signature is accepted.
-spec service_key(#lyn_config{}) -> binary() | undefined.
service_key(#lyn_config{service_secret = S} = Cfg) ->
    case is_prod(Cfg) of
        true when byte_size(S) >= ?MIN_SECRET -> S;
        true -> undefined;
        false when S =/= <<>> -> S;
        false -> key_for(Cfg, <<"service">>)
    end.

%% What must be right before a production server starts: `ok`, or the problem in words.
-spec check_production(#lyn_config{}) -> ok | {error, binary()}.
check_production(#lyn_config{secret = S, service_secret = SS} = Cfg) ->
    case is_prod(Cfg) of
        false -> ok;
        true when byte_size(S) < ?MIN_SECRET -> {error, secret_problem(S)};
        true when SS =/= <<>>, byte_size(SS) < ?MIN_SECRET ->
            {error, <<"LYN_SERVICE_SECRET is shorter than 32 characters.">>};
        true -> ok
    end.

secret_problem(<<>>) ->
    <<"Production needs LYN_SECRET (32 characters or more). Make one with: openssl rand -hex 32">>;
secret_problem(_) ->
    <<"LYN_SECRET is shorter than 32 characters. Make one with: openssl rand -hex 32">>.

ensure_secret(_Dir, true) ->
    <<>>;
ensure_secret(Dir, false) ->
    KeyFile = filename:join([Dir, ".lyn-cache", "dev.secret"]),
    case file:read_file(KeyFile) of
        {ok, Bin} when byte_size(Bin) >= 32 ->
            string:trim(Bin);
        _ ->
            Sec = hex(crypto:strong_rand_bytes(32)),
            _ = filelib:ensure_dir(KeyFile),
            _ = file:write_file(KeyFile, Sec),
            _ = file:change_mode(KeyFile, 8#600),
            Sec
    end.

hex(Bin) ->
    <<<<(hex_char(X bsr 4)), (hex_char(X band 15))>> || <<X>> <= Bin>>.

hex_char(N) when N < 10 -> $0 + N;
hex_char(N) -> $a + (N - 10).

parse_bool(true, _) -> true;
parse_bool(false, _) -> false;
parse_bool(<<"1">>, _) -> true;
parse_bool(<<"true">>, _) -> true;
parse_bool(<<"yes">>, _) -> true;
parse_bool(<<"0">>, _) -> false;
parse_bool(<<"false">>, _) -> false;
parse_bool(<<"no">>, _) -> false;
parse_bool(_, Def) -> Def.

parse_int(N, _) when is_integer(N) -> N;
parse_int(B, Def) when is_binary(B) ->
    try binary_to_integer(string:trim(B)) catch _:_ -> Def end;
parse_int(_, Def) -> Def.


to_list(B) when is_binary(B) -> unicode:characters_to_list(B);
to_list(L) when is_list(L) -> L.
