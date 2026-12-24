-module(lyn_uploaded_file).

-include("lyn.hrl").

-export([
    new/4,
    validate/2,
    save_to/2,
    detect_mime/1,
    safe_filename/1
]).

new(Field, Filename, ContentType, Data) when is_binary(Data) ->
    #lyn_upload{
        field = to_bin(Field),
        filename = safe_filename(to_bin(Filename)),
        content_type = to_bin(ContentType),
        size = byte_size(Data),
        data = Data
    }.

validate(#lyn_upload{size = Size, filename = Name, content_type = CT, data = Data}, Opts) ->
    Checks = [
        fun() ->
            case maps:get(max_bytes, Opts, undefined) of
                undefined -> ok;
                Max when Size > Max -> {error, <<"File exceeds maximum allowed size">>};
                _ -> ok
            end
        end,
        fun() ->
            case maps:get(extensions, Opts, undefined) of
                undefined -> ok;
                Exts ->
                    Ext = string:lowercase(string:trim(to_bin(filename:extension(binary_to_list(Name))), leading, ".")),
                    Allowed = [string:lowercase(string:trim(to_bin(E), leading, ".")) || E <- Exts],
                    case lists:member(Ext, Allowed) of
                        true -> ok;
                        false -> {error, <<"File extension not allowed">>}
                    end
            end
        end,
        fun() ->
            case maps:get(mimes, Opts, undefined) of
                undefined -> ok;
                Mimes ->
                    Allowed = [string:lowercase(to_bin(M)) || M <- Mimes],
                    Declared = string:lowercase(hd(binary:split(CT, <<";">>))),
                    Detected = detect_mime(Data),
                    case lists:member(Declared, Allowed) andalso (Detected =:= unknown orelse lists:member(Detected, Allowed)) of
                        true -> ok;
                        false -> {error, <<"File MIME type not allowed or does not match content">>}
                    end
            end
        end
    ],
    run_checks(Checks).

run_checks([]) -> ok;
run_checks([F | Rest]) ->
    case F() of
        ok -> run_checks(Rest);
        Err -> Err
    end.

save_to(#lyn_upload{data = Data}, DestPath) ->
    Dest = unicode:characters_to_list(to_bin(DestPath)),
    ok = filelib:ensure_dir(Dest),
    file:write_file(Dest, Data).

%% Magic-byte content sniffing (H-16 upload integrity)
detect_mime(<<16#89, "PNG\r\n", 16#1A, "\n", _/binary>>) -> <<"image/png">>;
detect_mime(<<16#FF, 16#D8, 16#FF, _/binary>>) -> <<"image/jpeg">>;
detect_mime(<<"GIF87a", _/binary>>) -> <<"image/gif">>;
detect_mime(<<"GIF89a", _/binary>>) -> <<"image/gif">>;
detect_mime(<<"RIFF", _:32, "WEBP", _/binary>>) -> <<"image/webp">>;
detect_mime(<<"%PDF-", _/binary>>) -> <<"application/pdf">>;
detect_mime(<<"PK", 3, 4, _/binary>>) -> <<"application/zip">>;
detect_mime(<<16#1F, 16#8B, _/binary>>) -> <<"application/gzip">>;
detect_mime(Bin) when byte_size(Bin) > 0 ->
    case is_plain_text(binary:part(Bin, 0, min(512, byte_size(Bin)))) of
        true -> <<"text/plain">>;
        false -> unknown
    end;
detect_mime(_) ->
    unknown.

is_plain_text(Bin) ->
    binary:match(Bin, <<0>>) =:= nomatch.

safe_filename(Name) ->
    Base = lists:last([<<>> | binary:split(Name, [<<"/">>, <<"\\">>], [global])]),
    Clean = re:replace(Base, <<"[^A-Za-z0-9._\\-]">>, <<"_">>, [global, {return, binary}]),
    case Clean of
        <<>> -> <<"upload.bin">>;
        <<".", _/binary>> -> <<"f", Clean/binary>>;
        _ when byte_size(Clean) > 200 -> binary:part(Clean, byte_size(Clean) - 200, 200);
        _ -> Clean
    end.

to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
