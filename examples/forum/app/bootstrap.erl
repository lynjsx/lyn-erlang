-module(bootstrap).

-export([init/0, init/1]).

-define(SCHEMA_VERSION, 3).
-define(DEMO_PASSWORD, <<"agora-demo">>).
-define(REP_DAILY_CAP, 200).

init() ->
    DbPath = default_db_path(<<".">>),
    setup(DbPath).

init(Cfg) ->
    DbPath = case os:getenv("FORUM_DATA_DIR") of
        false -> lyn_config:resolve_path(Cfg, <<"database/app.sqlite">>);
        "" -> lyn_config:resolve_path(Cfg, <<"database/app.sqlite">>);
        Dir -> list_to_binary(filename:join(Dir, "forum.sqlite"))
    end,
    setup(DbPath).

default_db_path(Root) ->
    case os:getenv("FORUM_DATA_DIR") of
        false -> list_to_binary(filename:join([binary_to_list(Root), "database", "app.sqlite"]));
        "" -> list_to_binary(filename:join([binary_to_list(Root), "database", "app.sqlite"]));
        Dir -> list_to_binary(filename:join(Dir, "forum.sqlite"))
    end.

setup(DbPath) ->
    %% The role comes from the database on every request, so a demoted or removed member loses access at once
    lyn_auth:set_user_loader(fun(SessionUser) ->
        case forum_store:user_by_id(maps:get(<<"id">>, SessionUser, 0)) of
            undefined -> undefined;
            User -> maps:with([<<"id">>, <<"username">>, <<"role">>], User)
        end
    end),
    ok = filelib:ensure_dir(binary_to_list(DbPath)),
    {ok, _} = lyn_db:connect(DbPath),
    ok = lyn_db:exec_raw(<<"PRAGMA foreign_keys = ON;">>),
    Ver = pragma_user_version(),
    case Ver of
        ?SCHEMA_VERSION ->
            case count_users() of
                N when N > 0 -> ok;
                _ -> seed_forum()
            end;
        0 ->
            ok = lyn_db:exec_raw(schema_sql()),
            ok = lyn_db:exec_raw(<<"PRAGMA user_version = 3;">>),
            seed_forum(),
            ok;
        _ ->
            lyn_db:close(),
            Base = binary_to_list(DbPath),
            _ = file:delete(Base),
            _ = file:delete(Base ++ "-wal"),
            _ = file:delete(Base ++ "-shm"),
            {ok, _} = lyn_db:connect(DbPath),
            ok = lyn_db:exec_raw(<<"PRAGMA foreign_keys = ON;">>),
            ok = lyn_db:exec_raw(schema_sql()),
            ok = lyn_db:exec_raw(<<"PRAGMA user_version = 3;">>),
            seed_forum(),
            ok
    end.

pragma_user_version() ->
    case lyn_db:query_one(<<"PRAGMA user_version">>) of
        #{<<"user_version">> := V} when is_integer(V) -> V;
        _ -> 0
    end.

count_users() ->
    try
        case lyn_db:query_one(<<"SELECT COUNT(*) AS n FROM users">>) of
            #{<<"n">> := N} when is_integer(N) -> N;
            _ -> 0
        end
    catch
        _:_ -> 0
    end.

schema_sql() ->
    <<
    "CREATE TABLE IF NOT EXISTS users (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    username TEXT NOT NULL UNIQUE COLLATE NOCASE,\n"
    "    display_name TEXT NOT NULL,\n"
    "    email TEXT NOT NULL UNIQUE COLLATE NOCASE,\n"
    "    password_hash TEXT NOT NULL,\n"
    "    role TEXT NOT NULL DEFAULT 'member' CHECK (role IN ('admin', 'moderator', 'member')),\n"
    "    reputation INTEGER NOT NULL DEFAULT 1,\n"
    "    trust_level INTEGER NOT NULL DEFAULT 0,\n"
    "    bio TEXT NOT NULL DEFAULT '',\n"
    "    location TEXT NOT NULL DEFAULT '',\n"
    "    hue INTEGER NOT NULL DEFAULT 200,\n"
    "    post_count INTEGER NOT NULL DEFAULT 0,\n"
    "    thread_count INTEGER NOT NULL DEFAULT 0,\n"
    "    solution_count INTEGER NOT NULL DEFAULT 0,\n"
    "    created_at INTEGER NOT NULL,\n"
    "    last_seen_at INTEGER NOT NULL,\n"
    "    suspended_until INTEGER NOT NULL DEFAULT 0,\n"
    "    suspend_reason TEXT NOT NULL DEFAULT '',\n"
    "    email_digest INTEGER NOT NULL DEFAULT 1,\n"
    "    notify_mentions INTEGER NOT NULL DEFAULT 1,\n"
    "    notify_reactions INTEGER NOT NULL DEFAULT 1\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS categories (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    parent_id INTEGER REFERENCES categories(id),\n"
    "    slug TEXT NOT NULL UNIQUE,\n"
    "    name TEXT NOT NULL,\n"
    "    description TEXT NOT NULL DEFAULT '',\n"
    "    color TEXT NOT NULL DEFAULT '#4f46e5',\n"
    "    position INTEGER NOT NULL DEFAULT 0,\n"
    "    min_trust_to_post INTEGER NOT NULL DEFAULT 0,\n"
    "    staff_only INTEGER NOT NULL DEFAULT 0,\n"
    "    qa INTEGER NOT NULL DEFAULT 0,\n"
    "    thread_count INTEGER NOT NULL DEFAULT 0,\n"
    "    post_count INTEGER NOT NULL DEFAULT 0\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS threads (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    slug TEXT NOT NULL UNIQUE,\n"
    "    category_id INTEGER NOT NULL REFERENCES categories(id),\n"
    "    user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    title TEXT NOT NULL,\n"
    "    created_at INTEGER NOT NULL,\n"
    "    last_post_at INTEGER NOT NULL,\n"
    "    last_post_user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    last_post_id INTEGER NOT NULL DEFAULT 0,\n"
    "    first_post_id INTEGER NOT NULL DEFAULT 0,\n"
    "    reply_count INTEGER NOT NULL DEFAULT 0,\n"
    "    view_count INTEGER NOT NULL DEFAULT 0,\n"
    "    score INTEGER NOT NULL DEFAULT 0,\n"
    "    hot REAL NOT NULL DEFAULT 0,\n"
    "    pinned INTEGER NOT NULL DEFAULT 0,\n"
    "    locked INTEGER NOT NULL DEFAULT 0,\n"
    "    solved_post_id INTEGER,\n"
    "    deleted_at INTEGER\n"
    ");\n"
    "CREATE INDEX IF NOT EXISTS threads_category ON threads (category_id, deleted_at, last_post_at);\n"
    "CREATE INDEX IF NOT EXISTS threads_hot ON threads (deleted_at, hot);\n"
    "CREATE INDEX IF NOT EXISTS threads_user ON threads (user_id);\n"
    "CREATE TABLE IF NOT EXISTS posts (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    thread_id INTEGER NOT NULL REFERENCES threads(id),\n"
    "    user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    reply_to_id INTEGER REFERENCES posts(id),\n"
    "    number INTEGER NOT NULL,\n"
    "    body TEXT NOT NULL,\n"
    "    html TEXT NOT NULL,\n"
    "    created_at INTEGER NOT NULL,\n"
    "    edited_at INTEGER,\n"
    "    edit_count INTEGER NOT NULL DEFAULT 0,\n"
    "    score INTEGER NOT NULL DEFAULT 0,\n"
    "    hidden_reason TEXT,\n"
    "    deleted_at INTEGER,\n"
    "    deleted_by INTEGER REFERENCES users(id)\n"
    ");\n"
    "CREATE INDEX IF NOT EXISTS posts_thread ON posts (thread_id, number);\n"
    "CREATE INDEX IF NOT EXISTS posts_user ON posts (user_id, created_at);\n"
    "CREATE TABLE IF NOT EXISTS post_revisions (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    post_id INTEGER NOT NULL REFERENCES posts(id),\n"
    "    editor_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    body TEXT NOT NULL,\n"
    "    reason TEXT NOT NULL DEFAULT '',\n"
    "    created_at INTEGER NOT NULL\n"
    ");\n"
    "CREATE INDEX IF NOT EXISTS revisions_post ON post_revisions (post_id, id);\n"
    "CREATE TABLE IF NOT EXISTS votes (\n"
    "    post_id INTEGER NOT NULL REFERENCES posts(id),\n"
    "    user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    value INTEGER NOT NULL CHECK (value IN (-1, 1)),\n"
    "    created_at INTEGER NOT NULL,\n"
    "    PRIMARY KEY (post_id, user_id)\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS reactions (\n"
    "    post_id INTEGER NOT NULL REFERENCES posts(id),\n"
    "    user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    emoji TEXT NOT NULL,\n"
    "    created_at INTEGER NOT NULL,\n"
    "    PRIMARY KEY (post_id, user_id, emoji)\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS tags (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    name TEXT NOT NULL UNIQUE,\n"
    "    description TEXT NOT NULL DEFAULT ''\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS thread_tags (\n"
    "    thread_id INTEGER NOT NULL REFERENCES threads(id),\n"
    "    tag_id INTEGER NOT NULL REFERENCES tags(id),\n"
    "    PRIMARY KEY (thread_id, tag_id)\n"
    ");\n"
    "CREATE INDEX IF NOT EXISTS thread_tags_tag ON thread_tags (tag_id);\n"
    "CREATE TABLE IF NOT EXISTS polls (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    thread_id INTEGER NOT NULL UNIQUE REFERENCES threads(id),\n"
    "    question TEXT NOT NULL,\n"
    "    multiple INTEGER NOT NULL DEFAULT 0,\n"
    "    closes_at INTEGER,\n"
    "    closed INTEGER NOT NULL DEFAULT 0\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS poll_options (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    poll_id INTEGER NOT NULL REFERENCES polls(id),\n"
    "    label TEXT NOT NULL,\n"
    "    position INTEGER NOT NULL\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS poll_votes (\n"
    "    poll_id INTEGER NOT NULL REFERENCES polls(id),\n"
    "    option_id INTEGER NOT NULL REFERENCES poll_options(id),\n"
    "    user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    PRIMARY KEY (option_id, user_id)\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS bookmarks (\n"
    "    user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    post_id INTEGER NOT NULL REFERENCES posts(id),\n"
    "    note TEXT NOT NULL DEFAULT '',\n"
    "    created_at INTEGER NOT NULL,\n"
    "    PRIMARY KEY (user_id, post_id)\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS subscriptions (\n"
    "    user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    thread_id INTEGER NOT NULL REFERENCES threads(id),\n"
    "    level TEXT NOT NULL CHECK (level IN ('watching', 'tracking', 'muted')),\n"
    "    PRIMARY KEY (user_id, thread_id)\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS thread_reads (\n"
    "    user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    thread_id INTEGER NOT NULL REFERENCES threads(id),\n"
    "    last_number INTEGER NOT NULL,\n"
    "    PRIMARY KEY (user_id, thread_id)\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS thread_views (\n"
    "    thread_id INTEGER NOT NULL REFERENCES threads(id),\n"
    "    viewer TEXT NOT NULL,\n"
    "    PRIMARY KEY (thread_id, viewer)\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS notifications (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    type TEXT NOT NULL,\n"
    "    actor_id INTEGER REFERENCES users(id),\n"
    "    thread_id INTEGER REFERENCES threads(id),\n"
    "    post_id INTEGER REFERENCES posts(id),\n"
    "    detail TEXT NOT NULL DEFAULT '',\n"
    "    created_at INTEGER NOT NULL,\n"
    "    read_at INTEGER\n"
    ");\n"
    "CREATE INDEX IF NOT EXISTS notifications_user ON notifications (user_id, read_at, id);\n"
    "CREATE TABLE IF NOT EXISTS reputation_events (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    delta INTEGER NOT NULL,\n"
    "    reason TEXT NOT NULL,\n"
    "    post_id INTEGER REFERENCES posts(id),\n"
    "    actor_id INTEGER REFERENCES users(id),\n"
    "    created_at INTEGER NOT NULL\n"
    ");\n"
    "CREATE INDEX IF NOT EXISTS rep_user ON reputation_events (user_id, created_at);\n"
    "CREATE TABLE IF NOT EXISTS user_badges (\n"
    "    user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    badge TEXT NOT NULL,\n"
    "    awarded_at INTEGER NOT NULL,\n"
    "    PRIMARY KEY (user_id, badge)\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS reports (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    post_id INTEGER NOT NULL REFERENCES posts(id),\n"
    "    reporter_id INTEGER REFERENCES users(id),\n"
    "    reason TEXT NOT NULL,\n"
    "    detail TEXT NOT NULL DEFAULT '',\n"
    "    status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'actioned', 'dismissed')),\n"
    "    resolved_by INTEGER REFERENCES users(id),\n"
    "    resolved_at INTEGER,\n"
    "    resolution TEXT NOT NULL DEFAULT '',\n"
    "    created_at INTEGER NOT NULL\n"
    ");\n"
    "CREATE INDEX IF NOT EXISTS reports_status ON reports (status, created_at);\n"
    "CREATE TABLE IF NOT EXISTS mod_log (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    actor_id INTEGER REFERENCES users(id),\n"
    "    action TEXT NOT NULL,\n"
    "    target_type TEXT NOT NULL,\n"
    "    target_id INTEGER NOT NULL,\n"
    "    detail TEXT NOT NULL DEFAULT '',\n"
    "    created_at INTEGER NOT NULL\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS conversations (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    subject TEXT NOT NULL,\n"
    "    created_by INTEGER NOT NULL REFERENCES users(id),\n"
    "    created_at INTEGER NOT NULL,\n"
    "    last_message_at INTEGER NOT NULL\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS conversation_members (\n"
    "    conversation_id INTEGER NOT NULL REFERENCES conversations(id),\n"
    "    user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    last_read_id INTEGER NOT NULL DEFAULT 0,\n"
    "    PRIMARY KEY (conversation_id, user_id)\n"
    ");\n"
    "CREATE TABLE IF NOT EXISTS messages (\n"
    "    id INTEGER PRIMARY KEY,\n"
    "    conversation_id INTEGER NOT NULL REFERENCES conversations(id),\n"
    "    user_id INTEGER NOT NULL REFERENCES users(id),\n"
    "    body TEXT NOT NULL,\n"
    "    html TEXT NOT NULL,\n"
    "    created_at INTEGER NOT NULL\n"
    ");\n"
    "CREATE INDEX IF NOT EXISTS messages_conversation ON messages (conversation_id, id);\n"
    "CREATE VIRTUAL TABLE IF NOT EXISTS search_index USING fts5(\n"
    "    title, body, author UNINDEXED, kind UNINDEXED, post_id UNINDEXED, thread_id UNINDEXED,\n"
    "    tokenize = 'porter unicode61 remove_diacritics 2'\n"
    ");\n"
    >>.

