-module(lyn_routes_tests).
-include_lib("eunit/include/eunit.hrl").

%% Pages by their file's place, routes with typed parameters, and which requests to an endpoint need to show that they
%% come from the app itself.

files() ->
    #{
        "lyn.json" => <<"{\"name\": \"Routes\"}">>,
        %% No attributes: the file's place is its address. In a file with several functions the page is `page`, `index` or
        %% `render`, else the last one.
        "ui/pages/layout.lyne" => <<"frame(#{<<\"children\">> := C}) -> <div class=\"frame\">{C}</div>.\n">>,
        "ui/pages/index.lyne" => <<"index() -> <p>home</p>.\n\nother() -> <p>not the page</p>.\n">>,
        "ui/pages/about.lyne" => <<"part() -> <i>part</i>.\n\nabout() -> <p>about</p>.\n">>,
        "ui/pages/not_found.lyne" => <<"lost() -> <p>nothing here</p>.\n">>,
        "ui/pages/users/[id].lyne" => <<"-module(routes_user).\n\nuser(#{<<\"id\">> := Id}) -> <p>user {Id}</p>.\n">>,
        "ui/pages/docs/[...path].lyne" => <<"-module(routes_docs).\n\ndocs(#{<<\"path\">> := P}) -> <p>docs {P}</p>.\n">>,
        "ui/api.lyne" => <<"-module(routes_api).
-route({get, \"/api/things/:id::int\"}).
thing(P) -> P.

-route({get, \"/api/scale/:by::float\"}).
scale(P) -> P.

-route({get, \"/api/flag/:on::bool\"}).
flag(P) -> P.

-route({put, \"/api/things\"}).
put_thing(_) -> #{<<\"did\">> => <<\"put\">>}.

-route({patch, \"/api/things\"}).
patch_thing(_) -> #{<<\"did\">> => <<\"patch\">>}.

-route({delete, \"/api/things\"}).
delete_thing(_) -> #{<<\"did\">> => <<\"delete\">>}.

-route({post, \"/api/things\"}).
post_thing(_) -> #{<<\"did\">> => <<\"post\">>}.
">>
    }.

with_app(Fun) ->
    {ok, _} = application:ensure_all_started(lyn),
    lyn_state:clear_req(),
    Dir = lyn_test:tmp_dir("lyn routes"),
    maps:foreach(fun(F, Text) ->
        Path = filename:join(Dir, F),
        ok = filelib:ensure_dir(Path),
        ok = file:write_file(Path, Text)
    end, files()),
    try Fun(lyn_test:new(Dir))
    after file:del_dir_r(Dir) end.

status(R) -> maps:get(status, R).

file_routes_test() ->
    with_app(fun(C) ->
        Page = fun(Path) ->
            #{status := S, body := B} = lyn_test:get(C, Path),
            {S, case re:run(B, <<"<div class=\"frame\"[^>]*>(.*?)</div>">>, [dotall, {capture, [1], binary}]) of
                    {match, [In]} -> re:replace(In, <<"<[^>]*>">>, <<>>, [global, {return, binary}]);
                    nomatch -> none
                end}
        end,
        ?assertEqual({200, <<"home">>}, Page(<<"/">>)),
        ?assertEqual({200, <<"home">>}, Page(<<>>)),
        ?assertEqual({200, <<"about">>}, Page(<<"/about">>)),
        ?assertEqual({200, <<"about">>}, Page(<<"/about/">>)),
        ?assertEqual({200, <<"user 7">>}, Page(<<"/users/7">>)),
        ?assertEqual({200, <<"user &lt;b&gt;">>}, Page(<<"/users/%3Cb%3E">>)),
        ?assertEqual({200, <<"docs guide/start">>}, Page(<<"/docs/guide/start">>)),
        [?assertMatch({404, _}, Page(P)) || P <- [<<"/layout">>, <<"/not_found">>, <<"/users">>, <<"/users/7/x">>, <<"/part">>, <<"/nowhere">>]],
        ?assertNotEqual(nomatch, binary:match(maps:get(body, lyn_test:get(C, <<"/nowhere">>)), <<"nothing here">>))
    end).

typed_parameters_test() ->
    with_app(fun(C) ->
        Json = fun(Path) -> #{status := S} = R = lyn_test:get(C, Path), {S, maps:get(json, R, none)} end,
        ?assertEqual({200, #{<<"id">> => 7}}, Json(<<"/api/things/7">>)),
        [?assertMatch({404, _}, Json(<<"/api/things/", V/binary>>)) || V <- [<<"x">>, <<"7x">>, <<"7.5">>, <<"%zz">>]],
        ?assertEqual({200, #{<<"by">> => 1.5}}, Json(<<"/api/scale/1.5">>)),
        ?assertMatch({200, #{<<"by">> := By}} when By == 2, Json(<<"/api/scale/2">>)),
        ?assertMatch({404, _}, Json(<<"/api/scale/two">>)),
        ?assertEqual([{200, #{<<"on">> => B}} || B <- [true, true, false, false]], [Json(<<"/api/flag/", V/binary>>) || V <- [<<"true">>, <<"1">>, <<"false">>, <<"0">>]]),
        ?assertMatch({404, _}, Json(<<"/api/flag/yes">>))
    end).

%% POST, PUT, PATCH and DELETE change things: another site's request is refused for each of them
writes_from_elsewhere_test() ->
    with_app(fun(C) ->
        Send = fun(Method, Headers) ->
            lyn_test:dispatch(C, Method, <<"/api/things">>, <<"{}">>, #{headers => Headers#{<<"host">> => <<"localhost">>, <<"content-type">> => <<"application/json">>}})
        end,
        [begin
             ?assertMatch({M, 200, #{<<"did">> := _}}, {M, status(Send(M, Own)), maps:get(json, Send(M, Own))}),
             ?assertEqual({M, 403}, {M, status(Send(M, #{<<"origin">> => <<"https://evil.example">>, <<"sec-fetch-site">> => <<"cross-site">>}))}),
             ?assertEqual({M, 403}, {M, status(Send(M, #{<<"origin">> => <<"https://evil.example">>}))})
         end || M <- [<<"POST">>, <<"PUT">>, <<"PATCH">>, <<"DELETE">>], Own <- [#{<<"origin">> => <<"http://localhost">>, <<"sec-fetch-site">> => <<"same-origin">>}]]
    end).
