-module(lyn_admin_edge_tests).
-include_lib("eunit/include/eunit.hrl").
-include("lyn.hrl").
-compile(nowarn_update_literal).

%% The Admin Console on the edges: every way in and out, accounts that change while signed in, sessions that
%% were tampered with, odd bodies and names, and what discovery makes of functions it has to guess about.

-define(ADMIN, #{<<"x-lyn-admin">> => <<"1">>}).
-define(SECRET, "0123456789abcdef0123456789abcdef").

app_files() ->
    #{
        "lyn.json" => <<"{\"name\": \"Edge 🎉 </script>\", \"sources\": [\"ui\"]}"/utf8>>,
        "ui/admin_ops.lyne" => <<"-module(admin_ops).
%% Server functions with no -admin: every name below makes discovery guess its type and inputs

%% Reads users from CSV text
-rpc.
import_users(Csv) -> #{<<\"rows\">> => length(binary:split(Csv, <<\"\\n\">>, [global]))}.

-rpc.
kpi_summary() -> #{<<\"users\">> => 3}.

-rpc.
audit_log() -> [#{<<\"at\">> => 1}].

-rpc.
signup_chart() -> [#{<<\"x\">> => 1, <<\"y\">> => 2}].

-rpc.
show_config() -> #{<<\"debug\">> => false}.

-rpc.
list_things() -> [].

-rpc.
purge_cache() -> ok.

-rpc.
update_profile(Email, Password, DueDate, WebsiteUrl, Notes, Age, Score, Active, Tags, Plain) ->
    #{email => Email, password => Password, due => DueDate, url => WebsiteUrl, notes => Notes, age => Age, score => Score,
      active => Active, tags => Tags, plain => Plain}.

-rpc.
fails() -> error(on_purpose).

-rpc.
refuses() -> lyn_rpc_error:raise(<<\"Not now\">>, 409, #{<<\"why\">> => <<\"busy\">>}).

-rpc.
invalid() -> lyn_rpc_error:raise(<<\"Check the form\">>, 422, #{<<\"email\">> => [<<\"is missing\">>]}).

-rpc.
gives_atom() -> done.

-rpc.
gives_tuple() -> {a, 1}.

-rpc.
gives_text_list() -> \"plain text\".

-rpc.
gives_list() -> [one, 2, <<\"three\">>].

-rpc.
gives_nested() -> #{1 => one, key => [<<\"x\">>], 1.5 => half}.

-rpc.
set_limit(N, Tags, Ratio) when is_integer(N), is_list(Tags), is_float(Ratio) -> #{n => N, tags => Tags, ratio => Ratio}.

-rpc.
weigh(W, Name, Who, Flag, {pair, _}, Opts) when is_number(W), is_atom(Name), is_binary(Who), is_boolean(Flag), is_map(Opts) -> W.

-rpc.
gives_response() -> lyn_response:json(#{<<\"made\">> => true}, 201).

-rpc.
gives_error_response() -> lyn_response:text(<<\"teapot\">>, 418).

-rpc.
gives_nested_response() -> [lyn_response:text(<<\"inside\">>)].
">>,
        "ui/api/admin_api.lyne" => <<"-module(edge_admin_api).

-route({get, \"/api/admin/users/:user_id::int\"}).
user(P) -> P.

-route({delete, \"/api/admin/users/:user_id\"}).
remove_user(P) -> #{<<\"removed\">> => maps:get(<<\"user_id\">>, P)}.

-route({post, \"/api/admin/files/*path\"}).
-admin(#{title => \"Upload\", group => \"Files\", fields => [{path, #{}}, {upload, #{type => file}}, {note, #{type => textarea, required => false}}]}).
upload(P) -> P.

-route({get, \"/api/admin/search\"}).
-admin(#{fields => [{q, #{label => \"Query\", placeholder => \"name\", help => \"Part of a name\"}},
                    {limit, #{type => number, default => 10, min => 1, max => 100, step => 5}},
                    {exact, #{type => checkbox}},
                    {filter, #{type => json, value_type => array}},
                    {kind, #{options => #{<<\"a\">> => <<\"Alpha\">>, <<\"b\">> => <<\"Beta\">>}}},
                    {mode, #{options => [{fast, \"Fast\"}, #{value => slow, label => \"Slow\"}, #{<<\"value\">> => <<\"mid\">>}, other]}},
                    {single, #{options => \"only\"}},
                    {rows, #{type => textarea, rows => 8}}]}).
search(P) -> P.

-route({post, \"/api/admin/echo\"}).
echo(P) -> P.

-route({get, \"/api/admin/guarded\"}).
-middleware(edge_admin_mw).
guarded(_) -> <<\"ran\">>.

-route({get, \"/api/admin\"}).
root(_) -> ok.

-route({get, \"/api/admin/typed/:f::float/:b::bool/:i::integer\"}).
typed(P) -> P.

-route({post, \"/api/admin/loose\"}).
-admin(#{fields => none, group => \"🎉\"}).
loose(P) -> P.

-route({post, \"/api/admin/odd_fields\"}).
-admin(#{fields => [{a, required}, {b, #{options => 5}}, {c, #{<<\"type\">> => <<\"textarea\">>, \"label\" => \"Text key\", 1 => one}}]}).
odd_fields(P) -> P.
"/utf8>>,
        "ui/plain.lyne" => <<"-module(edge_plain).\n-rpc.\nrename_note(Id, Title) -> {Id, Title}.\n">>,
        "ui/admin_first.lyne" => <<"-admin(true).\nfirst_thing() -> ok.\n">>,
        "ui/hidden.lyne" => <<"-module(edge_hidden).
-admin(#{hidden => true}).
admin_secret_tool() -> secret.

-admin(true).
plain_admin() -> plain.

-rpc.
-auth(#{role => <<\"admin\">>}).
role_map() -> ok.

-rpc.
-auth(#{role => \"superadmin\"}).
role_text() -> ok.

-admin(#{title => \"Ordered\", group => \"Zeta\", order => 1, group_order => 9, auto_load => false, submit_label => \"Go\",
         type => \"nonsense\", icon => \"star\", description => \"Given\", ability => \"zeta.use\", columns => [a, \"b\"]}).
ordered() -> ok.

-admin(#{title => \"Second\", group => \"Zeta\", group_order => 3}).
second() -> ok.
">>,
        "app/edge_admin_mw.erl" => <<"-module(edge_admin_mw).\n-export([call/2]).\n"
                                       "call(Req, Next) -> case lyn_request:header(Req, <<\"x-stop\">>, <<>>) of\n"
                                       "    <<\"json\">> -> lyn_response:json(#{<<\"error\">> => <<\"Stopped\">>}, 409);\n"
                                       "    <<\"text\">> -> lyn_response:text(<<\"plain stop\">>, 418);\n"
                                       "    <<\"ok\">> -> lyn_response:json(#{<<\"by\">> => <<\"middleware\">>});\n"
                                       "    _ -> Next(Req) end.\n">>
    }.

with_app(Fun) -> with_app(app_files(), Fun).
with_app(Files, Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    try lyn_db:close() catch _:_ -> ok end,
    Dir = lyn_test:tmp_dir("admin edge"),
    maps:foreach(fun(F, Text) ->
        Path = filename:join(Dir, F),
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path, Text)
    end, Files),
    Env = ["LYN_ENV", "LYN_ADMIN", "LYN_ADMIN_PASSWORD", "LYN_ADMIN_PASSWORD_HASH", "LYN_ADMIN_EMAIL", "LYN_ADMIN_USER", "LYN_ADMIN_HOSTS", "LYN_SECRET"],
    Saved = [{N, os:getenv(N)} || N <- Env],
    [os:unsetenv(N) || N <- Env],
    lyn_admin:configure(#{}),
    reset_limits(),
    try
        Fun(lyn_test:new(Dir), Dir)
    after
        [case V of false -> os:unsetenv(N); _ -> os:putenv(N, V) end || {N, V} <- Saved],
        lyn_admin:configure(#{}),
        lyn_auth:set_user_loader(undefined),
        reset_limits(),
        try lyn_db:close() catch _:_ -> ok end,
        file:del_dir_r(Dir)
    end.

reset_limits() ->
    [lyn_rate_limit:reset(<<"lyn_admin_login:", Ip/binary>>) || Ip <- [<<"127.0.0.1">> | [ip(N) || N <- lists:seq(1, 30)]]],
    [lyn_rate_limit:reset(<<"lyn_admin_login_account:", (binary:encode_hex(crypto:hash(sha256, A), lowercase))/binary>>)
     || A <- [<<"admin">>, <<"al@example.com">>, <<"ed@example.com">>, <<"boss@example.com">>, <<"ann">>]],
    ok.

ip(N) -> <<"198.51.100.", (integer_to_binary(N))/binary>>.

users(Dir) ->
    {ok, _} = lyn_db:connect(filename:join(Dir, "app.sqlite")),
    ok = lyn_db:exec_raw(<<"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, username TEXT, password_hash TEXT, role TEXT)">>),
    H = lyn_auth:hash_password(<<"right-password">>),
    _ = lyn_db:execute(<<"INSERT INTO users VALUES (1, 'Al', 'al@example.com', 'al', ?, 'admin'), (2, 'Ed', 'ed@example.com', 'ann', ?, 'member'), "
                         "(3, 'Boss', 'Boss@Example.com', NULL, ?, 'Owner')">>, [H, H, H]),
    ok.

status(R) -> maps:get(status, R).
json(R) -> maps:get(json, R).
header(R, H) -> maps:get(H, maps:get(headers, R), undefined).
client(R) -> maps:get(client, R).

aget(C, A) -> aget(C, A, #{}).
aget(C, A, Opts) -> lyn_test:get(C, <<"/_lyn/admin/api/", A/binary>>, Opts#{headers => maps:merge(?ADMIN, maps:get(headers, Opts, #{}))}).
apost(C, A, Body) -> apost(C, A, Body, #{}).
apost(C, A, Body, Opts) -> lyn_test:post_json(C, <<"/_lyn/admin/api/", A/binary>>, Body, Opts#{headers => maps:merge(?ADMIN, maps:get(headers, Opts, #{}))}).
araw(C, Method, A, Raw) ->
    lyn_test:dispatch(C, Method, <<"/_lyn/admin/api/", A/binary>>, Raw, #{headers => ?ADMIN#{<<"content-type">> => <<"application/json">>}}).
login(C, Email, Password) -> login(C, Email, Password, #{}).
login(C, Email, Password, Opts) -> apost(C, <<"login">>, #{<<"email">> => Email, <<"password">> => Password}, Opts).
invoke(C, Id) -> invoke(C, Id, #{}).
invoke(C, Id, Args) -> apost(C, <<"invoke">>, #{<<"id">> => Id, <<"args">> => Args}).
item(C, Id) ->
    [I] = [I || #{<<"id">> := X} = I <- maps:get(<<"items">>, json(aget(C, <<"schema">>))), X =:= Id],
    I.

%% ---------------------------------------------------------------------------------------------
%% Paths, methods, prefix

paths_and_methods_test() ->
    with_app(fun(C, _) ->
        ?assertEqual(200, status(lyn_test:dispatch(C, <<"HEAD">>, <<"/_lyn/admin">>, <<>>, #{}))),
        ?assertEqual(200, status(lyn_test:dispatch(C, <<"HEAD">>, <<"/_lyn/admin/login">>, <<>>, #{}))),
        ?assertEqual(200, status(lyn_test:get(C, <<"/_lyn/admin/">>))),
        ?assertEqual(405, status(lyn_test:post_json(C, <<"/_lyn/admin">>, #{}))),
        ?assertEqual(404, status(lyn_test:get(C, <<"/_lyn/admin/elsewhere">>))),
        [?assertEqual({A, 405}, {A, status(aget(C, A))}) || A <- [<<"login">>, <<"logout">>, <<"dev-login">>, <<"invoke">>]],
        [?assertEqual({A, 405}, {A, status(apost(C, A, #{}))}) || A <- [<<"rbac">>, <<"rbac/inspect">>, <<"docs">>]],
        [?assertEqual({A, 405}, {A, status(aget(C, A))}) || A <- [<<"rbac/permissions">>, <<"rbac/roles">>, <<"rbac/groups">>]],
        %% Another prefix: the old one is the app's again
        lyn_admin:configure(#{prefix => <<"/ops/">>}),
        ?assertEqual(<<"/ops">>, lyn_admin:prefix()),
        ?assertEqual(200, status(lyn_test:get(C, <<"/ops">>))),
        ?assertMatch(#{<<"prefix">> := <<"/ops">>}, json(lyn_test:get(C, <<"/ops/api/schema">>, #{headers => ?ADMIN}))),
        ?assertEqual(404, status(lyn_test:get(C, <<"/_lyn/admin">>))),
        lyn_admin:configure(#{prefix => <<"/">>}),
        ?assertEqual(<<"/_lyn/admin">>, lyn_admin:prefix()),
        ?assertNot(lyn_admin:handles(<<"/_lyn/adminx">>))
    end).

%% The name in lyn.json goes into the page as text and into its script as JSON that can't end the script
title_test() ->
    with_app(fun(C, _) ->
        Body = maps:get(body, lyn_test:get(C, <<"/_lyn/admin">>)),
        ?assertNotEqual(nomatch, binary:match(Body, <<"Edge 🎉 &lt;/script&gt; Admin"/utf8>>)),
        ?assertMatch(#{<<"title">> := <<"Edge 🎉 </script> Admin"/utf8>>}, json(aget(C, <<"schema">>))),
        lyn_admin:configure(#{studio_url => fun() -> <<"/studio-here">> end}),
        ?assertMatch(#{<<"studioUrl">> := <<"/studio-here">>}, json(aget(C, <<"schema">>))),
        lyn_admin:configure(#{studio_url => "/studio-text"}),
        ?assertMatch(#{<<"studioUrl">> := <<"/studio-text">>}, json(aget(C, <<"schema">>)))
    end).

%% ---------------------------------------------------------------------------------------------
%% Bodies

bodies_test() ->
    with_app(fun(C, Dir) ->
        users(Dir),
        In = client(apost(C, <<"dev-login">>, #{<<"id">> => 1})),
        [begin
             R = araw(case A of <<"login">> -> C; <<"dev-login">> -> C; _ -> In end, <<"POST">>, A, Raw),
             ?assertEqual({A, Raw, Want}, {A, Raw, status(R)}),
             ?assertMatch(#{<<"ok">> := false, <<"error">> := <<_/binary>>}, json(R))
         end || {A, Raw, Want} <- [
             {<<"login">>, <<"{">>, 400}, {<<"login">>, <<>>, 422}, {<<"login">>, <<"null">>, 400}, {<<"login">>, <<"[]">>, 400},
             {<<"login">>, <<"{\"username\": true, \"password\": \"x\"}">>, 422}, {<<"dev-login">>, <<"{">>, 400}, {<<"dev-login">>, <<"{\"id\": [1]}">>, 422},
             {<<"dev-login">>, <<"{\"id\": \"1x\"}">>, 403}, {<<"dev-login">>, <<"{\"id\": 1.0}">>, 422},
             {<<"login">>, <<"{\"email\": {\"a\": 1}, \"password\": \"x\"}">>, 422}, {<<"login">>, <<"{\"email\": \"a\", \"password\": [1]}">>, 422}, {<<"login">>, <<"{\"email\": \"  \", \"password\": \"x\"}">>, 422},
             {<<"dev-login">>, <<"{\"id\": null}">>, 422}, {<<"dev-login">>, <<"{}">>, 422},
             {<<"invoke">>, <<"{\"id\": 5}">>, 400}, {<<"invoke">>, <<"{\"id\": \" \"}">>, 400}, {<<"invoke">>, <<"{}">>, 400}, {<<"invoke">>, <<"{\"id\"">>, 400}, {<<"invoke">>, <<"[1]">>, 400},
             {<<"invoke">>, <<"{\"id\": \"  nope  \"}">>, 404},
             {<<"rbac/permissions">>, <<"[]">>, 400}, {<<"rbac/roles">>, <<"5">>, 400}, {<<"rbac/groups">>, <<"\"x\"">>, 400},
             {<<"rbac/permissions">>, <<"{\"key\": {\"a\": 1}}">>, 422}, {<<"rbac/permissions">>, <<"{\"key\": \"Bad key!\"}">>, 422}, {<<"rbac/permissions">>, <<"{\"key\": \"a\\u0000b\"}">>, 422},
             {<<"rbac/roles">>, <<"{\"name\": \"\"}">>, 422}, {<<"rbac/groups">>, <<"{\"name\": null}">>, 422},
             %% One field of the wrong type is refused by name, and nothing is saved
             {<<"rbac/roles">>, <<"{\"name\": [\"x\"]}">>, 422}, {<<"rbac/roles">>, <<"{\"name\": \"x\", \"id\": 1.5}">>, 422},
             {<<"rbac/roles">>, <<"{\"name\": \"x\", \"id\": -1}">>, 422}, {<<"rbac/roles">>, <<"{\"name\": \"x\", \"permissions\": \"a.b\"}">>, 422},
             {<<"rbac/roles">>, <<"{\"name\": \"x\", \"permissions\": [{\"a\": 1}]}">>, 422}, {<<"rbac/roles">>, <<"{\"name\": \"x\", \"slug\": {}}">>, 422},
             {<<"rbac/groups">>, <<"{\"name\": \"x\", \"roleIds\": 1}">>, 422}, {<<"rbac/groups">>, <<"{\"name\": \"x\", \"roleIds\": [true]}">>, 422},
             {<<"rbac/groups">>, <<"{\"name\": \"x\", \"memberIds\": {\"a\": 1}}">>, 422}, {<<"rbac/groups">>, <<"{\"name\": \"x\", \"memberIds\": [[1]]}">>, 422}]],
        ?assertMatch(#{<<"roles">> := [], <<"groups">> := []}, json(aget(In, <<"rbac">>))),
        [?assertEqual({A, Raw, Want}, {A, Raw, status(araw(In, <<"DELETE">>, A, Raw))})
         || {A, Raw, Want} <- [{<<"rbac/roles">>, <<"{}">>, 400}, {<<"rbac/roles">>, <<>>, 400}, {<<"rbac/groups">>, <<"{\"id\": \"x\"}">>, 422},
                               {<<"rbac/groups">>, <<"{\"id\": 0}">>, 400}, {<<"rbac/permissions">>, <<"[]">>, 400}, {<<"rbac/permissions">>, <<"{}">>, 400},
                               {<<"rbac/permissions">>, <<"{\"key\": 5.5}">>, 422}, {<<"rbac/permissions">>, <<"{\"key\": [\"a\"]}">>, 422}]],
        ?assertEqual(400, status(aget(In, <<"rbac/inspect">>))),
        %% Nobody has this id: said, rather than somebody without permissions. "007" is somebody else than 7.
        [?assertEqual({U, 404, <<"No user has the id ", U/binary>>}, {U, status(R), maps:get(<<"error">>, json(R))})
         || U <- [<<"999">>, <<"01">>, <<"1x">>, <<"99999999999999999999999">>], R <- [aget(In, <<"rbac/inspect?check=reports.view&userId=", U/binary>>)]],
        %% Arguments that aren't a map are no arguments
        ?assertMatch(#{<<"ok">> := true}, json(apost(In, <<"invoke">>, #{<<"id">> => <<"admin_rpc:admin_ops:kpi_summary">>, <<"args">> => <<"x">>}))),
        %% A path value the route can't take
        Bad = apost(In, <<"invoke">>, #{<<"id">> => <<"endpoint:GET:/api/admin/users/:user_id::int">>, <<"args">> => #{<<"user_id">> => <<"seven">>}}),
        ?assertMatch({422, #{<<"error">> := <<"'user_id' must be a whole number.">>}}, {status(Bad), json(Bad)})
    end).

%% ---------------------------------------------------------------------------------------------
%% Who gets in

guards_test() ->
    with_app(fun(C, _) ->
        %% Dev mode, someone else's computer, a proxy, another Host: no
        ?assertEqual(403, status(aget(C, <<"schema">>, #{remote_ip => <<"203.0.113.1">>}))),
        ?assertEqual(403, status(aget(C, <<"schema">>, #{headers => #{<<"host">> => <<"admin.example">>}}))),
        os:putenv("LYN_ADMIN_HOSTS", "admin.example"),
        ?assertEqual(200, status(aget(C, <<"schema">>, #{headers => #{<<"host">> => <<"admin.example">>}}))),
        os:unsetenv("LYN_ADMIN_HOSTS"),
        lyn_admin:configure(#{allowed_hosts => [<<"other.example">>]}),
        ?assertEqual(200, status(aget(C, <<"schema">>, #{headers => #{<<"host">> => <<"other.example:8080">>}}))),
        %% A guard that crashes
        lyn_admin:configure(#{guard => fun(_) -> error(boom) end}),
        ?assertEqual(403, status(aget(C, <<"schema">>))),
        ?assertEqual(403, status(lyn_test:get(C, <<"/_lyn/admin">>))),
        %% A guarded console checks Host only against names the app allows
        lyn_admin:configure(#{guard => fun(_) -> true end, allowed_hosts => [<<"ok.example">>]}),
        ?assertEqual(403, status(aget(C, <<"schema">>, #{headers => #{<<"host">> => <<"evil.example">>}}))),
        ?assertEqual(200, status(aget(C, <<"schema">>, #{headers => #{<<"host">> => <<"ok.example">>}, remote_ip => <<"203.0.113.1">>}))),
        %% Sign-in that isn't required: this computer in development
        lyn_admin:configure(#{authenticate => fun(_, _, _) -> false end, require_login => false}),
        ?assertEqual(200, status(aget(C, <<"schema">>))),
        ?assertEqual(403, status(aget(C, <<"schema">>, #{remote_ip => <<"203.0.113.1">>}))),
        %% require_login => true without a way to sign in: the sign-in page, which says there is none
        lyn_admin:configure(#{require_login => true}),
        ?assertEqual(401, status(aget(C, <<"schema">>))),
        ?assertEqual(400, status(apost(C, <<"login">>, #{<<"email">> => <<"a">>, <<"password">> => <<"b">>})))
    end).

production_test() ->
    Prod = (app_files())#{"lyn.json" => <<"{\"env\": \"production\", \"admin\": true, \"secret\": \"", ?SECRET, "\"}">>},
    with_app(Prod, fun(C, Dir) ->
        %% admin.access by default; nobody has it
        ?assertEqual(401, status(aget(C, <<"schema">>))),
        ?assertMatch(#{<<"error">> := <<"Unauthenticated">>}, json(aget(C, <<"schema">>))),
        ?assertEqual(403, status(apost(C, <<"dev-login">>, #{<<"id">> => 1}))),
        %% An authenticator, sign-in not required, in production: nobody
        lyn_admin:configure(#{authenticate => fun(_, _, _) -> true end, require_login => false}),
        ?assertEqual(403, status(aget(C, <<"schema">>))),
        %% Errors don't tell their insides in production
        lyn_admin:configure(#{authenticate => fun(_, _, _) -> true end}),
        In = client(login(C, <<"admin">>, <<"anything-at-all">>)),
        R = invoke(In, <<"admin_rpc:admin_ops:fails">>),
        ?assertMatch(#{<<"ok">> := false, <<"status">> := 500, <<"error">> := <<"Internal Server Error">>}, json(R)),
        users(Dir),
        lyn_admin:configure(#{}),
        %% A users table in production: still admin.access, given by role
        ?assertEqual(401, status(aget(C, <<"schema">>)))
    end).

ability_test() ->
    with_app(fun(C, Dir) ->
        users(Dir),
        lyn_permissions:define_role(<<"member">>, [<<"reports.view">>]),
        lyn_admin:configure(#{ability => <<"console.use">>}),
        %% Ed signs in but hasn't the ability: refused at sign-in
        R = login(C, <<"ed@example.com">>, <<"right-password">>),
        ?assertEqual(403, status(R)),
        ?assertMatch(<<"Account does not have the required 'console.use' permission.">>, maps:get(<<"error">>, json(R))),
        %% Signed in to the app but without the ability: 403 for the API, the forbidden page for the page
        lyn_permissions:define_role(<<"member">>, [<<"reports.view">>]),
        App = signed_in(C, #{<<"id">> => 2, <<"role">> => <<"member">>}),
        ?assertEqual(403, status(aget(App, <<"schema">>))),
        Page = lyn_test:get(App, <<"/_lyn/admin">>),
        ?assertEqual(403, status(Page)),
        ?assertNotEqual(nomatch, binary:match(maps:get(body, Page), <<"console.use">>)),
        %% With it
        lyn_permissions:define_role(<<"member">>, [<<"console.use">>]),
        ?assertEqual(200, status(aget(App, <<"schema">>))),
        %% Items with an ability the user hasn't are left out
        ?assertEqual([], [I || #{<<"id">> := <<"admin_rpc:edge_hidden:ordered">>} = I <- maps:get(<<"items">>, json(aget(App, <<"schema">>)))]),
        ?assertEqual(403, status(invoke(App, <<"admin_rpc:edge_hidden:ordered">>))),
        lyn_permissions:define_role(<<"member">>, [<<"console.use">>, <<"zeta.use">>]),
        ?assertEqual(200, status(invoke(App, <<"admin_rpc:edge_hidden:ordered">>))),
        %% The app's own policy for an item's ability says no in its own words, or fails: a JSON answer either way
        lyn_permissions:define_policy(<<"zeta.use">>, fun(_, _) -> lyn_rpc_error:raise(<<"Not during the audit">>, 409) end),
        Said = aget(App, <<"schema">>),
        ?assertMatch({409, #{<<"ok">> := false, <<"error">> := <<"Not during the audit">>}}, {status(Said), json(Said)}),
        lyn_permissions:define_policy(<<"zeta.use">>, fun(_, _) -> error(policy_broke) end),
        Broke = aget(App, <<"schema">>),
        ?assertMatch({500, #{<<"ok">> := false, <<"error">> := <<"error:policy_broke">>}}, {status(Broke), json(Broke)}),
        lyn_permissions:clear()
    end).

signed_in(Client, User) ->
    #{project := #{config := Cfg}} = Client,
    lyn_state:clear_req(),
    {Req, Meta} = lyn_auth:hydrate_request(lyn_request:new(#{method => <<"GET">>, path => <<"/">>}), Cfg),
    lyn_auth:login(User),
    #lyn_res{cookies = [Cookie | _]} = lyn_auth:persist_request_session(Req, lyn_response:text(<<>>), Meta, Cfg),
    [Pair | _] = binary:split(Cookie, <<";">>),
    [Name, Value] = binary:split(Pair, <<"=">>),
    lyn_state:clear_req(),
    Client#{cookies => maps:put(Name, Value, maps:get(cookies, Client))}.

%% ---------------------------------------------------------------------------------------------
%% Sign-in backends, and accounts that change afterwards

env_password_test() ->
    with_app(fun(C, _) ->
        os:putenv("LYN_ADMIN_PASSWORD", "first long password"),
        os:putenv("LYN_ADMIN_EMAIL", "Boss@Example.com"),
        ?assertEqual(401, status(login(C, <<"admin">>, <<"first long password">>))),
        In = login(C, <<"boss@example.com">>, <<"first long password">>),
        ?assertMatch(#{<<"user">> := #{<<"email">> := <<"Boss@Example.com">>, <<"role">> := <<"admin">>}}, json(In)),
        S = client(In),
        ?assertEqual(200, status(aget(S, <<"schema">>))),
        %% A new password signs the session out
        os:putenv("LYN_ADMIN_PASSWORD", "second long password"),
        ?assertEqual(401, status(aget(S, <<"schema">>))),
        %% A hash instead of the password
        os:unsetenv("LYN_ADMIN_PASSWORD"),
        os:putenv("LYN_ADMIN_PASSWORD_HASH", binary_to_list(lyn_auth:hash_password(<<"hashed one">>))),
        reset_limits(),
        ?assertEqual(401, status(login(C, <<"boss@example.com">>, <<"second long password">>))),
        S2 = client(login(C, <<"boss@example.com">>, <<"hashed one">>)),
        ?assertEqual(200, status(aget(S2, <<"schema">>))),
        %% Signing out
        ?assertMatch(#{<<"ok">> := true}, json(apost(S2, <<"logout">>, #{}))),
        ?assertEqual(401, status(aget(S2, <<"schema">>))),
        %% LYN_ADMIN_USER when there is no email
        os:unsetenv("LYN_ADMIN_EMAIL"),
        os:putenv("LYN_ADMIN_USER", "ops"),
        reset_limits(),
        ?assertEqual(200, status(login(C, <<"OPS">>, <<"hashed one">>)))
    end).

%% A session cookie that was changed is no session
tampered_session_test() ->
    with_app(fun(C, Dir) ->
        os:putenv("LYN_ADMIN_PASSWORD", "first long password"),
        S = client(login(C, <<"admin">>, <<"first long password">>)),
        ?assertEqual(200, status(aget(S, <<"schema">>))),
        Cookies = maps:get(cookies, S),
        Tampered = maps:map(fun(_, V) -> <<V/binary, "x">> end, Cookies),
        ?assertEqual(401, status(aget(S#{cookies => Tampered}, <<"schema">>))),
        Swapped = maps:map(fun(_, V) -> binary:replace(V, binary:part(V, 0, 1), <<"Z">>) end, Cookies),
        ?assertEqual(401, status(aget(S#{cookies => Swapped}, <<"schema">>))),
        ?assertEqual(401, status(aget(S#{cookies => #{}}, <<"schema">>))),
        %% A session that expired on the server is no session either
        ?assertEqual(200, status(aget(S, <<"schema">>))),
        Files = filelib:wildcard(filename:join([Dir, ".lyn-cache", "sessions", "*"])),
        ?assertNotEqual([], Files),
        [begin
             {ok, Json} = file:read_file(F),
             ok = file:write_file(F, lyn_json:encode((lyn_json:decode(Json))#{<<"exp">> => erlang:system_time(second) - 1}))
         end || F <- Files],
        ?assertEqual(401, status(aget(S, <<"schema">>)))
    end).

users_table_test() ->
    with_app(fun(C, Dir) ->
        users(Dir),
        %% By email whatever its case, by username; an unknown account takes as long and fails the same way
        ?assertEqual(200, status(login(C, <<"AL@example.com">>, <<"right-password">>))),
        reset_limits(),
        ?assertEqual(200, status(login(C, <<"boss@example.com">>, <<"right-password">>))),
        ?assertEqual(403, status(apost(C, <<"login">>, #{<<"username">> => <<"ann">>, <<"password">> => <<"right-password">>}))),
        ?assertEqual(401, status(login(C, <<"nobody@example.com">>, <<"right-password">>))),
        ?assertEqual(401, status(login(C, <<"al@example.com">>, <<"wrong">>))),
        reset_limits(),
        S = client(login(C, <<"al@example.com">>, <<"right-password">>)),
        ?assertMatch(#{<<"loggedIn">> := true, <<"user">> := #{<<"id">> := 1, <<"email">> := <<"al@example.com">>}}, json(aget(S, <<"schema">>))),
        %% Demoted while signed in: out
        _ = lyn_db:execute(<<"UPDATE users SET role = 'member' WHERE id = 1">>, []),
        ?assertEqual(401, status(aget(S, <<"schema">>))),
        _ = lyn_db:execute(<<"UPDATE users SET role = 'admin' WHERE id = 1">>, []),
        reset_limits(),
        S2 = client(login(C, <<"al@example.com">>, <<"right-password">>)),
        ?assertEqual(200, status(aget(S2, <<"schema">>))),
        %% A new password: out
        _ = lyn_db:execute(<<"UPDATE users SET password_hash = ? WHERE id = 1">>, [lyn_auth:hash_password(<<"changed">>)]),
        ?assertEqual(401, status(aget(S2, <<"schema">>))),
        %% Deleted: out
        reset_limits(),
        S3 = client(login(C, <<"al@example.com">>, <<"changed">>)),
        ?assertEqual(200, status(aget(S3, <<"schema">>))),
        _ = lyn_db:execute(<<"DELETE FROM users WHERE id = 1">>, []),
        ?assertEqual(401, status(aget(S3, <<"schema">>)))
    end).

%% A users table with only username and a plain `password` column (a hash in it)
username_table_test() ->
    with_app(fun(C, Dir) ->
        {ok, _} = lyn_db:connect(filename:join(Dir, "app.sqlite")),
        ok = lyn_db:exec_raw(<<"CREATE TABLE users (id TEXT PRIMARY KEY, username TEXT, password TEXT, role TEXT)">>),
        _ = lyn_db:execute(<<"INSERT INTO users VALUES ('u-1', 'root', ?, 'super_admin'), ('u-2', 'nohash', NULL, 'admin')">>,
                           [lyn_auth:hash_password(<<"pw-pw-pw-pw">>)]),
        ?assertEqual(200, status(login(C, <<"root">>, <<"pw-pw-pw-pw">>))),
        ?assertEqual(401, status(login(C, <<"nohash">>, <<"pw-pw-pw-pw">>)))
    end).

authenticate_test() ->
    with_app(fun(C, _) ->
        lyn_admin:configure(#{authenticate => fun(<<"yes">>, _, _) -> true;
                                                 (<<"map">>, _, _) -> #{name => <<"Atom Keys">>, role => <<"admin">>};
                                                 (<<"crash">>, _, _) -> error(boom);
                                                 (<<"odd">>, _, _) -> {ok, 1};
                                                 (_, _, _) -> false end}),
        ?assertMatch(#{<<"user">> := #{<<"id">> := <<"yes">>, <<"role">> := <<"admin">>}}, json(login(C, <<"yes">>, <<"p">>))),
        ?assertMatch(#{<<"user">> := #{<<"name">> := <<"Atom Keys">>, <<"id">> := null}}, json(login(C, <<"map">>, <<"p">>))),
        ?assertEqual(401, status(login(C, <<"crash">>, <<"p">>))),
        ?assertEqual(401, status(login(C, <<"odd">>, <<"p">>))),
        ?assertEqual(401, status(login(C, <<"no">>, <<"p">>)))
    end).

rate_limits_test() ->
    with_app(fun(C, _) ->
        os:putenv("LYN_ADMIN_PASSWORD", "first long password"),
        %% One account from many addresses: 20 tries, then 429
        Tries = [status(login(C, <<"admin">>, <<"guess">>, #{remote_ip => ip(N)})) || N <- lists:seq(1, 21)],
        ?assertEqual(lists:duplicate(20, 401) ++ [429], Tries),
        Last = login(C, <<"admin">>, <<"first long password">>, #{remote_ip => ip(22)}),
        ?assertEqual(429, status(Last)),
        ?assertMatch(<<_/binary>>, header(Last, <<"retry-after">>)),
        %% An address that signed in to the account before isn't held up by the others
        reset_limits(),
        ?assertEqual(200, status(login(C, <<"admin">>, <<"first long password">>, #{remote_ip => ip(23)}))),
        _ = [login(C, <<"admin">>, <<"guess">>, #{remote_ip => ip(N)}) || N <- lists:seq(1, 21)],
        lyn_rate_limit:reset(<<"lyn_admin_login:", (ip(23))/binary>>),
        ?assertEqual(200, status(login(C, <<"admin">>, <<"first long password">>, #{remote_ip => ip(23)})))
    end).

%% However many customers come before them, and in whatever case the role is written
administrators_behind_customers_test() ->
    with_app(fun(C, Dir) ->
        users(Dir),
        ok = lyn_db:exec_raw(<<"DELETE FROM users; WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1200) "
                               "INSERT INTO users (id, name, email, role) SELECT i, 'C' || i, 'c' || i || '@example.com', CASE i % 3 WHEN 0 THEN NULL ELSE 'customer' END FROM n; "
                               "INSERT INTO users (id, name, email, password_hash, role) VALUES (1201, 'Boss', 'boss@example.com', 'HUSH', ' Admin ')">>),
        Page = maps:get(body, lyn_test:get(C, <<"/_lyn/admin">>)),
        ?assertMatch({{_, _}, nomatch}, {binary:match(Page, <<"boss@example.com">>), binary:match(Page, [<<"c1@example.com">>, <<"c1200@example.com">>, <<"HUSH">>])}),
        ?assertEqual([#{<<"id">> => 1201}], [maps:with([<<"id">>, <<"password_hash">>], A) || A <- lyn_auth:accounts_with_role([<<"admin">>, <<"owner">>], 50)]),
        ?assertEqual([], lyn_auth:accounts_with_role([<<"owner">>], 50)),
        ?assertMatch(#{<<"user">> := #{<<"id">> := 1201}}, json(apost(C, <<"dev-login">>, #{<<"id">> => 1201}))),
        ?assertEqual(403, status(apost(C, <<"dev-login">>, #{<<"id">> => 1200})))
    end).

dev_login_test() ->
    with_app(fun(C, Dir) ->
        users(Dir),
        ?assertEqual(403, status(apost(C, <<"dev-login">>, #{<<"id">> => 2}))),
        ?assertEqual(403, status(apost(C, <<"dev-login">>, #{<<"id">> => 404}))),
        ?assertMatch(#{<<"user">> := #{<<"id">> := 3}}, json(apost(C, <<"dev-login">>, #{<<"id">> => <<"3">>}))),
        %% An id that JavaScript would round: as a text wherever the account is told, and given back so
        _ = lyn_db:execute(<<"INSERT INTO users (id, name, email, role) VALUES (9007199254740993, 'Big', 'big@example.com', 'admin'), (9007199254740992, 'Near', 'near@example.com', 'user')">>, []),
        Big = apost(C, <<"dev-login">>, #{<<"id">> => <<"9007199254740993">>}),
        ?assertMatch(#{<<"user">> := #{<<"id">> := <<"9007199254740993">>, <<"name">> := <<"Big">>}}, json(Big)),
        ?assertMatch(#{<<"user">> := #{<<"id">> := <<"9007199254740993">>}}, json(aget(client(Big), <<"schema">>))),
        %% Not from another computer, and not once the console has a password
        ?assertEqual(403, status(apost(C, <<"dev-login">>, #{<<"id">> => 1}, #{remote_ip => <<"203.0.113.1">>}))),
        os:putenv("LYN_ADMIN_PASSWORD", "first long password"),
        ?assertEqual(403, status(apost(C, <<"dev-login">>, #{<<"id">> => 1}))),
        Login = maps:get(body, lyn_test:get(C, <<"/_lyn/admin/login">>)),
        ?assertNotEqual(nomatch, binary:match(Login, <<"\"devAccounts\":[]">>))
    end).

%% ---------------------------------------------------------------------------------------------
%% Discovery

discovery_test() ->
    with_app(fun(C, _) ->
        lyn_admin:configure(#{include_all => false}),
        Items = maps:get(<<"items">>, json(aget(C, <<"schema">>))),
        Type = fun(Id) -> [T || #{<<"id">> := I, <<"type">> := T} <- Items, I =:= Id] end,
        ?assertEqual([<<"import">>], Type(<<"admin_rpc:admin_ops:import_users">>)),
        ?assertEqual([<<"stats">>], Type(<<"admin_rpc:admin_ops:kpi_summary">>)),
        ?assertEqual([<<"log">>], Type(<<"admin_rpc:admin_ops:audit_log">>)),
        ?assertEqual([<<"chart">>], Type(<<"admin_rpc:admin_ops:signup_chart">>)),
        ?assertEqual([<<"detail">>], Type(<<"admin_rpc:admin_ops:show_config">>)),
        ?assertEqual([<<"table">>], Type(<<"admin_rpc:admin_ops:list_things">>)),
        ?assertEqual([<<"action">>], Type(<<"admin_rpc:admin_ops:purge_cache">>)),
        ?assertEqual([<<"form">>], Type(<<"admin_rpc:admin_ops:update_profile">>)),
        ?assertEqual([<<"table">>], Type(<<"endpoint:GET:/api/admin/users/:user_id::int">>)),
        ?assertEqual([<<"action">>], Type(<<"endpoint:DELETE:/api/admin/users/:user_id">>)),
        ?assertEqual([<<"action">>], Type(<<"endpoint:POST:/api/admin/echo">>)),
        %% Danger and confirmation from the name or the method
        ?assertMatch(#{<<"danger">> := true, <<"confirm">> := <<"Are you sure you want to run Purge Cache?">>}, item(C, <<"admin_rpc:admin_ops:purge_cache">>)),
        ?assertMatch(#{<<"danger">> := true, <<"group">> := <<"Users">>, <<"path">> := <<"/api/admin/users/{user_id}">>},
                     item(C, <<"endpoint:DELETE:/api/admin/users/:user_id">>)),
        %% Inputs from argument names and guards
        #{<<"params">> := Ps} = item(C, <<"admin_rpc:admin_ops:update_profile">>),
        ?assertEqual([{<<"email">>, <<"email">>}, {<<"password">>, <<"password">>}, {<<"due_date">>, <<"date">>}, {<<"website_url">>, <<"url">>},
                      {<<"notes">>, <<"textarea">>}, {<<"age">>, <<"text">>}, {<<"score">>, <<"text">>}, {<<"active">>, <<"text">>},
                      {<<"tags">>, <<"text">>}, {<<"plain">>, <<"text">>}],
                     [{N, In} || #{<<"name">> := N, <<"input">> := In} <- Ps]),
        %% Hidden, plain -admin(true), conventions by role
        Ids = [I || #{<<"id">> := I} <- Items],
        ?assertNot(lists:member(<<"admin_rpc:edge_hidden:admin_secret_tool">>, Ids)),
        ?assert(lists:member(<<"admin_rpc:edge_hidden:plain_admin">>, Ids)),
        ?assert(lists:member(<<"rpc:edge_hidden:role_map">>, Ids) orelse lists:member(<<"admin_rpc:edge_hidden:role_map">>, Ids)),
        ?assert(lists:member(<<"rpc:edge_hidden:role_text">>, Ids) orelse lists:member(<<"admin_rpc:edge_hidden:role_text">>, Ids)),
        %% Everything an -admin map can say
        ?assertMatch(#{<<"title">> := <<"Ordered">>, <<"group">> := <<"Zeta">>, <<"order">> := 1, <<"groupOrder">> := 9, <<"autoLoad">> := false,
                       <<"submitLabel">> := <<"Go">>, <<"type">> := <<"custom">>, <<"icon">> := <<"star">>, <<"description">> := <<"Given">>,
                       <<"ability">> := <<"zeta.use">>, <<"columns">> := [<<"a">>, <<"b">>]}, item(C, <<"admin_rpc:edge_hidden:ordered">>)),
        %% A group's order is its smallest
        [Zeta] = [G || #{<<"name">> := <<"Zeta">>} = G <- maps:get(<<"groups">>, json(aget(C, <<"schema">>)))],
        ?assertMatch(#{<<"order">> := 3, <<"count">> := 2, <<"slug">> := <<"zeta">>}, Zeta),
        %% Registered groups win
        lyn_admin:group(<<"zeta">>, #{icon => <<"bolt">>, order => 0, description => <<"Registered">>}),
        try
            [Z2] = [G || #{<<"slug">> := <<"zeta">>} = G <- maps:get(<<"groups">>, json(aget(C, <<"schema">>)))],
            ?assertMatch(#{<<"order">> := 0, <<"icon">> := <<"bolt">>, <<"description">> := <<"Registered">>, <<"name">> := <<"zeta">>}, Z2)
        after persistent_term:erase({lyn_admin, groups}) end,
        %% Discovery off: only -admin items; include_all: everything
        lyn_admin:configure(#{auto_discover => false}),
        Off = [I || #{<<"id">> := I} <- maps:get(<<"items">>, json(aget(C, <<"schema">>)))],
        ?assertNot(lists:member(<<"admin_rpc:admin_ops:kpi_summary">>, Off)),
        ?assert(lists:member(<<"admin_rpc:edge_hidden:plain_admin">>, Off)),
        lyn_admin:configure(#{include_all => true}),
        All = maps:get(<<"items">>, json(aget(C, <<"schema">>))),
        ?assertMatch([#{<<"discovery">> := <<"convention">>}], [I || #{<<"id">> := <<"admin_rpc:admin_ops:kpi_summary">>} = I <- All]),
        %% What is only there because everything was asked for says so
        ?assertMatch([#{<<"discovery">> := <<"all">>, <<"type">> := <<"form">>}], [I || #{<<"id">> := <<"admin_rpc:edge_plain:rename_note">>} = I <- All]),
        ?assertNot(lists:member(<<"admin_rpc:edge_plain:rename_note">>, Ids)),
        lyn_admin:configure(#{include_all => true, auto_discover => false}),
        ?assertMatch(#{<<"discovery">> := <<"all">>}, item(C, <<"admin_rpc:admin_ops:kpi_summary">>))
    end).

fields_test() ->
    with_app(fun(C, _) ->
        #{<<"params">> := Up, <<"hasUpload">> := true} = item(C, <<"endpoint:POST:/api/admin/files/*path">>),
        ?assertEqual([{<<"path">>, <<"path">>}, {<<"upload">>, <<"file">>}, {<<"note">>, <<"body">>}], [{N, S} || #{<<"name">> := N, <<"source">> := S} <- Up]),
        ?assertMatch(#{<<"path">> := <<"/api/admin/files/{path}">>, <<"placeholders">> := [<<"path">>]}, item(C, <<"endpoint:POST:/api/admin/files/*path">>)),
        #{<<"params">> := Ps} = item(C, <<"endpoint:GET:/api/admin/search">>),
        P = maps:from_list([{N, X} || #{<<"name">> := N} = X <- Ps]),
        ?assertMatch(#{<<"label">> := <<"Query">>, <<"placeholder">> := <<"name">>, <<"help">> := <<"Part of a name">>, <<"source">> := <<"query">>}, maps:get(<<"q">>, P)),
        ?assertMatch(#{<<"valueType">> := <<"float">>, <<"input">> := <<"number">>, <<"default">> := 10, <<"min">> := 1, <<"max">> := 100, <<"step">> := 5}, maps:get(<<"limit">>, P)),
        ?assertMatch(#{<<"valueType">> := <<"bool">>, <<"input">> := <<"checkbox">>}, maps:get(<<"exact">>, P)),
        ?assertMatch(#{<<"valueType">> := <<"array">>, <<"input">> := <<"json">>}, maps:get(<<"filter">>, P)),
        ?assertMatch(#{<<"input">> := <<"select">>, <<"options">> := [#{<<"value">> := <<"a">>, <<"label">> := <<"Alpha">>}, #{<<"value">> := <<"b">>}]}, maps:get(<<"kind">>, P)),
        ?assertEqual([#{<<"value">> => <<"fast">>, <<"label">> => <<"Fast">>}, #{<<"value">> => <<"slow">>, <<"label">> => <<"Slow">>},
                      #{<<"value">> => <<"mid">>, <<"label">> => <<"mid">>}, #{<<"value">> => <<"other">>, <<"label">> => <<"other">>}],
                     maps:get(<<"options">>, maps:get(<<"mode">>, P))),
        ?assertMatch(#{<<"options">> := [#{<<"value">> := <<"only">>}]}, maps:get(<<"single">>, P)),
        ?assertMatch(#{<<"rows">> := 8, <<"input">> := <<"textarea">>}, maps:get(<<"rows">>, P))
    end).

%% ---------------------------------------------------------------------------------------------
%% Invoke: results of every kind, errors, middleware, endpoints

invoke_results_test() ->
    with_app(fun(C, _) ->
        Result = fun(Fn) -> maps:get(<<"result">>, json(invoke(C, <<"admin_rpc:admin_ops:", Fn/binary>>))) end,
        ?assertEqual(<<"done">>, Result(<<"gives_atom">>)),
        ?assertEqual(<<"{a,1}">>, Result(<<"gives_tuple">>)),
        ?assertEqual(<<"plain text">>, Result(<<"gives_text_list">>)),
        ?assertEqual([<<"one">>, 2, <<"three">>], Result(<<"gives_list">>)),
        ?assertEqual(#{<<"1">> => <<"one">>, <<"key">> => [<<"x">>], <<"1.5">> => <<"half">>}, Result(<<"gives_nested">>)),
        ?assertMatch(#{<<"rows">> := 3}, maps:get(<<"result">>, json(invoke(C, <<"admin_rpc:admin_ops:import_users">>, #{<<"csv">> => <<"a\nb\nc">>})))),
        %% Errors: the function's own status, validation, a crash with its reason in development
        Refused = invoke(C, <<"admin_rpc:admin_ops:refuses">>),
        ?assertMatch({409, #{<<"ok">> := false, <<"status">> := 409, <<"error">> := <<"Not now">>, <<"data">> := #{<<"why">> := <<"busy">>}}}, {status(Refused), json(Refused)}),
        Invalid = invoke(C, <<"admin_rpc:admin_ops:invalid">>),
        ?assertMatch({422, #{<<"errors">> := #{<<"email">> := [<<"is missing">>]}}}, {status(Invalid), json(Invalid)}),
        Crash = invoke(C, <<"admin_rpc:admin_ops:fails">>),
        ?assertMatch({500, #{<<"error">> := <<"error:on_purpose">>}}, {status(Crash), json(Crash)}),
        %% Named arguments: empty optional ones are left out, values keep their type, an id past 2^53 its digits
        R = json(invoke(C, <<"admin_rpc:admin_ops:update_profile">>, #{<<"email">> => <<"é@x.y"/utf8>>, <<"password">> => <<"p">>, <<"due_date">> => null,
                                                                        <<"website_url">> => <<>>, <<"notes">> => <<"line\nbreak \"quoted\" </script>">>,
                                                                        <<"age">> => 9007199254740993, <<"score">> => 1.5, <<"active">> => true,
                                                                        <<"tags">> => [<<"a">>], <<"plain">> => #{<<"k">> => <<"v">>}})),
        ?assertMatch(#{<<"ok">> := true, <<"result">> := #{<<"email">> := <<"é@x.y"/utf8>>, <<"age">> := 9007199254740993, <<"score">> := 1.5,
                                                            <<"active">> := true, <<"tags">> := [<<"a">>], <<"notes">> := <<"line\nbreak \"quoted\" </script>">>}}, R),
        %% Endpoints: path values, a body, a DELETE
        ?assertMatch(#{<<"result">> := #{<<"user_id">> := 42}},
                     json(invoke(C, <<"endpoint:GET:/api/admin/users/:user_id::int">>, #{<<"user_id">> => <<"42">>}))),
        ?assertMatch(#{<<"result">> := #{<<"removed">> := <<"a b/c">>}},
                     json(invoke(C, <<"endpoint:DELETE:/api/admin/users/:user_id">>, #{<<"user_id">> => <<"a b/c">>}))),
        ?assertMatch(#{<<"result">> := #{<<"extra">> := <<"ünï"/utf8>>, <<"n">> := 3}},
                     json(invoke(C, <<"endpoint:POST:/api/admin/echo">>, #{<<"extra">> => <<"ünï"/utf8>>, <<"n">> => 3}))),
        %% The endpoint's middleware decides first
        Mw = fun(Stop) -> json(apost(C, <<"invoke">>, #{<<"id">> => <<"endpoint:GET:/api/admin/guarded">>}, #{headers => #{<<"x-stop">> => Stop}})) end,
        ?assertMatch(#{<<"ok">> := true, <<"result">> := <<"ran">>}, Mw(<<"no">>)),
        ?assertMatch(#{<<"ok">> := false, <<"status">> := 409, <<"error">> := <<"Stopped">>}, Mw(<<"json">>)),
        ?assertMatch(#{<<"ok">> := false, <<"status">> := 418}, Mw(<<"text">>)),
        ?assertMatch(#{<<"ok">> := true, <<"result">> := #{<<"by">> := <<"middleware">>}}, Mw(<<"ok">>))
    end).

registered_test() ->
    with_app(fun(C, _) ->
        ?assertError({admin_register, _}, lyn_admin:register(<<"bad">>, fun(_, _) -> ok end, #{fields => [{a, #{}}]})),
        ok = lyn_admin:register(<<"greet">>, fun(Name, Times) -> binary:copy(Name, Times) end,
                                #{title => <<"Greet">>, group => <<"Fun">>, fields => [{name, #{default => <<"hi">>, required => false}}, {times, #{type => number, value_type => int}}]}),
        ok = lyn_admin:register(<<"boom">>, fun() -> error(kaput) end, #{}),
        ok = lyn_admin:register(<<"rpc_err">>, fun() -> lyn_rpc_error:raise(<<"Gone">>, 410) end, #{}),
        try
            ?assertMatch(#{<<"kind">> := <<"admin_rpc">>, <<"discovery">> := <<"registered">>, <<"group">> := <<"Fun">>}, item(C, <<"registered:greet">>)),
            ?assertMatch(#{<<"result">> := <<"hihi">>}, json(invoke(C, <<"registered:greet">>, #{<<"times">> => 2, <<"name">> => <<>>}))),
            ?assertMatch(#{<<"result">> := <<"yoyoyo">>}, json(invoke(C, <<"registered:greet">>, #{<<"times">> => 3, <<"name">> => <<"yo">>}))),
            ?assertEqual(500, status(invoke(C, <<"registered:boom">>))),
            ?assertEqual(410, status(invoke(C, <<"registered:rpc_err">>)))
        after [lyn_admin:unregister(N) || N <- [<<"greet">>, <<"boom">>, <<"rpc_err">>]] end
    end).

%% Two items registered and invoked at once, and the same sign-in twice at once
twice_at_once_test() ->
    with_app(fun(C, _) ->
        os:putenv("LYN_ADMIN_PASSWORD", "first long password"),
        Self = self(),
        [spawn(fun() -> Self ! {done, status(login(C, <<"admin">>, <<"first long password">>))} end) || _ <- [1, 2]],
        ?assertEqual([200, 200], [receive {done, S} -> S after 20000 -> timeout end || _ <- [1, 2]])
    end).

%% ---------------------------------------------------------------------------------------------
%% Access Control on the edges

rbac_edges_test() ->
    with_app(fun(C, Dir) ->
        %% No database: it says so
        ?assertMatch(#{<<"dbAvailable">> := false, <<"roles">> := [], <<"groups">> := []}, json(aget(C, <<"rbac">>))),
        ?assertEqual(422, status(apost(C, <<"rbac/roles">>, #{<<"name">> => <<"X">>}))),
        users(Dir),
        A = client(apost(C, <<"dev-login">>, #{<<"id">> => 1})),
        %% Names with quotes, emoji, </script>, a newline
        Odd = <<"Ed's \"crew\" 🎉 </script>\nnext"/utf8>>,
        #{<<"role">> := #{<<"id">> := R1} = Role} = json(apost(A, <<"rbac/roles">>, #{<<"name">> => Odd, <<"description">> => Odd,
                                                                                       <<"permissions">> => [<<"Reports.*">>, <<"reports.view">>, <<"reports.view">>]})),
        ?assertMatch(#{<<"name">> := Odd, <<"permissions">> := [<<"reports.*">>, <<"reports.view">>]}, Role),
        ?assertMatch(<<_/binary>>, maps:get(<<"slug">>, Role)),
        %% The same slug twice
        ?assertEqual(422, status(apost(A, <<"rbac/roles">>, #{<<"name">> => <<"Other">>, <<"slug">> => maps:get(<<"slug">>, Role)}))),
        %% Updating by id, a string id, an id that isn't there
        ?assertMatch(#{<<"role">> := #{<<"name">> := <<"Renamed">>}},
                     json(apost(A, <<"rbac/roles">>, #{<<"id">> => integer_to_binary(R1), <<"name">> => <<"Renamed">>, <<"permissions">> => []}))),
        ?assertEqual(422, status(apost(A, <<"rbac/roles">>, #{<<"id">> => 999, <<"name">> => <<"Ghost">>}))),
        %% A role that doesn't exist: a later one could get its id, with permissions that nobody could judge here
        NoRole = apost(A, <<"rbac/groups">>, #{<<"name">> => <<"Grp">>, <<"roleIds">> => [R1, 999]}),
        ?assertEqual({422, <<"Role #999 not found.">>}, {status(NoRole), maps:get(<<"error">>, json(NoRole))}),
        ?assertMatch(#{<<"groups">> := []}, json(aget(A, <<"rbac">>))),
        %% Members needn't exist (the app may keep its accounts elsewhere); their ids are text
        G = apost(A, <<"rbac/groups">>, #{<<"name">> => <<"Grp">>, <<"roleIds">> => [R1, integer_to_binary(R1)], <<"memberIds">> => [2, 9007199254740993, <<"x">>, <<" ">>]}),
        ?assertEqual(200, status(G)),
        #{<<"group">> := #{<<"id">> := G1, <<"roleIds">> := [R1], <<"roles">> := [#{<<"id">> := R1}],
                           <<"memberIds">> := [<<"2">>, <<"9007199254740993">>, <<"x">>]}} = json(G),
        Rbac = json(aget(A, <<"rbac">>)),
        ?assertMatch([#{<<"id">> := G1}], maps:get(<<"groups">>, Rbac)),
        ?assertEqual(3, length(maps:get(<<"users">>, Rbac))),
        %% Inspect: by string id, with a check that fails, and a wildcard
        I = json(aget(A, <<"rbac/inspect?userId=2&check=reports.anything">>)),
        ?assertMatch(#{<<"check">> := #{<<"allowed">> := false}}, I),
        _ = json(apost(A, <<"rbac/roles">>, #{<<"id">> => R1, <<"name">> => <<"Renamed">>, <<"permissions">> => [<<"reports.*">>]})),
        ?assertMatch(#{<<"check">> := #{<<"allowed">> := true}}, json(aget(A, <<"rbac/inspect?userId=2&check=reports.anything">>))),
        %% Custom permissions: labels with odd text; deleting one that is used by code is refused, a custom one isn't
        ?assertMatch(#{<<"permission">> := #{<<"label">> := Odd}},
                     json(apost(A, <<"rbac/permissions">>, #{<<"key">> => <<"odd.key">>, <<"label">> => Odd, <<"category">> => <<>>}))),
        ?assertMatch(#{<<"deleted">> := true}, json(araw(A, <<"DELETE">>, <<"rbac/permissions">>, <<"{\"key\": \"odd.key\"}">>))),
        ?assertMatch(#{<<"deleted">> := false}, json(araw(A, <<"DELETE">>, <<"rbac/permissions">>, <<"{\"key\": \"never.made\"}">>))),
        %% Deleting twice
        ?assertMatch(#{<<"deleted">> := true}, json(araw(A, <<"DELETE">>, <<"rbac/groups">>, iolist_to_binary(["{\"id\": ", integer_to_binary(G1), "}"])))),
        ?assertMatch(#{<<"deleted">> := false}, json(araw(A, <<"DELETE">>, <<"rbac/groups">>, iolist_to_binary(["{\"id\": ", integer_to_binary(G1), "}"])))),
        ?assertMatch(#{<<"deleted">> := true}, json(araw(A, <<"DELETE">>, <<"rbac/roles">>, iolist_to_binary(["{\"id\": \"", integer_to_binary(R1), "\"}"])))),
        %% Someone with admin.rbac who isn't an administrator may only grant what they hold
        lyn_permissions:define_role(<<"member">>, [<<"admin.rbac">>, <<"reports.view">>]),
        try
            Ed = signed_in(C, #{<<"id">> => 2, <<"role">> => <<"member">>}),
            lyn_admin:configure(#{ability => <<"admin.rbac">>}),
            ?assertEqual(200, status(aget(Ed, <<"rbac">>))),
            ?assertEqual(200, status(apost(Ed, <<"rbac/roles">>, #{<<"name">> => <<"Viewers">>, <<"permissions">> => [<<"reports.view">>]}))),
            Denied = apost(Ed, <<"rbac/roles">>, #{<<"name">> => <<"Bosses">>, <<"permissions">> => [<<"billing.refund">>]}),
            ?assertEqual(403, status(Denied)),
            ?assertMatch(<<"This needs the 'billing.refund' permission", _/binary>>, maps:get(<<"error">>, json(Denied)))
        after lyn_permissions:clear() end
    end).

%% ---------------------------------------------------------------------------------------------
%% More of what discovery makes of odd declarations, and results of every shape

more_discovery_test() ->
    with_app(fun(C, Dir) ->
        P = fun(Id) -> [{N, In, V} || #{<<"name">> := N, <<"input">> := In, <<"valueType">> := V} <- maps:get(<<"params">>, item(C, Id))] end,
        %% Guards say what the inputs are
        ?assertEqual([{<<"n">>, <<"number">>, <<"int">>}, {<<"tags">>, <<"json">>, <<"array">>}, {<<"ratio">>, <<"number">>, <<"float">>}],
                     P(<<"admin_rpc:admin_ops:set_limit">>)),
        ?assertEqual([{<<"w">>, <<"float">>}, {<<"name">>, <<"mixed">>}, {<<"who">>, <<"string">>}, {<<"flag">>, <<"bool">>},
                      {<<"arg">>, <<"mixed">>}, {<<"opts">>, <<"array">>}],
                     [{N, V} || {N, _, V} <- P(<<"admin_rpc:admin_ops:weigh">>)]),
        %% On this computer in development, without accounts: items that name an ability are there too
        ?assertMatch(#{<<"ability">> := <<"zeta.use">>}, item(C, <<"admin_rpc:edge_hidden:ordered">>)),
        ?assertEqual(200, status(invoke(C, <<"admin_rpc:edge_hidden:ordered">>))),
        %% Only the project's own functions: not a module compiled from elsewhere (as Studio does for a demo)
        _ = lyn_file_compiler:compile_and_load(<<"-module(edge_elsewhere).\n-admin(\"Far away\").\nfar() -> <<\"ran\">>.\n">>,
                                               #{file => <<"/nowhere/elsewhere.lyne">>}),
        ?assertEqual([], [I || #{<<"id">> := Id} = I <- maps:get(<<"items">>, json(aget(C, <<"schema">>))),
                               binary:match(Id, <<"edge_elsewhere">>) =/= nomatch]),
        ?assertEqual(404, status(invoke(C, <<"admin_rpc:edge_elsewhere:far">>))),
        %% A path with nothing but api/admin, fields that aren't a list, a group with nothing for a slug
        ?assertMatch(#{<<"group">> := <<"General">>}, item(C, <<"endpoint:GET:/api/admin">>)),
        %% ("General" has that slug: two groups never share a tab)
        ?assertMatch(#{<<"params">> := [], <<"icon">> := <<>>, <<"group">> := <<"🎉"/utf8>>, <<"groupSlug">> := <<"general-2">>},
                     item(C, <<"endpoint:POST:/api/admin/loose">>)),
        %% Field options that aren't a map, options that aren't a list, keys as text
        ?assertEqual([{<<"a">>, <<"text">>, <<"string">>}, {<<"b">>, <<"text">>, <<"string">>}, {<<"c">>, <<"textarea">>, <<"string">>}],
                     P(<<"endpoint:POST:/api/admin/odd_fields">>)),
        #{<<"params">> := [_, #{<<"options">> := []}, #{<<"label">> := <<"Text key">>}]} = item(C, <<"endpoint:POST:/api/admin/odd_fields">>),
        %% The comment above a function is its description; none for a function on a file's first line, or a file that can't be read
        ?assertMatch(#{<<"description">> := <<"Reads users from CSV text">>},
                     item(C, <<"admin_rpc:admin_ops:import_users">>)),
        [First] = [I || #{<<"id">> := Id} = I <- maps:get(<<"items">>, json(aget(C, <<"schema">>))), binary:match(Id, <<"first_thing">>) =/= nomatch],
        ?assertMatch(#{<<"description">> := <<>>}, First),
        Ops = filename:join(Dir, "ui/admin_ops.lyne"),
        ok = file:change_mode(Ops, 8#000),
        try ?assertMatch(#{<<"description">> := <<>>}, item(C, <<"admin_rpc:admin_ops:import_users">>))
        after file:change_mode(Ops, 8#644) end
    end).

more_results_test() ->
    with_app(fun(C, _) ->
        %% A response of the function's own: its status and body
        ?assertMatch({200, #{<<"ok">> := true, <<"status">> := 201, <<"result">> := #{<<"made">> := true}}},
                     {status(invoke(C, <<"admin_rpc:admin_ops:gives_response">>)), json(invoke(C, <<"admin_rpc:admin_ops:gives_response">>))}),
        Tea = invoke(C, <<"admin_rpc:admin_ops:gives_error_response">>),
        ?assertMatch({418, #{<<"ok">> := false, <<"status">> := 418, <<"result">> := <<"teapot">>}}, {status(Tea), json(Tea)}),
        ?assertMatch(#{<<"result">> := [<<"inside">>]}, json(invoke(C, <<"admin_rpc:admin_ops:gives_nested_response">>))),
        ?assertMatch(#{<<"result">> := #{<<"1.5">> := <<"half">>}}, json(invoke(C, <<"admin_rpc:admin_ops:gives_nested">>))),
        ?assertMatch(#{<<"result">> := #{<<"n">> := 3, <<"ratio">> := 0.5}},
                     json(invoke(C, <<"admin_rpc:admin_ops:set_limit">>, #{<<"n">> => 3, <<"tags">> => [], <<"ratio">> => 0.5}))),
        %% Path values the route can't take, each type
        Typed = fun(F, B, I) -> json(invoke(C, <<"endpoint:GET:/api/admin/typed/:f::float/:b::bool/:i::integer">>,
                                            #{<<"f">> => F, <<"b">> => B, <<"i">> => I})) end,
        ?assertMatch(#{<<"result">> := #{<<"f">> := 1.5, <<"b">> := true, <<"i">> := 7}}, Typed(<<"1.5">>, <<"true">>, <<"7">>)),
        ?assertMatch(#{<<"result">> := #{<<"f">> := 2.0, <<"b">> := false}}, Typed(2, <<"0">>, 7)),
        ?assertMatch(#{<<"error">> := <<"'f' must be a number.">>}, Typed(<<"x">>, <<"true">>, <<"7">>)),
        ?assertMatch(#{<<"error">> := <<"'b' must be true or false.">>}, Typed(<<"1">>, <<"maybe">>, <<"7">>)),
        ?assertMatch(#{<<"error">> := <<"'i' must be a whole number.">>}, Typed(<<"1">>, <<"1">>, <<"7.5">>)),
        %% Registered with keys as text
        ok = lyn_admin:register(<<"texty">>, fun(V) -> V end, #{<<"title">> => <<"Text keys">>, "group" => "Odd", 7 => seven,
                                                                 fields => [{<<"v">>, #{"type" => "textarea"}}]}),
        try
            ?assertMatch(#{<<"title">> := <<"Text keys">>, <<"group">> := <<"Odd">>, <<"params">> := [#{<<"input">> := <<"textarea">>}]},
                         item(C, <<"registered:texty">>)),
            ?assertMatch(#{<<"result">> := <<"é"/utf8>>}, json(invoke(C, <<"registered:texty">>, #{<<"v">> => <<"é"/utf8>>})))
        after lyn_admin:unregister(<<"texty">>) end
    end).

%% Accounts that change under a signed-in console, and the users tables apps really have
more_accounts_test() ->
    with_app(fun(C, Dir) ->
        users(Dir),
        %% The email exactly as stored
        ?assertEqual(200, status(login(C, <<"Boss@Example.com">>, <<"right-password">>))),
        reset_limits(),
        S = client(login(C, <<"al@example.com">>, <<"right-password">>)),
        ?assertEqual(200, status(aget(S, <<"schema">>))),
        %% The users table went away: so did the console's session (this computer in development still opens the console,
        %% as it does with no way to sign in)
        ok = lyn_db:exec_raw(<<"ALTER TABLE users RENAME TO people">>),
        ?assertMatch({200, #{<<"mode">> := <<"dev-loopback">>, <<"loginAvailable">> := false}}, {status(aget(S, <<"schema">>)), json(aget(S, <<"schema">>))}),
        ?assertEqual(403, status(aget(S, <<"schema">>, #{remote_ip => <<"203.0.113.9">>}))),
        %% A users table without an id column: signs in, and stays signed in
        ok = lyn_db:exec_raw(<<"CREATE TABLE users (email TEXT PRIMARY KEY, password_hash TEXT, role TEXT)">>),
        _ = lyn_db:execute(<<"INSERT INTO users VALUES ('ops@example.com', ?, 'admin')">>, [lyn_auth:hash_password(<<"pw-pw-pw-pw">>)]),
        reset_limits(),
        In = login(C, <<"ops@example.com">>, <<"pw-pw-pw-pw">>),
        ?assertMatch({200, #{<<"user">> := #{<<"email">> := <<"ops@example.com">>}}}, {status(In), json(In)}),
        S2 = client(In),
        ?assertMatch({200, #{<<"loggedIn">> := true}}, {status(aget(S2, <<"schema">>)), json(aget(S2, <<"schema">>))}),
        %% ...until its password changes
        _ = lyn_db:execute(<<"UPDATE users SET password_hash = 'changed'">>, []),
        ?assertEqual(401, status(aget(S2, <<"schema">>))),
        %% A table with neither id nor email: by username
        ok = lyn_db:exec_raw(<<"DROP TABLE users">>),
        ok = lyn_db:exec_raw(<<"CREATE TABLE users (username TEXT, password_hash TEXT, role TEXT)">>),
        _ = lyn_db:execute(<<"INSERT INTO users VALUES ('root', ?, 'admin')">>, [lyn_auth:hash_password(<<"pw-pw-pw-pw">>)]),
        reset_limits(),
        S3 = client(login(C, <<"root">>, <<"pw-pw-pw-pw">>)),
        ?assertEqual(200, status(aget(S3, <<"schema">>))),
        _ = lyn_db:execute(<<"UPDATE users SET role = 'member'">>, []),
        ?assertEqual(401, status(aget(S3, <<"schema">>))),
        %% Signed in, then the table loses every column that finds an account: signed out
        _ = lyn_db:execute(<<"UPDATE users SET role = 'admin'">>, []),
        reset_limits(),
        S4 = client(login(C, <<"root">>, <<"pw-pw-pw-pw">>)),
        ?assertEqual(200, status(aget(S4, <<"schema">>))),
        ok = lyn_db:exec_raw(<<"ALTER TABLE users RENAME COLUMN username TO handle">>),
        ?assertEqual(401, status(aget(S4, <<"schema">>)))
    end).

%% Without a loaded project the console can't tell development from production: it acts as in production
no_project_is_strict_test() ->
    with_app(fun(C, _) ->
        ?assertEqual(200, status(aget(C, <<"schema">>))),
        Current = lyn_project:current(),
        lyn_state:delete_global(project, current),
        try
            R = aget(C, <<"schema">>),
            ?assertMatch({401, #{<<"ok">> := false}}, {status(R), json(R)})
        after lyn_state:put_global(project, current, Current) end,
        ?assertEqual(200, status(aget(C, <<"schema">>)))
    end).

more_dev_accounts_test() ->
    with_app(fun(C, Dir) ->
        users(Dir),
        _ = lyn_db:execute(<<"INSERT INTO users (id, name, email, role) VALUES (4, NULL, NULL, 'admin')">>, []),
        Page = maps:get(body, lyn_test:get(C, <<"/_lyn/admin/login">>)),
        [?assertNotEqual({F, nomatch}, {F, binary:match(Page, F)}) || F <- [<<"\"id\":4,">>, <<"\"name\":null">>, <<"\"email\":null">>]],
        lyn_auth:set_accounts_resolver(fun(_) -> [#{<<"id">> => <<"r-1">>, <<"name">> => null, <<"role">> => <<"Admin">>},
                                                  #{<<"id">> => undefined, <<"email">> => undefined, <<"role">> => <<"admin">>}] end),
        try
            Page2 = maps:get(body, lyn_test:get(C, <<"/_lyn/admin/login">>)),
            [?assertNotEqual({F, nomatch}, {F, binary:match(Page2, F)}) || F <- [<<"\"id\":\"r-1\"">>, <<"\"role\":\"Admin\"">>,
                                                                              <<"{\"email\":null,\"id\":null">>]],
            ?assertEqual(nomatch, binary:match(Page2, <<"\"id\":4,">>)),
            ?assertMatch(#{<<"user">> := #{<<"id">> := <<"r-1">>}}, json(apost(C, <<"dev-login">>, #{<<"id">> => <<"r-1">>})))
        after lyn_auth:set_accounts_resolver(undefined) end
    end).

more_rbac_test() ->
    with_app(fun(C, Dir) ->
        users(Dir),
        %% A guard lets someone in without an account: they may change every role
        lyn_admin:configure(#{guard => fun(_) -> true end}),
        #{<<"role">> := #{<<"id">> := R1}} = json(apost(C, <<"rbac/roles">>, #{<<"name">> => <<"Any">>, <<"permissions">> => [<<"billing.refund">>]})),
        %% An id as text is that id; a float isn't one (bodies_test has the rest)
        ?assertMatch(#{<<"role">> := #{<<"id">> := R1, <<"name">> := <<"Text id">>, <<"slug">> := <<"any">>}},
                     json(apost(C, <<"rbac/roles">>, #{<<"id">> => integer_to_binary(R1), <<"name">> => <<"Text id">>, <<"permissions">> => null}))),
        ?assertEqual(422, status(apost(C, <<"rbac/roles">>, #{<<"id">> => R1 * 1.0, <<"name">> => <<"Float id">>}))),
        #{<<"group">> := G} = json(apost(C, <<"rbac/groups">>, #{<<"name">> => <<"G">>, <<"roleIds">> => [integer_to_binary(R1)]})),
        ?assertMatch(#{<<"roleIds">> := [R1], <<"memberIds">> := []}, G),
        %% Changing one: its short name only when one is sent, and never another's
        #{<<"role">> := #{<<"id">> := R2}} = json(apost(C, <<"rbac/roles">>, #{<<"name">> => <<"Second">>})),
        ?assertMatch(#{<<"role">> := #{<<"slug">> := <<"second_one">>}}, json(apost(C, <<"rbac/roles">>, #{<<"id">> => R2, <<"name">> => <<"Second">>, <<"slug">> => <<"Second one">>}))),
        InUse = apost(C, <<"rbac/roles">>, #{<<"id">> => R2, <<"name">> => <<"Changed">>, <<"slug">> => <<"any">>}),
        ?assertEqual({422, <<"Role slug 'any' is already in use.">>}, {status(InUse), maps:get(<<"error">>, json(InUse))}),
        ?assertMatch(#{<<"name">> := <<"Second">>, <<"slug">> := <<"second_one">>}, lyn_rbac:get_role(R2)),
        #{<<"group">> := #{<<"id">> := G2}} = json(apost(C, <<"rbac/groups">>, #{<<"name">> => <<"G 2">>})),
        ?assertEqual(422, status(apost(C, <<"rbac/groups">>, #{<<"id">> => G2, <<"name">> => <<"G 2">>, <<"slug">> => <<"g">>}))),
        ?assertEqual(422, status(apost(C, <<"rbac/groups">>, #{<<"id">> => 999, <<"name">> => <<"Ghost">>}))),
        ?assertEqual(422, status(apost(C, <<"rbac/groups">>, #{<<"name">> => <<"g">>}))),
        ?assertMatch(#{<<"group">> := #{<<"name">> := <<"Better">>, <<"slug">> := <<"g_2">>}}, json(apost(C, <<"rbac/groups">>, #{<<"id">> => G2, <<"name">> => <<"Better">>}))),
        %% Without a body, the query says what to delete
        ?assertMatch(#{<<"deleted">> := true}, json(araw(C, <<"DELETE">>, <<"rbac/roles?id=", (integer_to_binary(R2))/binary>>, <<>>))),
        ?assertMatch(#{<<"deleted">> := false}, json(araw(C, <<"DELETE">>, <<"rbac/permissions?key=never.made">>, <<>>))),
        %% Inspect without a check
        I = json(aget(C, <<"rbac/inspect?userId=1">>)),
        ?assertNot(maps:is_key(<<"check">>, I)),
        ?assertMatch(#{<<"user">> := #{<<"id">> := 1, <<"email">> := <<"al@example.com">>}}, I)
    end).

%% The same new role twice at once: one is made, the other told that the name is taken
same_role_twice_at_once_test() ->
    with_app(fun(C, Dir) ->
        users(Dir),
        In = client(apost(C, <<"dev-login">>, #{<<"id">> => 1})),
        Self = self(),
        [begin
             [spawn(fun() -> Self ! {made, status(apost(In, A, #{<<"name">> => <<"Same">>}))} end) || _ <- lists:seq(1, 6)],
             Got = lists:sort([receive {made, X} -> X after 20000 -> timeout end || _ <- lists:seq(1, 6)]),
             ?assertEqual({A, [200, 422, 422, 422, 422, 422]}, {A, Got})
         end || A <- [<<"rbac/roles">>, <<"rbac/groups">>]]
    end).

%% Names and roles in the users table that aren't UTF-8 (a BLOB, a wrong import), and a name without a Latin letter:
%% the tab still opens, and nobody gets or loses a permission by it
odd_bytes_in_users_test() ->
    with_app(fun(C, Dir) ->
        users(Dir),
        _ = lyn_db:execute(<<"UPDATE users SET name = CAST(x'41ff42' AS TEXT), role = CAST(x'ff' AS TEXT) WHERE id = 2">>, []),
        _ = lyn_db:execute(<<"INSERT INTO users (id, name, email, role) VALUES (5, NULL, NULL, x'00ff'), (6, '', 'six@example.com', NULL)">>, []),
        In = client(apost(C, <<"dev-login">>, #{<<"id">> => 1})),
        R = aget(In, <<"rbac">>),
        ?assertEqual(200, status(R)),
        Names = maps:from_list([{maps:get(<<"id">>, U), maps:get(<<"name">>, U)} || U <- maps:get(<<"users">>, json(R))]),
        ?assertMatch(#{<<"5">> := <<"#5">>, <<"6">> := <<"six@example.com">>, <<"2">> := <<"A", _/binary>>}, Names),
        I = aget(In, <<"rbac/inspect?userId=2&check=reports.view">>),
        ?assertMatch({200, #{<<"check">> := #{<<"allowed">> := false}, <<"roles">> := []}}, {status(I), json(I)}),
        ?assertEqual(200, status(aget(In, <<"rbac/inspect?userId=5">>))),
        %% A permission whose first letter isn't ASCII, in the app's own code
        ok = lyn_permissions:define(<<"été.voir"/utf8>>, #{}),
        try ?assertMatch([#{<<"category">> := <<"Été"/utf8>>, <<"label">> := <<"Été — Voir"/utf8>>}],
                         [P || #{<<"key">> := <<"été.voir"/utf8>>} = P <- maps:get(<<"permissions">>, json(aget(In, <<"rbac">>)))])
        after lyn_permissions:clear() end
    end).

%% A users table without an id column: nobody a group could have, and no error
users_without_ids_test() ->
    with_app(fun(C, Dir) ->
        {ok, _} = lyn_db:connect(filename:join(Dir, "app.sqlite")),
        ok = lyn_db:exec_raw(<<"CREATE TABLE users (email TEXT, password_hash TEXT, role TEXT)">>),
        _ = lyn_db:execute(<<"INSERT INTO users VALUES ('al@example.com', ?, 'admin')">>, [lyn_auth:hash_password(<<"right-password">>)]),
        In = client(login(C, <<"al@example.com">>, <<"right-password">>)),
        ?assertMatch(#{<<"users">> := []}, json(aget(In, <<"rbac">>))),
        ?assertEqual(404, status(aget(In, <<"rbac/inspect?userId=1">>)))
    end).

%% A group never takes the place of one of the console's own tabs, nor of another group with the same letters
group_slugs_test() ->
    with_app(fun(C, _) ->
        Ids = [<<"a1">>, <<"a2">>, <<"a3">>, <<"a4">>, <<"a5">>, <<"a6">>],
        try
            [lyn_admin:register(I, fun() -> ok end, #{group => G})
             || {I, G} <- lists:zip(Ids, [<<"R&D">>, <<"R D">>, <<"r-d">>, <<"RBAC">>, <<"Docs">>, <<"é"/utf8>>])],
            #{<<"items">> := Items, <<"groups">> := Groups} = json(aget(C, <<"schema">>)),
            Slugs = [S || #{<<"slug">> := S} <- Groups],
            ?assertEqual(length(Slugs), length(lists:usort(Slugs))),
            [?assertNot(lists:member(S, Slugs)) || S <- [<<"overview">>, <<"rbac">>, <<"docs">>]],
            [?assert(lists:member(S, Slugs)) || S <- [<<"r-d">>, <<"r-d-2">>, <<"r-d-3">>, <<"rbac-2">>, <<"docs-2">>]],
            [?assertMatch({_, [_]}, {I, [G || #{<<"name">> := N, <<"slug">> := S} = G <- Groups, S =:= maps:get(<<"groupSlug">>, I), N =:= maps:get(<<"group">>, I)]})
             || #{<<"kind">> := <<"admin_rpc">>, <<"discovery">> := <<"registered">>} = I <- Items]
        after [lyn_admin:unregister(I) || I <- Ids] end
    end).

%% A quick sign-in's session lasts as long as the account is an administrator's with the same password
quick_session_and_its_account_test() ->
    with_app(fun(C, Dir) ->
        users(Dir),
        In = fun() -> client(apost(C, <<"dev-login">>, #{<<"id">> => 1})) end,
        Change = fun(Sql) ->
            S = In(),
            ?assertEqual({Sql, 200}, {Sql, status(aget(S, <<"schema">>))}),
            _ = lyn_db:execute(Sql, []),
            ?assertEqual({Sql, 401}, {Sql, status(aget(S, <<"schema">>))}),
            ?assertEqual({Sql, 401}, {Sql, status(aget(S, <<"rbac">>))})
        end,
        Change(<<"UPDATE users SET password_hash = 'another' WHERE id = 1">>),
        Change(<<"UPDATE users SET role = 'member' WHERE id = 1">>),
        ?assertEqual(403, status(apost(C, <<"dev-login">>, #{<<"id">> => 1}))),
        _ = lyn_db:execute(<<"UPDATE users SET role = 'admin' WHERE id = 1">>, []),
        Change(<<"DELETE FROM users WHERE id = 1">>),
        %% Accounts that the app keeps elsewhere: while it still names them as administrators
        Resolve = fun(Role) -> lyn_auth:set_accounts_resolver(fun(_) -> [#{<<"id">> => <<"r-1">>, <<"name">> => <<"Ria">>, <<"role">> => Role}] end) end,
        Resolve(<<"admin">>),
        try
            S = client(apost(C, <<"dev-login">>, #{<<"id">> => <<"r-1">>})),
            ?assertEqual(200, status(aget(S, <<"schema">>))),
            Resolve(<<"member">>),
            ?assertEqual(401, status(aget(S, <<"schema">>)))
        after lyn_auth:set_accounts_resolver(undefined) end
    end).

%% Once something else decides who gets in, a quick sign-in from before that is over, and stays so
quick_session_after_a_password_test() ->
    with_app(fun(C, Dir) ->
        users(Dir),
        [begin
             S = client(apost(C, <<"dev-login">>, #{<<"id">> => 1})),
             ?assertEqual(200, status(aget(S, <<"schema">>))),
             Set(),
             ?assertEqual({What, 401}, {What, status(aget(S, <<"schema">>))}),
             Unset(),
             ?assertEqual({What, 401}, {What, status(aget(S, <<"schema">>))})
         end || {What, Set, Unset} <- [
             {password, fun() -> os:putenv("LYN_ADMIN_PASSWORD", "a long enough password") end, fun() -> os:unsetenv("LYN_ADMIN_PASSWORD") end},
             {authenticator, fun() -> lyn_admin:configure(#{authenticate => fun(_, _, _) -> false end}) end, fun() -> lyn_admin:configure(#{}) end}]]
    end).

%% Every route of the console's API, signed in: only with X-Lyn-Admin, only from the console's own page
every_route_is_guarded_test() ->
    with_app(fun(C0, Dir) ->
        users(Dir),
        C = client(apost(C0, <<"dev-login">>, #{<<"id">> => 1})),
        Here = #{<<"host">> => <<"localhost:8080">>},
        Refused = [Here, Here#{<<"x-lyn-admin">> => <<>>}, Here#{<<"x-lyn-admin">> => <<"0">>}
                   | [maps:merge(maps:merge(?ADMIN, Here), H) || H <- [
                       #{<<"sec-fetch-site">> => <<"cross-site">>}, #{<<"sec-fetch-site">> => <<"same-site">>}, #{<<"sec-fetch-site">> => <<>>},
                       #{<<"origin">> => <<"http://evil.example">>}, #{<<"origin">> => <<"http://localhost:8081">>},
                       #{<<"host">> => <<"evil.example">>}, #{<<"x-forwarded-for">> => <<"203.0.113.9">>}]]],
        Body = #{<<"id">> => <<"admin_rpc:admin_ops:purge_cache">>, <<"email">> => <<"al@example.com">>, <<"password">> => <<"right-password">>,
                 <<"name">> => <<"Made elsewhere">>, <<"slug">> => <<"made.elsewhere">>},
        Path = fun(A) -> <<"/_lyn/admin/api/", A/binary>> end,
        [?assertMatch({A, H, 403, #{<<"ok">> := false, <<"error">> := _}}, {A, H, status(R), json(R)})
         || A <- [<<"schema">>, <<"docs">>, <<"invoke">>, <<"login">>, <<"logout">>, <<"dev-login">>, <<"rbac">>, <<"rbac/permissions">>, <<"rbac/roles">>,
                  <<"rbac/groups">>, <<"rbac/inspect">>],
            H <- Refused, R <- [lyn_test:get(C, Path(A), #{headers => H}), lyn_test:post_json(C, Path(A), Body, #{headers => H})]],
        %% Still signed in, and nothing was made
        Rbac = aget(C, <<"rbac">>, #{headers => Here}),
        ?assertEqual(200, status(Rbac)),
        ?assertEqual(nomatch, binary:match(maps:get(body, Rbac), <<"elsewhere">>))
    end).

%% The page that says no names the ability: as text
forbidden_page_text_test() ->
    with_app(fun(C, _) ->
        lyn_admin:configure(#{ability => <<"<img src=x onerror=alert(1)>">>}),
        Page = lyn_test:get(signed_in(C, #{<<"id">> => 2, <<"role">> => <<"member">>}), <<"/_lyn/admin">>),
        ?assertEqual({403, nomatch}, {status(Page), binary:match(maps:get(body, Page), <<"<img">>)}),
        ?assertNotEqual(nomatch, binary:match(maps:get(body, Page), <<"&lt;img src=x onerror=alert(1)&gt;">>))
    end).

%% The developer at another name of this computer: no list, and the page says where the quick sign-in works
open_at_localhost_test() ->
    with_app(fun(C, Dir) ->
        os:putenv("LYN_ADMIN_HOSTS", "myapp.test"),
        Page = fun(H) -> maps:get(body, lyn_test:get(C, <<"/_lyn/admin/login">>, #{headers => H})) end,
        At = fun(H) -> binary:match(Page(H), <<"\"openAtLocalhost\":true">>) =/= nomatch end,
        Here = #{<<"host">> => <<"myapp.test:8080">>},
        ?assertNot(At(Here)), %% (no users table: nobody to sign in as)
        users(Dir),
        ?assert(At(Here)),
        ?assertEqual(nomatch, binary:match(Page(Here), <<"al@example.com">>)),
        ?assertNot(At(#{<<"host">> => <<"localhost:8080">>})),
        os:putenv("LYN_ADMIN_PASSWORD", "a long enough password"),
        ?assertNot(At(Here)),
        os:unsetenv("LYN_ADMIN_PASSWORD"),
        ?assertEqual(403, status(lyn_test:get(C, <<"/_lyn/admin/login">>, #{headers => Here#{<<"x-forwarded-for">> => <<"203.0.113.9">>}})))
    end).

%% A password doesn't switch the Host check off in development; an ability, guard, authenticator or production does
host_check_with_a_password_test() ->
    with_app(fun(C, _) ->
        At = fun(Host) -> status(login(C, <<"admin">>, <<"a long enough password">>, #{headers => #{<<"host">> => Host}})) end,
        os:putenv("LYN_ADMIN_PASSWORD", "a long enough password"),
        ?assertEqual(200, At(<<"localhost">>)),
        ?assertEqual(200, At(<<"192.168.1.5:8080">>)),
        ?assertEqual(403, At(<<"rebound.example">>)),
        ?assertEqual(403, At(<<"localhost", 0>>)),
        ?assertEqual(403, At(<<0>>)),
        ?assertEqual(403, At(<<"localhost", 255>>)),
        os:putenv("LYN_ADMIN_HOSTS", "rebound.example"),
        ?assertEqual(200, At(<<"rebound.example">>)),
        os:unsetenv("LYN_ADMIN_HOSTS"),
        lyn_admin:configure(#{guard => fun(_) -> true end}),
        ?assertEqual(200, status(aget(C, <<"schema">>, #{headers => #{<<"host">> => <<"ops.example">>}})))
    end).

%% ---------------------------------------------------------------------------------------------
%% The contract's last points

%% Looking at Access Control leaves a database as it is; the first change makes its tables
reading_makes_no_tables_test() ->
    with_app(fun(C0, Dir) ->
        users(Dir),
        Schema = fun() -> lyn_db:query(<<"SELECT name, sql FROM sqlite_master ORDER BY name">>) end,
        Before = Schema(),
        C = client(apost(C0, <<"dev-login">>, #{<<"id">> => 1})),
        ?assertMatch(#{<<"rbacSummary">> := #{<<"roles">> := 0, <<"groups">> := 0}}, json(aget(C, <<"schema">>))),
        ?assertMatch(#{<<"dbAvailable">> := true, <<"roles">> := [], <<"groups">> := [], <<"users">> := [_, _, _]}, json(aget(C, <<"rbac">>))),
        ?assertMatch(#{<<"user">> := #{<<"id">> := 2}, <<"roles">> := [], <<"groups">> := [], <<"check">> := #{<<"allowed">> := false}},
                     json(aget(C, <<"rbac/inspect?userId=2&check=a.b">>))),
        [?assertEqual(200, status(lyn_test:get(C, P))) || P <- [<<"/_lyn/admin">>, <<"/_lyn/admin/login">>]],
        ?assertEqual(Before, Schema()),
        ?assertMatch(#{<<"role">> := #{<<"id">> := 1}}, json(apost(C, <<"rbac/roles">>, #{<<"name">> => <<"First">>}))),
        ?assertNotEqual(Before, Schema())
    end).

%% Rows of a role or a group that isn't there (an earlier version left them, or somebody wrote them) are neither shown nor
%% counted, and a role made later with that id is the only one that gives anything
orphan_rows_give_nothing_test() ->
    with_app(fun(C0, Dir) ->
        users(Dir),
        C = client(apost(C0, <<"dev-login">>, #{<<"id">> => 1})),
        #{<<"role">> := #{<<"id">> := R}} = json(apost(C, <<"rbac/roles">>, #{<<"name">> => <<"Real">>, <<"permissions">> => [<<"real.do">>]})),
        #{<<"group">> := #{<<"id">> := G}} = json(apost(C, <<"rbac/groups">>, #{<<"name">> => <<"Team">>, <<"roleIds">> => [R]})),
        [_ = lyn_db:execute(Sql, []) || Sql <- [
            %% A group that is gone, with a real role and with Ed; a role that is gone, given to Ed and to the real group
            <<"INSERT INTO lyn_group_roles (group_id, role_id) VALUES (77, 1), (1, 88)">>,
            <<"INSERT INTO lyn_user_group_members (group_id, user_id) VALUES (77, '2')">>,
            <<"INSERT INTO lyn_user_roles (user_id, role_id) VALUES ('2', 88)">>,
            <<"INSERT INTO lyn_role_permissions (role_id, permission_key) VALUES (88, 'gone.do')">>]],
        Rbac = json(aget(C, <<"rbac">>)),
        ?assertMatch([#{<<"id">> := R, <<"groupIds">> := [G], <<"groupCount">> := 1}], maps:get(<<"roles">>, Rbac)),
        ?assertMatch([#{<<"id">> := G, <<"roleIds">> := [R], <<"effectivePermissions">> := [<<"real.do">>]}], maps:get(<<"groups">>, Rbac)),
        Ed = #{<<"id">> => 2, <<"role">> => <<"member">>},
        ?assertEqual([], lyn_rbac:db_grants(Ed)),
        ?assertMatch(#{<<"roles">> := [], <<"groups">> := [], <<"permissions">> := []}, json(aget(C, <<"rbac/inspect?userId=2">>))),
        %% (Ed in the real group gets its role, and nothing of the other one)
        _ = lyn_db:execute(<<"INSERT INTO lyn_user_group_members (group_id, user_id) VALUES (1, '2')">>, []),
        ?assertEqual([<<"real.do">>], lyn_rbac:db_grants(Ed))
    end).

%% A change is made whole or not at all, and what the caller may give out is checked in the same transaction
change_and_check_in_one_transaction_test() ->
    with_app(fun(C0, Dir) ->
        users(Dir),
        C = client(apost(C0, <<"dev-login">>, #{<<"id">> => 1})),
        #{<<"role">> := #{<<"id">> := R}} = json(apost(C, <<"rbac/roles">>, #{<<"name">> => <<"Real">>, <<"permissions">> => [<<"real.do">>]})),
        #{<<"group">> := #{<<"id">> := G}} = json(apost(C, <<"rbac/groups">>, #{<<"name">> => <<"Team">>, <<"roleIds">> => [R], <<"memberIds">> => [2]})),
        Now = fun() -> maps:with([<<"roles">>, <<"groups">>], json(aget(C, <<"rbac">>))) end,
        Before = Now(),
        %% The database fails halfway
        [ok = lyn_db:exec_raw(<<"CREATE TRIGGER ", N/binary, " BEFORE INSERT ON ", T/binary, " WHEN NEW.", When/binary, " BEGIN SELECT RAISE(ABORT, 'halfway'); END">>)
         || {N, T, When} <- [{<<"t1">>, <<"lyn_role_permissions">>, <<"permission_key = 'x.y'">>}, {<<"t2">>, <<"lyn_user_group_members">>, <<"user_id = '9'">>}]],
        ?assertMatch(#{<<"error">> := <<"halfway">>}, json(apost(C, <<"rbac/roles">>, #{<<"id">> => R, <<"name">> => <<"Half">>, <<"permissions">> => [<<"a.b">>, <<"x.y">>]}))),
        ?assertEqual(500, status(apost(C, <<"rbac/roles">>, #{<<"name">> => <<"Half new">>, <<"permissions">> => [<<"a.b">>, <<"x.y">>]}))),
        ?assertEqual(500, status(apost(C, <<"rbac/groups">>, #{<<"id">> => G, <<"name">> => <<"Half">>, <<"memberIds">> => [3, 9]}))),
        ?assertEqual({422, #{<<"ok">> => false, <<"error">> => <<"Role #9 not found.">>}},
                     (fun(A) -> {status(A), json(A)} end)(apost(C, <<"rbac/groups">>, #{<<"id">> => G, <<"name">> => <<"Half">>, <<"roleIds">> => [R, 9]}))),
        ?assertEqual({422, #{<<"ok">> => false, <<"error">> => <<"User group #9 not found.">>}},
                     (fun(A) -> {status(A), json(A)} end)(apost(C, <<"rbac/groups">>, #{<<"id">> => 9, <<"name">> => <<"Half">>, <<"roleIds">> => [R]}))),
        ?assertEqual(Before, Now()),
        %% The order of things, for everyone who may only give out what they have
        lyn_permissions:define_role(<<"member">>, [<<"admin.rbac">>, <<"real.do">>]),
        lyn_admin:configure(#{ability => <<"admin.rbac">>}),
        Ed = signed_in(C, #{<<"id">> => 2, <<"role">> => <<"member">>}),
        try
            [begin
                 {Seen, Status} = calls(fun() -> status(Do()) end),
                 {Before1, After} = lists:splitwith(fun({_, F}) -> F =/= begin_tx end, Seen),
                 ?assertEqual({What, 200, true}, {What, Status, lists:member({lyn_permissions, grants_for}, After)}),
                 %% (nothing about these permissions was read before it began)
                 ?assertEqual({What, []}, {What, [F || {lyn_rbac, F} <- Before1]})
             end || {What, Do} <- [
                {role, fun() -> apost(Ed, <<"rbac/roles">>, #{<<"id">> => R, <<"name">> => <<"Same">>, <<"permissions">> => [<<"real.do">>]}) end},
                {group, fun() -> apost(Ed, <<"rbac/groups">>, #{<<"id">> => G, <<"name">> => <<"Same">>, <<"roleIds">> => [R]}) end},
                {no_group, fun() -> araw(Ed, <<"DELETE">>, <<"rbac/groups">>, iolist_to_binary(["{\"id\": ", integer_to_binary(G), "}"])) end},
                {no_role, fun() -> araw(Ed, <<"DELETE">>, <<"rbac/roles">>, iolist_to_binary(["{\"id\": ", integer_to_binary(R), "}"])) end}]]
        after lyn_permissions:clear()
        end
    end).

%% The calls that matter here, in the order in which this process makes them
calls(Fun) ->
    Self = self(),
    Tracer = spawn_link(fun() -> trace_loop(Self, []) end),
    Mfas = [{lyn_sqlite_port, begin_tx, 2}, {lyn_permissions, grants_for, 1}, {lyn_rbac, get_role, 1}],
    [1 = erlang:trace_pattern(Mfa, true, []) || Mfa <- Mfas],
    1 = erlang:trace(self(), true, [call, {tracer, Tracer}]),
    Result = try Fun()
    after
        1 = erlang:trace(self(), false, [call]),
        [1 = erlang:trace_pattern(Mfa, false, []) || Mfa <- Mfas]
    end,
    Ref = erlang:trace_delivered(self()),
    receive {trace_delivered, Self, Ref} -> ok end,
    Tracer ! {done, Self},
    receive {seen, Seen} -> {Seen, Result} end.

trace_loop(Asks, Seen) ->
    receive
        {trace, _, call, {M, F, _}} -> trace_loop(Asks, [{M, F} | Seen]);
        {done, Asks} -> Asks ! {seen, lists:reverse(Seen)}
    end.

%% What a driver says, a refusal that repeats it, and what a middleware answers
errors_are_masked_test() ->
    with_app(fun(C, _) ->
        Address = <<"can't reach app:S3cr/et@1@cache.example:6379">>,
        Named = [{<<"boom">>, fun() -> error({redis, Address}) end, 500}, {<<"gone">>, fun() -> lyn_rpc_error:raise(Address, 410) end, 410},
                 {<<"form">>, fun() -> lyn_rpc_error:raise(Address, 422, #{<<"email">> => [<<"is missing">>]}) end, 422}],
        [ok = lyn_admin:register(N, F, #{}) || {N, F, _} <- Named],
        try
            [begin
                 A = invoke(C, <<"registered:", N/binary>>),
                 Error = maps:get(<<"error">>, json(A)),
                 ?assertEqual({N, Status, nomatch}, {N, status(A), binary:match(maps:get(body, A), <<"S3cr">>)}),
                 ?assertNotEqual(nomatch, binary:match(Error, <<"••••••••@cache.example:6379"/utf8>>))
             end || {N, _, Status} <- Named]
        after [lyn_admin:unregister(N) || {N, _, _} <- Named]
        end,
        Unknown = invoke(C, <<"redis://a:S3cr/et@1@h">>),
        ?assertEqual({404, nomatch}, {status(Unknown), binary:match(maps:get(body, Unknown), <<"S3cr">>)})
    end).

%% A panel that changes something never runs by itself, and one that shows something does as the app says
auto_load_test() ->
    with_app(fun(C, _) ->
        Types = [<<"form">>, <<"action">>, <<"import">>, <<"custom">>, <<"table">>, <<"stats">>, <<"chart">>, <<"log">>, <<"detail">>],
        Loads = fun(Meta) ->
            [ok = lyn_admin:register(<<"al_", T/binary>>, fun() -> ok end, Meta#{type => T}) || T <- Types],
            try [T || T <- Types, maps:get(<<"autoLoad">>, item(C, <<"registered:al_", T/binary>>))]
            after [lyn_admin:unregister(<<"al_", T/binary>>) || T <- Types]
            end
        end,
        Shows = lists:nthtail(4, Types),
        ?assertEqual(Shows, Loads(#{})),
        ?assertEqual(Shows, Loads(#{auto_load => true})),
        ?assertEqual([], Loads(#{auto_load => false}))
    end).

%% Addresses that the pages link to or call: paths of this site, or http(s)
addresses_test() ->
    with_app(fun(C, _) ->
        Studio = fun(U) -> lyn_admin:configure(#{studio_url => U}), maps:get(<<"studioUrl">>, json(aget(C, <<"schema">>))) end,
        [?assertEqual({U, U}, {U, Studio(U)}) || U <- [<<"/">>, <<"/studio?x=1#y">>, <<"https://studio.example/a">>, <<"HTTP://studio.example">>]],
        Bad = [<<"javascript:alert(1)">>, <<"//evil.example">>, <<"/\\evil.example">>, <<"/a\nb">>, <<"/a", 0>>, <<1, "/a">>, <<" /a">>, <<"https://">>, <<"https:///x">>,
               <<"data:text/html,x">>, <<"studio">>, <<>>, <<"https://\\evil.example">>, <<"/", 255, " x">>],
        [?assertEqual({U, null}, {U, Studio(U)}) || U <- Bad],
        ?assertEqual(null, Studio(fun() -> <<"javascript:alert(1)">> end)),
        ?assertEqual(null, Studio(fun() -> undefined end)),
        %% A prefix that isn't a path leaves the console where it always is
        [begin
             lyn_admin:configure(#{prefix => P}),
             ?assertEqual({P, <<"/_lyn/admin">>}, {P, lyn_admin:prefix()})
         end || P <- [<<"ops console">>, <<"a//b">>, <<"/a\nb">>, <<"\\\\evil.example">>, <<"a?b">>, <<"a#b">>, <<"\"><b>">>, <<"ä"/utf8>>, <<0>>, <<>>]],
        lyn_admin:configure(#{prefix => "team/ops-1/"}),
        ?assertEqual(<<"/team/ops-1">>, lyn_admin:prefix())
    end).