%% ============================================================================
%% Deterministic Demo Seeder (100% parity with phpeir/examples/forum)
%% ============================================================================

seed_forum() ->
    _ = rand:seed(exsss, {2026, 12, 4}),
    Now = erlang:system_time(second),
    PassHash = lyn_auth:hash_password(?DEMO_PASSWORD),
    lyn_db:transaction(fun() ->
        People = [
            {<<"ada">>, <<"Ada Okafor">>, <<"admin">>, 400, <<"Runs Agora. Backend engineer, SQLite enthusiast, occasional potter.">>, <<"Lagos">>},
            {<<"mira">>, <<"Mira Castellanos">>, <<"moderator">>, 380, <<"Moderator. Frontend and accessibility. Ask me about focus management.">>, <<"Valencia">>},
            {<<"tomas">>, <<"Tomás Ferreira"/utf8>>, <<"member">>, 360, <<"PHP since 5.2. Now mostly queues, caches and the occasional Go service.">>, <<"Porto">>},
            {<<"priya">>, <<"Priya Raman">>, <<"member">>, 340, <<"Data engineer. Postgres by day, SQLite by night.">>, <<"Bengaluru">>},
            {<<"kenji">>, <<"Kenji Watanabe">>, <<"member">>, 300, <<"Design systems and CSS that behaves.">>, <<"Osaka">>},
            {<<"sam">>, <<"Sam Delaney">>, <<"member">>, 250, <<"Bootcamp grad, first dev job. Asking lots of questions.">>, <<"Dublin">>},
            {<<"noor">>, <<"Noor Haddad">>, <<"member">>, 220, <<"SRE. I break things on purpose so they don't break by accident.">>, <<"Amman">>},
            {<<"zoe">>, <<"Zoe Lindqvist">>, <<"member">>, 120, <<"Indie hacker. Shipping a habit tracker nobody asked for.">>, <<"Malmö"/utf8>>},
            {<<"felix">>, <<"Felix Brandt">>, <<"member">>, 12, <<>>, <<"Hamburg">>},
            {<<"dealsdaily">>, <<"Cheap Deals">>, <<"member">>, 10, <<>>, <<>>}
        ],
        U = lists:foldl(
            fun({Name, Display, Role, DaysAgo, Bio, Loc}, Acc) ->
                Created = Now - DaysAgo * 86400,
                Hue = erlang:crc32(Name) rem 360,
                Trust = case Role of <<"member">> -> 0; _ -> 4 end,
                Email = <<Name/binary, "@agora.test">>,
                Id = lyn_db:insert_get_id(
                    <<"INSERT INTO users (username, display_name, email, password_hash, role, hue, bio, location, created_at, last_seen_at, trust_level) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)">>,
                    [Name, Display, Email, PassHash, Role, Hue, Bio, Loc, Created, Created, Trust]
                ),
                lyn_db:execute(<<"INSERT OR IGNORE INTO user_badges (user_id, badge, awarded_at) VALUES (?, ?, ?)">>, [Id, <<"welcome">>, Created]),
                Acc#{Name => Id}
            end,
            #{},
            People
        ),

        Cats = [
            {<<"announcements">>, undefined, <<"Announcements">>, <<"News about Agora itself.">>, <<"#dc2626">>, 0, 4, 0, 0},
            {<<"help">>, undefined, <<"Help & Questions">>, <<"Stuck? Ask here. Mark the answer that solved it.">>, <<"#2563eb">>, 1, 0, 0, 1},
            {<<"backend">>, <<"help">>, <<"Backend & PHP">>, <<"Servers, frameworks, queues, APIs.">>, <<"#7c3aed">>, 0, 0, 0, 1},
            {<<"frontend">>, <<"help">>, <<"Frontend">>, <<"HTML, CSS, JavaScript and accessibility.">>, <<"#db2777">>, 1, 0, 0, 1},
            {<<"databases">>, <<"help">>, <<"Databases">>, <<"SQL, indexing, migrations, data modelling.">>, <<"#0891b2">>, 2, 0, 0, 1},
            {<<"devops">>, <<"help">>, <<"DevOps">>, <<"Deploys, containers, monitoring, incidents.">>, <<"#ea580c">>, 3, 0, 0, 1},
            {<<"show">>, undefined, <<"Show & Tell">>, <<"Share what you built and get feedback.">>, <<"#16a34a">>, 2, 1, 0, 0},
            {<<"discussion">>, undefined, <<"Discussion">>, <<"Opinions, careers, industry talk.">>, <<"#ca8a04">>, 3, 0, 0, 0},
            {<<"careers">>, <<"discussion">>, <<"Careers">>, <<"Interviews, salaries, growing as an engineer.">>, <<"#9333ea">>, 0, 0, 0, 0},
            {<<"off-topic">>, <<"discussion">>, <<"Off-topic">>, <<"Anything else. Be kind.">>, <<"#64748b">>, 1, 0, 0, 0},
            {<<"meta">>, undefined, <<"Meta">>, <<"Feedback about this forum.">>, <<"#475569">>, 4, 0, 0, 0},
            {<<"staff">>, undefined, <<"Staff Lounge">>, <<"Private to moderators and admins.">>, <<"#111827">>, 5, 4, 1, 0}
        ],
        C = lists:foldl(
            fun({Slug, Parent, Name, Desc, Color, Pos, MinTrust, StaffOnly, Qa}, Acc) ->
                ParentId = case Parent of undefined -> undefined; P -> maps:get(P, Acc) end,
                Id = lyn_db:insert_get_id(
                    <<"INSERT INTO categories (parent_id, slug, name, description, color, position, min_trust_to_post, staff_only, qa) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)">>,
                    [ParentId, Slug, Name, Desc, Color, Pos, MinTrust, StaffOnly, Qa]
                ),
                Acc#{Slug => Id}
            end,
            #{},
            Cats
        ),

        Tags = [
            {<<"php">>, <<"The language">>},
            {<<"sqlite">>, <<"The embedded database">>},
            {<<"postgres">>, <<"PostgreSQL">>},
            {<<"css">>, <<"Styling the web">>},
            {<<"accessibility">>, <<"Making things usable by everyone">>},
            {<<"performance">>, <<"Making things fast">>},
            {<<"security">>, <<"Keeping things safe">>},
            {<<"career">>, <<"Jobs and growth">>},
            {<<"testing">>, <<"Automated tests">>},
            {<<"docker">>, <<"Containers">>}
        ],
        lists:foreach(
            fun({Name, Desc}) ->
                lyn_db:execute(<<"INSERT OR IGNORE INTO tags (name, description) VALUES (?, ?)">>, [Name, Desc])
            end,
            Tags
        ),

        AllUids = [maps:get(element(1, P), U) || P <- People],
        DealsUid = maps:get(<<"dealsdaily">>, U),

        Threads = seed_threads(),
        PostIdsMap = lists:foldl(
            fun({Ti, T}, AccMap) ->
                Start = Now - trunc(maps:get(days, T) * 86400),
                AuthorUid = maps:get(maps:get(by, T), U),
                CatId = maps:get(maps:get(cat, T), C),
                {ThreadId, FirstPostId} = seed_create_thread(
                    AuthorUid, CatId, maps:get(title, T), maps:get(body, T),
                    maps:get(tags, T, []), maps:get(poll, T, undefined), Start
                ),
                Ids = lists:foldl(
                    fun(R, IdList) ->
                        {RBy, RHours, RBody, RReplyIdx} = case R of
                            {B, H, Bo} -> {B, H, Bo, undefined};
                            {B, H, Bo, RIdx} -> {B, H, Bo, RIdx}
                        end,
                        At = min(Now - 60, Start + trunc(RHours * 3600)),
                        ReplyToId = case RReplyIdx of
                            undefined -> undefined;
                            Idx -> lists:nth(Idx + 1, IdList)
                        end,
                        PId = seed_create_post(maps:get(RBy, U), ThreadId, RBody, ReplyToId, At),
                        IdList ++ [PId]
                    end,
                    [FirstPostId],
                    maps:get(replies, T, [])
                ),

                %% Deterministic votes and reactions
                Quality = maps:get(quality, T, []),
                lists:foreach(
                    fun({K0, Pid}) ->
                        K = K0 - 1,
                        Q = case K0 =< length(Quality) of
                            true -> lists:nth(K0, Quality);
                            false -> case K of 0 -> 4; _ -> 2 end
                        end,
                        #{<<"user_id">> := PAuthor, <<"created_at">> := PAt} = lyn_db:query_one(<<"SELECT user_id, created_at FROM posts WHERE id = ?">>, [Pid]),
                        Voters0 = [Uid || Uid <- AllUids, Uid =/= PAuthor, Uid =/= DealsUid],
                        Voters = shuffle(Voters0),
                        N = max(0, min(length(Voters), abs(Q) + (rand:uniform(4) - 2))),
                        VoteVal = case Q < 0 of true -> -1; false -> 1 end,
                        lists:foreach(
                            fun({Vi, Voter}) ->
                                seed_vote(Voter, Pid, VoteVal, min(Now - 30, PAt + 1800 + (Vi - 1) * 2400))
                            end,
                            lists:enumerate(1, lists:sublist(Voters, N))
                        ),
                        case rand:uniform(3) =:= 1 andalso Q > 0 of
                            true ->
                                Emojis = shuffle(reactions_list()),
                                Rc = rand:uniform(min(4, length(Voters))),
                                lists:foreach(
                                    fun({Vi, Voter}) ->
                                        Emoji = lists:nth(((Vi - 1) rem 2) + 1, Emojis),
                                        seed_reaction(Voter, Pid, Emoji, min(Now - 30, PAt + 3600))
                                    end,
                                    lists:enumerate(1, lists:sublist(Voters, Rc))
                                );
                            false -> ok
                        end
                    end,
                    lists:enumerate(1, Ids)
                ),

                %% Poll votes
                case maps:get(poll, T, undefined) of
                    undefined -> ok;
                    _ ->
                        #{<<"id">> := PollId} = lyn_db:query_one(<<"SELECT id FROM polls WHERE thread_id = ?">>, [ThreadId]),
                        OptRows = lyn_db:query(<<"SELECT id FROM poll_options WHERE poll_id = ? ORDER BY position">>, [PollId]),
                        OptIds = [maps:get(<<"id">>, OR) || OR <- OptRows],
                        Picks = [1, 1, 0, 2, 1, 0, 3, 1, 4, 2],
                        lists:foreach(
                            fun({K, Voter}) ->
                                PickIdx = lists:nth(((K - 1) rem 10) + 1, Picks) + 1,
                                OptId = lists:nth(PickIdx, OptIds),
                                lyn_db:execute(<<"INSERT OR IGNORE INTO poll_votes (poll_id, option_id, user_id) VALUES (?, ?, ?)">>, [PollId, OptId, Voter])
                            end,
                            lists:enumerate(1, AllUids)
                        )
                end,

                %% Solved post
                case maps:get(solved, T, undefined) of
                    undefined -> ok;
                    SIdx ->
                        SolPid = lists:nth(SIdx + 1, Ids),
                        seed_accept_solution(AuthorUid, ThreadId, SolPid, min(Now - 30, Start + 86400))
                end,

                %% Views, pinned, locked
                Views = case maps:get(views, T, 0) of
                    0 -> 12 + length(Ids) * (5 + rand:uniform(14));
                    V -> V
                end,
                Pinned = case maps:get(pinned, T, false) of true -> 1; false -> 0 end,
                Locked = case maps:get(locked, T, false) of true -> 1; false -> 0 end,
                lyn_db:execute(<<"UPDATE threads SET view_count = ?, pinned = ?, locked = ? WHERE id = ?">>, [Views, Pinned, Locked, ThreadId]),
                seed_recompute_hot(ThreadId),

                %% Read states
                lists:foreach(
                    fun(Reader) ->
                        case rand:uniform(4) > 1 of
                            true ->
                                LastN = max(1, length(Ids) - (rand:uniform(3) - 1)),
                                lyn_db:execute(<<"INSERT OR REPLACE INTO thread_reads (user_id, thread_id, last_number) VALUES (?, ?, ?)">>, [Reader, ThreadId, LastN]);
                            false -> ok
                        end
                    end,
                    AllUids
                ),

                AccMap#{Ti => {ThreadId, Ids}}
            end,
            #{},
            lists:enumerate(0, Threads)
        ),

        %% One edit with history on thread #2 (0-indexed), reply #1 (Covering indexes)
        {_, T2Ids} = maps:get(2, PostIdsMap),
        EditedPid = lists:nth(2, T2Ids),
        lyn_db:execute(
            <<"INSERT INTO post_revisions (post_id, editor_id, body, reason, created_at) VALUES (?, ?, ?, ?, ?)">>,
            [EditedPid, maps:get(<<"tomas">>, U),
             <<"Use a covering index. Add an index on (user_id, created_at) and SQLite can answer the query without touching the table.">>,
             <<"Added EXPLAIN output">>, Now - 20 * 86400]
        ),
        lyn_db:execute(<<"UPDATE posts SET edited_at = ?, edit_count = 1 WHERE id = ?">>, [Now - 20 * 86400, EditedPid]),

        %% Spam thread + open flags waiting for moderators
        {_SpamTid, SpamPid} = seed_create_thread(
            DealsUid, maps:get(<<"off-topic">>, C),
            <<"Best deals on premium hosting, limited time only!!!">>,
            <<"Get **90% off** premium hosting today. Visit our site for the crypto giveaway, free followers and more. Don't miss out, offer ends soon.">>,
            [], undefined, Now - 5 * 3600
        ),
        lyn_db:execute(
            <<"INSERT INTO reports (post_id, reporter_id, reason, detail, created_at) VALUES (?, ?, 'spam', ?, ?)">>,
            [SpamPid, maps:get(<<"priya">>, U), <<"Account created today, only post is an ad.">>, Now - 4 * 3600]
        ),
        lyn_db:execute(
            <<"INSERT INTO reports (post_id, reporter_id, reason, detail, created_at) VALUES (?, ?, 'spam', ?, ?)">>,
            [SpamPid, maps:get(<<"kenji">>, U), <<>>, Now - 3 * 3600]
        ),
        lyn_db:execute(
            <<"INSERT INTO reports (post_id, reporter_id, reason, detail, created_at) VALUES (?, NULL, 'spam', ?, ?)">>,
            [SpamPid, <<"Automatic: contains the watched word \"crypto giveaway\"">>, Now - 5 * 3600]
        ),
        lyn_db:execute(<<"UPDATE posts SET hidden_reason = 'Hidden after community flags (Spam or advertising)' WHERE id = ?">>, [SpamPid]),
        seed_index_post(SpamPid),

        %% Rude post report
        {_, T5Ids} = maps:get(5, PostIdsMap),
        RudePid = lists:nth(5, T5Ids),
        lyn_db:execute(
            <<"INSERT INTO reports (post_id, reporter_id, reason, detail, created_at) VALUES (?, ?, 'rude', ?, ?)">>,
            [RudePid, maps:get(<<"zoe">>, U), <<"The last sentence is a bit much, maybe have a look.">>, Now - 26 * 3600]
        ),

        %% Resolved report + mod log entries
        {_, T1Ids} = maps:get(1, PostIdsMap),
        DismissedPid = lists:nth(3, T1Ids),
        lyn_db:execute(
            <<"INSERT INTO reports (post_id, reporter_id, reason, detail, status, resolved_by, resolved_at, resolution, created_at) VALUES (?, ?, 'off-topic', '', 'dismissed', ?, ?, ?, ?)">>,
            [DismissedPid, maps:get(<<"sam">>, U), maps:get(<<"mira">>, U), Now - 9 * 86400,
             <<"Dismissed: post restored — On topic for the thread"/utf8>>, Now - 10 * 86400]
        ),
        lyn_db:execute(
            <<"INSERT INTO mod_log (actor_id, action, target_type, target_id, detail, created_at) VALUES (?, 'flags_dismiss', 'post', ?, 'On topic for the thread', ?)">>,
            [maps:get(<<"mira">>, U), DismissedPid, Now - 9 * 86400]
        ),
        {T0Id, _} = maps:get(0, PostIdsMap),
        lyn_db:execute(
            <<"INSERT INTO mod_log (actor_id, action, target_type, target_id, detail, created_at) VALUES (?, 'update_thread', 'thread', ?, 'pinned', ?)">>,
            [maps:get(<<"ada">>, U), T0Id, Now - 30 * 86400]
        ),

        %% Bookmarks
        {_, T14Ids} = maps:get(14, PostIdsMap),
        lyn_db:execute(
            <<"INSERT OR IGNORE INTO bookmarks (user_id, post_id, note, created_at) VALUES (?, ?, ?, ?)">>,
            [maps:get(<<"mira">>, U), lists:nth(1, T14Ids), <<"OKLCH WCAG palette generator">>, Now - 17 * 86400]
        ),
        lyn_db:execute(
            <<"INSERT OR IGNORE INTO bookmarks (user_id, post_id, note, created_at) VALUES (?, ?, ?, ?)">>,
            [maps:get(<<"ada">>, U), lists:nth(2, T2Ids), <<"SQLite covering index notes">>, Now - 19 * 86400]
        ),
        lyn_db:execute(
            <<"INSERT OR IGNORE INTO bookmarks (user_id, post_id, note, created_at) VALUES (?, ?, ?, ?)">>,
            [maps:get(<<"sam">>, U), lists:nth(5, T1Ids), <<"Partial index solution">>, Now - 5 * 86400]
        ),

        %% Private messages
        Cid1 = seed_start_conversation(
            maps:get(<<"tomas">>, U), [maps:get(<<"sam">>, U)],
            <<"Your queue question — want to pair on it?"/utf8>>,
            <<"Hey Sam, saw your thread about the job queue. Happy to do a 30-minute call this week if it helps. I've made every mistake in that area at least twice :sweat_smile:">>,
            Now - 3 * 86400
        ),
        seed_add_message(maps:get(<<"sam">>, U), Cid1, <<"That would be amazing, thank you! Thursday after 17:00 CET works for me.">>, Now - 3 * 86400 + 5400),
        seed_add_message(maps:get(<<"tomas">>, U), Cid1, <<"Thursday 17:30 it is. Bring the `EXPLAIN QUERY PLAN` output for the polling query.">>, Now - 2 * 86400),

        Cid2 = seed_start_conversation(
            maps:get(<<"mira">>, U), [maps:get(<<"ada">>, U), maps:get(<<"noor">>, U)],
            <<"Moderation rota for December">>,
            <<"Proposal:\n\n| Week | Primary | Backup |\n| --- | --- | --- |\n| 49 | Mira | Noor |\n| 50 | Ada | Mira |\n| 51 | Noor | Ada |\n\nObjections?">>,
            Now - 4 * 86400
        ),
        seed_add_message(maps:get(<<"ada">>, U), Cid2, <<"Works for me. @noor ok with week 51 even though it's the holidays?">>, Now - 4 * 86400 + 7200),
        seed_add_message(maps:get(<<"noor">>, U), Cid2, <<"Yep, I'll be home anyway. :+1:">>, Now - 1 * 86400),

        %% Settle users, last_seen_at, and mark older notifications read
        lists:foreach(
            fun(Uid) ->
                seed_settle_user(Uid, Now),
                Offset = (rand:uniform(4) - 1) * (59 + rand:uniform(8941)),
                lyn_db:execute(<<"UPDATE users SET last_seen_at = ? WHERE id = ?">>, [Now - Offset, Uid])
            end,
            AllUids
        ),
        lyn_db:execute(<<"UPDATE notifications SET read_at = created_at + 3600 WHERE created_at < ?">>, [Now - 2 * 86400]),
        lyn_db:execute(<<"UPDATE users SET last_seen_at = ? WHERE username = 'dealsdaily'">>, [Now - 5 * 3600]),
        ok
    end).

