-module(lyn_oauth).

%% OAuth 2.0 + PKCE (S256) client supporting Google, GitHub, Discord, Microsoft, and custom providers.
%%
%% What a provider says about a person is their claim, not yours: the user that comes out holds `id`
%% (`github:583231`), `provider`, `name`, `avatar`, and `email` only if the provider says that it checked the address
%% (never for Microsoft, where anyone can set it). Roles and permissions are never taken from there.

-include("lyn.hrl").

-export([
    authorization_url/2,
    exchange_code/3,
    handle/3,
    pkce_pair/0,
    provider_defaults/1,
    profile/2,
    set_callback_handler/1
]).

provider_defaults(<<"google">>) -> #{
    auth_url => <<"https://accounts.google.com/o/oauth2/v2/auth">>,
    token_url => <<"https://oauth2.googleapis.com/token">>,
    userinfo_url => <<"https://openidconnect.googleapis.com/v1/userinfo">>,
    scope => <<"openid email profile">>
};
provider_defaults(<<"github">>) -> #{
    auth_url => <<"https://github.com/login/oauth/authorize">>,
    token_url => <<"https://github.com/login/oauth/access_token">>,
    userinfo_url => <<"https://api.github.com/user">>,
    emails_url => <<"https://api.github.com/user/emails">>,
    scope => <<"read:user user:email">>
};
provider_defaults(<<"discord">>) -> #{
    auth_url => <<"https://discord.com/api/oauth2/authorize">>,
    token_url => <<"https://discord.com/api/oauth2/token">>,
    userinfo_url => <<"https://discord.com/api/users/@me">>,
    scope => <<"identify email">>
};
provider_defaults(<<"microsoft">>) -> #{
    auth_url => <<"https://login.microsoftonline.com/common/oauth2/v2.0/authorize">>,
    token_url => <<"https://login.microsoftonline.com/common/oauth2/v2.0/token">>,
    userinfo_url => <<"https://graph.microsoft.com/v1.0/me">>,
    scope => <<"openid email profile User.Read">>
};
provider_defaults(_) -> #{}.

pkce_pair() ->
    Verifier = b64u(crypto:strong_rand_bytes(32)),
    Challenge = b64u(crypto:hash(sha256, Verifier)),
    {Verifier, Challenge}.

authorization_url(Provider0, Cfg0) ->
    Provider = to_bin(Provider0),
    Conf = maps:merge(provider_defaults(Provider), Cfg0),
    {Verifier, Challenge} = pkce_pair(),
    State = b64u(crypto:strong_rand_bytes(24)),
    lyn_auth:session_put(<<"_oauth_state_", Provider/binary>>, State),
    lyn_auth:session_put(<<"_oauth_verifier_", Provider/binary>>, Verifier),
    Params = [
        {<<"client_id">>, to_bin(maps:get(client_id, Conf, maps:get(<<"client_id">>, Conf, <<>>)))},
        {<<"redirect_uri">>, to_bin(maps:get(redirect_uri, Conf, maps:get(<<"redirect_uri">>, Conf, <<>>)))},
        {<<"response_type">>, <<"code">>},
        {<<"scope">>, to_bin(maps:get(scope, Conf, maps:get(<<"scope">>, Conf, <<"openid email profile">>)))},
        {<<"state">>, State},
        {<<"code_challenge">>, Challenge},
        {<<"code_challenge_method">>, <<"S256">>}
    ],
    Qs = uri_string:compose_query([{binary_to_list(K), binary_to_list(V)} || {K, V} <- Params]),
    AuthUrl = to_bin(maps:get(auth_url, Conf, maps:get(<<"auth_url">>, Conf, <<>>))),
    #{
        url => <<AuthUrl/binary, "?", (list_to_binary(Qs))/binary>>,
        state => State,
        verifier => Verifier
    }.

