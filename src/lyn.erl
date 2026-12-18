-module(lyn).

-include("lyn.hrl").

-export([
    version/0,
    start/0,
    serve/1, serve/2,
    raw/1,
    escape/1,
    classes/1,
    z_index/1, z_index/2,
    z_index_next/1, z_index_current/1, z_index_release/2,
    provide/2,
    context/2,
    can/1, can/2,
    user/0,
    csrf_token/0,
    title/1,
    head/1,
    meta/2,
    redirect/1, redirect/2,
    publish/2,
    e_value/1, e_checked/1, e_key/1, e_prevent/1, e_stop/1,
    prop/2,
    mcall/3,
    to_bin/1
]).

version() ->
    ?LYN_VERSION.

start() ->
    application:ensure_all_started(lyn).

serve(Dir) ->
    serve(Dir, #{}).

serve(Dir, Opts) ->
    {ok, _} = start(),
    Cfg0 = lyn_config:load_file(Dir),
    Dev = not lyn_config:is_prod(Cfg0),
    Cfg = Cfg0#lyn_config{
        host = maps:get(host, Opts, Cfg0#lyn_config.host),
        port = maps:get(port, Opts, Cfg0#lyn_config.port),
        hot_reload = Dev andalso maps:get(hot_reload, Opts, Cfg0#lyn_config.hot_reload),
        studio = Dev andalso maps:get(studio, Opts, Cfg0#lyn_config.studio)
    },
    Project = lyn_project:load(Cfg),
    lyn_http_server:start(Project).

raw(Html) -> lyn_raw_html:new(Html).
escape(Text) -> lyn_html:escape(Text).
classes(List) -> lyn_html:classes(List).

z_index(Layer) -> lyn_ui:z_index(Layer).
z_index(Layer, Offset) -> lyn_ui:z_index(Layer, Offset).
z_index_next(Layer) -> lyn_ui:z_index_next(Layer).
z_index_current(Layer) -> lyn_ui:z_index_current(Layer).
z_index_release(Layer, Val) -> lyn_ui:z_index_release(Layer, Val).

provide(Key, Val) -> lyn_context:provide(Key, Val).
context(Key, Default) -> lyn_context:use_context(Key, Default).

can(Perm) -> lyn_permissions:allowed(Perm).
can(User, Perm) -> lyn_permissions:allowed(User, Perm).

user() -> lyn_auth:user().
csrf_token() -> lyn_auth:csrf_token().

title(T) -> lyn_page:title(T).
head(H) -> lyn_page:head(H).
meta(N, C) -> lyn_page:meta(N, C).
redirect(Url) -> lyn_page:redirect(Url).
redirect(Url, Status) -> lyn_page:redirect(Url, Status).

publish(Channel, Payload) -> lyn_live:publish(Channel, Payload).

%% Server-side fallbacks for browser event/dot helpers
e_value(M) when is_map(M) ->
    T = maps:get(<<"target">>, M, maps:get(target, M, #{})),
    maps:get(<<"value">>, T, maps:get(value, T, <<>>));
e_value(_) -> <<>>.

e_checked(M) when is_map(M) ->
    T = maps:get(<<"target">>, M, maps:get(target, M, #{})),
    maps:get(<<"checked">>, T, maps:get(checked, T, false)) =:= true;
e_checked(_) -> false.

e_key(M) when is_map(M) ->
    maps:get(<<"key">>, M, maps:get(key, M, <<>>));
e_key(_) -> <<>>.

e_prevent(_) -> ok.
e_stop(_) -> ok.

%% Property access helper for `Obj.field` in server-evaluated .lyne expressions
prop(M, Field) when is_map(M) ->
    BinKey = to_bin(Field),
    case maps:find(BinKey, M) of
        {ok, V} -> V;
        error ->
            AtomKey = try binary_to_existing_atom(BinKey, utf8) catch _:_ -> undefined end,
            case AtomKey of
                undefined -> undefined;
                A -> maps:get(A, M, undefined)
            end
    end;
prop(_, _) -> undefined.

mcall(_Obj, _Method, _Args) -> undefined.

to_bin(undefined) -> <<>>;
to_bin(nil) -> <<>>;
to_bin(null) -> <<>>;
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(I) when is_integer(I) -> integer_to_binary(I);
to_bin(F) when is_float(F) -> lyn_html:float_text(F);
to_bin(L) when is_list(L) ->
    case io_lib:printable_unicode_list(L) of
        true -> unicode:characters_to_binary(L);
        false -> iolist_to_binary(L)
    end;
to_bin(Other) -> iolist_to_binary(io_lib:format("~p", [Other])).