seed_create_thread(UserId, CatId, Title, Body, Tags, Poll, At) ->
    Slug = unique_slug(slugify(Title)),
    ThreadId = lyn_db:insert_get_id(
        <<"INSERT INTO threads (slug, category_id, user_id, title, created_at, last_post_at, last_post_user_id) VALUES (?, ?, ?, ?, ?, ?, ?)">>,
        [Slug, CatId, UserId, Title, At, At, UserId]
    ),
    Html = seed_render_md(Body),
    PostId = lyn_db:insert_get_id(
        <<"INSERT INTO posts (thread_id, user_id, reply_to_id, number, body, html, created_at) VALUES (?, ?, NULL, 1, ?, ?, ?)">>,
        [ThreadId, UserId, Body, Html, At]
    ),
    lyn_db:execute(<<"UPDATE threads SET first_post_id = ?, last_post_id = ? WHERE id = ?">>, [PostId, PostId, ThreadId]),
    lists:foreach(
        fun(Tag) ->
            lyn_db:execute(<<"INSERT OR IGNORE INTO tags (name) VALUES (?)">>, [Tag]),
            lyn_db:execute(<<"INSERT OR IGNORE INTO thread_tags (thread_id, tag_id) SELECT ?, id FROM tags WHERE name = ?">>, [ThreadId, Tag])
        end,
        Tags
    ),
    case Poll of
        undefined -> ok;
        #{question := PQ, options := POpts, multiple := PMult, days := PDays} ->
            Closes = case PDays > 0 of true -> At + PDays * 86400; false -> undefined end,
            MultInt = case PMult of true -> 1; false -> 0 end,
            PollId = lyn_db:insert_get_id(
                <<"INSERT INTO polls (thread_id, question, multiple, closes_at) VALUES (?, ?, ?, ?)">>,
                [ThreadId, PQ, MultInt, Closes]
            ),
            lists:foreach(
                fun({Idx, Label}) ->
                    lyn_db:execute(<<"INSERT INTO poll_options (poll_id, label, position) VALUES (?, ?, ?)">>, [PollId, Label, Idx - 1])
                end,
                lists:enumerate(1, POpts)
            )
    end,
    lyn_db:execute(<<"UPDATE categories SET thread_count = thread_count + 1, post_count = post_count + 1 WHERE id = ?">>, [CatId]),
    lyn_db:execute(<<"UPDATE users SET thread_count = thread_count + 1, post_count = post_count + 1 WHERE id = ?">>, [UserId]),
    lyn_db:execute(<<"INSERT OR REPLACE INTO subscriptions (user_id, thread_id, level) VALUES (?, ?, 'watching')">>, [UserId, ThreadId]),
    lyn_db:execute(<<"INSERT OR REPLACE INTO thread_reads (user_id, thread_id, last_number) VALUES (?, ?, 1)">>, [UserId, ThreadId]),
    seed_index_post(PostId),
    seed_notify_new_post(PostId, ThreadId, UserId, 1, undefined, Body, At),
    seed_recompute_hot(ThreadId),
    {ThreadId, PostId}.

