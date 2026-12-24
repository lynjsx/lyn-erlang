-module(lyn_page_renderer).

%% Renders a matched `.lyne` page route wrapped in its nested layout chain,
%% injecting `<meta name="lyn-csrf">` (if the visitor has a session), `<meta name="lyn-permissions">`,
%% `<meta name="lyn-navigation">`, `<lyn-slot>` SPA markers, dynamic `<title>`/`<head>`,
%% and ONLY the JS needed for interactive components (0 bytes JS on static pages!).

-include("lyn.hrl").

-export([
    render_page/4,
    render_not_found/2,
    render_component_document/5
]).

render_page(Route, Params, #lyn_req{} = Req, #{config := Cfg, router := Router}) ->
    lyn_component_registry:reset_page_usage(),
    lyn_page:reset(),
    lyn_ui:z_reset(),
    lyn_context:clear(),
    lyn_page:set_request(Req#lyn_req{params = Params}),
    Html = try
        PageHtml0 = invoke_component(Route, maps:merge(Req#lyn_req.query, Params)),
        wrap_layouts(lyn_router:layouts_for(Route, Router), PageHtml0, Req)
    catch
        throw:lyn_page_redirect -> undefined
    end,
    %% Asked even without the throw: a page's own `catch` may have caught it
    case lyn_page:get_redirect() of
        undefined -> {ok, finalize_document(Html, Cfg, Req)};
        Redirect -> Redirect
    end.

%% One component as a whole page, without layouts and with the runtime in it: it has no server to ask (Lyn Studio's
%% component demos)
render_component_document(Mod, Name, Title, #lyn_req{} = Req, Cfg) ->
    lyn_component_registry:reset_page_usage(),
    lyn_page:reset(),
    lyn_ui:z_reset(),
    lyn_context:clear(),
    lyn_page:set_request(Req),
    lyn_page:title(Title),
    Html = invoke_component(#{fqn => Name, module => Mod, name => Name}, #{}),
    Page = finalize_document(lyn_raw_html:new(lyn_html:render_children(Html)), Cfg, Req),
    Linked = <<"<script src=\"/_lyn/runtime.js?v=", (lyn_browser_runtime:version())/binary, "\"></script>">>,
    case binary:split(Page, Linked) of
        [Before, After] -> <<Before/binary, "<script>", (lyn_browser_runtime:script(<<"lyn">>))/binary, "</script>", After/binary>>;
        [_] -> Page
    end.

render_not_found(#lyn_req{} = Req, #{config := Cfg, router := Router}) ->
    lyn_component_registry:reset_page_usage(),
    lyn_page:reset(),
    lyn_ui:z_reset(),
    lyn_context:clear(),
    lyn_page:set_request(Req),
    case lyn_router:not_found(Router) of
        undefined ->
            {ok, <<"<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>404 Not Found</title></head><body><h1>404 Not Found</h1></body></html>">>};
        NFRoute ->
            Body = invoke_component(NFRoute, #{}),
            Layouts = lyn_router:layouts_for(NFRoute, Router),
            Wrapped = wrap_layouts(Layouts, Body, Req),
            {ok, finalize_document(Wrapped, Cfg, Req)}
    end.

invoke_component(#{fqn := Fqn, module := Mod, name := Name}, Props) ->
    RFun = binary_to_atom(<<"__lyn_render_", Name/binary>>, utf8),
    _ = Fqn,
    Mod:RFun(Props).

wrap_layouts([], Content, _Req) ->
    lyn_raw_html:new(lyn_html:render_children(Content));
wrap_layouts(Layouts, Content0, _Req) ->
    %% Innermost layout wraps content first, then outer layouts wrap inner ones
    Res = lists:foldr(
        fun(#{module := Mod, name := Name, fqn := Fqn}, InnerHtml) ->
            Slot = lyn_raw_html:new(<<"<lyn-slot data-lyn-layout=\"", (lyn_html:escape(Fqn))/binary, "\">", (lyn_html:render_children(InnerHtml))/binary, "</lyn-slot>">>),
            RFun = binary_to_atom(<<"__lyn_render_", Name/binary>>, utf8),
            Props = #{
                <<"children">> => Slot,
                <<"title">> => title()
            },
            Mod:RFun(Props)
        end,
        Content0,
        Layouts
    ),
    lyn_raw_html:new(lyn_html:render_children(Res)).

%% The page's own title, else the app's name: lyn.json's, .env's, or its folder's
title() ->
    case lyn_page:title() of
        undefined ->
            #lyn_config{name = Name, root = Root} = lyn_auth:current_config(),
            case {Name, lyn_config:env(<<"APP_NAME">>, <<>>)} of
                {N, _} when is_binary(N), N =/= <<>> -> N;
                {_, N} when N =/= <<>> -> N;
                _ -> filename:basename(Root)
            end;
        Title -> Title
    end.

finalize_document(Html0, #lyn_config{navigation = Nav, debug = Debug, hot_reload = Hot}, #lyn_req{csrf_token = Csrf, user = User} = Req) ->
    Html = lyn_html:render_children(Html0),
    Ver = lyn_browser_runtime:version(),
    CompJs = lyn_component_registry:page_js(#{
        %% With source maps, which hold the text of the .lyne files
        debug => Debug andalso lyn_devguard:developer(Req),
        rpc_url => <<"/_lyn/rpc">>,
        hmr_url => case Hot of true -> <<"/_lyn/hmr">>; false -> undefined end
    }),
    MetaTags = build_meta_tags(Nav, Csrf, User, CompJs),
    HeadTags = lyn_page:render_head_tags(),
    Scripts = build_scripts(Ver, CompJs, Nav, Hot),
    HasDoc = binary:match(string:lowercase(Html), <<"<html">>) =/= nomatch,
    case HasDoc of
        true ->
            Html1 = maybe_update_title(Html, lyn_page:title()),
            Html2 = inject_before(Html1, <<"</head>">>, <<MetaTags/binary, "\n", HeadTags/binary>>),
            inject_before(Html2, <<"</body>">>, Scripts);
        false ->
            Title = title(),
            <<"<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>",
              (lyn_html:escape(Title))/binary, "</title>\n",
              MetaTags/binary, "\n", HeadTags/binary,
              "\n</head>\n<body>\n",
              Html/binary, "\n",
              Scripts/binary,
              "\n</body>\n</html>">>
    end.

build_meta_tags(Nav, Csrf, User, CompJs) ->
    HasJs = CompJs =/= <<>>,
    Parts0 = [],
    Parts1 = case Nav of
        <<"spa">> -> Parts0 ++ [<<"<meta name=\"lyn-navigation\" content=\"spa\">">>];
        _ -> Parts0
    end,
    Parts2 = case Csrf of
        <<>> -> Parts1;
        _ -> Parts1 ++ [<<"<meta name=\"lyn-csrf\" content=\"", (lyn_html:escape(Csrf))/binary, "\">">>]
    end,
    %% Only for browser code that asks (is_allowed, can, permission=""): the roles of the Admin Console are in the database.
    %% An empty list goes out too: after a sign-out it takes the place of the one before
    Parts3 = case binary:match(CompJs, <<"is_allowed(">>) of
        nomatch -> Parts2;
        _ ->
            Perms = lyn_permissions:grants_for(User),
            Parts2 ++ [<<"<meta name=\"lyn-permissions\" content=\"", (lyn_html:escape(lyn_json:encode(Perms)))/binary, "\">">>]
    end,
    CtxPayload = lyn_context:client_payload(),
    Parts4 = case HasJs andalso maps:size(CtxPayload) > 0 of
        true -> Parts3 ++ [<<"<script type=\"application/json\" data-pe-context>", (lyn_json:encode_safe_script(CtxPayload))/binary, "</script>">>];
        false -> Parts3
    end,
    iolist_to_binary(lists:join(<<"\n">>, Parts4)).

build_scripts(Ver, CompJs, Nav, Hot) ->
    Parts0 = [],
    Parts1 = case CompJs of
        <<>> -> Parts0;
        _ ->
            Parts0 ++ [
                <<"<script src=\"/_lyn/runtime.js?v=", Ver/binary, "\"></script>">>,
                <<"<script data-lyn-components>", CompJs/binary, "</script>">>
            ]
    end,
    Parts2 = case Nav =:= <<"spa">> andalso CompJs =/= <<>> of
        true -> Parts1 ++ [<<"<script src=\"/_lyn/nav.js?v=", Ver/binary, "\" defer></script>">>];
        false -> Parts1
    end,
    Parts3 = case Hot of
        true -> Parts2 ++ [<<"<script src=\"/_lyn/hmr.js?v=", Ver/binary, "\" defer></script>">>];
        false -> Parts2
    end,
    iolist_to_binary(lists:join(<<"\n">>, Parts3)).

maybe_update_title(Html, undefined) -> Html;
maybe_update_title(Html, Title) ->
    Tag = <<"<title>", (lyn_html:escape(Title))/binary, "</title>">>,
    case re:run(Html, <<"<title>[^<]*</title>">>, [caseless, {capture, first, index}]) of
        nomatch -> inject_before(Html, <<"</head>">>, Tag);
        %% (not re:replace: a `&` in the new title would stand for the old one there)
        {match, [{At, Len}]} ->
            <<Before:At/binary, _:Len/binary, After/binary>> = Html,
            <<Before/binary, Tag/binary, After/binary>>
    end.

inject_before(Html, <<>>, _) -> Html;
inject_before(Html, _Marker, <<>>) -> Html;
inject_before(Html, Marker, Insert) ->
    case binary:split(Html, Marker) of
        [Before, After] -> <<Before/binary, Insert/binary, "\n", Marker/binary, After/binary>>;
        _ -> <<Html/binary, "\n", Insert/binary>>
    end.
