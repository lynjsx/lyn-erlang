-module(lyn_config).

-include("lyn.hrl").

-export([
    load/1,
    load_file/1,
    load_dotenv/1,
    env/1, env/2,
    resolve_path/2,
    is_prod/1,
    secret_for/1,
    key_for/2,
    service_key/1,
    check_production/1,
    dotenv_keys/0, dotenv_value/1, env_masked/0,
    notice/1
]).

-define(MIN_SECRET, 32).

-spec load(binary() | string()) -> #lyn_config{}.
load(Dir) ->
    load_file(Dir).

-spec load_file(binary() | string()) -> #lyn_config{}.
load_file(Dir0) ->
    Dir = filename:absname(to_list(Dir0)),
    RootBin = list_to_binary(Dir),
    load_dotenv(filename:join(Dir, ".env")),
    JsonPath = filename:join(Dir, "lyn.json"),
    Raw = case file:read_file(JsonPath) of
        {ok, Bin} ->
            case lyn_json:decode_safe(Bin) of
                {ok, M} when is_map(M) -> M;
                _ -> #{}
            end;
        _ ->
            #{}
    end,
    EnvName = string:lowercase(string:trim(to_bin(env(<<"LYN_ENV">>, maps:get(<<"env">>, Raw, <<"dev">>))))),
    IsProd = is_prod_name(EnvName),
    DebugDefault = not IsProd,
    %% Production never shows debug output, whatever LYN_DEBUG or lyn.json say
    Debug = (not IsProd) andalso parse_bool(env(<<"LYN_DEBUG">>, maps:get(<<"debug">>, Raw, DebugDefault)), DebugDefault),
    HotDefault = not IsProd,
    Hot = (not IsProd) andalso parse_bool(env(<<"LYN_HOT">>, maps:get(<<"hotReload">>, Raw, maps:get(<<"hot_reload">>, Raw, HotDefault))), HotDefault),
    StudioDefault = not IsProd,
    Studio = (not IsProd) andalso parse_bool(env(<<"LYN_STUDIO">>, maps:get(<<"studio">>, Raw, StudioDefault)), StudioDefault),
    %% The admin console is off in production until the app asks for it
    AdminDefault = not IsProd,
    Admin = parse_bool(env(<<"LYN_ADMIN">>, maps:get(<<"admin">>, Raw, AdminDefault)), AdminDefault),
    %% `sources`: a list of folders, or (as in ports with namespaces) an object whose keys are the folders
    Sources = case maps:get(<<"sources">>, Raw, [<<"ui">>]) of
        SM when is_map(SM) -> [to_bin(S) || S <- lists:sort(maps:keys(SM))];
        SL when is_list(SL) -> [to_bin(S) || S <- SL];
        S1 -> [to_bin(S1)]
    end,
    Name = case maps:get(<<"name">>, Raw, undefined) of
        undefined ->
            case maps:get(<<"title">>, Raw, undefined) of
                undefined -> undefined;
                T -> notice(<<"lyn.json: \"title\" is now \"name\"">>), to_bin(T)
            end;
        null -> undefined;
        N -> to_bin(N)
    end,
    Components = to_bin(maps:get(<<"components">>, Raw, <<"ui/components">>)),
    Pages = to_bin(maps:get(<<"pages">>, Raw, <<"ui/pages">>)),
    PublicDir = to_bin(maps:get(<<"public">>, Raw, <<"public">>)),
    CacheDir = to_bin(maps:get(<<"cache">>, Raw, <<".lyn-cache">>)),
    StorageDir = to_bin(maps:get(<<"storageDir">>, Raw, maps:get(<<"storage_dir">>, Raw, <<"storage">>))),
    MigDir = to_bin(maps:get(<<"migrations">>, Raw, <<"database/migrations">>)),
    DbPath = to_bin(env(<<"LYN_DB_PATH">>, maps:get(<<"database">>, Raw, <<"database/app.sqlite">>))),
    Nav = to_bin(maps:get(<<"navigation">>, Raw, <<"spa">>)),
    Bootstrap = case maps:get(<<"bootstrap">>, Raw, undefined) of
        undefined ->
            %% The standard place, also when lyn.json doesn't name it
            case filelib:is_regular(filename:join([Dir, "app", "bootstrap.erl"])) of
                true -> <<"app/bootstrap.erl">>;
                false -> undefined
            end;
        null -> undefined;
        B ->
            case B of
                <<"app/", _/binary>> -> ok;
                _ -> notice(<<"lyn.json: the bootstrap file now goes in app/ (\"bootstrap\": \"app/bootstrap.erl\")">>)
            end,
            to_bin(B)
    end,
    Host = to_bin(env(<<"HOST">>, maps:get(<<"host">>, Raw, <<"127.0.0.1">>))),
    Port = parse_int(env(<<"PORT">>, maps:get(<<"port">>, Raw, 8080)), 8080),
    %% (`lyn new` writes APP_KEY, as in every Lyn port; LYN_SECRET is the older name)
    Secret0 = to_bin(env(<<"LYN_SECRET">>, maps:get(<<"secret">>, Raw, env(<<"APP_KEY">>, <<>>)))),
    Secret = case Secret0 of
        <<>> -> ensure_secret(Dir, IsProd);
        S -> S
    end,
    ServiceSecret = to_bin(env(<<"LYN_SERVICE_SECRET">>, maps:get(<<"serviceSecret">>, Raw, <<>>))),
    SessDriver = to_bin(env(<<"LYN_SESSION_DRIVER">>, maps:get(<<"sessionDriver">>, Raw, <<"file">>))),
    SessDir = to_bin(maps:get(<<"sessionDir">>, Raw, <<".lyn-cache/sessions">>)),
    SessCookie = to_bin(maps:get(<<"sessionCookie">>, Raw, <<"lyn_session">>)),
    SessTtl = parse_int(maps:get(<<"sessionTtl">>, Raw, 86400), 86400),
    CacheDriver = to_bin(env(<<"LYN_CACHE_DRIVER">>, maps:get(<<"cacheDriver">>, Raw, <<"ets">>))),
    CacheFileDir = to_bin(maps:get(<<"cacheFileDir">>, Raw, <<".lyn-cache/cache">>)),
    RedisUrl = opt_bin(env(<<"REDIS_URL">>, maps:get(<<"redisUrl">>, Raw, undefined))),
    MercureUrl = opt_bin(env(<<"MERCURE_URL">>, maps:get(<<"mercureUrl">>, Raw, undefined))),
    MercureJwt = opt_bin(env(<<"MERCURE_JWT">>, maps:get(<<"mercureJwt">>, Raw, undefined))),
    Mail = maps:get(<<"mail">>, Raw, #{}),
    Storage = maps:get(<<"storage">>, Raw, #{}),
    OAuth = maps:get(<<"oauth">>, Raw, #{}),
    Services = maps:get(<<"services">>, Raw, #{}),
    Proxies = [to_bin(P) || P <- maps:get(<<"trustedProxies">>, Raw, [])],
    Csp = opt_bin(maps:get(<<"csp">>, Raw, undefined)),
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
        extra = Raw,
        name = Name,
        components = Components
    }.

%% Says once (per Erlang node) that a project uses an older key or folder
notice(Text) ->
    case persistent_term:get({?MODULE, notice, Text}, false) of
        true -> ok;
        false ->
            persistent_term:put({?MODULE, notice, Text}, true),
            io:format(standard_error, "~ts~n", [Text])
    end.

load_dotenv(Path) ->
    case file:read_file(Path) of
        {ok, Bin} ->
            Lines = binary:split(Bin, [<<"\r\n">>, <<"\n">>], [global]),
            lists:foreach(fun parse_env_line/1, Lines),
            ok;
        _ ->
            ok
    end.

parse_env_line(Line0) ->
    Line = string:trim(Line0),
    case Line of
        <<>> -> ok;
        <<"#", _/binary>> -> ok;
        _ ->
            Line1 = case Line of
                <<"export ", Rest/binary>> -> string:trim(Rest);
                _ -> Line
            end,
            case binary:split(Line1, <<"=">>) of
                [K0, V0] ->
                    K = binary_to_list(string:trim(K0)),
                    V = binary_to_list(unquote(string:trim(V0))),
                    case os:getenv(K) of
                        false -> os:putenv(K, V);
                        _ -> ok
                    end,
                    Keys = persistent_term:get({?MODULE, dotenv_keys}, []),
                    persistent_term:put({?MODULE, dotenv_keys}, lists:usort([list_to_binary(K) | Keys]));
                _ ->
                    ok
            end
    end.

unquote(Bin) ->
    Sz = byte_size(Bin),
    if
        Sz >= 2 ->
            First = binary:first(Bin),
            Last = binary:last(Bin),
            if
                (First =:= $" andalso Last =:= $") orelse (First =:= $' andalso Last =:= $') ->
                    binary:part(Bin, 1, Sz - 2);
                true -> Bin
            end;
        true -> Bin
    end.

%% The variables that .env files set (Studio's Environment section)
dotenv_keys() ->
    persistent_term:get({?MODULE, dotenv_keys}, []).

%% A variable's full value, if a .env file set it
dotenv_value(Key) when is_binary(Key) ->
    case lists:member(Key, dotenv_keys()) of
        true -> env(Key);
        false -> undefined
    end;
dotenv_value(_) -> undefined.

%% Every .env variable with the middle of its value hidden: `base…f3`
env_masked() ->
    [begin
         V = case env(K) of undefined -> <<>>; Val -> Val end,
         Len = string:length(V),
         Masked = if
             Len =:= 0 -> <<>>;
             Len =< 6 -> binary:copy(<<"•"/utf8>>, Len);
             true -> iolist_to_binary([string:slice(V, 0, 4), <<"…"/utf8>>, string:slice(V, Len - 2)])
         end,
         #{<<"key">> => K, <<"value">> => Masked, <<"masked">> => true}
     end || K <- dotenv_keys()].

env(Key) ->
    env(Key, undefined).

env(Key, Default) ->
    K = to_list(Key),
    case os:getenv(K) of
        false -> Default;
        "" -> Default;
        Val -> list_to_binary(Val)
    end.

resolve_path(#lyn_config{root = Root}, Rel) ->
    RelStr = to_list(Rel),
    case filename:pathtype(RelStr) of
        absolute -> list_to_binary(RelStr);
        _ -> list_to_binary(filename:absname(RelStr, to_list(Root)))
    end.

is_prod(#lyn_config{env = Env}) -> is_prod_name(Env).

is_prod_name(Env) -> Env =:= <<"prod">> orelse Env =:= <<"production">>.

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
parse_int(L, Def) when is_list(L) ->
    try list_to_integer(string:trim(L)) catch _:_ -> Def end;
parse_int(_, Def) -> Def.

opt_bin(undefined) -> undefined;
opt_bin(null) -> undefined;
opt_bin(<<>>) -> undefined;
opt_bin(V) -> to_bin(V).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> list_to_binary(L);
to_bin(I) when is_integer(I) -> integer_to_binary(I).

to_list(B) when is_binary(B) -> binary_to_list(B);
to_list(L) when is_list(L) -> L;
to_list(A) when is_atom(A) -> atom_to_list(A).