seed_create_post(UserId, ThreadId, Body, ReplyToId, At) ->
    #{<<"category_id">> := CatId} = lyn_db:query_one(<<"SELECT category_id FROM threads WHERE id = ?">>, [ThreadId]),
    #{<<"m">> := MaxNum} = lyn_db:query_one(<<"SELECT COALESCE(MAX(number), 0) AS m FROM posts WHERE thread_id = ?">>, [ThreadId]),
    Number = MaxNum + 1,
    Html = seed_render_md(Body),
    PostId = lyn_db:insert_get_id(
        <<"INSERT INTO posts (thread_id, user_id, reply_to_id, number, body, html, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)">>,
        [ThreadId, UserId, ReplyToId, Number, Body, Html, At]
    ),
    lyn_db:execute(<<"UPDATE threads SET reply_count = reply_count + 1, last_post_at = ?, last_post_user_id = ?, last_post_id = ? WHERE id = ?">>, [At, UserId, PostId, ThreadId]),
    lyn_db:execute(<<"UPDATE categories SET post_count = post_count + 1 WHERE id = ?">>, [CatId]),
    lyn_db:execute(<<"UPDATE users SET post_count = post_count + 1 WHERE id = ?">>, [UserId]),
    lyn_db:execute(<<"INSERT OR IGNORE INTO subscriptions (user_id, thread_id, level) VALUES (?, ?, 'tracking')">>, [UserId, ThreadId]),
    lyn_db:execute(<<"INSERT INTO thread_reads (user_id, thread_id, last_number) VALUES (?, ?, ?) ON CONFLICT (user_id, thread_id) DO UPDATE SET last_number = MAX(last_number, excluded.last_number)">>, [UserId, ThreadId, Number]),
    seed_index_post(PostId),
    seed_notify_new_post(PostId, ThreadId, UserId, Number, ReplyToId, Body, At),
    seed_recompute_hot(ThreadId),
    PostId.

seed_vote(UserId, PostId, Val, At) ->
    #{<<"user_id">> := Author, <<"thread_id">> := ThreadId, <<"number">> := Num} =
        lyn_db:query_one(<<"SELECT user_id, thread_id, number FROM posts WHERE id = ?">>, [PostId]),
    case Author =:= UserId of
        true -> ok;
        false ->
            lyn_db:execute(<<"INSERT OR REPLACE INTO votes (post_id, user_id, value, created_at) VALUES (?, ?, ?, ?)">>, [PostId, UserId, Val, At]),
            lyn_db:execute(<<"UPDATE posts SET score = score + ? WHERE id = ?">>, [Val, PostId]),
            case Num of
                1 -> lyn_db:execute(<<"UPDATE threads SET score = score + ? WHERE id = ?">>, [Val, ThreadId]);
                _ -> ok
            end,
            case Val of
                1 -> seed_add_rep(Author, 10, <<"upvote">>, PostId, UserId, At);
                -1 ->
                    seed_add_rep(Author, -2, <<"downvote">>, PostId, UserId, At),
                    seed_add_rep(UserId, -1, <<"downvote cast">>, PostId, undefined, At)
            end
    end.

seed_reaction(UserId, PostId, Emoji, At) ->
    #{<<"user_id">> := Owner, <<"thread_id">> := ThreadId} =
        lyn_db:query_one(<<"SELECT user_id, thread_id FROM posts WHERE id = ?">>, [PostId]),
    lyn_db:execute(<<"INSERT OR IGNORE INTO reactions (post_id, user_id, emoji, created_at) VALUES (?, ?, ?, ?)">>, [PostId, UserId, Emoji, At]),
    case Owner =/= UserId of
        true ->
            case lyn_db:query_one(<<"SELECT id, detail FROM notifications WHERE user_id = ? AND type = 'reaction' AND post_id = ? AND read_at IS NULL">>, [Owner, PostId]) of
                #{<<"id">> := Nid, <<"detail">> := Detail} ->
                    Parts = binary:split(Detail, <<" ">>, [global, trim_all]),
                    Next = case lists:member(Emoji, Parts) of
                        true -> Detail;
                        false -> iolist_to_binary(lists:join(<<" ">>, Parts ++ [Emoji]))
                    end,
                    lyn_db:execute(<<"UPDATE notifications SET actor_id = ?, detail = ?, created_at = ? WHERE id = ?">>, [UserId, Next, At, Nid]);
                undefined ->
                    lyn_db:execute(<<"INSERT INTO notifications (user_id, type, actor_id, thread_id, post_id, detail, created_at) VALUES (?, 'reaction', ?, ?, ?, ?, ?)">>, [Owner, UserId, ThreadId, PostId, Emoji, At])
            end;
        false -> ok
    end.

