-ifndef(LYN_HRL).
-define(LYN_HRL, true).

-define(LYN_VERSION, <<"0.3.0">>).

-record(lyn_raw, {
    html = <<>> :: binary()
}).

-record(lyn_node, {
    tag :: binary() | fragment | text | raw | component,
    attrs = #{} :: map(),
    children = [] :: list(),
    text = <<>> :: binary(),
    key = undefined :: term()
}).

-record(lyn_upload, {
    field = <<>> :: binary(),
    filename = <<>> :: binary(),
    content_type = <<"application/octet-stream">> :: binary(),
    size = 0 :: non_neg_integer(),
    data = <<>> :: binary(),
    tmp_path = undefined :: binary() | undefined
}).

-record(lyn_req, {
    method = <<"GET">> :: binary(),
    path = <<"/">> :: binary(),
    raw_path = <<"/">> :: binary(),
    query_string = <<>> :: binary(),
    query = #{} :: map(),
    params = #{} :: map(),
    headers = #{} :: map(),
    cookies = #{} :: map(),
    body = <<>> :: binary(),
    json = undefined :: term(),
    form = #{} :: map(),
    files = #{} :: map(),
    remote_ip = <<"127.0.0.1">> :: binary(),
    scheme = <<"http">> :: binary(),
    host = <<"127.0.0.1">> :: binary(),
    port = 8080 :: non_neg_integer(),
    user = undefined :: term(),
    session = #{} :: map(),
    session_id = undefined :: binary() | undefined,
    csrf_token = <<>> :: binary(),
    start_us = 0 :: integer(),
    socket = undefined :: term(),
    %% The address that connected, before trustedProxies made remote_ip the visitor's (lyn_devguard)
    peer = undefined :: binary() | undefined
}).

-record(lyn_res, {
    status = 200 :: pos_integer(),
    headers = #{} :: map(),
    cookies = [] :: list(),
    body = <<>> :: iodata(),
    sse = undefined :: term()
}).

-record(lyn_config, {
    root = <<".">> :: binary(),
    sources = [<<"ui">>] :: [binary()],
    pages = <<"ui/pages">> :: binary(),
    public_dir = <<"public">> :: binary(),
    cache_dir = <<".lyn-cache">> :: binary(),
    storage_dir = <<"storage">> :: binary(),
    migrations_dir = <<"database/migrations">> :: binary(),
    db_path = <<"database/app.sqlite">> :: binary(),
    navigation = <<"spa">> :: binary(),
    bootstrap = undefined :: binary() | undefined,
    host = <<"127.0.0.1">> :: binary(),
    port = 8080 :: non_neg_integer(),
    env = <<"dev">> :: binary(),
    debug = true :: boolean(),
    hot_reload = true :: boolean(),
    studio = true :: boolean(),
    admin = true :: boolean(),
    secret = <<>> :: binary(),
    session_driver = <<"file">> :: binary(),
    session_dir = <<".lyn-cache/sessions">> :: binary(),
    session_cookie = <<"lyn_session">> :: binary(),
    session_ttl = 86400 :: pos_integer(),
    cache_driver = <<"ets">> :: binary(),
    cache_file_dir = <<".lyn-cache/cache">> :: binary(),
    redis_url = undefined :: binary() | undefined,
    mercure_url = undefined :: binary() | undefined,
    mercure_jwt = undefined :: binary() | undefined,
    mail = #{} :: map(),
    storage = #{} :: map(),
    oauth = #{} :: map(),
    services = #{} :: map(),
    service_secret = <<>> :: binary(),
    middlewares = [] :: list(),
    trusted_proxies = [] :: [binary()],
    csp = undefined :: binary() | undefined,
    extra = #{} :: map(),
    %% (added at the end: some code reads fields by position)
    name = undefined :: binary() | undefined,
    components = <<"ui/components">> :: binary(),
    %% What is wrong in lyn.json, one text per key whose default is used instead
    problems = [] :: [binary()],
    %% What the generators name source files: <<"lyne">> or <<"lerl">> (lyn_source_file)
    extension = <<"lyne">> :: binary()
}).

-endif.
