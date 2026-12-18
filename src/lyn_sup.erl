-module(lyn_sup).
-behaviour(supervisor).

-export([start_link/0, init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        strategy => one_for_one,
        intensity => 10,
        period => 10
    },
    Children = [
        #{
            id => lyn_live,
            start => {lyn_live, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker
        },
        #{
            id => lyn_cache,
            start => {lyn_cache, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker
        },
        #{
            id => lyn_rate_limit,
            start => {lyn_rate_limit, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker
        },
        #{
            id => lyn_hmr,
            start => {lyn_hmr, start_link, []},
            restart => permanent,
            shutdown => 5000,
            type => worker
        }
    ],
    {ok, {SupFlags, Children}}.