seed_accept_solution(ActorId, ThreadId, PostId, At) ->
    #{<<"user_id">> := PostAuthor} = lyn_db:query_one(<<"SELECT user_id FROM posts WHERE id = ?">>, [PostId]),
    #{<<"user_id">> := ThreadAuthor} = lyn_db:query_one(<<"SELECT user_id FROM threads WHERE id = ?">>, [ThreadId]),
    lyn_db:execute(<<"UPDATE threads SET solved_post_id = ? WHERE id = ?">>, [PostId, ThreadId]),
    lyn_db:execute(<<"UPDATE users SET solution_count = solution_count + 1 WHERE id = ?">>, [PostAuthor]),
    case PostAuthor =/= ThreadAuthor of
        true ->
            seed_add_rep(PostAuthor, 15, <<"accepted answer">>, PostId, ActorId, At),
            seed_add_rep(ThreadAuthor, 2, <<"accepted an answer">>, PostId, undefined, At),
            lyn_db:execute(<<"INSERT INTO notifications (user_id, type, actor_id, thread_id, post_id, detail, created_at) VALUES (?, 'accepted', ?, ?, ?, '', ?)">>, [PostAuthor, ActorId, ThreadId, PostId, At]);
        false -> ok
    end.

seed_add_rep(UserId, Delta0, Reason, PostId, ActorId, At) ->
    Delta = case Delta0 > 0 andalso binary:match(Reason, <<"upvote">>) =:= {0, 6} of
        true ->
            DayStart = At - (At rem 86400),
            #{<<"s">> := Today} = lyn_db:query_one(<<"SELECT COALESCE(SUM(delta), 0) AS s FROM reputation_events WHERE user_id = ? AND reason LIKE 'upvote%' AND created_at >= ?">>, [UserId, DayStart]),
            max(0, min(Delta0, ?REP_DAILY_CAP - Today));
        false ->
            Delta0
    end,
    lyn_db:execute(<<"INSERT INTO reputation_events (user_id, delta, reason, post_id, actor_id, created_at) VALUES (?, ?, ?, ?, ?, ?)">>, [UserId, Delta, Reason, PostId, ActorId, At]),
    case Delta =/= 0 of
        true -> lyn_db:execute(<<"UPDATE users SET reputation = MAX(1, reputation + ?) WHERE id = ?">>, [Delta, UserId]);
        false -> ok
    end.

