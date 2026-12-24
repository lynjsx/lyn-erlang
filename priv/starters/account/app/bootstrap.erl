-module(bootstrap).

%% Runs once when the app starts, before the first request: connect databases, configure auth, the Admin
%% Console (lyn_admin:configure/1), permissions (lyn_permissions:define/2), queues and schedules here.
%% Without a connection here, the first query opens lyn.json's "database" (database/app.sqlite).
%% The tables come from database/migrations: `lyne migrate` makes them.
-export([init/1]).

init(_Cfg) ->
    %% Each request reads its user again, so one that was removed or lost a role loses access at once
    lyn_auth:set_user_loader(fun(#{<<"id">> := Id}) -> accounts:find(Id) end),

    %% What a role may do. Everybody who signs up is a member; the role admin may do everything.
    lyn_permissions:define_role(<<"member">>, []),
    ok.