%% `{ok, #{token := Map, user := profile(), raw := Map}}`, with `raw` as the provider sent it
exchange_code(Provider0, Code, Cfg0) ->
    Provider = to_bin(Provider0),
    Conf = maps:merge(provider_defaults(Provider), Cfg0),
    Verifier = lyn_auth:session_get(<<"_oauth_verifier_", Provider/binary>>, <<>>),
    lyn_auth:session_delete(<<"_oauth_verifier_", Provider/binary>>),
    Form = uri_string:compose_query([
        {<<"grant_type">>, <<"authorization_code">>},
        {<<"code">>, to_bin(Code)},
        {<<"client_id">>, conf(client_id, Conf)},
        {<<"client_secret">>, conf(client_secret, Conf)},
        {<<"redirect_uri">>, conf(redirect_uri, Conf)},
        {<<"code_verifier">>, Verifier}
    ]),
    Opts = #{allow_private => conf(allow_private, Conf) =:= <<"true">>},
    case fetch(post, conf(token_url, Conf), #{<<"content-type">> => <<"application/x-www-form-urlencoded">>}, Form, Opts) of
        {ok, #{<<"access_token">> := AccessTok} = TokData} when is_binary(AccessTok) ->
            Auth = #{<<"authorization">> => <<"Bearer ", AccessTok/binary>>},
            case fetch(get, conf(userinfo_url, Conf), Auth, <<>>, Opts) of
                {ok, Info} when is_map(Info) ->
                    Emails = case conf(emails_url, Conf) of
                        <<>> -> [];
                        EmailsUrl ->
                            case fetch(get, EmailsUrl, Auth, <<>>, Opts) of {ok, L} when is_list(L) -> L; _ -> [] end
                    end,
                    case profile(Provider, Info#{<<"_emails">> => Emails}) of
                        #{<<"id">> := undefined} -> {error, no_user_id};
                        User -> {ok, #{token => TokData, user => User, raw => Info}}
                    end;
                _ -> {error, no_profile}
            end;
        {ok, _} -> {error, invalid_token_response};
        Err -> Err
    end.

fetch(Method, Url, Headers, Body, Opts) ->
    Hdrs = Headers#{<<"accept">> => <<"application/json">>, <<"user-agent">> => <<"Lyn">>},
    case lyn_outbound:request(Method, Url, Hdrs, Body, Opts) of
        {ok, #{status := S, body := RBody}} when S >= 200, S < 300 -> lyn_json:decode_safe(RBody);
        {ok, #{status := S}} -> {error, {provider_status, S}};
        {error, _} = Err -> Err
    end.

conf(Key, Conf) ->
    to_bin(maps:get(Key, Conf, maps:get(atom_to_binary(Key, utf8), Conf, <<>>))).

%% The provider's answer, reduced to what can be relied on
-spec profile(binary(), map()) -> map().
profile(Provider, Info) ->
    Id = case maps:get(<<"sub">>, Info, maps:get(<<"id">>, Info, undefined)) of
        I when is_integer(I) -> integer_to_binary(I);
        I when is_binary(I), I =/= <<>> -> I;
        _ -> undefined
    end,
    User = #{
        <<"id">> => case Id of undefined -> undefined; _ -> <<Provider/binary, ":", Id/binary>> end,
        <<"provider">> => Provider,
        <<"name">> => first_text([<<"name">>, <<"global_name">>, <<"displayName">>, <<"login">>, <<"username">>], Info),
        <<"avatar">> => first_text([<<"picture">>, <<"avatar_url">>], Info)
    },
    case verified_email(Provider, Info) of
        undefined -> User;
        Email -> User#{<<"email">> => string:lowercase(Email)}
    end.

verified_email(<<"microsoft">>, _) -> undefined;
verified_email(<<"github">>, Info) ->
    case [E || #{<<"email">> := E, <<"verified">> := true, <<"primary">> := true} <- maps:get(<<"_emails">>, Info, []), is_binary(E)] of
        [E | _] -> E;
        [] -> undefined
    end;
verified_email(<<"discord">>, #{<<"email">> := E, <<"verified">> := true}) when is_binary(E) -> E;
verified_email(<<"discord">>, _) -> undefined;
verified_email(_, #{<<"email">> := E, <<"email_verified">> := true}) when is_binary(E) -> E;
verified_email(_, _) -> undefined.

first_text([], _) -> <<>>;
first_text([K | Rest], Info) ->
    case Info of
        #{K := V} when is_binary(V), V =/= <<>> -> V;
        _ -> first_text(Rest, Info)
    end.

%% `Fun(Provider, #{user := Profile, token := ..., raw := ...})` finds or creates your own user, signs them in with
%% lyn_auth:login/1 and answers with a response. Without one, the visitor is signed in as the bare profile.
set_callback_handler(Fun) when is_function(Fun, 2) ->
    lyn_state:put_global(oauth, callback_handler, Fun),
    ok.

handle(Rest, #lyn_req{query = Q}, #lyn_config{oauth = OAuthCfg}) ->
    case binary:split(Rest, <<"/">>, [global, trim_all]) of
        [Provider, <<"redirect">>] ->
            case maps:find(Provider, OAuthCfg) of
                {ok, PCfg} ->
                    #{url := Url} = authorization_url(Provider, PCfg),
                    lyn_response:redirect_external(Url, 302);
                error ->
                    lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Unknown OAuth provider">>}, 404)
            end;
        [Provider, <<"callback">>] ->
            case maps:find(Provider, OAuthCfg) of
                {ok, PCfg} ->
                    Code = maps:get(<<"code">>, Q, <<>>),
                    State = maps:get(<<"state">>, Q, <<>>),
                    Expected = lyn_auth:session_get(<<"_oauth_state_", Provider/binary>>, <<>>),
                    lyn_auth:session_delete(<<"_oauth_state_", Provider/binary>>),
                    case State =/= <<>> andalso lyn_auth:constant_time_eq(State, Expected) of
                        false ->
                            lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Invalid OAuth state">>}, 400);
                        true ->
                            case exchange_code(Provider, Code, PCfg) of
                                {ok, Res} ->
                                    case lyn_state:get_global(oauth, callback_handler) of
                                        Fun when is_function(Fun, 2) ->
                                            Fun(Provider, Res);
                                        _ ->
                                            lyn_auth:login(maps:get(user, Res)),
                                            lyn_response:redirect(<<"/">>, 302)
                                    end;
                                {error, Reason} ->
                                    logger:error("Lyn: OAuth sign-in with ~s failed: ~p", [Provider, Reason]),
                                    lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Sign-in with this provider failed">>}, 502)
                            end
                    end;
                error ->
                    lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Unknown OAuth provider">>}, 404)
            end;
        _ ->
            lyn_response:json(#{<<"ok">> => false, <<"error">> => <<"Not found">>}, 404)
    end.

b64u(Bin) ->
    B = base64:encode(Bin),
    B1 = binary:replace(B, <<"+">>, <<"-">>, [global]),
    B2 = binary:replace(B1, <<"/">>, <<"_">>, [global]),
    binary:replace(B2, <<"=">>, <<>>, [global]).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