seed_notify_new_post(PostId, ThreadId, AuthorId, Number, ReplyToId, Body, At) ->
    Prio = fun(<<"mention">>) -> 5; (<<"quote">>) -> 4; (<<"reply_post">>) -> 3; (<<"reply">>) -> 2; (<<"watching">>) -> 1 end,
    Want = fun(Uid, Type, Map) ->
        case maps:find(Uid, Map) of
            {ok, Prev} -> case Prio(Type) > Prio(Prev) of true -> Map#{Uid => Type}; false -> Map end;
            error -> Map#{Uid => Type}
        end
    end,
    T0 = #{},
    %% Mentions
    Mentions = extract_mentions(Body),
    T1 = lists:foldl(
        fun(MName, Acc) ->
            case lyn_db:query_one(<<"SELECT id, notify_mentions FROM users WHERE username = ?">>, [MName]) of
                #{<<"id">> := Uid, <<"notify_mentions">> := 1} -> Want(Uid, <<"mention">>, Acc);
                _ -> Acc
            end
        end,
        T0,
        Mentions
    ),
    %% Reply-to post author
    T2 = case ReplyToId of
        undefined -> T1;
        Rid ->
            case lyn_db:query_one(<<"SELECT user_id FROM posts WHERE id = ?">>, [Rid]) of
                #{<<"user_id">> := Puid} -> Want(Puid, <<"reply_post">>, T1);
                _ -> T1
            end
    end,
    %% Thread author
    T3 = case Number > 1 of
        true ->
            #{<<"user_id">> := Tuid} = lyn_db:query_one(<<"SELECT user_id FROM threads WHERE id = ?">>, [ThreadId]),
            Want(Tuid, <<"reply">>, T2);
        false -> T2
    end,
    %% Watchers
    Watchers = lyn_db:query(<<"SELECT user_id FROM subscriptions WHERE thread_id = ? AND level = 'watching'">>, [ThreadId]),
    T4 = lists:foldl(fun(#{<<"user_id">> := Wuid}, Acc) -> Want(Wuid, <<"watching">>, Acc) end, T3, Watchers),
    maps:foreach(
        fun(Uid, Type) ->
            case Uid =/= AuthorId of
                true ->
                    lyn_db:execute(
                        <<"INSERT INTO notifications (user_id, type, actor_id, thread_id, post_id, detail, created_at) VALUES (?, ?, ?, ?, ?, '', ?)">>,
                        [Uid, Type, AuthorId, ThreadId, PostId, At]
                    );
                false -> ok
            end
        end,
        T4
    ).

seed_recompute_hot(ThreadId) ->
    #{<<"score">> := Score, <<"reply_count">> := Replies, <<"view_count">> := Views, <<"created_at">> := Created, <<"last_post_at">> := LastPost} =
        lyn_db:query_one(<<"SELECT score, reply_count, view_count, created_at, last_post_at FROM threads WHERE id = ?">>, [ThreadId]),
    Eng = max(0, Score) * 3 + Replies * 2 + Views / 25.0,
    Age = 0.4 * Created + 0.6 * LastPost,
    Pen = case Score < 0 of true -> 1.0; false -> 0.0 end,
    Hot = math:log10(max(1.0, 1.0 + Eng)) + (Age - 1700000000.0) / 45000.0 - Pen,
    lyn_db:execute(<<"UPDATE threads SET hot = ? WHERE id = ?">>, [Hot, ThreadId]).

seed_settle_user(Uid, Now) ->
    #{<<"role">> := Role, <<"post_count">> := Posts, <<"reputation">> := Rep, <<"solution_count">> := Sols, <<"trust_level">> := OldTrust} =
        lyn_db:query_one(<<"SELECT role, post_count, reputation, solution_count, trust_level FROM users WHERE id = ?">>, [Uid]),
    Staff = (Role =:= <<"admin">>) orelse (Role =:= <<"moderator">>),
    Trust = if
        Staff -> 4;
        Posts >= 50, Rep >= 250 -> 3;
        Posts >= 15, Rep >= 50 -> 2;
        Posts >= 3 -> 1;
        true -> 0
    end,
    case Trust =/= OldTrust of
        true -> lyn_db:execute(<<"UPDATE users SET trust_level = ? WHERE id = ?">>, [Trust, Uid]);
        false -> ok
    end,
    HasNice = lyn_db:query_one(<<"SELECT 1 AS ok FROM posts WHERE user_id = ? AND score >= 3 AND deleted_at IS NULL LIMIT 1">>, [Uid]) =/= undefined,
    HasGreat = lyn_db:query_one(<<"SELECT 1 AS ok FROM posts WHERE user_id = ? AND score >= 10 AND deleted_at IS NULL LIMIT 1">>, [Uid]) =/= undefined,
    HasPop = lyn_db:query_one(<<"SELECT 1 AS ok FROM threads WHERE user_id = ? AND view_count >= 50 AND deleted_at IS NULL LIMIT 1">>, [Uid]) =/= undefined,
    HasPoll = lyn_db:query_one(<<"SELECT 1 AS ok FROM polls p JOIN threads t ON t.id = p.thread_id WHERE t.user_id = ? LIMIT 1">>, [Uid]) =/= undefined,
    #{<<"n">> := RxCount} = lyn_db:query_one(<<"SELECT COUNT(*) AS n FROM reactions r JOIN posts p ON p.id = r.post_id WHERE p.user_id = ? AND r.user_id != ?">>, [Uid, Uid]),
    Checks = [
        {<<"first-post">>, Posts >= 1},
        {<<"conversationalist">>, Posts >= 25},
        {<<"nice-answer">>, HasNice},
        {<<"great-answer">>, HasGreat},
        {<<"solver">>, Sols >= 1},
        {<<"popular">>, HasPop},
        {<<"pollster">>, HasPoll},
        {<<"appreciated">>, RxCount >= 10},
        {<<"regular">>, Trust >= 3 andalso (not Staff)}
    ],
    lists:foreach(
        fun({Badge, true}) ->
                lyn_db:execute(<<"INSERT OR IGNORE INTO user_badges (user_id, badge, awarded_at) VALUES (?, ?, ?)">>, [Uid, Badge, Now]);
           (_) -> ok
        end,
        Checks
    ).

seed_start_conversation(FromUid, ToUids, Subject, Body, At) ->
    Cid = lyn_db:insert_get_id(
        <<"INSERT INTO conversations (subject, created_by, created_at, last_message_at) VALUES (?, ?, ?, ?)">>,
        [Subject, FromUid, At, At]
    ),
    Members = lists:usort([FromUid | ToUids]),
    lists:foreach(
        fun(Muid) ->
            lyn_db:execute(<<"INSERT INTO conversation_members (conversation_id, user_id) VALUES (?, ?)">>, [Cid, Muid])
        end,
        Members
    ),
    seed_add_message(FromUid, Cid, Body, At),
    Cid.

seed_add_message(Uid, Cid, Body, At) ->
    Html = seed_render_md(Body),
    Mid = lyn_db:insert_get_id(
        <<"INSERT INTO messages (conversation_id, user_id, body, html, created_at) VALUES (?, ?, ?, ?, ?)">>,
        [Cid, Uid, Body, Html, At]
    ),
    lyn_db:execute(<<"UPDATE conversations SET last_message_at = ? WHERE id = ?">>, [At, Cid]),
    lyn_db:execute(<<"UPDATE conversation_members SET last_read_id = ? WHERE conversation_id = ? AND user_id = ?">>, [Mid, Cid, Uid]),
    Mid.

seed_index_post(PostId) ->
    lyn_db:execute(<<"DELETE FROM search_index WHERE post_id = ?">>, [PostId]),
    case lyn_db:query_one(
        <<"SELECT p.body, p.thread_id, p.deleted_at, p.hidden_reason, t.title, t.first_post_id, u.username "
          "FROM posts p JOIN threads t ON t.id = p.thread_id JOIN users u ON u.id = p.user_id WHERE p.id = ?">>,
        [PostId]
    ) of
        #{<<"deleted_at">> := undefined, <<"hidden_reason">> := undefined, <<"body">> := Body, <<"thread_id">> := Tid, <<"title">> := Title, <<"first_post_id">> := FirstId, <<"username">> := User} ->
            IsFirst = (FirstId =:= PostId),
            IdxTitle = case IsFirst of true -> Title; false -> <<>> end,
            Kind = case IsFirst of true -> <<"thread">>; false -> <<"post">> end,
            lyn_db:execute(
                <<"INSERT INTO search_index (title, body, author, kind, post_id, thread_id) VALUES (?, ?, ?, ?, ?, ?)">>,
                [IdxTitle, plain_text(Body), User, Kind, PostId, Tid]
            );
        _ -> ok
    end.

%% ============================================================================
%% Seed Content (exact match with phpeir/examples/forum/ui/Data/seed.lyn)
%% ============================================================================

seed_threads() ->
    [
        #{
            cat => <<"announcements">>, by => <<"ada">>, days => 42, pinned => true, tags => [], views => 412,
            title => <<"Welcome to Agora: how this forum works">>,
            body => <<
                "Welcome! Agora is a place to ask questions, share what you build and talk shop. A few things that make it work:\n\n"
                "### Trust levels\n"
                "Everyone starts at **New**. As you post and people find your posts useful you move up, and more features unlock:\n\n"
                "| Level | How | Unlocks |\n"
                "| --- | --- | --- |\n"
                "| 0 New | Sign up | Posting (slowly), reactions, up-votes |\n"
                "| 1 Basic | 3 posts | Flags, private messages, polls |\n"
                "| 2 Member | 15 posts, 50 rep | Down-votes, faster posting |\n"
                "| 3 Regular | 50 posts, 250 rep | Your flags hide posts at once |\n\n"
                "### Questions and answers\n"
                "In the **Help** categories, the person who asked can mark the reply that solved it. That reply gets pinned under the question and its author gets +15 reputation.\n\n"
                "### Formatting\n"
                "Markdown works: `code`, **bold**, *italic*, > quotes, lists, tables, ```fenced code```, ||spoilers|| and :tada: emoji. Mention someone with @mira and they'll be notified.\n\n"
                "Be kind, be specific, and search before you ask. :wave:"
            >>,
            replies => [
                {<<"mira">>, 3, <<"Thanks Ada! One tip from the moderators: if you see something that breaks the rules, **flag it** rather than replying to it. Flags from Regulars hide a post immediately while we take a look.">>},
                {<<"sam">>, 30, <<"Just joined. Is there a way to get notified about every reply in one thread but not others?">>},
                {<<"ada">>, 31, <<"Yes: use the bell button at the top of the thread. **Watching** notifies you of every post, **Tracking** shows an unread count, **Muted** hides it from your notifications entirely (except direct @mentions).">>, 2}
            ]
        },
        #{
            cat => <<"backend">>, by => <<"sam">>, days => 6, solved => 4, tags => [<<"php">>, <<"performance">>, <<"sqlite">>],
            quality => [5, 3, 1, 4, 9, 2],
            title => <<"Job queue table gets slower every week, polling query takes 800 ms">>,
            body => <<
                "We run a small job queue in SQLite (yes, I know). Workers poll every second with:\n\n"
                "```sql\n"
                "SELECT * FROM jobs\n"
                "WHERE status = 'pending' AND run_at <= :now\n"
                "ORDER BY priority DESC, run_at\n"
                "LIMIT 10;\n"
                "```\n\n"
                "The table has about 2 million rows now, nearly all `done`. The query started at ~5 ms and is now 800 ms. There's an index on `status`. What am I missing?"
            >>,
            replies => [
                {<<"priya">>, 2, <<"An index on `status` alone is almost useless when 99.9% of rows share one value... wait, no, it's the opposite here: `pending` is rare, so it *should* be selective. Can you post `EXPLAIN QUERY PLAN`?">>},
                {<<"sam">>, 3, <<"```\nQUERY PLAN\n`--SCAN jobs USING INDEX jobs_status\n   `--USE TEMP B-TREE FOR ORDER BY\n```\n\nSo it's using the index at least?">>, 1},
                {<<"noor">>, 5, <<"Are you ever deleting `done` jobs? 2M rows of history in the hot table is going to hurt everything, not just this query. Move them to `jobs_archive` nightly.">>},
                {<<"tomas">>, 8, <<
                    "Two things are going on.\n\n"
                    "1. **The temp B-tree.** SQLite finds the pending rows via `jobs_status`, then has to sort them. Make the index match the whole query so it can walk it in order and stop after 10:\n\n"
                    "```sql\n"
                    "CREATE INDEX jobs_ready ON jobs (status, priority DESC, run_at);\n"
                    "```\n\n"
                    "2. **A partial index is even better** here, because you only ever poll pending jobs:\n\n"
                    "```sql\n"
                    "CREATE INDEX jobs_pending ON jobs (priority DESC, run_at) WHERE status = 'pending';\n"
                    "```\n\n"
                    "It stays tiny no matter how much history you keep. With that, the plan becomes `SEARCH jobs USING INDEX jobs_pending` and no temp B-tree. I'd still do what @noor says and archive old rows.\n\n"
                    "Also run `ANALYZE` once after creating it so the planner has statistics."
                >>, 1},
                {<<"sam">>, 26, <<"The partial index did it: **800 ms → 0.4 ms**. :tada: And we're archiving now. Thank you all, marking Tomás's answer."/utf8>>, 4}
            ]
        },
        #{
            cat => <<"databases">>, by => <<"priya">>, days => 21, solved => 1, tags => [<<"sqlite">>, <<"performance">>],
            quality => [6, 8, 3],
            title => <<"Covering indexes in SQLite: when does the planner actually use them?">>,
            body => <<"I keep reading that SQLite will answer a query from the index alone if the index has every column the query needs. In my tests it sometimes still reads the table. What are the rules?\n\n```sql\nCREATE INDEX posts_user ON posts (user_id, created_at);\nSELECT id, created_at FROM posts WHERE user_id = ? ORDER BY created_at DESC LIMIT 20;\n```">>,
            replies => [
                {<<"tomas">>, 5, <<"Use a covering index. Add an index on `(user_id, created_at)` and SQLite can answer the query without touching the table.\n\nYour query also selects `id`, which is the rowid, and every index entry already stores the rowid, so `posts_user` *does* cover this query. `EXPLAIN QUERY PLAN` should say `USING COVERING INDEX posts_user`. If you add `body` to the select list, it can't cover it any more.">>},
                {<<"priya">>, 9, <<"You're right, it says `COVERING INDEX` now. My earlier test selected `*` without me noticing. Thanks!">>, 1}
            ]
        },
        #{
            cat => <<"frontend">>, by => <<"kenji">>, days => 15, solved => 2, tags => [<<"css">>, <<"accessibility">>],
            quality => [4, 2, 7, 1],
            title => <<"Focus outline disappears on buttons inside a dialog in Safari">>,
            body => <<"I have a custom dialog (`<dialog>` element, opened with `showModal()`). Keyboard focus moves into it fine, but the focus ring is invisible on the buttons, only in Safari. Outside the dialog it's fine. I'm using `:focus-visible { outline: 2px solid var(--ring) }`.">>,
            replies => [
                {<<"zoe">>, 1, <<"Is `--ring` defined on `:root`? `<dialog>` in the top layer still inherits custom properties, so that shouldn't be it... :thinking:">>},
                {<<"mira">>, 2, <<
                    "This is the `::backdrop` + `overflow` combination. Check whether the dialog has `overflow: hidden` and the outline is drawn *outside* the button's box: Safari clips it at the dialog edge when the buttons sit flush with the padding box.\n\n"
                    "Two fixes, pick one:\n\n"
                    "```css\n"
                    "dialog :focus-visible { outline-offset: -2px; }\n"
                    "/* or */\n"
                    "dialog { overflow: visible; }\n"
                    "```\n\n"
                    "And please keep a visible focus style no matter what: it's WCAG 2.4.7."
                >>},
                {<<"kenji">>, 4, <<"`outline-offset: -2px` fixed it. I had `overflow: hidden` for the rounded corners. Thanks @mira!">>, 2}
            ]
        },
        #{
            cat => <<"show">>, by => <<"zoe">>, days => 3, tags => [<<"php">>, <<"sqlite">>],
            quality => [9, 3, 2, 4, 1],
            title => <<"I shipped a habit tracker with a 9 KB frontend. Here is how">>,
            body => <<
                "After two rewrites in heavy frameworks I rebuilt **Streaky** with server-rendered pages and tiny islands of interactivity. Numbers:\n\n"
                "- First load: **9 KB** of JavaScript (gzipped), most of it the runtime\n"
                "- Time to interactive on a low-end phone: 0.6 s\n"
                "- One SQLite file, backed up with `sqlite3 .backup` every hour\n\n"
                "What I'd do differently: start with the database schema, not the UI. Happy to answer questions!"
            >>,
            replies => [
                {<<"kenji">>, 2, <<"Love this. What do you do for the streak calendar? That looks like it'd need a lot of client-side rendering.">>},
                {<<"zoe">>, 3, <<"It's just server-rendered SVG! 365 `<rect>`s. Only the \"mark today\" button is interactive.">>, 1},
                {<<"tomas">>, 7, <<"How do you handle the hourly backup while writes are happening? WAL mode?">>},
                {<<"zoe">>, 8, <<"Yes, WAL, and `.backup` uses the online backup API so it's consistent. Restore-tested monthly (learned that one the hard way).">>, 3},
                {<<"felix">>, 30, <<"This is really cool. I'm new here, is the source on GitHub?">>}
            ]
        },
        #{
            cat => <<"careers">>, by => <<"noor">>, days => 9, tags => [<<"career">>],
            quality => [6, 4, 3, 1, -3, 5, 2],
            poll => #{
                question => <<"How did you get your current job?">>,
                options => [<<"Applied cold">>, <<"Referral from someone I know">>, <<"Recruiter reached out">>, <<"Internal move">>, <<"Freelance turned full-time">>],
                multiple => false,
                days => 0
            },
            title => <<"Poll: how did you land your current role?">>,
            body => <<"Curious how people here actually got hired. In my circles it's almost all referrals, but I suspect that's survivorship bias. Vote in the poll and share stories below if you like.">>,
            replies => [
                {<<"tomas">>, 2, <<"Referral, every time for the last 12 years. Cold applications never got me past the first screen, even with a decent CV.">>},
                {<<"sam">>, 4, <<"Cold applied! 140 applications, 9 interviews, 1 offer. It works, it's just a numbers game.">>},
                {<<"priya">>, 6, <<"Recruiter, but only because of a conference talk I gave. Public work is a referral that scales.">>},
                {<<"dealsdaily">>, 9, <<"Honestly if you're still applying cold in 2026 you're doing it wrong and wasting everyone's time, just stop.">>},
                {<<"ada">>, 11, <<"@sam 140 applications takes real persistence. Congratulations on the offer, and thanks for sharing the real numbers, it helps people who are in the middle of it.">>, 2},
                {<<"kenji">>, 20, <<"Internal move from support to frontend. Underrated path!">>}
            ]
        },
        #{
            cat => <<"devops">>, by => <<"felix">>, days => 1.5, tags => [<<"docker">>],
            quality => [2, 3],
            title => <<"Docker container exits immediately with code 0, no logs">>,
            body => <<"My image builds fine but `docker run myapp` exits right away with status 0 and `docker logs` is empty. The Dockerfile ends with:\n\n```dockerfile\nCMD [\"php\", \"-S\", \"0.0.0.0:8080\", \"-t\", \"public\"] &\n```\n\nAny idea?">>,
            replies => [
                {<<"noor">>, 1, <<"That trailing `&` is the problem: it's not valid in the exec form, so Docker falls back to... actually it should fail to parse. Can you post `docker inspect --format '{{json .Config.Cmd}}' myapp`?">>}
            ]
        },
        #{
            cat => <<"backend">>, by => <<"tomas">>, days => 12, tags => [<<"php">>, <<"security">>],
            quality => [8, 5, 6, 2],
            title => <<"PSA: password_hash() and long passwords (bcrypt truncates at 72 bytes)">>,
            body => <<
                "Reminder that `PASSWORD_BCRYPT` only uses the first **72 bytes** of the password. Two passwords that share their first 72 bytes verify against each other's hash.\n\n"
                "Options:\n\n"
                "1. Use `PASSWORD_ARGON2ID` if your PHP has it.\n"
                "2. Pre-hash with HMAC: `password_hash(base64_encode(hash_hmac('sha384', $pw, $pepper, true)), PASSWORD_BCRYPT)`. Base64 matters: raw binary can contain NUL bytes, which bcrypt also truncates at.\n"
                "3. Limit passwords to 72 bytes and say so.\n\n"
                "Don't pre-hash with plain `sha256()` without base64 for the same NUL-byte reason."
            >>,
            replies => [
                {<<"priya">>, 3, <<"Good one. Worth adding: `password_needs_rehash()` on every login lets you migrate existing hashes to Argon2id gradually.">>},
                {<<"ada">>, 5, <<"Agora does exactly that on login, for what it's worth. :sweat_smile:">>, 1},
                {<<"noor">>, 9, <<"And rate-limit the login endpoint. The best hash doesn't help if someone can try 10k passwords a second against it.">>}
            ]
        },
        #{
            cat => <<"off-topic">>, by => <<"kenji">>, days => 4, tags => [],
            quality => [3, 2, 2, 1, 2],
            title => <<"What is on your desk right now? (setup thread)">>,
            body => <<"Post your setup! Mine: a 14\" laptop on a cardboard box, a split keyboard I'm still slow on, and a plant that is clearly dying. :coffee:">>,
            replies => [
                {<<"zoe">>, 1, <<"A standing desk I never stand at and three monitors, one of which shows only Slack. ||The plant is plastic.||">>},
                {<<"sam">>, 2, <<"Kitchen table. One monitor borrowed from my flatmate.">>},
                {<<"noor">>, 5, <<"Two laptops (work + personal), a pager-duty phone face down, and a rubber duck named Incident.">>},
                {<<"mira">>, 9, <<"A screen reader running at 400 words per minute because I test with it daily. Highly recommend everyone tries it for an hour.">>}
            ]
        },
        #{
            cat => <<"meta">>, by => <<"priya">>, days => 7, tags => [],
            quality => [5, 3, 2],
            title => <<"Feature request: search operators like author: and is:solved">>,
            body => <<"Would love to filter search results by author and by solved state. Something like `author:tomas is:solved sqlite`.">>,
            replies => [
                {<<"ada">>, 20, <<
                    "Done! :rocket: Search now understands:\n\n"
                    "- `author:name`, `tag:name`, `in:category`\n"
                    "- `is:solved`, `is:unsolved`, `is:unanswered`, `is:thread`\n"
                    "- `after:2026-11-01`\n"
                    "- `\"exact phrases\"`, `-excluded` words and `prefix*`\n\n"
                    "Results are ranked by relevance (titles count six times more than bodies) and the matching words are highlighted."
                >>},
                {<<"priya">>, 22, <<"Wow, that was fast. `author:tomas is:solved index` gives exactly what I wanted. Thanks!">>, 1}
            ]
        },
        #{
            cat => <<"frontend">>, by => <<"sam">>, days => 0.6, tags => [<<"accessibility">>],
            quality => [2],
            title => <<"Should icon-only buttons have aria-label or visually hidden text?">>,
            body => <<"I have a row of icon buttons (edit, delete, share). Is `aria-label` enough, or should I put visually hidden text inside? Is one better for translation?">>,
            replies => []
        },
        #{
            cat => <<"databases">>, by => <<"noor">>, days => 2, tags => [<<"postgres">>, <<"performance">>],
            quality => [4, 3, 2],
            title => <<"Postgres: VACUUM not reclaiming space after big DELETE">>,
            body => <<"Deleted 40M rows from an events table, ran `VACUUM`, and the table is the same size on disk. `VACUUM FULL` locks the table for too long in production. What are my options?">>,
            replies => [
                {<<"priya">>, 2, <<"Plain `VACUUM` marks the space reusable but only returns it to the OS when the free pages are at the end of the file. Look at `pg_repack`: it rebuilds the table online with only a brief lock at the end.">>},
                {<<"tomas">>, 6, <<"And for next time: partition by month and `DROP` old partitions instead of `DELETE`. Instant and no bloat.">>, 1}
            ]
        },
        #{
            cat => <<"backend">>, by => <<"felix">>, days => 0.3, tags => [<<"php">>, <<"testing">>],
            quality => [1, 2],
            title => <<"How do you test code that calls time() everywhere?">>,
            body => <<"Half my functions call `time()` or `new DateTimeImmutable()`. Tests for \"expires after 24 hours\" are flaky. What's the usual approach in PHP?">>,
            replies => [
                {<<"tomas">>, 1, <<"Inject a clock. PSR-20 defines `ClockInterface` with `now(): DateTimeImmutable`. Production gets a system clock, tests get a frozen one you can advance: `$clock->modify('+25 hours')`.">>}
            ]
        },
        #{
            cat => <<"staff">>, by => <<"mira">>, days => 5, tags => [],
            title => <<"New spam pattern: hosting \"deals\" from fresh accounts">>,
            body => <<"Seeing a wave of hosting ads from accounts created the same day. The watched-word list catches most of them. Proposal: add \"premium hosting\" to the list too. Thoughts?">>,
            replies => [
                {<<"ada">>, 2, <<"Agreed, and let's keep the 2-link limit for new accounts. It's doing most of the work.">>}
            ]
        },
        #{
            cat => <<"show">>, by => <<"kenji">>, days => 18, tags => [<<"css">>, <<"accessibility">>],
            quality => [7, 3, 2],
            title => <<"A color palette generator that checks WCAG contrast as you go">>,
            body => <<"Built a small tool: pick a base hue, it generates 10 steps in OKLCH and shows the contrast ratio of every text/background pair, with AA/AAA badges. No dependencies, 300 lines.\n\nThe trick was doing the lightness steps in OKLCH instead of HSL: the perceived brightness is far more even.">>,
            replies => [
                {<<"mira">>, 3, <<"Bookmarked. Does it handle the APCA draft as well, or only WCAG 2 ratios?">>},
                {<<"kenji">>, 5, <<"Only WCAG 2 for now, APCA is next on the list.">>, 1}
            ]
        },
        #{
            cat => <<"careers">>, by => <<"sam">>, days => 25, solved => 2, tags => [<<"career">>],
            quality => [5, 4, 8],
            title => <<"First code review at a new job was brutal. Normal?">>,
            body => <<"My first PR got 47 comments. Most were small (naming, formatting) but a few were \"why would you do it this way?\". I'm feeling pretty discouraged. Is this normal?">>,
            replies => [
                {<<"zoe">>, 2, <<"47 is a lot, but on a first PR it's often the team dumping their unwritten conventions on you all at once. It gets better fast.">>},
                {<<"tomas">>, 4, <<
                    "Some of it is normal, some isn't.\n\n"
                    "**Normal:** lots of comments on a first PR, nitpicks about conventions nobody wrote down.\n\n"
                    "**Not normal:** \"why would you do it this way?\" with no suggestion. A good review comment says what to change and why.\n\n"
                    "What helped me: ask the reviewer for 20 minutes to walk through it together. You learn the conventions in one go and they see you as a person, not a diff. And suggest the team adopts a formatter, so humans stop commenting on formatting at all."
                >>}
            ]
        }
    ].

