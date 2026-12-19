-module(lyn_admin).

%% Admin console (`/_lyn/admin`): the app's `-admin(...)` functions and its database tables (search, pages, CSV export
%% and import), and signing in as another user.
%%
%% In production it is off until `LYN_ADMIN=1` (or `"admin": true` in lyn.json). Two ways in:
%%   - a signed-in user of the app with the permission `admin.access` (the role `admin` has it unless you define it
%%     otherwise with lyn_permissions:define_role/2)
%%   - the console's own password, `LYN_ADMIN_PASSWORD` (12 characters or more; with `LYN_ADMIN_EMAIL`, that address
%%     too). There is no default password: without one, this way is closed.
%% Everything that changes something is a POST with the session's CSRF token.

-include("lyn.hrl").

-export([handle/2, export_csv/2, import_csv/2]).

-define(FLAG, <<"_lyn_admin">>).
-define(MIN_PASSWORD, 12).
%% Values of such columns are never shown or exported
-define(SECRET_COLUMN, <<"pass(word|wd)?|secret|token|api_?key|_hash$|^hash$|salt">>).

handle(Req, #{config := #lyn_config{admin = true}} = Project) ->
    case route(Req, Project) of
        #lyn_res{} = Res -> Res;
        {page, Html} -> page(Html)
    end;
handle(_Req, _Project) ->
    lyn_response:html(<<"<h1>404 Not Found</h1>">>, 404).

route(#lyn_req{method = <<"GET">>, path = <<"/_lyn/admin/login">>}, _) ->
    {page, render_login(<<>>)};
route(#lyn_req{method = <<"POST">>, path = <<"/_lyn/admin/login">>} = Req, #{config := Cfg}) ->
    handle_login(Req, Cfg);
route(#lyn_req{method = Method, path = Path} = Req, #{config := Cfg} = Project) ->
    case admin_user(Req, Cfg) of
        undefined ->
            case lyn_request:wants_json(Req) of
                true -> json_error(403, <<"Admin access required">>);
                false -> lyn_response:redirect(<<"/_lyn/admin/login">>, 302)
            end;
        User ->
            Token = case lyn_request:header(Req, <<"x-csrf-token">>, <<>>) of
                <<>> -> maps:get(<<"_csrf">>, Req#lyn_req.form, <<>>);
                T -> T
            end,
            Changes = Method =/= <<"GET">> andalso Method =/= <<"HEAD">>,
            case Changes andalso (lyn_origin:cross_site(Req) orelse not lyn_auth:verify_csrf(Req, Token)) of
                true -> json_error(403, <<"Missing or wrong CSRF token">>);
                false -> dispatch(Method, Path, Req#lyn_req{user = User}, Project)
            end
    end.

%% The user that the console acts as: the app's own, or the console's if the visitor gave its password
admin_user(#lyn_req{user = User, session = Session}, Cfg) ->
    case lyn_permissions:allowed(User, <<"admin.access">>) of
        true -> User;
        false ->
            case Session of
                #{?FLAG := Flag} when is_binary(Flag) ->
                    case password() of
                        undefined -> undefined;
                        Pass ->
                            case lyn_auth:constant_time_eq(Flag, fingerprint(Pass, Cfg)) of
                                true ->
                                    U = #{<<"id">> => <<"lyn-admin">>, <<"name">> => <<"Admin">>, <<"role">> => <<"admin">>, <<"permissions">> => [<<"*">>]},
                                    lyn_state:put_req(current_user, U),
                                    U;
                                false -> undefined
                            end
                    end;
                %% While signed in as someone else, only the way back is open
                #{<<"_impersonator">> := Orig} when is_map(Orig) -> {impersonating, Orig};
                _ -> undefined
            end
    end.

password() ->
    case lyn_config:env(<<"LYN_ADMIN_PASSWORD">>) of
        P when is_binary(P), byte_size(P) >= ?MIN_PASSWORD -> P;
        _ -> undefined
    end.

%% In the session instead of a plain yes: changing the password signs everybody out
fingerprint(Pass, Cfg) ->
    binary:encode_hex(crypto:mac(hmac, sha256, lyn_config:key_for(Cfg, <<"admin">>), Pass)).

handle_login(#lyn_req{form = Form, json = Json, remote_ip = Ip} = Req, Cfg) ->
    Data = case is_map(Json) of true -> Json; false -> Form end,
    Given = fun(K) -> case maps:get(K, Data, <<>>) of V when is_binary(V) -> V; _ -> <<>> end end,
    Email = lyn_config:env(<<"LYN_ADMIN_EMAIL">>, <<>>),
    case {lyn_origin:may_change(Req, Given(<<"_csrf">>)), password()} of
        {false, _} ->
            lyn_origin:refuse();
        {true, undefined} ->
            login_page(<<"Set LYN_ADMIN_PASSWORD (12 characters or more) to sign in here.">>, 403);
        {true, Pass} ->
            case lyn_rate_limit:check(<<"admin-login:", Ip/binary>>, 5, 300) of
                {denied, Wait} ->
                    lyn_response:with_header(login_page(<<"Too many tries. Please wait a few minutes.">>, 429), <<"retry-after">>, integer_to_binary(Wait));
                {ok, _} ->
                    EmailOk = Email =:= <<>> orelse same(string:lowercase(Given(<<"email">>)), string:lowercase(Email)),
                    case same(Given(<<"password">>), Pass) andalso EmailOk of
                        true ->
                            ok = lyn_auth:console_login(?FLAG, fingerprint(Pass, Cfg)),
                            lyn_rate_limit:reset(<<"admin-login:", Ip/binary>>),
                            lyn_response:redirect(<<"/_lyn/admin">>, 302);
                        false ->
                            login_page(<<"Invalid credentials">>, 401)
                    end
            end
    end.

%% Equal length for the comparison, whatever was typed
same(A, B) -> crypto:hash_equals(crypto:hash(sha256, A), crypto:hash(sha256, B)).

dispatch(<<"POST">>, <<"/_lyn/admin/api/impersonate">>, #lyn_req{json = #{<<"stop">> := true}}, _) ->
    lyn_auth:stop_impersonating(),
    lyn_response:json(#{<<"ok">> => true});
dispatch(<<"POST">>, <<"/_lyn/admin/logout">>, _Req, _) ->
    lyn_auth:logout(),
    lyn_response:redirect(<<"/_lyn/admin/login">>, 302);
dispatch(<<"GET">>, <<"/_lyn/admin">>, #lyn_req{user = {impersonating, _}}, _) ->
    {page, render(impersonating_html())};
dispatch(_, _, #lyn_req{user = {impersonating, _}}, _) ->
    json_error(403, <<"You are signed in as another user">>);
dispatch(<<"GET">>, <<"/_lyn/admin">>, _Req, _) ->
    {page, render(admin_html())};
dispatch(<<"GET">>, <<"/_lyn/admin/api/meta">>, #lyn_req{user = User}, _) ->
    Actions = [
        #{
            <<"fqn">> => maps:get(fqn, A),
            <<"name">> => maps:get(name, A),
            <<"params">> => maps:get(params, A, []),
            <<"admin">> => maps:get(admin, A, #{})
        }
        || A <- lyn_server_registry:all_admin_fns()
    ],
    Counts = [#{<<"table">> => T, <<"count">> => lyn_query:count(lyn_query:from(T))} || T <- tables()],
    lyn_response:json(#{
        <<"ok">> => true,
        <<"actions">> => Actions,
        <<"tables">> => Counts,
        <<"user">> => User,
        <<"impersonating">> => lyn_auth:is_impersonating()
    });
dispatch(<<"GET">>, <<"/_lyn/admin/api/table/", Table/binary>>, #lyn_req{query = Q}, _) ->
    with_table(Table, fun() ->
        Cols = [maps:get(<<"name">>, C) || C <- lyn_db:columns(Table)],
        Q0 = lyn_query:from(Table),
        Q1 = case maps:get(<<"q">>, Q, <<>>) of
            <<>> -> Q0;
            Text ->
                Like = <<"%", Text/binary, "%">>,
                lyn_query:where_group(Q0, fun(G) ->
                    lists:foldl(fun(C, Acc) -> lyn_query:or_where(Acc, lyn_query:raw(<<"CAST(", C/binary, " AS TEXT)">>), <<"LIKE">>, Like) end,
                        G, [C || C <- Cols, plain_column(C)])
                end)
        end,
        #{<<"data">> := Rows} = Paged = lyn_query:paginate(Q1, int(<<"page">>, Q, 1), int(<<"per_page">>, Q, 25)),
        lyn_response:json(Paged#{<<"ok">> => true, <<"table">> => Table, <<"columns">> => Cols, <<"data">> => [masked(R) || R <- Rows]})
    end);
dispatch(<<"GET">>, <<"/_lyn/admin/api/export/", Table/binary>>, _Req, _) ->
    with_table(Table, fun() ->
        Csv = export_csv(Table, [masked(R) || R <- lyn_query:get(lyn_query:from(Table))]),
        lyn_response:new(Csv, 200, #{
            <<"content-type">> => <<"text/csv; charset=utf-8">>,
            <<"content-disposition">> => <<"attachment; filename=\"", Table/binary, ".csv\"">>
        })
    end);
dispatch(<<"POST">>, <<"/_lyn/admin/api/import/", Table/binary>>, #lyn_req{body = Body, json = Json}, _) ->
    with_table(Table, fun() ->
        Csv = case Json of #{<<"csv">> := C} when is_binary(C) -> C; _ -> Body end,
        try lyn_response:json(#{<<"ok">> => true, <<"imported">> => import_csv(Table, Csv)})
        catch
            error:{csv, Why} -> json_error(422, Why);
            error:{sql_error, _, Msg, _} -> json_error(422, lyn:to_bin(Msg))
        end
    end);
dispatch(<<"POST">>, <<"/_lyn/admin/api/action">>, #lyn_req{json = #{<<"fn">> := Fqn} = Body} = Req, _) ->
    lyn_server_registry:respond(admin, Fqn, maps:get(<<"args">>, Body, []), Req);
%% Only the id comes from the request; who that is, and what they may do, comes from the app
dispatch(<<"POST">>, <<"/_lyn/admin/api/impersonate">>, #lyn_req{json = #{<<"user">> := #{<<"id">> := Id}}, user = User}, _) ->
    case lyn_permissions:allowed(User, <<"admin.impersonate">>) of
        false -> json_error(403, <<"Not allowed">>);
        true ->
            case lyn_auth:find_user(Id) of
                undefined -> json_error(404, <<"No such user (the app needs lyn_auth:set_user_loader/1 for this)">>);
                Target ->
                    lyn_auth:impersonate(Target),
                    lyn_response:json(#{<<"ok">> => true, <<"user">> => lyn_auth:user()})
            end
    end;
dispatch(_, _, _, _) ->
    json_error(404, <<"Admin endpoint not found">>).

json_error(Status, Msg) ->
    lyn_response:json(#{<<"ok">> => false, <<"error">> => Msg}, Status).

int(Key, Q, Default) ->
    try binary_to_integer(maps:get(Key, Q)) catch _:_ -> Default end.

%% (the query builder takes plain names only)
tables() ->
    try [T || T <- lyn_db:tables(), re:run(T, <<"^[A-Za-z_][A-Za-z0-9_]*\\z">>) =/= nomatch] catch _:_ -> [] end.

with_table(Table, Fun) ->
    case lists:member(Table, tables()) of
        true -> Fun();
        false -> json_error(404, <<"No such table">>)
    end.

plain_column(C) ->
    re:run(C, <<"^[A-Za-z_][A-Za-z0-9_]*\\z">>) =/= nomatch andalso not secret_column(C).

secret_column(C) -> re:run(C, ?SECRET_COLUMN, [caseless]) =/= nomatch.

masked(Row) ->
    maps:map(fun(K, V) -> case V =/= undefined andalso V =/= null andalso secret_column(K) of true -> <<"(hidden)">>; false -> V end end, Row).

export_csv(_Table, []) ->
    <<>>;
export_csv(_Table, [First | _] = Rows) ->
    Cols = lists:sort(maps:keys(First)),
    Line = fun(Vals) -> [lists:join(<<",">>, [csv_cell(V) || V <- Vals]), <<"\r\n">>] end,
    iolist_to_binary([Line(Cols) | [Line([maps:get(C, R, <<>>) || C <- Cols]) || R <- Rows]]).

%% A cell that starts like a formula is written with a leading ', or a spreadsheet would run it
csv_cell(V) ->
    B0 = case V of null -> <<>>; _ -> lyn:to_bin(V) end,
    B = case is_binary(V) andalso re:run(B0, <<"^[=+@\\t\\r-]">>) =/= nomatch andalso re:run(B0, <<"^[+-]?[0-9.]+\\z">>) =:= nomatch of
        true -> <<"'", B0/binary>>;
        false -> B0
    end,
    <<"\"", (binary:replace(B, <<"\"">>, <<"\"\"">>, [global]))/binary, "\"">>.

%% All rows or none. The first line names the columns, and they have to be columns of the table.
import_csv(Table, CsvBin) ->
    case parse_csv(CsvBin) of
        [] -> 0;
        [Cols | Rows] ->
            Known = [maps:get(<<"name">>, C) || C <- lyn_db:columns(Table)],
            case [C || C <- Cols, not lists:member(C, Known) orelse secret_column(C)] of
                [] -> ok;
                Bad -> error({csv, <<"These columns can't be imported: ", (iolist_to_binary(lists:join(<<", ">>, Bad)))/binary>>})
            end,
            Q = lyn_query:from(Table),
            lyn_db:transaction(fun() ->
                lists:foreach(
                    fun(Vals) when length(Vals) =:= length(Cols) -> lyn_query:insert(Q, maps:from_list(lists:zip(Cols, Vals)));
                       (Vals) -> error({csv, iolist_to_binary(io_lib:format("A row has ~p values, the first line has ~p", [length(Vals), length(Cols)]))})
                    end, Rows)
            end),
            length(Rows)
    end.

%% RFC 4180: quoted cells may hold commas, quotes ("") and line breaks
parse_csv(Bin) -> csv(Bin, <<>>, [], []).

csv(<<>>, <<>>, [], Rows) -> lists:reverse(Rows);
csv(<<>>, Cell, Row, Rows) -> lists:reverse([lists:reverse([Cell | Row]) | Rows]);
csv(<<$", R/binary>>, <<>>, Row, Rows) -> csv_quoted(R, <<>>, Row, Rows);
csv(<<$,, R/binary>>, Cell, Row, Rows) -> csv(R, <<>>, [Cell | Row], Rows);
csv(<<"\r\n", R/binary>>, Cell, Row, Rows) -> csv_line(R, Cell, Row, Rows);
csv(<<"\n", R/binary>>, Cell, Row, Rows) -> csv_line(R, Cell, Row, Rows);
csv(<<C, R/binary>>, Cell, Row, Rows) -> csv(R, <<Cell/binary, C>>, Row, Rows).

csv_line(R, <<>>, [], Rows) -> csv(R, <<>>, [], Rows);
csv_line(R, Cell, Row, Rows) -> csv(R, <<>>, [], [lists:reverse([Cell | Row]) | Rows]).

csv_quoted(<<"\"\"", R/binary>>, Cell, Row, Rows) -> csv_quoted(R, <<Cell/binary, $">>, Row, Rows);
csv_quoted(<<$", R/binary>>, Cell, Row, Rows) -> csv(R, Cell, Row, Rows);
csv_quoted(<<C, R/binary>>, Cell, Row, Rows) -> csv_quoted(R, <<Cell/binary, C>>, Row, Rows);
csv_quoted(<<>>, _, _, _) -> error({csv, <<"A quoted cell isn't closed">>}).

%% The console's pages run one script, which carries the page's nonce; text from the database can't add another
page(Html) -> page(Html, 200).
page(Html0, Status) ->
    Nonce = binary:encode_hex(crypto:strong_rand_bytes(16)),
    Html = binary:replace(Html0, <<"NONCE">>, Nonce, [global]),
    Res = lyn_response:html(Html, Status),
    Res#lyn_res{headers = (Res#lyn_res.headers)#{
        <<"cache-control">> => <<"no-store">>,
        <<"x-frame-options">> => <<"DENY">>,
        <<"content-security-policy">> => <<"default-src 'self'; script-src 'nonce-", Nonce/binary,
            "'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'">>
    }}.

login_page(Msg, Status) -> page(render_login(Msg), Status).

render_login(Err) ->
    ErrHtml = case Err of <<>> -> <<>>; _ -> <<"<p style=\"color:#f87171\">", (lyn_html:escape(Err))/binary, "</p>">> end,
    EmailHtml = case lyn_config:env(<<"LYN_ADMIN_EMAIL">>) of
        undefined -> <<>>;
        _ -> <<"<label>Email or name<input name=\"email\" required autocapitalize=\"none\" autocomplete=\"username\"></label>">>
    end,
    <<"<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\"><title>Admin Sign In — Lyn Erlang</title>"/utf8,
      "<style>body{background:#080812;color:#f1f5f9;font-family:Inter,system-ui,sans-serif;display:grid;place-items:center;min-height:100vh;margin:0}"
      "form{background:#10101d;border:1px solid #29283b;padding:28px;border-radius:14px;width:340px}"
      "input{width:100%;box-sizing:border-box;padding:10px;margin:8px 0 14px;background:#080812;border:1px solid #29283b;border-radius:8px;color:#fff}"
      "button{width:100%;padding:10px;background:#7952ed;color:#fff;border:0;border-radius:8px;font-weight:600;cursor:pointer}</style></head><body>"
      "<form method=\"post\" action=\"/_lyn/admin/login\"><h2 style=\"margin:0 0 16px\">Lyn Admin Sign In</h2>",
      ErrHtml/binary, EmailHtml/binary,
      "<label>Password<input name=\"password\" type=\"password\" required autocomplete=\"current-password\"></label>"
      "<button type=\"submit\">Sign In</button></form></body></html>">>.

render(Html) ->
    binary:replace(Html, <<"CSRF_TOKEN">>, lyn_auth:csrf_token(), [global]).

impersonating_html() ->
    ~B"""
    <!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Lyn Admin</title></head>
    <body style="background:#080812;color:#f1f5f9;font-family:system-ui,sans-serif;padding:40px">
    <p>You are signed in as another user.</p><button id="stop">Back to my own account</button>
    <script nonce="NONCE">
    document.getElementById('stop').onclick = async () => {
      await fetch('/_lyn/admin/api/impersonate', {method: 'POST',
        headers: {'content-type': 'application/json', 'x-csrf-token': 'CSRF_TOKEN'}, body: '{"stop":true}'});
      location.reload();
    };
    </script></body></html>
    """.

admin_html() ->
    ~B"""
    <!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Lyn Admin</title>
    <style>*{box-sizing:border-box}body{margin:0;display:flex;min-height:100vh;font-family:Inter,system-ui,sans-serif;background:#080812;color:#f1f5f9}
    aside{width:240px;background:#10101d;border-right:1px solid #29283b;padding:20px}aside h2{margin:0 0 16px;color:#b89aff;font-size:18px}
    aside nav button{display:block;width:100%;text-align:left;background:none;border:0;color:#cbd5e1;padding:8px 10px;border-radius:8px;cursor:pointer;margin-bottom:4px;font:inherit}
    aside nav button:hover{background:#1e1b33;color:#fff}
    main{flex:1;padding:28px;overflow:auto}.card{background:#10101d;border:1px solid #29283b;border-radius:12px;padding:18px;margin-bottom:18px}
    .bar{display:flex;gap:8px;align-items:center;margin-bottom:12px}.bar h3{margin:0;flex:1}
    table{width:100%;border-collapse:collapse;font-size:13px}th,td{padding:8px 10px;border-bottom:1px solid #222135;text-align:left}th{color:#a5b4fc}
    input{background:#080812;color:#fff;border:1px solid #29283b;border-radius:8px;padding:7px 10px;font:inherit}pre{white-space:pre-wrap}
    .btn{background:#7952ed;color:#fff;border:0;padding:7px 14px;border-radius:8px;cursor:pointer;text-decoration:none;font-size:13px}</style></head><body>
    <aside><h2>Lyn Admin</h2><nav><b>Tables</b><div id="nav-tables"></div><hr style="border-color:#222135"><b>Actions</b><div id="nav-actions"></div></nav>
    <form method="post" action="/_lyn/admin/logout" style="margin-top:24px"><input type="hidden" name="_csrf" value="CSRF_TOKEN"><button class="btn" style="background:#334155">Sign Out</button></form></aside>
    <main><div class="card"><h3>Overview &amp; Table Counts</h3><div id="chart" style="display:flex;gap:16px;align-items:flex-end;height:140px;overflow:auto"></div></div>
    <div class="card" id="view">Select a table or admin action from the sidebar.</div></main>
    <script nonce="NONCE">
    const CSRF = 'CSRF_TOKEN';
    const $ = (id) => document.getElementById(id);
    // Builds elements from values: what comes from the database is text, never HTML
    const el = (tag, props, ...kids) => {
      const n = document.createElement(tag);
      for (const [k, v] of Object.entries(props || {})) { if (k === 'style') n.style.cssText = v; else n[k] = v; }
      n.append(...kids.map((k) => (k instanceof Node ? k : String(k ?? ''))));
      return n;
    };
    const get = async (url) => (await fetch(url, {headers: {accept: 'application/json'}})).json();
    const post = async (url, body) => (await fetch(url, {method: 'POST',
      headers: {'content-type': 'application/json', 'x-csrf-token': CSRF}, body: JSON.stringify(body)})).json();

    async function boot() {
      const d = await get('/_lyn/admin/api/meta');
      $('nav-tables').replaceChildren(...d.tables.map((t) => el('button', {onclick: () => loadTable(t.table)}, `${t.table} (${t.count})`)));
      $('nav-actions').replaceChildren(...d.actions.map((a) => el('button', {onclick: () => showAction(a)}, a.admin.title || a.name)));
      const max = Math.max(1, ...d.tables.map((t) => t.count));
      $('chart').replaceChildren(...d.tables.map((t) => el('div', {style: 'text-align:center;font-size:11px'}, t.count,
        el('div', {style: `width:60px;margin:4px auto;border-radius:6px;background:#7952ed;height:${Math.round(t.count / max * 80) + 6}px`}), t.table)));
    }

    async function loadTable(t, page = 1, q = '') {
      const path = encodeURIComponent(t);
      const d = await get(`/_lyn/admin/api/table/${path}?page=${page}&q=${encodeURIComponent(q)}`);
      if (!d.ok) return $('view').replaceChildren(el('p', {}, d.error));
      const search = el('input', {value: q, placeholder: 'Search', onchange: (e) => loadTable(t, 1, e.target.value)});
      $('view').replaceChildren(
        el('div', {className: 'bar'}, el('h3', {}, `${t} (${d.total})`), search,
          el('button', {className: 'btn', onclick: () => importCsv(t)}, 'Import CSV'),
          el('a', {className: 'btn', href: `/_lyn/admin/api/export/${path}`}, 'Export CSV')),
        el('table', {}, el('tr', {}, ...d.columns.map((c) => el('th', {}, c))),
          ...d.data.map((r) => el('tr', {}, ...d.columns.map((c) => el('td', {}, r[c]))))),
        el('div', {className: 'bar', style: 'margin-top:12px'},
          el('button', {className: 'btn', disabled: d.page <= 1, onclick: () => loadTable(t, d.page - 1, q)}, 'Previous'),
          `Page ${d.page} of ${d.last_page}`,
          el('button', {className: 'btn', disabled: d.page >= d.last_page, onclick: () => loadTable(t, d.page + 1, q)}, 'Next')));
    }

    function importCsv(t) {
      const pick = el('input', {type: 'file', accept: '.csv,text/csv', onchange: async () => {
        const r = await post(`/_lyn/admin/api/import/${encodeURIComponent(t)}`, {csv: await pick.files[0].text()});
        alert(r.ok ? `${r.imported} rows imported` : r.error);
        loadTable(t);
      }});
      pick.click();
    }

    // A value that reads as JSON (a number, true, a list) is sent as such, anything else as text
    const typed = (s) => { try { return JSON.parse(s); } catch { return s === '' ? null : s; } };
    function showAction(a) {
      const inputs = a.params.map((p) => el('input', {placeholder: p}));
      const out = el('pre', {});
      const run = async () => { out.textContent = JSON.stringify(await post('/_lyn/admin/api/action', {fn: a.fqn, args: inputs.map((i) => typed(i.value))}), null, 2); };
      $('view').replaceChildren(el('div', {className: 'bar'}, el('h3', {}, a.admin.title || a.name), ...inputs,
        el('button', {className: 'btn', onclick: run}, 'Run')), el('p', {}, a.admin.description), out);
    }
    boot();
    </script></body></html>
    """.
