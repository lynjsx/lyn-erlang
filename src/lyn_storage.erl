-module(lyn_storage).

%% File Storage & Uploads:
%%   - Local disk driver (traversal-safe)
%%   - S3 / Cloudflare R2 / MinIO driver with AWS Signature V4 signing
%%   - HMAC-signed temporary download URLs (`signed_url/3`, `verify_signed_url/3`, `handle_signed_download/3`)

-include("lyn.hrl").

-export([
    put/2, put/3,
    put_upload/2, put_upload/3,
    get/1, get/2,
    exists/1, exists/2,
    delete/1, delete/2,
    signed_url/2, signed_url/3,
    verify_signed/4,
    handle_signed_download/3,
    s3_sigv4_headers/6
]).

put(Key, Data) -> ?MODULE:put(Key, Data, current_cfg()).
put(Key0, Data, Cfg) when is_binary(Data) ->
    Key = clean_key(Key0),
    case storage_driver(Cfg) of
        local ->
            case local_path(Key, Cfg) of
                {ok, Full} ->
                    ok = filelib:ensure_dir(Full),
                    ok = file:write_file(Full, Data),
                    {ok, Key};
                Err -> Err
            end;
        {s3, S3Cfg} ->
            s3_put(Key, Data, S3Cfg)
    end.