%% ============================================================================
%% Helpers (Slug, Shuffle, Minimal Safe Markdown for Seeded Posts)
%% ============================================================================

reactions_list() ->
    [<<"👍"/utf8>>, <<"❤️"/utf8>>, <<"😄"/utf8>>, <<"🎉"/utf8>>, <<"🤔"/utf8>>, <<"🚀"/utf8>>, <<"👀"/utf8>>].

shuffle(List) ->
    Tagged = [{rand:uniform(), X} || X <- List],
    [X || {_, X} <- lists:sort(Tagged)].

slugify(Bin) ->
    Lower = string:lowercase(Bin),
    Rep = re:replace(Lower, <<"[^a-z0-9]+">>, <<"-">>, [global, {return, binary}]),
    Trim = string:trim(Rep, both, "-"),
    case Trim of
        <<>> -> <<"thread">>;
        _ -> binary:part(Trim, 0, min(80, byte_size(Trim)))
    end.

unique_slug(Base) ->
    unique_slug(Base, 1).

unique_slug(Base, N) ->
    Cand = case N of
        1 -> Base;
        _ -> <<Base/binary, "-", (integer_to_binary(N))/binary>>
    end,
    case lyn_db:query_one(<<"SELECT 1 AS ok FROM threads WHERE slug = ?">>, [Cand]) of
        undefined -> Cand;
        _ -> unique_slug(Base, N + 1)
    end.

extract_mentions(Body) ->
    NoCode1 = re:replace(Body, <<"```[\\s\\S]*?```">>, <<>>, [global, {return, binary}]),
    NoCode2 = re:replace(NoCode1, <<"`[^`\n]+`">>, <<>>, [global, {return, binary}]),
    case re:run(NoCode2, <<"(?:^|[^A-Za-z0-9_@/])@([A-Za-z0-9_]{2,30})\\b">>, [global, {capture, [1], binary}]) of
        {match, Ms} -> lists:usort([string:lowercase(M) || [M] <- Ms]);
        nomatch -> []
    end.

