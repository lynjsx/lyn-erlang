-module(lyn_page).

-include("lyn.hrl").

-export([
    title/0, title/1,
    head/0, head/1,
    meta/2,
    link_tag/2,
    json_ld/1,
    redirect/1, redirect/2, redirect_external/1,
    get_redirect/0,
    path/0,
    params/0, param/1, param/2,
    query/0, query_param/1, query_param/2,
    request/0,
    set_request/1,
    reset/0,
    render_head_tags/0
]).

title() ->
    lyn_state:get_req(page_title, undefined).

title(T) ->
    Bin = to_bin(T),
    lyn_state:put_req(page_title, Bin),
    Bin.

head() ->
    lists:reverse(lyn_state:get_req(page_head, [])).

head(#lyn_raw{html = H}) ->
    add_head(H);
head(Html) when is_binary(Html) ->
    add_head(Html);
head(IoList) when is_list(IoList) ->
    add_head(iolist_to_binary(IoList));
head(_) ->
    ok.

meta(Name, Content) ->
    N = lyn_html:escape(to_bin(Name)),
    C = lyn_html:escape(to_bin(Content)),
    Attr = case Name of
        <<"og:", _/binary>> -> <<"property">>;
        <<"article:", _/binary>> -> <<"property">>;
        _ -> <<"name">>
    end,
    add_head(<<"<meta ", Attr/binary, "=\"", N/binary, "\" content=\"", C/binary, "\">">>).

link_tag(Rel, Href) ->
    R = lyn_html:escape(to_bin(Rel)),
    H = lyn_html:escape(lyn_html:safe_url(to_bin(Href), <<"href">>)),
    add_head(<<"<link rel=\"", R/binary, "\" href=\"", H/binary, "\">">>).

json_ld(Data) ->
    Json = lyn_json:encode_safe_script(Data),
    add_head(<<"<script type=\"application/ld+json\">", Json/binary, "</script>">>).

%% Sends the visitor to another address of this site instead of the page. The page stops here: nothing after the
%% call runs. An address on another site is refused, so a `?next=` from the visitor can't send them away;
%% `redirect_external/1` is for an address that the app itself chose.
-spec redirect(iodata()) -> no_return().
redirect(Url) ->
    redirect(Url, 302).

-spec redirect(iodata(), 300..399) -> no_return().
redirect(Url, Status) ->
    stop({redirect, Status, to_bin(Url)}).

-spec redirect_external(iodata()) -> no_return().
redirect_external(Url) ->
    stop({redirect_external, 302, to_bin(Url)}).

stop(Redirect) ->
    lyn_state:put_req(page_redirect, Redirect),
    throw(lyn_page_redirect).

get_redirect() ->
    lyn_state:get_req(page_redirect, undefined).

path() ->
    case request() of
        #lyn_req{path = P} -> P;
        _ -> <<"/">>
    end.

params() ->
    case request() of
        #lyn_req{params = P} -> P;
        _ -> #{}
    end.

param(Key) ->
    param(Key, undefined).

param(Key, Default) ->
    K = to_bin(Key),
    maps:get(K, params(), Default).

query() ->
    case request() of
        #lyn_req{query = Q} -> Q;
        _ -> #{}
    end.

query_param(Key) ->
    query_param(Key, undefined).

query_param(Key, Default) ->
    K = to_bin(Key),
    maps:get(K, query(), Default).

request() ->
    lyn_state:get_req(http_request, undefined).

set_request(#lyn_req{} = Req) ->
    lyn_state:put_req(http_request, Req),
    ok.

reset() ->
    lyn_state:delete_req(page_title),
    lyn_state:delete_req(page_head),
    lyn_state:delete_req(page_redirect),
    ok.

render_head_tags() ->
    iolist_to_binary(lists:join(<<"\n">>, head())).

add_head(Tag) ->
    Existing = lyn_state:get_req(page_head, []),
    lyn_state:put_req(page_head, [Tag | Existing]),
    ok.

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(I) when is_integer(I) -> integer_to_binary(I).
