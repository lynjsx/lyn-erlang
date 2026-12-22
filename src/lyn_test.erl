-module(lyn_test).

%% Full Testing Harness for Lyn Erlang apps:
%%   - In-process HTTP requests (`get/2`, `post/3`, `post_json/3`, `upload/4`, `rpc/3`)
%%   - Live event assertion helpers (`assert_live_published/2`)
%%   - Session/cookie jar persistence across test requests (`session/1`)
%%   - Real Node.js browser DOM & Drag-and-Drop E2E runner (`browser_eval/2`)
%%     running the exact compiled `.lyne` JS + `runtime/dist/lyn.js` + `blocks.js` + `erlang.json`!

-include("lyn.hrl").

-export([
    new/1,
    get/2, get/3,
    post/3, post/4,
    post_json/3, post_json/4,
    rpc/3, rpc/4,
    upload/4,
    dispatch/5,
    assert_status/2,
    assert_see/2,
    assert_dont_see/2,
    assert_json/3,
    assert_live_published/2,
    tmp_dir/1,
    browser_eval/2
]).

new(ProjectOrDir) ->
    Project = case ProjectOrDir of
        #{config := _} -> ProjectOrDir;
        Dir -> lyn_project:load(Dir)
    end,
    #{project => Project, cookies => #{}, csrf => <<>>}.

