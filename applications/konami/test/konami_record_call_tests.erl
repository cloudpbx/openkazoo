-module(konami_record_call_tests).

-include_lib("eunit/include/eunit.hrl").

media_name_test_() ->
    Encoded = fun(Root) -> <<"/tmp/", (kz_amqp_util:encode(Root))/binary, ".mp3">> end,
    [?_assertEqual(<<"/tmp/", Root/binary, ".mp3">>, konami_record_call:media_name(Encoded(Root)))
     || Root <- [<<"3de5a9eefa8ec9ff9583df59b669c373">>
                ,<<"call.recording">>
                ,<<"call recording+1">>
                ,<<"50%_off">>
                ]
    ].

decode_test_() ->
    [?_assertEqual(<<"50%zz">>, konami_record_call:decode(<<"50%zz">>))
    ,?_assertEqual(<<"100%">>, konami_record_call:decode(<<"100%">>))
    ,?_assertEqual(<<"a b/c">>, konami_record_call:decode(<<"a+b%2Fc">>))
    ].

skip_notice_test_() ->
    [?_assertNot(konami_record_call:skip_notice('undefined', 'false'))
    ,?_assertNot(konami_record_call:skip_notice('undefined', 'true'))
    ,?_assertNot(konami_record_call:skip_notice(<<"all_calls">>, 'false'))
    ,?_assertNot(konami_record_call:skip_notice(<<"all_calls">>, 'true'))
    ,?_assert(konami_record_call:skip_notice(<<"off">>, 'false'))
    ,?_assert(konami_record_call:skip_notice(<<"off">>, 'true'))
    ,?_assert(konami_record_call:skip_notice(<<"inbound_only">>, 'false'))
    ,?_assertNot(konami_record_call:skip_notice(<<"inbound_only">>, 'true'))
    ,?_assertNot(konami_record_call:skip_notice(<<"unknown">>, 'false'))
    ].
