-module(lyn_mail).

%% Full Mail subsystem:
%%   - SMTP client with STARTTLS & implicit TLS (OTP `ssl`) + AUTH PLAIN/LOGIN
%%   - HTTP Mail API driver (Resend, Postmark, SendGrid, custom endpoint)
%%   - Queued mail (`queue/1` via `lyn_queue`)
%%   - Test fake (`fake/0`, `unfake/0`, `sent/0`, `assert_sent/1`)

-include("lyn.hrl").

-export([
    send/1, send/2,
    queue/1,
    fake/0,
    unfake/0,
    sent/0,
    assert_sent/1,
    format_rfc2822/1,
    data_section/1
]).

-define(KEEP_LOGGED, 200).

fake() ->
    lyn_state:put_global(mail, fake, true),
    lyn_state:put_global(mail, sent, []),
    ok.

unfake() ->
    lyn_state:delete_global(mail, fake),
    lyn_state:delete_global(mail, sent),
    ok.

sent() ->
    lists:reverse(lyn_state:get_global(mail, sent, [])).

assert_sent(Pred) when is_function(Pred, 1) ->
    case lists:any(Pred, sent()) of
        true -> ok;
        false -> error(mail_not_sent)
    end;
assert_sent(ToEmail) ->
    Target = to_bin(ToEmail),
    assert_sent(fun(M) -> to_bin(maps:get(to, M, maps:get(<<"to">>, M, <<>>))) =:= Target end).

queue(Message) when is_map(Message) ->
    lyn_queue:register_handler(<<"lyn:mail">>, fun(Pay) -> send(Pay) end),
    lyn_queue:enqueue(<<"lyn:mail">>, Message).

send(Message) ->
    MailCfg = case lyn_project:current() of
        #{config := #lyn_config{mail = M}} -> M;
        _ -> #{}
    end,
    send(Message, MailCfg).

send(Message0, MailCfg) when is_map(Message0) ->
    Message = normalize_msg(Message0, MailCfg),
    case lyn_state:get_global(mail, fake, false) of
        true ->
            Prev = lyn_state:get_global(mail, sent, []),
            lyn_state:put_global(mail, sent, [Message | Prev]),
            {ok, fake};
        false ->
            Driver = to_bin(maps:get(<<"driver">>, MailCfg, maps:get(driver, MailCfg, <<"log">>))),
            case Driver of
                <<"smtp">> ->
                    case smtp_message(Message) of
                        %% (a bad address: nothing was handed over)
                        {error, _} = Refused -> Refused;
                        Built -> kept(Driver, Message, maps:get(headers, Built), fun() -> send_smtp(Built, MailCfg) end)
                    end;
                <<"resend">> -> kept(Driver, Message, [], fun() -> send_http_api(<<"https://api.resend.com/emails">>, Message, MailCfg) end);
                <<"postmark">> -> kept(Driver, Message, [], fun() -> send_postmark(Message, MailCfg) end);
                <<"http">> ->
                    Url = to_bin(maps:get(<<"url">>, MailCfg, maps:get(url, MailCfg, <<>>))),
                    kept(Driver, Message, [], fun() -> send_http_api(Url, Message, MailCfg) end);
                _ ->
                    %% No driver: keep the message in memory, for development
                    kept(<<"memory">>, Message, [], fun() ->
                        %% (two at once: both are kept)
                        global:trans({{?MODULE, sent}, self()}, fun() ->
                            Prev = lyn_state:get_global(mail, sent, []),
                            lyn_state:put_global(mail, sent, lists:sublist([Message | Prev], ?KEEP_LOGGED)),
                            {ok, logged}
                        end, [node()])
                    end)
            end
    end.

