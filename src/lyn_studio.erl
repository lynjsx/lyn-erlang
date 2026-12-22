-module(lyn_studio).

%% Lyn Studio (`/_lyn/studio`):
%%   - Development only, and only for the developer at this computer (lyn_devguard): never in production, not for the
%%     visitors of a tunnel or proxy, not under another host name, not for another site's page. From elsewhere:
%%     ssh -L 8080:127.0.0.1:8080 yourserver
%%   - Overview, Routes & Pages, the component graph (Components), Interactive RPC Playground, Database Browser + SQL Runner,
%%     Queue Inspector, Request Profiler, Sign-in Tester, and CRUD Generator!

-include("lyn.hrl").

-export([handle/2]).

handle(#lyn_req{method = Method, path = Path} = Req, #{config := Cfg} = Project) ->
    On = Cfg#lyn_config.studio =:= true andalso not lyn_config:is_prod(Cfg),
    Open = On andalso lyn_origin:dev_access(Req),
    Changes = Method =/= <<"GET">> andalso Method =/= <<"HEAD">>,
    case Open of
        false ->
            Why = case On of true -> lyn_html:escape(lyn_devguard:reason(Req)); false -> <<>> end,
            lyn_response:html(<<"<h1>403 Lyn Studio is only available in local development</h1><p>", Why/binary, "</p>">>, 403);
        true when Changes ->
            case lyn_auth:verify_csrf(Req, lyn_request:header(Req, <<"x-csrf-token">>, <<>>)) of
                true -> route_studio(Method, Path, Req, Project);
                false -> lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Missing or wrong CSRF token">>}, 403)
            end;
        true ->
            route_studio(Method, Path, Req, Project)
    end.

route_studio(<<"GET">>, <<"/_lyn/studio">>, _Req, Project) ->
    Nonce = binary:encode_hex(crypto:strong_rand_bytes(16)),
    Res = lyn_response:html(binary:replace(render_studio_ui(Project), <<"NONCE">>, Nonce, [global]), 200),
    Res#lyn_res{headers = (Res#lyn_res.headers)#{
        <<"cache-control">> => <<"no-store">>,
        <<"x-frame-options">> => <<"DENY">>,
        <<"content-security-policy">> => <<"default-src 'self'; script-src 'nonce-", Nonce/binary,
            "'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'">>
    }};
