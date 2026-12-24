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

is_announced_test_() ->
    Call = kapps_call:new(),
    [?_assertNot(konami_record_call:is_announced(Call))
    ,?_assert(konami_record_call:is_announced(kapps_call:set_custom_channel_vars([{<<"Recording-Announced">>, <<"true">>}], Call)))
    ].

is_announced_event_test_() ->
    Event = fun(CCVs) -> kz_json:from_list([{<<"Custom-Channel-Vars">>, kz_json:from_list(CCVs)}]) end,
    [?_assert(konami_record_call:is_announced_event(Event([{<<"Recording-Announced">>, <<"true">>}])))
    ,?_assertNot(konami_record_call:is_announced_event(Event([])))
    ,?_assertNot(konami_record_call:is_announced_event(kz_json:new()))
    ].

claim_announcement_test_() ->
    {'setup'
    ,fun() -> ets:new('konami_announced', ['named_table', 'public', 'set']) end
    ,fun ets:delete/1
    ,fun(_) ->
             [?_assert(konami_event_listener:claim_announcement([<<"A">>, <<"B">>, 'undefined']))
             ,?_assertNot(konami_event_listener:claim_announcement([<<"B">>, <<"C">>]))
             ,?_assert(konami_event_listener:claim_announcement([<<"C">>]))
             ,?_assertEqual('ok', konami_event_listener:mark_announced([<<"D">>, 'undefined']))
             ,?_assertNot(konami_event_listener:claim_announcement([<<"D">>]))
             ,?_assertNot(konami_event_listener:release_announcement([<<"A">>, <<"B">>, 'undefined']))
             ,?_assert(konami_event_listener:claim_announcement([<<"A">>, <<"B">>]))
             ]
     end
    }.
