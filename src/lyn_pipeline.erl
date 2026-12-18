-module(lyn_pipeline).

%% Global, per-page, per-route and per-function middleware pipeline.
%% Middleware is `fun(Req, Next) -> Res`, `{Mod, Fun}`, or `Mod` (with `call/2`).
%% A middleware that isn't there stops the request with an error: it was written to guard something.

-include("lyn.hrl").

-export([run/3]).

run(undefined, Req, FinalFun) ->
    FinalFun(Req);
run([], Req, FinalFun) ->
    FinalFun(Req);
run([Mw | Rest], Req, FinalFun) ->
    Next = fun(#lyn_req{} = NextReq) -> run(Rest, NextReq, FinalFun) end,
    case lyn_guard:valid_middleware(Mw) of
        true -> apply_mw(Mw, Req, Next);
        false -> error({unknown_middleware, Mw})
    end;
run(Mw, Req, FinalFun) ->
    run([Mw], Req, FinalFun).

apply_mw(Fun, Req, Next) when is_function(Fun, 2) -> Fun(Req, Next);
apply_mw({Mod, Fun}, Req, Next) -> Mod:Fun(Req, Next);
apply_mw(Mod, Req, Next) -> Mod:call(Req, Next).