put_upload(Prefix, #lyn_upload{filename = Fn, data = Data}) ->
    put_upload(Prefix, #lyn_upload{filename = Fn, data = Data}, current_cfg()).
put_upload(Prefix, #lyn_upload{filename = Fn, data = Data}, Cfg) ->
    Rand = hex(crypto:strong_rand_bytes(8)),
    Key = <<(clean_key(Prefix))/binary, "/", Rand/binary, "_", Fn/binary>>,
    ?MODULE:put(Key, Data, Cfg).

get(Key) -> ?MODULE:get(Key, current_cfg()).
get(Key0, Cfg) ->
    Key = clean_key(Key0),
    case storage_driver(Cfg) of
        local ->
            case local_path(Key, Cfg) of
                {ok, Full} -> file:read_file(Full);
                Err -> Err
            end;
        {s3, S3Cfg} -> s3_get(Key, S3Cfg)
    end.

exists(Key) -> exists(Key, current_cfg()).
exists(Key0, Cfg) ->
    Key = clean_key(Key0),
    case storage_driver(Cfg) of
        local ->
            case local_path(Key, Cfg) of {ok, Full} -> filelib:is_regular(Full); _ -> false end;
        {s3, _} -> element(1, ?MODULE:get(Key, Cfg)) =:= ok
    end.

delete(Key) -> delete(Key, current_cfg()).
delete(Key0, Cfg) ->
    Key = clean_key(Key0),
    case storage_driver(Cfg) of
        local ->
            case local_path(Key, Cfg) of
                {ok, Full} -> _ = file:delete(Full), ok;
                Err -> Err
            end;
        {s3, S3Cfg} -> s3_delete(Key, S3Cfg)
    end.

signed_url(Key, TtlSec) -> signed_url(Key, TtlSec, current_cfg()).
signed_url(Key0, TtlSec, Cfg) ->
    Key = clean_key(Key0),
    Exp = erlang:system_time(second) + TtlSec,
    Sig = sign_key(Key, Exp, lyn_config:key_for(Cfg, <<"file-url">>)),
    <<"/_lyn/files/", (encode_key(Key))/binary, "?expires=", (integer_to_binary(Exp))/binary, "&sig=", Sig/binary>>.

verify_signed(Key0, ExpBin, Sig, Cfg) ->
    Key = clean_key(Key0),
    try
        Exp = binary_to_integer(to_bin(ExpBin)),
        Now = erlang:system_time(second),
        case Now =< Exp of
            false -> false;
            true ->
                Expected = sign_key(Key, Exp, lyn_config:key_for(Cfg, <<"file-url">>)),
                lyn_auth:constant_time_eq(Expected, to_bin(Sig))
        end
    catch
        _:_ -> false
    end.

handle_signed_download(Key0, #lyn_req{query = Q}, Cfg) ->
    Exp = maps:get(<<"expires">>, Q, <<>>),
    Sig = maps:get(<<"sig">>, Q, <<>>),
    case verify_signed(Key0, Exp, Sig, Cfg) of
        false ->
            lyn_response:text(<<"Invalid or expired signed URL">>, 403);
        true ->
            case ?MODULE:get(Key0, Cfg) of
                {ok, Bin} ->
                    %% Uploaded files can be anything: only pictures are shown in the page's own window, under
                    %% the type their bytes have; everything else is a download, and no script in it ever runs
                    {Mime, Show} = case lyn_uploaded_file:detect_mime(Bin) of
                        <<"image/", _/binary>> = M -> {M, <<"inline">>};
                        <<"application/pdf">> = M -> {M, <<"attachment">>};
                        _ -> {<<"application/octet-stream">>, <<"attachment">>}
                    end,
                    Name = lyn_uploaded_file:safe_filename(clean_key(Key0)),
                    lyn_response:new(Bin, 200, #{
                        <<"content-type">> => Mime,
                        <<"content-disposition">> => <<Show/binary, "; filename=\"", Name/binary, "\"">>,
                        <<"content-security-policy">> => <<"default-src 'none'; sandbox">>,
                        <<"cache-control">> => <<"private, max-age=60">>
                    });
                {error, _} ->
                    lyn_response:text(<<"File not found">>, 404)
            end
    end.

%% AWS Signature V4 for S3 / Cloudflare R2 / MinIO
s3_put(Key, Data, S3Cfg) ->
    {Url, Hdrs} = s3_prepare(<<"PUT">>, Key, Data, S3Cfg),
    case lyn_outbound:request(put, Url, Hdrs, Data, #{allow_private => true}) of
        {ok, #{status := S}} when S >= 200, S < 300 -> {ok, Key};
        Err -> {error, Err}
    end.

s3_get(Key, S3Cfg) ->
    {Url, Hdrs} = s3_prepare(<<"GET">>, Key, <<>>, S3Cfg),
    case lyn_outbound:request(get, Url, Hdrs, <<>>, #{allow_private => true}) of
        {ok, #{status := 200, body := B}} -> {ok, B};
        Err -> {error, Err}
    end.

s3_delete(Key, S3Cfg) ->
    {Url, Hdrs} = s3_prepare(<<"DELETE">>, Key, <<>>, S3Cfg),
    _ = lyn_outbound:request(delete, Url, Hdrs, <<>>, #{allow_private => true}),
    ok.

s3_prepare(Method, Key, Payload, S3Cfg) ->
    Endpoint = string:trim(to_bin(maps:get(<<"endpoint">>, S3Cfg, <<"https://s3.amazonaws.com">>)), trailing, "/"),
    Bucket = to_bin(maps:get(<<"bucket">>, S3Cfg)),
    Region = to_bin(maps:get(<<"region">>, S3Cfg, <<"us-east-1">>)),
    AccessKey = to_bin(maps:get(<<"access_key">>, S3Cfg)),
    SecretKey = to_bin(maps:get(<<"secret_key">>, S3Cfg)),
    Path = <<"/", Bucket/binary, "/", (encode_key(Key))/binary>>,
    Url = <<Endpoint/binary, Path/binary>>,
    %% The signed host is the one in the Host header, with its port
    #{host := Name} = U = uri_string:parse(Url),
    Host = case U of
        #{port := P} when is_integer(P) -> <<Name/binary, ":", (integer_to_binary(P))/binary>>;
        _ -> Name
    end,
    Hdrs = s3_sigv4_headers(Method, Host, Path, Payload, Region, {AccessKey, SecretKey}),
    {Url, Hdrs}.

s3_sigv4_headers(Method, Host, Path, Payload, Region, {AccessKey, SecretKey}) ->
    {{Y, Mo, D}, {H, Mi, S}} = calendar:universal_time(),
    DateStamp = iolist_to_binary(io_lib:format("~4..0B~2..0B~2..0B", [Y, Mo, D])),
    AmzDate = iolist_to_binary(io_lib:format("~sT~2..0B~2..0B~2..0BZ", [DateStamp, H, Mi, S])),
    PayloadHash = hex(crypto:hash(sha256, Payload)),
    CanonHeaders = <<"host:", Host/binary, "\nx-amz-content-sha256:", PayloadHash/binary, "\nx-amz-date:", AmzDate/binary, "\n">>,
    SignedHeaders = <<"host;x-amz-content-sha256;x-amz-date">>,
    CanonReq = <<Method/binary, "\n", Path/binary, "\n\n", CanonHeaders/binary, "\n", SignedHeaders/binary, "\n", PayloadHash/binary>>,
    Scope = <<DateStamp/binary, "/", Region/binary, "/s3/aws4_request">>,
    StrToSign = <<"AWS4-HMAC-SHA256\n", AmzDate/binary, "\n", Scope/binary, "\n", (hex(crypto:hash(sha256, CanonReq)))/binary>>,
    KDate = crypto:mac(hmac, sha256, <<"AWS4", SecretKey/binary>>, DateStamp),
    KReg = crypto:mac(hmac, sha256, KDate, Region),
    KSvc = crypto:mac(hmac, sha256, KReg, <<"s3">>),
    KSign = crypto:mac(hmac, sha256, KSvc, <<"aws4_request">>),
    Sig = hex(crypto:mac(hmac, sha256, KSign, StrToSign)),
    Auth = <<"AWS4-HMAC-SHA256 Credential=", AccessKey/binary, "/", Scope/binary, ", SignedHeaders=", SignedHeaders/binary, ", Signature=", Sig/binary>>,
    #{
        <<"x-amz-date">> => AmzDate,
        <<"x-amz-content-sha256">> => PayloadHash,
        <<"authorization">> => Auth
    }.

storage_driver(#lyn_config{storage = S}) ->
    case to_bin(maps:get(<<"driver">>, S, <<"local">>)) of
        <<"s3">> -> {s3, S};
        <<"r2">> -> {s3, S};
        <<"minio">> -> {s3, S};
        _ -> local
    end.

%% The file for a key, unless a symlink on the way leads out of the storage folder
local_path(Key, Cfg) ->
    Base = unicode:characters_to_list(lyn_config:resolve_path(Cfg, Cfg#lyn_config.storage_dir)),
    ok = filelib:ensure_path(Base),
    case {lyn_path:real(Base), unicode:characters_to_list(Key)} of
        {{ok, Root}, Rel} when is_list(Rel), Rel =/= "" -> contained(Root, Root, filename:split(Rel));
        _ -> {error, enoent}
    end.

contained(_Root, At, []) -> {ok, At};
contained(Root, At, [Seg | Rest]) ->
    Next = filename:join(At, Seg),
    case file:read_link_info(Next) of
        {error, enoent} -> {ok, filename:join([Next | Rest])};
        {error, _} = Err -> Err;
        {ok, _} ->
            case lyn_path:real(Next) of
                {ok, Real} ->
                    case lists:prefix(Root ++ "/", Real) of
                        true -> contained(Root, Real, Rest);
                        false -> {error, outside_storage}
                    end;
                error -> {error, outside_storage}
            end
    end.

encode_key(Key) ->
    iolist_to_binary(lists:join(<<"/">>, [uri_string:quote(S) || S <- binary:split(Key, <<"/">>, [global])])).

clean_key(Key0) ->
    K = to_bin(Key0),
    Segs = [S || S <- binary:split(K, [<<"/">>, <<"\\">>], [global, trim_all]), S =/= <<".">>, S =/= <<"..">>, binary:match(S, <<0>>) =:= nomatch],
    iolist_to_binary(lists:join(<<"/">>, Segs)).

sign_key(Key, Exp, Secret) ->
    hex(crypto:mac(hmac, sha256, Secret, <<Key/binary, "|", (integer_to_binary(Exp))/binary>>)).

current_cfg() ->
    case lyn_project:current() of
        #{config := Cfg} -> Cfg;
        _ -> #lyn_config{}
    end.

hex(Bin) -> <<<<(hc(X bsr 4)), (hc(X band 15))>> || <<X>> <= Bin>>.
hc(N) when N < 10 -> $0 + N;
hc(N) -> $a + (N - 10).

to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