route_studio(<<"GET">>, <<"/_lyn/studio/api/overview">>, _Req, #{router := Router, config := Cfg}) ->
    Pages = [#{<<"pattern">> => maps:get(pattern, P), <<"fqn">> => maps:get(fqn, P), <<"interactive">> => maps:get(interactive, P, false)} || P <- lyn_router:all_pages(Router)],
    Endpoints = [#{<<"method">> => maps:get(method, E), <<"pattern">> => maps:get(pattern, E), <<"fqn">> => maps:get(fqn, E)} || E <- lyn_router:all_endpoints(Router)],
    %% `open`: browsers can call it at /_lyn/rpc
    Rpcs = [#{<<"fqn">> => maps:get(fqn, F), <<"arity">> => maps:get(arity, F), <<"params">> => maps:get(params, F, []),
              <<"open">> => lyn_server_registry:is_allowed_rpc(maps:get(fqn, F))} || F <- lyn_server_registry:all_fns(), maps:get(rpc, F, false)],
    Tables = try lyn_db:tables() catch _:_ -> [] end,
    Jobs = try lyn_queue:list(30) catch _:_ -> [] end,
    lyn_response:json(#{
        <<"ok">> => true,
        <<"version">> => ?LYN_VERSION,
        <<"env">> => Cfg#lyn_config.env,
        <<"otp">> => list_to_binary(erlang:system_info(otp_release)),
        <<"pages">> => Pages,
        <<"endpoints">> => Endpoints,
        <<"rpcs">> => Rpcs,
        <<"tables">> => Tables,
        <<"jobs">> => Jobs,
        <<"profiler">> => lyn_profiler:recent(),
        <<"user">> => lyn_auth:user()
    });
%% Components, props, what renders what, and the contexts each component reads or writes (lyn_graph)
route_studio(<<"GET">>, <<"/_lyn/studio/api/graph">>, _Req, #{config := Cfg}) ->
    lyn_response:json(lyn_graph:build(Cfg));
route_studio(<<"POST">>, <<"/_lyn/studio/api/rpc">>, #lyn_req{json = Body} = Req, _Project) ->
    case Body of
        #{<<"fn">> := Fqn} ->
            Args = maps:get(<<"args">>, Body, []),
            lyn_server_registry:respond(studio, Fqn, Args, Req);
        _ ->
            lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Missing fn">>}, 400)
    end;
route_studio(<<"POST">>, <<"/_lyn/studio/api/sql">>, #lyn_req{json = Body}, _Project) ->
    case Body of
        #{<<"sql">> := Sql} when is_binary(Sql) ->
            Trimmed = string:trim(Sql),
            Upper = string:uppercase(Trimmed),
            IsRead = string:prefix(Upper, <<"SELECT">>) =/= nomatch orelse
                     string:prefix(Upper, <<"PRAGMA">>) =/= nomatch orelse
                     string:prefix(Upper, <<"EXPLAIN">>) =/= nomatch orelse
                     string:prefix(Upper, <<"WITH">>) =/= nomatch,
            try
                case IsRead of
                    true ->
                        Rows = lyn_db:query(Trimmed, []),
                        lyn_response:json(#{<<"ok">> => true, <<"rows">> => Rows});
                    false ->
                        Res = lyn_db:execute(Trimmed, []),
                        lyn_response:json(#{<<"ok">> => true, <<"result">> => Res})
                end
            catch
                _:Reason ->
                    lyn_response:json(#{<<"ok">> => false, <<"error">> => iolist_to_binary(io_lib:format("~p", [Reason]))}, 400)
            end;
        _ ->
            lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Missing sql">>}, 400)
    end;
route_studio(<<"GET">>, <<"/_lyn/studio/api/table/", Table/binary>>, _Req, _Project) ->
    try
        Cols = lyn_db:columns(Table),
        Rows = lyn_query:get(lyn_query:limit(lyn_query:from(Table), 100)),
        lyn_response:json(#{<<"ok">> => true, <<"table">> => Table, <<"columns">> => Cols, <<"rows">> => Rows})
    catch
        _:Reason ->
            lyn_response:json(#{<<"ok">> => false, <<"error">> => iolist_to_binary(io_lib:format("~p", [Reason]))}, 400)
    end;
route_studio(<<"POST">>, <<"/_lyn/studio/api/auth">>, #lyn_req{json = Body}, _Project) ->
    case Body of
        #{<<"action">> := <<"logout">>} ->
            lyn_auth:logout(),
            lyn_response:json(#{<<"ok">> => true, <<"user">> => null});
        #{<<"user">> := User} when is_map(User) ->
            lyn_auth:login(User),
            lyn_response:json(#{<<"ok">> => true, <<"user">> => User});
        _ ->
            lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Invalid auth action">>}, 400)
    end;
route_studio(<<"POST">>, <<"/_lyn/studio/api/crud">>, #lyn_req{json = Body}, #{config := Cfg}) ->
    case Body of
        #{<<"table">> := Table} when is_binary(Table) ->
            try lyn_response:json(#{<<"ok">> => true, <<"generated">> => lyn_cli:generate_crud_for_table(Table, Cfg)})
            catch error:{crud, Why} -> lyn_response:json(#{<<"ok">> => false, <<"error">> => Why}, 400)
            end;
        _ ->
            lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Missing table name">>}, 400)
    end;
route_studio(_, _, _, _) ->
    lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Studio endpoint not found">>}, 404).

render_studio_ui(#{config := Cfg}) ->
    Otp = list_to_binary(erlang:system_info(otp_release)),
    Csrf = lyn_auth:csrf_token(),
    <<"<!DOCTYPE html><html lang=\"en\" data-theme=\"dark\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
      "<title>Lyn Studio &mdash; Erlang OTP ", Otp/binary, "</title>"
      "<style>"
      "*{box-sizing:border-box}body{margin:0;font-family:Inter,ui-sans-serif,system-ui,sans-serif;background:#080812;color:#f1f5f9}"
      "header{display:flex;align-items:center;justify-content:space-between;padding:14px 24px;background:#10101d;border-bottom:1px solid #29283b}"
      ".brand{font-weight:700;font-size:18px;color:#b89aff}.badge{font-size:12px;background:#1e1b33;color:#c4b5fd;padding:3px 9px;border-radius:999px;margin-left:8px}"
      ".tabs{display:flex;gap:6px;padding:12px 24px;background:#0d0d19;border-bottom:1px solid #222135;flex-wrap:wrap}"
      ".tab{background:#151526;color:#cbd5e1;border:1px solid #29283b;padding:7px 14px;border-radius:8px;cursor:pointer;font:inherit;font-size:13px}"
      ".tab.active{background:#7952ed;color:#fff;border-color:#7952ed}"
      "main{max-width:1200px;margin:24px auto;padding:0 24px}"
      ".panel{display:none}.panel.active{display:block}"
      ".card{background:#10101d;border:1px solid #29283b;border-radius:12px;padding:18px;margin-bottom:16px}"
      "table{width:100%;border-collapse:collapse;font-size:13px}th,td{padding:8px 10px;border-bottom:1px solid #222135;text-align:left}th{color:#a5b4fc}"
      "input:not([type=checkbox]),textarea,select{background:#080812;color:#f1f5f9;border:1px solid #29283b;border-radius:8px;padding:8px 10px;font-family:monospace;font-size:13px;width:100%}"
      "button.run{background:#7952ed;color:#fff;border:0;padding:8px 16px;border-radius:8px;cursor:pointer;font-weight:600;margin-top:8px}"
      "pre{background:#070710;border:1px solid #222135;border-radius:8px;padding:12px;overflow:auto;font-size:12px;max-height:360px}"
      ".grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:12px;margin-bottom:16px}"
      ".stat{background:#141426;border:1px solid #29283b;border-radius:10px;padding:14px}.stat b{display:block;font-size:24px;color:#b89aff}"
      ":root{--border:#29283b;--panel:#10101d;--panel2:#151526;--text:#f1f5f9;--muted:#94a3b8;--code-bg:#070710;--accent-soft:#1e1b33;--link:#b89aff;--err-text:#f87171}"
      "</style></head><body>"
      "<header><div><span class=\"brand\">Lyn Studio</span><span class=\"badge\">Erlang/OTP ", Otp/binary, " &middot; v", ?LYN_VERSION/binary, "</span>"
      "<span class=\"badge\">", (lyn_html:escape(Cfg#lyn_config.env))/binary, "</span></div>"
      "<a href=\"/\" style=\"color:#a5b4fc;text-decoration:none;font-size:13px\">&larr; Back to App</a></header>"
      "<nav class=\"tabs\">"
      "<button class=\"tab active\" data-t=\"overview\">Overview</button>"
      "<button class=\"tab\" data-t=\"graph\">Components</button>"
      "<button class=\"tab\" data-t=\"rpc\">RPC Playground</button>"
      "<button class=\"tab\" data-t=\"db\">Database &amp; SQL</button>"
      "<button class=\"tab\" data-t=\"queue\">Job Queue</button>"
      "<button class=\"tab\" data-t=\"profiler\">Profiler</button>"
      "<button class=\"tab\" data-t=\"auth\">Sign-In Tester</button>"
      "</nav><main>"
      "<section id=\"p-overview\" class=\"panel active\"><div class=\"grid\" id=\"stats\"></div><div class=\"card\"><h3>Pages &amp; Routes</h3><table id=\"routes-tbl\"></table></div></section>"
      "<section id=\"p-graph\" class=\"panel\"><div class=\"card\" style=\"padding:10px 18px\"><b>Component graph</b> <span style=\"color:#94a3b8;font-size:13px\">Props, what renders what, and who reads or writes each context. Click a box for its details; scroll to zoom, drag to move.</span> <button class=\"run\" id=\"graph-go\" style=\"margin:0 0 0 8px\">Refresh</button></div><div id=\"lyn-graph\"><p>Reading the project&hellip;</p></div></section>"
      "<section id=\"p-rpc\" class=\"panel\"><div class=\"card\"><h3>RPC Playground</h3><select id=\"rpc-fn\"></select><textarea id=\"rpc-args\" rows=\"3\" style=\"margin-top:8px\">[]</textarea><button class=\"run\" id=\"rpc-go\">Invoke RPC</button><pre id=\"rpc-out\"></pre></div></section>"
      "<section id=\"p-db\" class=\"panel\"><div class=\"card\"><h3>Tables</h3><div id=\"db-tables\" style=\"display:flex;gap:8px;flex-wrap:wrap;margin-bottom:12px\"></div>"
      "<textarea id=\"sql-in\" rows=\"3\">SELECT name FROM sqlite_master WHERE type='table'</textarea><button class=\"run\" id=\"sql-go\">Run SQL</button><pre id=\"sql-out\"></pre></div></section>"
      "<section id=\"p-queue\" class=\"panel\"><div class=\"card\"><h3>Jobs</h3><pre id=\"jobs-out\"></pre></div></section>"
      "<section id=\"p-profiler\" class=\"panel\"><div class=\"card\"><h3>Recent Requests</h3><table id=\"prof-tbl\"></table></div></section>"
      "<section id=\"p-auth\" class=\"panel\"><div class=\"card\"><h3>Session Sign-In Tester</h3><p id=\"auth-cur\"></p>"
      "<textarea id=\"auth-user\" rows=\"3\">{\"id\":1,\"name\":\"Admin\",\"email\":\"admin@example.com\",\"role\":\"admin\",\"permissions\":[\"*\"]}</textarea>"
      "<button class=\"run\" id=\"auth-in\">Sign In as User</button> <button class=\"run\" style=\"background:#334155\" id=\"auth-out\">Sign Out</button></div></section>"
      "</main><script nonce=\"NONCE\">", (graph_js())/binary, "</script>"
      "<script nonce=\"NONCE\">const CSRF='", Csrf/binary, "';", (studio_js())/binary, "</script></body></html>">>.

%% The component graph view: one file, the same in every Lyn port
graph_js() ->
    case lyn_package:file(["priv", "studio-graph.js"]) of
        {ok, F} -> {ok, Js} = file:read_file(F), Js;
        error -> <<"console.error('Lyn Studio: priv/studio-graph.js is missing');">>
    end.

studio_js() ->
    ~B"""
    const $ = (id) => document.getElementById(id);
    // Builds elements from values: what comes from the app or its database is text, never HTML
    const el = (tag, props, ...kids) => {
      const n = document.createElement(tag);
      for (const [k, v] of Object.entries(props || {})) { if (k === 'style') n.style.cssText = v; else n[k] = v; }
      n.append(...kids.map((k) => (k instanceof Node ? k : String(k ?? ''))));
      return n;
    };
    const row = (cells, tag = 'td') => el('tr', {}, ...cells.map((c) => el(tag, {}, c)));
    const show = (id, v) => { $(id).textContent = JSON.stringify(v, null, 2); };
    const post = async (url, body) => (await fetch(url, {method: 'POST',
      headers: {'content-type': 'application/json', 'x-csrf-token': CSRF}, body: JSON.stringify(body)})).json();
    document.querySelectorAll('.tab[data-t]').forEach((b) => { b.onclick = () => {
      document.querySelectorAll('.tab,.panel').forEach((x) => x.classList.remove('active'));
      b.classList.add('active');
      $('p-' + b.dataset.t).classList.add('active');
      if (b.dataset.t === 'graph') loadGraph();
    }; });
    // The component graph (studio-graph.js, the same view in every Lyn port)
    async function loadGraph() {
      const box = $('lyn-graph');
      let data;
      try {
        const res = await fetch('/_lyn/studio/api/graph');
        data = await res.json();
        if (!res.ok) data = {error: data.error || ('HTTP ' + res.status)};
      } catch (e) { data = {error: String(e)}; }
      if (data.error) { box.replaceChildren(el('div', {className: 'card'}, 'Error: ' + data.error)); return; }
      LynGraph.mount(box, data);
    }
    $('graph-go').onclick = loadGraph;
    async function load() {
      const d = await (await fetch('/_lyn/studio/api/overview')).json();
      $('stats').replaceChildren(...[['Pages', d.pages], ['Endpoints', d.endpoints], ['RPCs', d.rpcs], ['Tables', d.tables]]
        .map(([name, list]) => el('div', {className: 'stat'}, el('span', {}, name), el('b', {}, list.length))));
      $('routes-tbl').replaceChildren(row(['Type', 'Path', 'Target'], 'th'),
        ...d.pages.map((p) => row(['PAGE', p.pattern.includes(':') ? p.pattern : el('a', {href: p.pattern, style: 'color:#b89aff'}, p.pattern), p.fqn])),
        ...d.endpoints.map((e) => row([e.method, e.pattern, e.fqn])));
      $('rpc-fn').replaceChildren(...d.rpcs.map((x) => el('option', {value: x.fqn}, `${x.fqn}/${x.arity}${x.open ? '' : ' (no browser code calls it)'}`)));
      $('db-tables').replaceChildren(...d.tables.map((t) => el('button', {className: 'tab', onclick: async () =>
        show('sql-out', await (await fetch('/_lyn/studio/api/table/' + encodeURIComponent(t))).json())}, t)));
      show('jobs-out', d.jobs);
      $('prof-tbl').replaceChildren(row(['Method', 'Path', 'Status', 'ms', 'SQL'], 'th'),
        ...d.profiler.map((p) => row([p.method, p.path, p.status, p.duration_ms, p.sql_count])));
      $('auth-cur').textContent = 'Current user: ' + JSON.stringify(d.user);
    }
    $('rpc-go').onclick = async () => show('rpc-out', await post('/_lyn/studio/api/rpc', {fn: $('rpc-fn').value, args: JSON.parse($('rpc-args').value || '[]')}));
    $('sql-go').onclick = async () => show('sql-out', await post('/_lyn/studio/api/sql', {sql: $('sql-in').value}));
    // The session gets a new token when the user changes: load the page again
    $('auth-in').onclick = async () => { await post('/_lyn/studio/api/auth', {user: JSON.parse($('auth-user').value)}); location.reload(); };
    $('auth-out').onclick = async () => { await post('/_lyn/studio/api/auth', {action: 'logout'}); location.reload(); };
    load();
    """.
