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

%% A call as Kazoo builds it from a real route request, with nothing sent to FreeSWITCH.
record_call_test_() ->
    {'foreach'
    ,fun setup/0
    ,fun(_) -> meck:unload() end
    ,[{"a start without the notice starts, counts as announced, and plays nothing"
      ,fun() ->
               handle([{<<"action">>, <<"start">>}, {<<"announce">>, 'false'}], call()),
               ?assertEqual(1, meck:num_calls('kapps_call', 'start_recording', '_')),
               ?assertEqual(1, meck:num_calls('konami_event_listener', 'mark_announced', '_')),
               ?assertEqual([], played())
       end
      }
     ,{"a start with announce true plays the start notice"
      ,fun() ->
               handle([{<<"action">>, <<"start">>}, {<<"announce">>, 'true'}], call()),
               ?assertEqual([<<"recording-start">>], played())
       end
      }
     ,{"a start without the key plays the start notice, as before"
      ,fun() ->
               handle([{<<"action">>, <<"start">>}], call()),
               ?assertEqual(1, meck:num_calls('kapps_call', 'start_recording', '_')),
               ?assertEqual([<<"recording-start">>], played())
       end
      }
     ,{"a stop without the notice stops Kazoo's recording and plays nothing"
      ,fun() ->
               handle([{<<"action">>, <<"stop">>}, {<<"announce">>, 'false'}], recording_call()),
               ?assertEqual(1, meck:num_calls('kapps_call_command', 'stop_record_call', '_')),
               ?assertEqual([], played())
       end
      }
     ,{"a stop without the key plays the stopped notice, as before"
      ,fun() ->
               handle([{<<"action">>, <<"stop">>}], recording_call()),
               ?assertEqual([<<"recording-stop">>], played())
       end
      }
     ,{"an on-demand start without the notice, while Kazoo records, marks the press and plays nothing"
      ,fun() ->
               handle([{<<"action">>, <<"start">>}, {<<"on_demand">>, 'true'}, {<<"announce">>, 'false'}]
                     ,recording_call()
                     ),
               ?assertEqual(1, meck:num_calls('kapps_call_command', 'set', '_')),
               ?assertEqual(0, meck:num_calls('kapps_call', 'start_recording', '_')),
               ?assertEqual(1, meck:num_calls('konami_event_listener', 'mark_announced', '_')),
               ?assertEqual([], played())
       end
      }
     ,{"an on-demand stop without the notice marks the press and plays nothing"
      ,fun() ->
               handle([{<<"action">>, <<"stop">>}, {<<"on_demand">>, 'true'}, {<<"announce">>, 'false'}]
                     ,recording_call()
                     ),
               ?assertEqual(1, meck:num_calls('kapps_call_command', 'set', '_')),
               ?assertEqual([], played())
       end
      }
     ]
    }.

setup() ->
    meck:new('konami_event_listener', ['non_strict']),
    meck:expect('konami_event_listener', 'fsms_for_callid', fun(_CallId) -> [] end),
    meck:expect('konami_event_listener', 'mark_announced', fun(_CallId) -> 'ok' end),
    meck:new('kz_media_util', ['passthrough']),
    meck:expect('kz_media_util', 'get_prompt', fun(PromptId, _Language, _AccountId) -> PromptId end),
    meck:new('kapps_call_command', ['passthrough']),
    meck:expect('kapps_call_command', 'play_command'
               ,fun(Media, _Terminators, _Leg, _Call) -> kz_json:from_list([{<<"Media-Name">>, Media}]) end
               ),
    meck:expect('kapps_call_command', 'send_command', fun(_Command, _Call) -> 'ok' end),
    meck:expect('kapps_call_command', 'stop_record_call', fun(_Props, _Call) -> 'ok' end),
    meck:expect('kapps_call_command', 'set', fun(_Channel, _Call, _Call2) -> 'ok' end),
    meck:new('kapps_call', ['passthrough']),
    meck:expect('kapps_call', 'start_recording', fun(_Data, Call) -> Call end).

handle(Props, Call) ->
    konami_record_call:handle(kz_json:from_list(Props), Call).

call() ->
    {'ok', RouteReq} = kz_json:fixture('kazoo_call', "fixtures/route_req/inbound-onnet-callflow.json"),
    kapps_call:from_route_req(RouteReq).

%% Kazoo's own auto-recording on the leg, as konami tracks it.
recording_call() ->
    Call = call(),
    Running = [{kapps_call:call_id_direct(Call), <<"/tmp/auto-recording.mp3">>}],
    kapps_call:kvs_store(<<"konami_call_recordings">>, Running, Call).

played() ->
    [kz_json:get_ne_binary_value(<<"Media-Name">>, Command)
     || {_Pid, {'kapps_call_command', 'send_command', [Command, _Call]}, _Result}
            <- meck:history('kapps_call_command')
    ].