plain_text(Md) ->
    T1 = re:replace(Md, <<"\\[quote[^\\]]*\\][\\s\\S]*?\\[/quote\\]">>, <<" ">>, [global, caseless, {return, binary}]),
    T2 = re:replace(T1, <<"```[A-Za-z0-9_+#.-]*\\n?">>, <<" ">>, [global, {return, binary}]),
    T3 = re:replace(T2, <<"\\[([^\\]]+)\\]\\([^)]+\\)">>, <<"\\1">>, [global, {return, binary}]),
    T4 = re:replace(T3, <<"[*~`#>|]+">>, <<" ">>, [global, {return, binary}]),
    string:trim(re:replace(T4, <<"\\s+">>, <<" ">>, [global, {return, binary}])).

seed_render_md(Text0) ->
    Text1 = binary:replace(Text0, <<"\r\n">>, <<"\n">>, [global]),
    Text2 = binary:replace(Text1, <<"\r">>, <<"\n">>, [global]),
    Lines = binary:split(Text2, <<"\n">>, [global]),
    iolist_to_binary(lists:join(<<"\n">>, render_blocks(Lines, [], []))).

render_blocks([], Para, Out) ->
    lists:reverse(flush_para(Para, Out));
render_blocks([Line | Rest], Para, Out) ->
    Trim = string:trim(Line),
    case re:run(Trim, <<"^```\\s*([A-Za-z0-9_+#.-]*)\\s*$">>, [{capture, [1], binary}]) of
        {match, [Lang]} ->
            Out1 = flush_para(Para, Out),
            {CodeLines, After} = take_until_fence(Rest, []),
            CodeHtml = lyn_html:escape(iolist_to_binary(lists:join(<<"\n">>, CodeLines))),
            LangAttr = case Lang of
                <<>> -> <<>>;
                _ ->
                    EL = lyn_html:escape(Lang),
                    <<" class=\"lang-", EL/binary, "\" data-lang=\"", EL/binary, "\"">>
            end,
            Block = <<"<pre><code", LangAttr/binary, ">", CodeHtml/binary, "</code></pre>">>,
            render_blocks(After, [], [Block | Out1]);
        nomatch ->
            case Trim of
                <<>> ->
                    render_blocks(Rest, [], flush_para(Para, Out));
                _ ->
                    case re:run(Trim, <<"^(#{1,3})\\s+(.+)$">>, [{capture, [1, 2], binary}]) of
                        {match, [Hashes, Title]} ->
                            Out1 = flush_para(Para, Out),
                            Lvl = integer_to_binary(byte_size(Hashes) + 2),
                            Block = <<"<h", Lvl/binary, ">", (render_inline(Title))/binary, "</h", Lvl/binary, ">">>,
                            render_blocks(Rest, [], [Block | Out1]);
                        nomatch ->
                            case is_table_start(Trim, Rest) of
                                {true, SepLine, BodyRest} ->
                                    Out1 = flush_para(Para, Out),
                                    {TableHtml, AfterTable} = parse_table(Line, SepLine, BodyRest),
                                    render_blocks(AfterTable, [], [TableHtml | Out1]);
                                false ->
                                    case re:run(Trim, <<"^([-*+]|\\d+[.)])\\s+">>, [{capture, [1], binary}]) of
                                        {match, [Marker]} ->
                                            Out1 = flush_para(Para, Out),
                                            Ordered = (binary:first(Marker) >= $0 andalso binary:first(Marker) =< $9),
                                            {Items, AfterList} = take_list_items([Line | Rest], []),
                                            Tag = case Ordered of true -> <<"ol">>; false -> <<"ul">> end,
                                            Block = <<"<", Tag/binary, ">", (iolist_to_binary(Items))/binary, "</", Tag/binary, ">">>,
                                            render_blocks(AfterList, [], [Block | Out1]);
                                        nomatch ->
                                            render_blocks(Rest, [Trim | Para], Out)
                                    end
                            end
                    end
            end
    end.

flush_para([], Out) -> Out;
flush_para(ParaRev, Out) ->
    Lines = lists:reverse(ParaRev),
    Html = <<"<p>", (iolist_to_binary(lists:join(<<"<br>">>, [render_inline(L) || L <- Lines])))/binary, "</p>">>,
    [Html | Out].

take_until_fence([], Acc) -> {lists:reverse(Acc), []};
take_until_fence([L | Rest], Acc) ->
    case string:trim(L) of
        <<"```">> -> {lists:reverse(Acc), Rest};
        _ -> take_until_fence(Rest, [L | Acc])
    end.

is_table_start(<<"|", _/binary>>, [Sep | Rest]) ->
    case re:run(string:trim(Sep), <<"^\\|?\\s*:?-{3,}:?\\s*(\\|\\s*:?-{3,}:?\\s*)*\\|?$">>) of
        {match, _} -> {true, Sep, Rest};
        nomatch -> false
    end;
is_table_start(_, _) -> false.

parse_table(HeadLine, _SepLine, Rest) ->
    HeadCells = table_cells(HeadLine),
    {Rows, After} = take_table_rows(Rest, []),
    Ths = iolist_to_binary([<<"<th>", (render_inline(C))/binary, "</th>">> || C <- HeadCells]),
    Trs = iolist_to_binary([
        <<"<tr>", (iolist_to_binary([<<"<td>", (render_inline(C))/binary, "</td>">> || C <- R]))/binary, "</tr>">>
        || R <- Rows
    ]),
    {<<"<div class=\"md-table\"><table><thead><tr>", Ths/binary, "</tr></thead><tbody>", Trs/binary, "</tbody></table></div>">>, After}.

table_cells(Line) ->
    T = string:trim(Line),
    T1 = re:replace(T, <<"^\\||\\|$">>, <<>>, [global, {return, binary}]),
    [string:trim(C) || C <- binary:split(T1, <<"|">>, [global])].

take_table_rows([], Acc) -> {lists:reverse(Acc), []};
take_table_rows([L | Rest], Acc) ->
    case string:trim(L) of
        <<"|", _/binary>> -> take_table_rows(Rest, [table_cells(L) | Acc]);
        _ -> {lists:reverse(Acc), [L | Rest]}
    end.

take_list_items([], Acc) -> {lists:reverse(Acc), []};
take_list_items([L | Rest], Acc) ->
    case re:run(L, <<"^\\s*(?:[-*+]|\\d+[.)])\\s+(.*)$">>, [{capture, [1], binary}]) of
        {match, [Item]} ->
            take_list_items(Rest, [<<"<li>", (render_inline(Item))/binary, "</li>">> | Acc]);
        nomatch ->
            {lists:reverse(Acc), [L | Rest]}
    end.

render_inline(Text0) ->
    {Text1, Slots} = extract_code_spans(Text0, [], 0),
    Esc = lyn_html:escape(Text1),
    S1 = re:replace(Esc, <<"\\*\\*(.+?)\\*\\*">>, <<"<strong>\\1</strong>">>, [global, dotall, {return, binary}]),
    S2 = re:replace(S1, <<"(?<![A-Za-z0-9_*])\\*(?!\\s)(.+?)(?<!\\s)\\*(?![A-Za-z0-9_*])">>, <<"<em>\\1</em>">>, [global, dotall, {return, binary}]),
    S3 = re:replace(S2, <<"~~(.+?)~~">>, <<"<del>\\1</del>">>, [global, dotall, {return, binary}]),
    S4 = re:replace(S3, <<"\\|\\|(.+?)\\|\\|">>, <<"<span class=\"spoiler\" tabindex=\"0\" title=\"Spoiler: click to reveal\">\\1</span>">>, [global, dotall, {return, binary}]),
    S5 = re:replace(S4, <<"(^|[^A-Za-z0-9_@/])@([A-Za-z0-9_]{2,30})\\b">>, <<"\\1<a class=\"mention\" href=\"/u/\\2\">@\\2</a>">>, [global, {return, binary}]),
    S6 = replace_emojis(S5),
    restore_slots(S6, Slots).

extract_code_spans(Bin, Slots, Idx) ->
    case re:run(Bin, <<"`([^`\n]+)`">>, [{capture, [0, 1], index}]) of
        {match, [{S, L}, {CS, CL}]} ->
            Before = binary:part(Bin, 0, S),
            Code = binary:part(Bin, CS, CL),
            After = binary:part(Bin, S + L, byte_size(Bin) - S - L),
            Token = <<1, (integer_to_binary(Idx))/binary, 2>>,
            Html = <<"<code>", (lyn_html:escape(Code))/binary, "</code>">>,
            {RestOut, SlotsOut} = extract_code_spans(After, [{Token, Html} | Slots], Idx + 1),
            {<<Before/binary, Token/binary, RestOut/binary>>, SlotsOut};
        nomatch ->
            {Bin, Slots}
    end.

restore_slots(Bin, []) -> Bin;
restore_slots(Bin, [{Tok, Html} | Rest]) ->
    restore_slots(binary:replace(Bin, Tok, Html, [global]), Rest).

replace_emojis(Bin) ->
    Pairs = [
        {<<":+1:">>, <<"👍"/utf8>>}, {<<":thumbsup:">>, <<"👍"/utf8>>}, {<<":-1:">>, <<"👎"/utf8>>},
        {<<":heart:">>, <<"❤️"/utf8>>}, {<<":smile:">>, <<"😄"/utf8>>}, {<<":laughing:">>, <<"😆"/utf8>>},
        {<<":tada:">>, <<"🎉"/utf8>>}, {<<":rocket:">>, <<"🚀"/utf8>>}, {<<":eyes:">>, <<"👀"/utf8>>},
        {<<":thinking:">>, <<"🤔"/utf8>>}, {<<":fire:">>, <<"🔥"/utf8>>}, {<<":100:">>, <<"💯"/utf8>>},
        {<<":warning:">>, <<"⚠️"/utf8>>}, {<<":bulb:">>, <<"💡"/utf8>>}, {<<":check:">>, <<"✅"/utf8>>},
        {<<":x:">>, <<"❌"/utf8>>}, {<<":wave:">>, <<"👋"/utf8>>}, {<<":pray:">>, <<"🙏"/utf8>>},
        {<<":bug:">>, <<"🐛"/utf8>>}, {<<":sparkles:">>, <<"✨"/utf8>>}, {<<":coffee:">>, <<"☕"/utf8>>},
        {<<":shrug:">>, <<"🤷"/utf8>>}, {<<":sweat_smile:">>, <<"😅"/utf8>>}, {<<":clap:">>, <<"👏"/utf8>>}
    ],
    lists:foldl(fun({K, V}, Acc) -> binary:replace(Acc, K, V, [global]) end, Bin, Pairs).