%% Hands a message to its transport and notes that for Lyn Studio (in development only: lyn_activity), also when it
%% fails. What the app gets is the same with and without.
kept(Transport, #{<<"from">> := From, <<"to">> := To, <<"subject">> := Subject, <<"text">> := Text, <<"html">> := Html}, Headers, Send) ->
    Note = fun(Outcome) ->
        lyn_activity:add_mail(Outcome#{transport => Transport, from => From, to => [To || To =/= <<>>], subject => Subject,
                                       text => Text, html => Html, headers => Headers})
    end,
    try Send() of
        {ok, Status} = Sent -> Note(#{status => Status}), Sent;
        {error, Why} = Failed -> Note(#{status => failed, error => Why}), Failed
    catch Class:Why:Stack ->
        Note(#{status => failed, error => Why}),
        erlang:raise(Class, Why, Stack)
    end.

api_result({ok, #{status := S}}) when S >= 200, S < 300 -> {ok, sent};
api_result({ok, #{status := S}}) -> {error, {mail_api_status, S}};
api_result({error, _} = Err) -> Err.

send_http_api(Url, Message, Cfg) ->
    ApiKey = to_bin(maps:get(<<"api_key">>, Cfg, maps:get(api_key, Cfg, <<>>))),
    Body = lyn_json:encode(#{
        <<"from">> => maps:get(<<"from">>, Message),
        <<"to">> => [maps:get(<<"to">>, Message)],
        <<"subject">> => maps:get(<<"subject">>, Message),
        <<"html">> => maps:get(<<"html">>, Message, <<>>),
        <<"text">> => maps:get(<<"text">>, Message, <<>>)
    }),
    api_result(lyn_outbound:request(post, Url, #{
        <<"content-type">> => <<"application/json">>,
        <<"authorization">> => <<"Bearer ", ApiKey/binary>>
    }, Body, #{allow_private => true})).

send_postmark(Message, Cfg) ->
    Tok = to_bin(maps:get(<<"token">>, Cfg, maps:get(token, Cfg, <<>>))),
    Body = lyn_json:encode(#{
        <<"From">> => maps:get(<<"from">>, Message),
        <<"To">> => maps:get(<<"to">>, Message),
        <<"Subject">> => maps:get(<<"subject">>, Message),
        <<"HtmlBody">> => maps:get(<<"html">>, Message, <<>>),
        <<"TextBody">> => maps:get(<<"text">>, Message, <<>>)
    }),
    api_result(lyn_outbound:post(<<"https://api.postmarkapp.com/email">>, Body, #{
        <<"content-type">> => <<"application/json">>,
        <<"x-postmark-server-token">> => Tok
    })).

%% What an SMTP server gets of a message, or why it can't be sent: a bad address
smtp_message(Message) ->
    try
        Headers = headers(Message),
        #{from => address(maps:get(<<"from">>, Message)), to => address(maps:get(<<"to">>, Message)),
          data => data_section(rfc2822(Headers, Message)),
          %% (for Studio, which has the others elsewhere)
          headers => [H || {Name, _} = H <- Headers, not lists:member(Name, [<<"From">>, <<"To">>, <<"Subject">>])]}
    catch error:Reason -> {error, Reason}
    end.

%% SMTP over TLS: `tls` is `starttls` (default), `implicit` (port 465) or `none`. The server's certificate is checked
%% against its name (`cacertfile` for a private authority), and a password is never sent without TLS.
send_smtp(#{from := From, to := To, data := Data}, Cfg) ->
    {ok, _} = application:ensure_all_started(ssl),
    Host = binary_to_list(to_bin(maps:get(<<"host">>, Cfg, maps:get(host, Cfg, <<"127.0.0.1">>)))),
    Port = maps:get(<<"port">>, Cfg, maps:get(port, Cfg, 587)),
    Mode = to_bin(maps:get(<<"tls">>, Cfg, maps:get(tls, Cfg, <<"starttls">>))),
    User = to_bin(maps:get(<<"username">>, Cfg, maps:get(username, Cfg, <<>>))),
    Pass = to_bin(maps:get(<<"password">>, Cfg, maps:get(password, Cfg, <<>>))),
    CaOpts = case maps:get(<<"cacertfile">>, Cfg, maps:get(cacertfile, Cfg, undefined)) of
        undefined -> #{};
        File -> #{cacertfile => File}
    end,
    Plain = [binary, {active, false}, {send_timeout, 10000}],
    Login = case User of <<>> -> none; _ -> {User, Pass} end,
    try
        Conn = case Mode of
            <<"implicit">> ->
                {ssl, ok(ssl:connect(Host, Port, Plain ++ lyn_outbound:tls_options(Host, CaOpts), 10000))};
            <<"starttls">> ->
                Tcp = ok(gen_tcp:connect(Host, Port, Plain, 10000)),
                {gen_tcp, Tcp};
            <<"none">> when Login =/= none ->
                error(password_without_tls);
            <<"none">> ->
                {gen_tcp, ok(gen_tcp:connect(Host, Port, Plain, 10000))};
            _ ->
                error({unknown_tls_mode, Mode})
        end,
        smtp_session(Conn, Mode, Host, CaOpts, Login, From, To, Data)
    catch
        error:Reason -> {error, Reason}
    end.

ok({ok, V}) -> V;
ok({error, Reason}) -> error(Reason).

smtp_session({Mod0, Sock0}, Mode, Host, CaOpts, Login, From, To, Data) ->
    try
        _ = smtp_reply(Mod0, Sock0),
        smtp_cmd(Mod0, Sock0, <<"EHLO localhost">>),
        {Mod, Sock} = case Mode of
            <<"starttls">> ->
                %% smtp_reply takes exactly one answer: text sent ahead of the TLS handshake is an error, not an answer
                smtp_cmd(Mod0, Sock0, <<"STARTTLS">>),
                Tls = ok(ssl:connect(Sock0, lyn_outbound:tls_options(Host, CaOpts), 10000)),
                smtp_cmd(ssl, Tls, <<"EHLO localhost">>),
                {ssl, Tls};
            _ ->
                {Mod0, Sock0}
        end,
        _ = case Login of
            {User, Pass} -> smtp_cmd(Mod, Sock, <<"AUTH PLAIN ", (base64:encode(<<0, User/binary, 0, Pass/binary>>))/binary>>);
            none -> ok
        end,
        smtp_cmd(Mod, Sock, <<"MAIL FROM:<", From/binary, ">">>),
        smtp_cmd(Mod, Sock, <<"RCPT TO:<", To/binary, ">">>),
        smtp_cmd(Mod, Sock, <<"DATA">>),
        ok = Mod:send(Sock, Data),
        _ = smtp_reply(Mod, Sock),
        _ = try smtp_cmd(Mod, Sock, <<"QUIT">>) catch _:_ -> ok end,
        _ = Mod:close(Sock),
        {ok, sent}
    after
        _ = try Mod0:close(Sock0) catch _:_ -> ok end
    end.

smtp_cmd(Mod, Sock, Line) ->
    ok = Mod:send(Sock, <<Line/binary, "\r\n">>),
    smtp_reply(Mod, Sock).

%% One whole answer, which may have several lines (`250-...` up to `250 ...`)
smtp_reply(Mod, Sock) -> smtp_reply(Mod, Sock, <<>>).
smtp_reply(Mod, Sock, Buf) when byte_size(Buf) < 65536 ->
    case re:run(Buf, <<"^(?:[0-9]{3}-[^\\n]*\\n)*([0-9])[0-9]{2}(?: [^\\n]*)?\\r?\\n">>, [{capture, all, binary}]) of
        {match, [Whole, Class]} when byte_size(Whole) =:= byte_size(Buf) ->
            case Class =:= <<"2">> orelse Class =:= <<"3">> of
                true -> ok;
                false -> error({smtp_error, string:trim(Buf)})
            end;
        {match, _} -> error(smtp_unexpected_data);
        nomatch -> smtp_reply(Mod, Sock, <<Buf/binary, (ok(Mod:recv(Sock, 0, 10000)))/binary>>)
    end;
smtp_reply(_, _, _) -> error(smtp_answer_too_long).

%% The message as it goes over the wire: every line ends with CRLF, a line that starts with a dot gets another one,
%% and a lone dot ends it. No text in a message can end it early and go on with commands of its own.
data_section(Msg) ->
    Lines = re:split(Msg, <<"\\r\\n|\\r|\\n">>),
    iolist_to_binary([[case L of <<".", _/binary>> -> [<<".">>, L]; _ -> L end, <<"\r\n">>] || L <- Lines] ++ [<<".\r\n">>]).

%% The bare address of `Name <address>` or `address`
address(Value) ->
    Addr = case re:run(Value, <<"<([^<>]*)>\\s*\\z">>, [{capture, [1], binary}]) of
        {match, [A]} -> A;
        nomatch -> string:trim(Value, both, " ")
    end,
    case re:run(Addr, <<"^[^\\x00-\\x20\\x7f<>,;]+\\z">>) of
        nomatch -> error({invalid_mail_address, Value});
        _ -> Addr
    end.

format_rfc2822(Msg) -> rfc2822(headers(Msg), Msg).

rfc2822(Headers, Msg) ->
    {_, Body} = body(Msg),
    iolist_to_binary([[[K, <<": ">>, V, <<"\r\n">>] || {K, V} <- Headers], <<"\r\n">>, wrap76(base64:encode(Body))]).

body(Msg) ->
    case maps:get(<<"html">>, Msg, <<>>) of
        <<>> -> {<<"text/plain">>, maps:get(<<"text">>, Msg, <<>>)};
        Html -> {<<"text/html">>, Html}
    end.

headers(Msg) ->
    {Type, _} = body(Msg),
    From = maps:get(<<"from">>, Msg),
    [_, Domain] = binary:split(<<(address(From))/binary, "@localhost">>, <<"@">>),
    [
        {<<"From">>, mailbox(From)},
        {<<"To">>, mailbox(maps:get(<<"to">>, Msg))},
        {<<"Subject">>, encoded(header_text(maps:get(<<"subject">>, Msg)))},
        {<<"Date">>, list_to_binary(httpd_util:rfc1123_date(calendar:local_time()))},
        {<<"Message-ID">>, <<"<", (binary:encode_hex(crypto:strong_rand_bytes(16)))/binary, "@", (hd(binary:split(Domain, <<"@">>)))/binary, ">">>},
        {<<"MIME-Version">>, <<"1.0">>},
        {<<"Content-Type">>, <<Type/binary, "; charset=utf-8">>},
        {<<"Content-Transfer-Encoding">>, <<"base64">>}
    ].

mailbox(Value) ->
    Addr = address(Value),
    case re:run(header_text(Value), <<"^\\s*(.*?)\\s*<[^<>]*>\\s*\\z">>, [{capture, [1], binary}]) of
        {match, [Name]} when Name =/= <<>> -> <<(encoded(string:trim(Name, both, "\"")))/binary, " <", Addr/binary, ">">>;
        _ -> <<"<", Addr/binary, ">">>
    end.

%% A line break in a header would start another header: such a message isn't sent
header_text(V) ->
    case re:run(V, <<"[\\x00-\\x08\\x0a-\\x1f\\x7f]">>) of
        nomatch -> V;
        _ -> error({invalid_mail_header, V})
    end.

%% RFC 2047 for anything but plain words
encoded(V) ->
    case re:run(V, <<"^[A-Za-z0-9 .!?'&/+_-]{0,60}\\z">>) of
        nomatch -> iolist_to_binary(lists:join(<<"\r\n ">>, [<<"=?UTF-8?B?", (base64:encode(P))/binary, "?=">> || P <- pieces(V)]));
        _ -> V
    end.

pieces(V) ->
    case string:length(V) > 10 of
        true -> [unicode:characters_to_binary(string:slice(V, 0, 10)) | pieces(unicode:characters_to_binary(string:slice(V, 10)))];
        false -> [V]
    end.

wrap76(<<L:76/binary, R/binary>>) when R =/= <<>> -> [L, <<"\r\n">> | wrap76(R)];
wrap76(L) -> [L].

normalize_msg(M, Cfg) ->
    DefFrom = to_bin(maps:get(<<"from">>, Cfg, maps:get(from, Cfg, <<"noreply@localhost">>))),
    #{
        <<"from">> => to_bin(maps:get(<<"from">>, M, maps:get(from, M, DefFrom))),
        <<"to">> => to_bin(maps:get(<<"to">>, M, maps:get(to, M, <<>>))),
        <<"subject">> => to_bin(maps:get(<<"subject">>, M, maps:get(subject, M, <<>>))),
        <<"text">> => to_bin(maps:get(<<"text">>, M, maps:get(text, M, <<>>))),
        <<"html">> => to_bin(maps:get(<<"html">>, M, maps:get(html, M, <<>>)))
    }.

to_bin(undefined) -> <<>>;
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