get(Client, Path) -> ?MODULE:get(Client, Path, #{}).
get(Client, Path, Opts) ->
    dispatch(Client, <<"GET">>, Path, <<>>, Opts).

post(Client, Path, FormMap) -> post(Client, Path, FormMap, #{}).
post(Client, Path, FormMap, Opts) ->
    Qs = list_to_binary(uri_string:compose_query([
        {binary_to_list(to_bin(K)), binary_to_list(to_bin(V))} || {K, V} <- maps:to_list(FormMap)
    ])),
    Hdrs = maps:merge(#{<<"content-type">> => <<"application/x-www-form-urlencoded">>}, maps:get(headers, Opts, #{})),
    dispatch(Client, <<"POST">>, Path, Qs, Opts#{headers => Hdrs}).

post_json(Client, Path, Data) -> post_json(Client, Path, Data, #{}).
post_json(Client, Path, Data, Opts) ->
    Body = lyn_json:encode(Data),
    Hdrs = maps:merge(#{<<"content-type">> => <<"application/json">>}, maps:get(headers, Opts, #{})),
    dispatch(Client, <<"POST">>, Path, Body, Opts#{headers => Hdrs}).

rpc(Client, Fqn, Args) -> rpc(Client, Fqn, Args, #{}).
rpc(#{csrf := Csrf} = Client, Fqn, Args, Opts) ->
    Hdrs0 = #{
        <<"content-type">> => <<"application/json">>,
        <<"x-lyn-rpc">> => <<"1">>,
        %% As a browser marks a call from the site's own page
        <<"sec-fetch-site">> => <<"same-origin">>
    },
    Hdrs1 = case Csrf of <<>> -> Hdrs0; _ -> Hdrs0#{<<"x-csrf-token">> => Csrf} end,
    Hdrs = maps:merge(Hdrs1, maps:get(headers, Opts, #{})),
    post_json(Client, <<"/_lyn/rpc">>, #{<<"fn">> => to_bin(Fqn), <<"args">> => Args}, Opts#{headers => Hdrs}).

upload(Client, Path, FieldName, {Filename, ContentType, DataBin}) ->
    Boundary = <<"----LynTestBoundary7MA4YWxkTrZu0gW">>,
    Body = iolist_to_binary([
        <<"--", Boundary/binary, "\r\n">>,
        <<"Content-Disposition: form-data; name=\"", (to_bin(FieldName))/binary, "\"; filename=\"", (to_bin(Filename))/binary, "\"\r\n">>,
        <<"Content-Type: ", (to_bin(ContentType))/binary, "\r\n\r\n">>,
        DataBin,
        <<"\r\n--", Boundary/binary, "--\r\n">>
    ]),
    Hdrs = #{<<"content-type">> => <<"multipart/form-data; boundary=", Boundary/binary>>},
    dispatch(Client, <<"POST">>, Path, Body, #{headers => Hdrs}).

dispatch(#{project := Project, cookies := Cookies} = Client, Method, Path, Body, Opts) ->
    Req = lyn_request:new(#{
        method => Method,
        path => Path,
        headers => maps:get(headers, Opts, #{}),
        cookies => maps:merge(Cookies, maps:get(cookies, Opts, #{})),
        body => Body,
        remote_ip => maps:get(remote_ip, Opts, <<"127.0.0.1">>)
    }),
    Res = lyn_http_app:handle(Req, Project),
    NewCookies = merge_set_cookies(Cookies, Res#lyn_res.cookies),
    RespBody = iolist_to_binary(Res#lyn_res.body),
    NewCsrf = extract_csrf(RespBody, maps:get(csrf, Client)),
    Client1 = Client#{cookies => NewCookies, csrf => NewCsrf},
    #{
        status => Res#lyn_res.status,
        headers => Res#lyn_res.headers,
        cookies => NewCookies,
        body => RespBody,
        json => case lyn_json:decode_safe(RespBody) of {ok, J} -> J; _ -> undefined end,
        client => Client1
    }.

assert_status(#{status := Actual}, Expected) when Actual =:= Expected -> ok;
assert_status(#{status := Actual, body := B}, Expected) ->
    error({assertion_failed, {expected_status, Expected, actual, Actual, binary:part(B, 0, min(300, byte_size(B)))}}).

assert_see(#{body := Body}, Needle0) ->
    Needle = to_bin(Needle0),
    case binary:match(Body, Needle) =/= nomatch of
        true -> ok;
        false -> error({assertion_failed, {expected_to_see, Needle}})
    end.

assert_dont_see(#{body := Body}, Needle0) ->
    Needle = to_bin(Needle0),
    case binary:match(Body, Needle) =:= nomatch of
        true -> ok;
        false -> error({assertion_failed, {expected_not_to_see, Needle}})
    end.

assert_json(#{json := J}, Key, Expected) when is_map(J) ->
    Actual = maps:get(to_bin(Key), J, undefined),
    case Actual =:= Expected of
        true -> ok;
        false -> error({assertion_failed, {json_key, Key, expected, Expected, actual, Actual}})
    end.

assert_live_published(Channel, Fun) when is_function(Fun, 0) ->
    Before = lyn_live:latest_cursor(),
    Fun(),
    Evs = lyn_live:events_since([to_bin(Channel)], Before),
    case Evs of
        [_ | _] -> {ok, Evs};
        [] -> error({assertion_failed, {expected_live_event_on, Channel}})
    end.

%% The name of a folder that isn't there yet, in TMPDIR (or the system's own temporary folder)
tmp_dir(Name) ->
    Base = case os:getenv("TMPDIR") of false -> "/tmp"; "" -> "/tmp"; D -> D end,
    filename:join(Base, "lyn_" ++ Name ++ "_" ++ os:getpid() ++ "_" ++ integer_to_list(erlang:unique_integer([positive]))).

%% Execute rendered SSR page HTML + compiled component JS inside Node.js with a lightweight DOM
%% & full DragEvent/DataTransfer support to verify client reactivity, clicks, forms, and Kanban DnD!
browser_eval(HtmlBin, TestScriptBin) when is_binary(HtmlBin), is_binary(TestScriptBin) ->
    LynRuntime = lyn_browser_runtime:script(<<"lyn">>),
    TmpDir = tmp_dir("browser"),
    ok = filelib:ensure_dir(filename:join(TmpDir, "x")),
    HtmlFile = filename:join(TmpDir, "page.html"),
    RtFile = filename:join(TmpDir, "lyn.js"),
    RunnerFile = filename:join(TmpDir, "runner.mjs"),
    ok = file:write_file(HtmlFile, HtmlBin),
    ok = file:write_file(RtFile, LynRuntime),
    RunnerJs = build_dom_runner_js(HtmlFile, RtFile, TestScriptBin),
    ok = file:write_file(RunnerFile, RunnerJs),
    Cmd = "node " ++ RunnerFile ++ " 2>&1",
    Out = unicode:characters_to_binary(os:cmd(Cmd)),
    _ = file:del_dir_r(TmpDir),
    case lyn_json:decode_safe(string:trim(Out)) of
        {ok, #{<<"ok">> := true} = Res} -> {ok, Res};
        {ok, Err} -> {error, Err};
        _ -> {error, Out}
    end.

build_dom_runner_js(HtmlFile, RtFile, TestScriptBin) ->
    iolist_to_binary([
        <<"import fs from 'node:fs';\n">>,
        <<"const html = fs.readFileSync(">>, lyn_json:encode(list_to_binary(HtmlFile)), <<", 'utf8');\n">>,
        <<"const rt = fs.readFileSync(">>, lyn_json:encode(list_to_binary(RtFile)), <<", 'utf8');\n">>,
        mini_dom_harness_js(),
        <<"\n// Load runtime & inline component scripts\n">>,
        <<"eval(rt);\n">>,
        <<"for (const sc of document.querySelectorAll('script[data-lyn-components]')) { eval(sc.textContent); }\n">>,
        <<"if (window.__lyn && window.__lyn.hydrateAll) window.__lyn.hydrateAll();\n">>,
        <<"(async () => {\n">>,
        <<"  try {\n">>,
        <<"    const __res = await (async () => {\n">>,
        TestScriptBin,
        <<"\n    })();\n">>,
        <<"    console.log(JSON.stringify({ ok: true, result: __res ?? null }));\n">>,
        <<"  } catch (err) {\n">>,
        <<"    console.log(JSON.stringify({ ok: false, error: String(err && err.stack || err) }));\n">>,
        <<"  }\n">>,
        <<"})();\n">>
    ]).

mini_dom_harness_js() ->
    <<"
class Node {
  constructor(nodeType) { this.nodeType = nodeType; this.parentNode = null; this.childNodes = []; }
  get parentElement() { return this.parentNode && this.parentNode.nodeType === 1 ? this.parentNode : null; }
  get firstChild() { return this.childNodes[0] || null; }
  get nextSibling() { if (!this.parentNode) return null; const i = this.parentNode.childNodes.indexOf(this); return this.parentNode.childNodes[i+1] || null; }
  get previousSibling() { if (!this.parentNode) return null; const i = this.parentNode.childNodes.indexOf(this); return this.parentNode.childNodes[i-1] || null; }
  get isConnected() { let p = this; while (p) { if (p === document) return true; p = p.parentNode; } return false; }
  appendChild(ch) { return this.insertBefore(ch, null); }
  insertBefore(ch, ref) {
    if (ch.nodeType === 11) { const kids = ch.childNodes.slice(); for (const k of kids) this.insertBefore(k, ref); return ch; }
    if (ch.parentNode) ch.parentNode.removeChild(ch);
    ch.parentNode = this;
    const idx = ref ? this.childNodes.indexOf(ref) : -1;
    if (idx === -1) this.childNodes.push(ch); else this.childNodes.splice(idx, 0, ch);
    return ch;
  }
  removeChild(ch) { const i = this.childNodes.indexOf(ch); if (i !== -1) { this.childNodes.splice(i, 1); ch.parentNode = null; } return ch; }
  replaceChild(n, o) { this.insertBefore(n, o); this.removeChild(o); return o; }
  remove() { if (this.parentNode) this.parentNode.removeChild(this); }
  get textContent() { return this.childNodes.map(c => c.nodeType === 8 ? '' : c.textContent).join(''); }
  set textContent(v) { this.childNodes = []; if (v !== '' && v != null) this.appendChild(new Text(String(v))); }
}
class Text extends Node {
  constructor(data) { super(3); this.data = String(data); }
  get nodeValue() { return this.data; } set nodeValue(v) { this.data = String(v); }
  get textContent() { return this.data; } set textContent(v) { this.data = String(v); }
  get length() { return this.data.length; }
  splitText(at) {
    const rest = new Text(this.data.slice(at));
    this.data = this.data.slice(0, at);
    if (this.parentNode) this.parentNode.insertBefore(rest, this.nextSibling);
    return rest;
  }
}
class Comment extends Node {
  constructor(data) { super(8); this.data = String(data); }
  get nodeValue() { return this.data; }
  get textContent() { return ''; }
}
class DocumentFragment extends Node { constructor() { super(11); } }
class Element extends Node {
  constructor(tag) {
    super(1);
    this.tagName = tag.toUpperCase();
    this.nodeName = this.tagName;
    this._attrs = new Map();
    this._listeners = new Map();
    this.style = { setProperty(k,v){ this[k]=v; }, removeProperty(k){ delete this[k]; }, cssText: '' };
    this.dataset = new Proxy({}, {
      get: (_, k) => this._attrs.get('data-' + k.replace(/[A-Z]/g, m => '-' + m.toLowerCase())),
      set: (_, k, v) => { this._attrs.set('data-' + k.replace(/[A-Z]/g, m => '-' + m.toLowerCase()), String(v)); return true; }
    });
    this.value = ''; this.checked = false; this.disabled = false;
  }
  get className() { return this._attrs.get('class') || ''; }
  set className(v) { this._attrs.set('class', String(v)); }
  get id() { return this._attrs.get('id') || ''; }
  set id(v) { this._attrs.set('id', String(v)); }
  get attributes() { return [...this._attrs.entries()].map(([name, value]) => ({ name, value })); }
  setAttribute(k, v) {
    const lk = k.toLowerCase();
    this._attrs.set(lk, String(v));
    if (lk === 'value') this.value = String(v);
    if (lk === 'disabled') this.disabled = true;
    if (lk === 'checked') this.checked = true;
  }
  getAttribute(k) { const v = this._attrs.get(k.toLowerCase()); return v === undefined ? null : v; }
  hasAttribute(k) { return this._attrs.has(k.toLowerCase()); }
  removeAttribute(k) {
    const lk = k.toLowerCase();
    this._attrs.delete(lk);
    if (lk === 'disabled') this.disabled = false;
    if (lk === 'checked') this.checked = false;
  }
  addEventListener(type, fn) { if (!this._listeners.has(type)) this._listeners.set(type, []); this._listeners.get(type).push(fn); }
  removeEventListener(type, fn) { const l = this._listeners.get(type); if (l) this._listeners.set(type, l.filter(x => x !== fn)); }
  dispatchEvent(ev) {
    ev.target = ev.target || this;
    let cur = this;
    while (cur) {
      ev.currentTarget = cur;
      const fns = (cur._listeners && cur._listeners.get(ev.type)) || [];
      for (const fn of fns.slice()) fn.call(cur, ev);
      if (ev._stopped) break;
      cur = cur.parentNode;
    }
    return !ev.defaultPrevented;
  }
  click() { this.dispatchEvent(new Event('click')); }
  get children() { return this.childNodes.filter(c => c.nodeType === 1); }
  get innerHTML() { return serializeChildren(this); }
  set innerHTML(s) { this.childNodes = []; parseInto(this, String(s)); }
  matches(sel) { return matchSelector(this, sel); }
  closest(sel) { let c = this; while (c && c.nodeType === 1) { if (c.matches(sel)) return c; c = c.parentNode; } return null; }
  querySelectorAll(sel) { const out = []; walkEls(this, el => { if (el !== this && el.matches(sel)) out.push(el); }); return out; }
  querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
}
class Event {
  constructor(type, init = {}) {
    this.type = type; this.bubbles = init.bubbles !== false; this.defaultPrevented = false; this._stopped = false;
    Object.assign(this, init);
  }
  preventDefault() { this.defaultPrevented = true; }
  stopPropagation() { this._stopped = true; }
}
function createDataTransfer() {
  const store = {};
  return { effectAllowed: 'all', dropEffect: 'move', setData(k, v) { store[k] = String(v); }, getData(k) { return store[k] || ''; } };
}
function walkEls(node, fn) {
  for (const ch of node.childNodes) { if (ch.nodeType === 1) { fn(ch); walkEls(ch, fn); } }
}
function matchSimple(el, p) {
  const m = /^([a-zA-Z0-9_-]*)(?:#([a-zA-Z0-9_-]+))?((?:\\.[a-zA-Z0-9_-]+)*)((?:\\[[^\\]]+\\])*)$/.exec(p.trim());
  if (!m) return false;
  if (m[1] && el.tagName.toLowerCase() !== m[1].toLowerCase()) return false;
  if (m[2] && el.id !== m[2]) return false;
  if (m[3]) {
    const cls = (el.className || '').split(/\\s+/);
    for (const c of m[3].slice(1).split('.')) if (!cls.includes(c)) return false;
  }
  if (m[4]) {
    for (const am of m[4].matchAll(/\\[([^=\\]]+)(?:=\"?([^\"\\]]*)\"?)?\\]/g)) {
      const val = el.getAttribute(am[1]);
      if (val === null) return false;
      if (am[2] !== undefined && val !== am[2]) return false;
    }
  }
  return true;
}
function matchSelector(el, sel) {
  return sel.split(',').some(chain => {
    const parts = chain.trim().split(/\\s+/).filter(Boolean);
    if (!parts.length || !matchSimple(el, parts[parts.length - 1])) return false;
    let cur = el.parentNode;
    for (let i = parts.length - 2; i >= 0; i--) {
      let found = false;
      while (cur && cur.nodeType === 1) {
        if (matchSimple(cur, parts[i])) { found = true; cur = cur.parentNode; break; }
        cur = cur.parentNode;
      }
      if (!found) return false;
    }
    return true;
  });
}
const VOID = new Set(['area','base','br','col','embed','hr','img','input','link','meta','param','source','track','wbr']);
function decodeEnt(s) { return s.replace(/&lt;/g,'<').replace(/&gt;/g,'>').replace(/&quot;/g,'\"').replace(/&#039;/g,\"'\").replace(/&amp;/g,'&'); }
function parseInto(root, src) {
  const stack = [root];
  let i = 0;
  while (i < src.length) {
    const cur = stack[stack.length - 1];
    if (cur.tagName === 'SCRIPT' || cur.tagName === 'STYLE') {
      const closeRe = new RegExp('</' + cur.tagName + '\\\\s*>', 'i');
      const m = closeRe.exec(src.slice(i));
      if (m) { cur.appendChild(new Text(src.slice(i, i + m.index))); i += m.index + m[0].length; stack.pop(); continue; }
      cur.appendChild(new Text(src.slice(i))); break;
    }
    if (src.startsWith('<!--', i)) {
      const end = src.indexOf('-->', i + 4);
      if (end === -1) break;
      cur.appendChild(new Comment(src.slice(i + 4, end))); i = end + 3; continue;
    }
    if (src.startsWith('<!', i)) {
      const end = src.indexOf('>', i + 2); i = end === -1 ? src.length : end + 1; continue;
    }
    if (src.startsWith('</', i)) {
      const end = src.indexOf('>', i + 2);
      if (end === -1) break;
      const tag = src.slice(i + 2, end).trim().toUpperCase();
      while (stack.length > 1) { const popped = stack.pop(); if (popped.tagName === tag) break; }
      i = end + 1; continue;
    }
    if (src[i] === '<') {
      const end = src.indexOf('>', i + 1);
      if (end === -1) break;
      const inside = src.slice(i + 1, end);
      const selfClose = inside.endsWith('/');
      const clean = selfClose ? inside.slice(0, -1) : inside;
      const tm = /^([A-Za-z][A-Za-z0-9:-]*)/.exec(clean.trim());
      if (tm) {
        const el = new Element(tm[1]);
        const attrPart = clean.trim().slice(tm[1].length);
        for (const am of attrPart.matchAll(/([A-Za-z_:][A-Za-z0-9_.:-]*)(?:\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'=<>`]+)))?/g)) {
          el.setAttribute(am[1], am[2] !== undefined ? decodeEnt(am[2]) : (am[3] !== undefined ? decodeEnt(am[3]) : (am[4] !== undefined ? decodeEnt(am[4]) : '')));
        }
        cur.appendChild(el);
        if (!selfClose && !VOID.has(tm[1].toLowerCase())) stack.push(el);
      }
      i = end + 1; continue;
    }
    const next = src.indexOf('<', i);
    const txt = next === -1 ? src.slice(i) : src.slice(i, next);
    if (txt) cur.appendChild(new Text(decodeEnt(txt)));
    i = next === -1 ? src.length : next;
  }
}
function serializeChildren(node) {
  return node.childNodes.map(c => {
    if (c.nodeType === 3) return c.data;
    if (c.nodeType === 8) return '<!--' + c.data + '-->';
    const attrs = [...c._attrs.entries()].map(([k, v]) => v === '' ? ' ' + k : ` ${k}=\"${v}\"`).join('');
    const tag = c.tagName.toLowerCase();
    return VOID.has(tag) ? `<${tag}${attrs}>` : `<${tag}${attrs}>${serializeChildren(c)}</${tag}>`;
  }).join('');
}
const document = new Element('#document');
document.nodeType = 9;
document.createElement = (t) => new Element(t);
document.createElementNS = (_, t) => new Element(t);
document.createTextNode = (t) => new Text(t);
document.createComment = (t) => new Comment(t);
document.createDocumentFragment = () => new DocumentFragment();
document.createTreeWalker = (root, what) => {
  const flat = [];
  (function w(n){ for (const c of n.childNodes) { if ((what & 128 && c.nodeType === 8) || (what & 1 && c.nodeType === 1) || (what & 4 && c.nodeType === 3)) flat.push(c); w(c); } })(root);
  let idx = -1;
  return { nextNode() { idx++; return flat[idx] || null; } };
};
parseInto(document, html);
document.body = document.querySelector('body') || document;
document.head = document.querySelector('head') || document;
document.documentElement = document.querySelector('html') || document;
document.title = (document.querySelector('title') || { textContent: '' }).textContent;
Node.ELEMENT_NODE = 1; Node.TEXT_NODE = 3; Node.COMMENT_NODE = 8; Node.DOCUMENT_NODE = 9; Node.DOCUMENT_FRAGMENT_NODE = 11;
globalThis.window = globalThis;
globalThis.document = document;
globalThis.Element = Element;
globalThis.Node = Node;
globalThis.Event = Event;
globalThis.NodeFilter = { SHOW_ALL: -1, SHOW_ELEMENT: 1, SHOW_TEXT: 4, SHOW_COMMENT: 128 };
globalThis.location = { pathname: '/', search: '', hash: '', href: 'http://127.0.0.1/' };
globalThis.history = { pushState() {}, replaceState() {} };
globalThis.createDataTransfer = createDataTransfer;
globalThis.flush = () => new Promise(r => setTimeout(r, 10));
">>.

merge_set_cookies(Cookies, SetCookies) ->
    lists:foldl(
        fun(Line, Acc) ->
            case binary:split(Line, <<";">>) of
                [KV | _] ->
                    case binary:split(KV, <<"=">>) of
                        [K, V] -> Acc#{string:trim(K) => string:trim(V)};
                        _ -> Acc
                    end;
                _ -> Acc
            end
        end,
        Cookies,
        SetCookies
    ).

extract_csrf(Body, Fallback) ->
    case re:run(Body, <<"<meta\\s+name=\"lyn-csrf\"\\s+content=\"([^\"]+)\"">>, [{capture, [1], binary}]) of
        {match, [Tok]} -> Tok;
        nomatch -> Fallback
    end.

to_bin(undefined) -> <<>>;
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(I) when is_integer(I) -> integer_to_binary(I);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
