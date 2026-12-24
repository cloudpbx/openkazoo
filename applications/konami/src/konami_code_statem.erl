%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2014-2022, 2600Hz
%%% @doc
%%% @author James Aimonetti
%%% @author Daniel Finke
%%% @end
%%%-----------------------------------------------------------------------------
-module(konami_code_statem).

-behaviour(gen_statem).

%% API
-export([start/2
        ,event/4
        ,transfer_to/2
        ,recording_announced/1
        ]).

%% gen_statem callbacks
-export([init/1
        ,callback_mode/0

        ,unarmed/3
        ,armed/3
        ,handing_over/3

        ,terminate/3
        ,code_change/4
        ]).

-export([format_status/1]).

-include("konami.hrl").

-type listen_on() :: 'a' | 'b' | 'ab'.

-record(state, {numbers :: kz_term:api_object()
               ,patterns :: kz_term:api_object()
               ,binding_digit = konami_config:binding_digit() :: kz_term:ne_binary()
               ,digit_timeout = konami_config:timeout() :: pos_integer()
               ,call :: kapps_call:call() | 'undefined'

               ,listen_on = 'a' :: listen_on()

               ,a_digit_timeout_ref :: kz_term:api_reference()
               ,a_collected_dtmf = <<>> :: binary()
               ,a_leg_armed = 'false' :: boolean()

               ,b_digit_timeout_ref :: kz_term:api_reference()
               ,b_collected_dtmf = <<>> :: binary()
               ,b_endpoint_id :: kz_term:api_binary()
               ,b_leg_armed = 'false' :: boolean()
               ,answered_elsewhere = [] :: kz_term:ne_binaries()
               ,bridged_to :: kz_term:api_binary()

               ,call_id :: kz_term:api_ne_binary()
               ,other_leg :: kz_term:api_binary()
               ,started_at = erlang:monotonic_time() :: integer()
               ,metaflows = [] :: [pid()]
               ,successor :: pid() | 'undefined'

               ,announce_on_answer = 'false' :: boolean()
               ,announced = 'false' :: boolean()
               ,callee_endpoint :: kz_term:api_binary()
               ,callee_announces = 'false' :: boolean()
               ,callee_recorded = [] :: kz_term:ne_binaries()
               ,notice_timer :: {reference(), kz_term:ne_binary()} | 'undefined'
               }).
-type recording_ref() :: {kz_term:ne_binary(), pid()}.
-type state() :: #state{}.

%% How long a caller's phone waits for the callee's phone to start recording, and so announce it.
-define(CALLEE_NOTICE_WAIT_MS, 3 * ?MILLISECONDS_IN_SECOND).

-define(WSD_ID, ?WSD_ENABLED
        andalso {'file', get('callid')}
       ).

-define(WSD_EVT(Fr, T, E), ?WSD_ENABLED
        andalso webseq:evt(?WSD_ID, Fr, T, <<(kz_term:to_binary(?LINE))/binary, "-", E/binary>>)
       ).

-define(WSD_NOTE(W, D, N), ?WSD_ENABLED
        andalso webseq:note(?WSD_ID, W, D, <<(kz_term:to_binary(?LINE))/binary, "-", N/binary>>)
       ).

-define(WSD_TITLE(T), ?WSD_ENABLED
        andalso webseq:title(?WSD_ID, [T, " in ", kz_term:to_binary(self())])
       ).
-define(WSD_START(), ?WSD_ENABLED
        andalso webseq:start(?WSD_ID)
       ).

-define(WSD_STOP(), ?WSD_ENABLED
        andalso webseq:stop(?WSD_ID)
       ).

%%%=============================================================================
%%% API
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec start(kapps_call:call(), kz_json:object()) -> any().
start(Call, JObj) ->
    gen_statem:start_link(?MODULE, {Call, JObj}, []).

-spec event(pid(), kz_term:ne_binary(), kz_term:ne_binary(), kz_json:object()) -> 'ok'.
event(ServerRef, CallId, <<"DTMF">>, JObj) ->
    gen_statem:cast(ServerRef, {'dtmf'
                               ,CallId
                               ,kz_call_event:dtmf_digit(JObj)
                               });
event(ServerRef, CallId, Event, JObj) ->
    gen_statem:cast(ServerRef, ?EVENT(CallId, Event, JObj)).

-spec transfer_to(kapps_call:call(), 'a' | 'b') -> 'ok'.
transfer_to(Call, Leg) ->
    gen_statem:cast(kapps_call:kvs_fetch(?MODULE, Call)
                   ,{'transfer_to', Call, Leg}
                   ).

%%%=============================================================================
%%% gen_statem callbacks
%%%=============================================================================

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec init({kapps_call:call(), kz_json:object()}) -> {'ok', 'unarmed', state(), [{'next_event', 'internal', 'take_over'}]}.
init({Call, JObj}) ->
    ListenOn = listen_on(Call, JObj),
    AuthorizingId = kapps_call:authorizing_id(Call),

    kapps_call:put_callid(Call),

    maybe_add_call_event_bindings(Call, ListenOn),
    _ = kz_json:is_true(<<"Announce-On-Answer">>, JObj)
        andalso konami_event_listener:add_notice_binding(kapps_call:call_id_direct(Call)),

    lager:debug("starting Konami statem, listening on '~s'", [ListenOn]),

    BEndpointId = b_endpoint_id(JObj, ListenOn, AuthorizingId),

    lager:debug("a endpoint: ~s b endpoint: ~s", [AuthorizingId, BEndpointId]),

    ?WSD_START(),
    ?WSD_TITLE(["FSM: ", kapps_call:call_id(Call), " listen on: ", kz_term:to_list(ListenOn)]),

    {'ok', 'unarmed', #state{numbers=numbers(Call, JObj)
                            ,patterns=patterns(Call, JObj)
                            ,binding_digit=binding_digit(Call, JObj)
                            ,digit_timeout=digit_timeout(Call, JObj)

                            ,listen_on=ListenOn

                            ,call=kapps_call:clear_helpers(
                                    kapps_call:kvs_store(?MODULE, self(), Call)
                                   )
                            ,call_id=kapps_call:call_id_direct(Call)

                            ,b_endpoint_id=BEndpointId
                            ,announce_on_answer=kz_json:is_true(<<"Announce-On-Answer">>, JObj)
                            }
    ,[{'next_event', 'internal', 'take_over'}]
    }.

%% A phone that can't play the recording notice itself (a deskphone) has `announce_on_answer` in its
%% metaflows: the first recording on its own leg is announced to both people, once per call. Whoever
%% announces (this statem, another phone's on the call, or a start konami runs) tells the call's
%% statems first, and marks the call's legs, which a transfer carries to the next phone.
%%
%% The two phones of a call between colleagues can be watched from different nodes, which can't see
%% each other's claims, so the caller's phone leaves the notice to a callee's phone that announces.
%% It waits for that notice, from a statem here or the mark on its leg, and announces if none comes.
-spec maybe_announce_recording(state(), kz_term:ne_binary(), kz_json:object()) -> state().
maybe_announce_recording(State, CallId, Evt) ->
    AuthorizingId = kz_call_event:authorizing_id(Evt),
    case is_own_leg(State, CallId, AuthorizingId) of
        'false' -> other_leg_recording(State, CallId, AuthorizingId);
        'true' when State#state.listen_on =:= 'a'
                    andalso State#state.callee_announces ->
            lager:debug("recording started on this phone's leg ~s, waiting for the callee's phone to announce it", [CallId]),
            arm_notice_timer(State, CallId);
        'true' -> announce_own_recording(State, CallId)
    end.

-spec other_leg_recording(state(), kz_term:ne_binary(), kz_term:api_binary()) -> state().
other_leg_recording(#state{listen_on='a', call=Call, callee_recorded=Recorded}=State, CallId, AuthorizingId)
  when is_binary(AuthorizingId) ->
    case AuthorizingId =:= kapps_call:authorizing_id(Call) of
        'true' -> State;
        'false' ->
            lager:debug("recording started on ~s for endpoint ~s", [CallId, AuthorizingId]),
            maybe_extend_notice_wait(State#state{callee_recorded=lists:usort([AuthorizingId | Recorded])})
    end;
other_leg_recording(State, CallId, _AuthorizingId) ->
    lager:debug("recording started on ~s, not this phone's leg", [CallId]),
    State.

-spec note_callee(state(), kz_term:api_binary()) -> state().
note_callee(#state{listen_on='a', announce_on_answer='true', call=Call}=State, EndpointId)
  when is_binary(EndpointId) ->
    Announces = EndpointId =/= kapps_call:authorizing_id(Call)
        andalso endpoint_announces(EndpointId, Call),
    lager:debug("callee endpoint ~s answered, announces: ~s", [EndpointId, Announces]),
    maybe_extend_notice_wait(State#state{callee_endpoint=EndpointId, callee_announces=Announces});
note_callee(State, _EndpointId) ->
    State.

-spec callee_announcing(state()) -> boolean().
callee_announcing(#state{callee_announces=Announces, callee_endpoint=EndpointId, callee_recorded=Recorded}) ->
    Announces
        andalso lists:member(EndpointId, Recorded).

%% Once the callee's phone starts recording, its notice gets a full wait to arrive.
-spec maybe_extend_notice_wait(state()) -> state().
maybe_extend_notice_wait(#state{notice_timer={_Ref, Leg}}=State) ->
    case callee_announcing(State) of
        'true' ->
            lager:debug("the callee's phone started recording, waiting for its notice"),
            arm_notice_timer(State, Leg);
        'false' -> State
    end;
maybe_extend_notice_wait(State) ->
    State.

-spec arm_notice_timer(state(), kz_term:ne_binary()) -> state().
arm_notice_timer(State, Leg) ->
    State1 = cancel_notice_timer(State),
    State1#state{notice_timer={erlang:start_timer(?CALLEE_NOTICE_WAIT_MS, self(), 'callee_notice'), Leg}}.

-spec cancel_notice_timer(state()) -> state().
cancel_notice_timer(#state{notice_timer='undefined'}=State) ->
    State;
cancel_notice_timer(#state{notice_timer={Ref, _Leg}}=State) ->
    _ = erlang:cancel_timer(Ref),
    State#state{notice_timer='undefined'}.

-spec callee_notice_timeout(reference(), atom(), state()) -> gen_statem:event_handler_result(atom()).
callee_notice_timeout(Ref, StateName, #state{notice_timer={Ref, Leg}}=State) ->
    State1 = State#state{notice_timer='undefined'},
    case State1#state.announced of
        'true' -> {'next_state', StateName, State1};
        'false' ->
            lager:debug("no notice from the callee's phone, so this phone announces it"),
            {'next_state', StateName, announce_own_recording(State1, Leg)}
    end;
callee_notice_timeout(_Ref, StateName, State) ->
    {'next_state', StateName, State}.

-spec maybe_seen_notice(state(), kz_json:object()) -> state().
maybe_seen_notice(#state{announced='false'}=State, Evt) ->
    case konami_record_call:is_announced_event(Evt) of
        'true' ->
            lager:debug("the call's notice played on ~s", [kz_call_event:call_id(Evt)]),
            notice_played(State);
        'false' -> State
    end;
maybe_seen_notice(State, _Evt) ->
    State.

-spec notice_played(state()) -> state().
notice_played(State) ->
    (cancel_notice_timer(State))#state{announced='true'}.

-spec announce_own_recording(state(), kz_term:ne_binary()) -> state().
announce_own_recording(#state{call=Call}=State, CallId) ->
    Legs = announce_legs(State, CallId),
    case konami_record_call:is_announced(Call) of
        'true' ->
            lager:debug("recording started on this phone's leg ~s, the call's notice already played", [CallId]),
            konami_event_listener:mark_announced(Legs);
        'false' ->
            _ = konami_event_listener:claim_announcement(Legs)
                andalso announce_recording(Call, CallId, Legs)
    end,
    notice_played(State).

-spec announce_legs(state(), kz_term:ne_binary()) -> kz_term:api_binaries().
announce_legs(#state{call_id=CallId, other_leg=OtherLeg}, Leg) ->
    [CallId, OtherLeg, Leg].

%% A notice the account skips leaves the legs unmarked, so a later phone on the call still decides.
-spec announce_recording(kapps_call:call(), kz_term:ne_binary(), kz_term:api_binaries()) -> boolean().
announce_recording(Call, CallId, Legs) ->
    lager:debug("recording started on this phone's leg ~s, announcing it", [CallId]),
    konami_record_call:announce_start(Call)
        orelse konami_event_listener:release_announcement(Legs).

-spec is_own_leg(state(), kz_term:ne_binary(), kz_term:api_binary()) -> boolean().
is_own_leg(#state{listen_on='a', call_id=CallId}, CallId, _AuthorizingId) -> 'true';
is_own_leg(#state{listen_on='b', other_leg=OtherLeg}, OtherLeg, _AuthorizingId) -> 'true';
is_own_leg(#state{listen_on='b', other_leg='undefined', b_endpoint_id=EndpointId}, _CallId, EndpointId)
  when is_binary(EndpointId) -> 'true';
is_own_leg(#state{listen_on='ab', b_endpoint_id='undefined', call_id=CallId}, CallId, _AuthorizingId) -> 'true';
is_own_leg(#state{listen_on='ab', other_leg=OtherLeg, b_endpoint_id=EndpointId}, OtherLeg, _AuthorizingId)
  when is_binary(EndpointId) -> 'true';
is_own_leg(#state{listen_on='ab', other_leg='undefined', b_endpoint_id=EndpointId}, _CallId, EndpointId)
  when is_binary(EndpointId) -> 'true';
is_own_leg(_State, _CallId, _AuthorizingId) -> 'false'.

-spec recording_announced(pid()) -> 'ok'.
recording_announced(FSM) ->
    gen_statem:cast(FSM, 'recording_announced').

-spec callback_mode() -> 'state_functions'.
callback_mode() ->
    'state_functions'.

-spec unarmed(gen_statem:event_type(), any(), state()) -> gen_statem:event_handler_result(atom()).
unarmed('internal', 'take_over', State) ->
    ask_older_to_hand_over(State),
    {'next_state', 'unarmed', State};
unarmed('cast', {'dtmf', CallId, BindingDigit}, #state{call_id=CallId
                                                      ,listen_on='a'
                                                      ,binding_digit=BindingDigit
                                                      }=State) ->
    lager:debug("recv binding digit ~s, arming a-leg", [BindingDigit]),
    ?WSD_NOTE(CallId, 'right', <<"arming">>),
    {'next_state', 'armed', arm_aleg(State)};
unarmed('cast', {'dtmf', CallId, BindingDigit}, #state{call_id=CallId
                                                      ,listen_on='ab'
                                                      ,binding_digit=BindingDigit
                                                      }=State) ->
    lager:debug("recv binding digit ~s, arming a leg", [BindingDigit]),
    ?WSD_NOTE(CallId, 'right', <<"arming">>),
    {'next_state', 'armed', arm_aleg(State)};

unarmed('cast', {'dtmf', CallId, BindingDigit}, #state{other_leg=CallId
                                                      ,listen_on='ab'
                                                      ,binding_digit=BindingDigit
                                                      }=State) ->
    lager:debug("recv binding digit '~s', arming b leg ~s", [BindingDigit, CallId]),
    ?WSD_NOTE(CallId, 'right', <<"arming">>),
    {'next_state', 'armed', arm_bleg(State)};
unarmed('cast', {'dtmf', CallId, BindingDigit}, #state{other_leg=CallId
                                                      ,listen_on='b'
                                                      ,binding_digit=BindingDigit
                                                      }=State) ->
    lager:debug("recv binding digit '~s', arming b leg ~s", [BindingDigit, CallId]),
    ?WSD_NOTE(CallId, 'right', <<"arming">>),
    {'next_state', 'armed', arm_bleg(State)};

unarmed('cast', {'dtmf', _CallId, _DTMF}, #state{call_id=_Id
                                                ,other_leg=_Oleg
                                                ,listen_on=_ListenOn
                                                }=State) ->
    lager:debug("ignoring dtmf '~s' from ~s while unarmed", [_DTMF, _CallId]),
    lager:debug("call id '~s' other_leg '~s' listen_on '~s'", [_Id, _Oleg, _ListenOn]),
    {'next_state', 'unarmed', State};
unarmed('cast', Evt, State) ->
    handle_event(Evt, ?FUNCTION_NAME, State);
unarmed('info', {'timeout', Ref, 'callee_notice'}, State) ->
    callee_notice_timeout(Ref, ?FUNCTION_NAME, State);
unarmed('info', _, State) ->
    {'next_state', ?FUNCTION_NAME, State}.

-spec armed(gen_statem:event_type(), any(), state()) -> gen_statem:event_handler_result(atom()).
armed('cast', {'dtmf', CallId, DTMF}, #state{call_id=CallId
                                            ,a_leg_armed='true'
                                            }=State) ->
    {'next_state', 'armed', add_aleg_dtmf(State, DTMF)};
armed('cast', {'dtmf', CallId, DTMF}, #state{other_leg=CallId
                                            ,b_leg_armed='true'
                                            }=State) ->
    {'next_state', 'armed', add_bleg_dtmf(State, DTMF)};
armed('cast', Evt, State) ->
    handle_event(Evt, ?FUNCTION_NAME, State);
armed('info', {'timeout', Ref, 'callee_notice'}, State) ->
    callee_notice_timeout(Ref, ?FUNCTION_NAME, State);
armed('info', {'timeout', Ref, 'digit_timeout'}, #state{a_digit_timeout_ref = Ref
                                                       ,call_id=_CallId
                                                       }=State) ->
    lager:debug("disarming 'a' leg"),
    State1 = maybe_handle_aleg_code(State),
    ?WSD_NOTE(_CallId, 'right', <<"disarming">>),
    {'next_state', 'unarmed', disarm_state(State1), 'hibernate'};
armed('info', {'timeout', Ref, 'digit_timeout'}, #state{b_digit_timeout_ref = Ref
                                                       ,other_leg=_OtherLeg
                                                       }=State) ->
    lager:debug("disarming 'b' leg"),
    State1 = maybe_handle_bleg_code(State),
    ?WSD_NOTE(_OtherLeg, 'right', <<"disarming">>),
    {'next_state', 'unarmed', disarm_state(State1), 'hibernate'};
%% The other leg's events (bound for its recordings), and a stale digit timeout.
armed('info', _, _State) ->
    'keep_state_and_data'.

%% Handed over but metaflows it started are still running: forward their recordings and new
%% metaflow requests to the successor, act on nothing else, and stop once they're all done.
-spec handing_over(gen_statem:event_type(), any(), state()) -> gen_statem:event_handler_result(atom()).
handing_over('cast', {'recordings', Metaflow, Added, Removed}, #state{successor=Successor
                                                                     ,metaflows=Metaflows
                                                                     }=State) ->
    gen_statem:cast(Successor, {'recordings', 'undefined', Added, Removed}),
    finish_hand_over(State#state{metaflows=lists:delete(Metaflow, Metaflows)});
handing_over('cast', ?EVENT(_CallId, <<"metaflow_exe">>, _Metaflow)=Evt, #state{successor=Successor}) ->
    gen_statem:cast(Successor, Evt),
    'keep_state_and_data';
handing_over('cast', ?EVENT(CallId, <<"CHANNEL_DESTROY">>, _Evt), #state{call_id=CallId}) ->
    {'stop', 'normal'};
handing_over(_EventType, _Event, _State) ->
    'keep_state_and_data'.

-spec handle_event(any(), atom(), state()) -> gen_statem:event_handler_result(atom()).
handle_event(?EVENT(CallId, <<"metaflow_exe">>, Metaflow), StateName, #state{call=Call}=State) ->
    Pid = exec_metaflow(Metaflow, Call),
    lager:debug("recv metaflow exe request for ~s, processing in ~p", [CallId, Pid]),
    {'next_state', StateName, track_metaflow(Pid, State)};
handle_event({'recordings', Metaflow, Added, Removed}, StateName, #state{call=Call
                                                                        ,metaflows=Metaflows
                                                                        }=State) ->
    {'next_state', StateName, State#state{call=merge_recordings(Added, Removed, Call)
                                         ,metaflows=lists:delete(Metaflow, Metaflows)
                                         }};
handle_event({'hand_over', Newer, ControlQueue, StartedAt, CallId, ListenOn}, _StateName, State) ->
    maybe_hand_over(Newer, ControlQueue, StartedAt, CallId, ListenOn, State);
handle_event('recording_announced', StateName, State) ->
    {'next_state', StateName, notice_played(State)};
handle_event('notice_pending', StateName, #state{announced='false', call_id=CallId}=State)
  when is_binary(CallId) ->
    lager:debug("took over a notice still pending on ~s", [CallId]),
    {'next_state', StateName, arm_notice_timer(State, CallId)};
handle_event(?EVENT(_CallId, <<"CHANNEL_EXECUTE">>, Evt), StateName, State) ->
    {'next_state', StateName, maybe_seen_notice(State, Evt)};
handle_event(?EVENT(_CallId, <<"CHANNEL_ANSWER">>, Evt)
            ,StateName
            ,State
            ) ->
    {'next_state', StateName, handle_channel_answer(State, kz_call_event:call_id(Evt), Evt)};
handle_event(?EVENT(CallId, <<"RECORD_START">>, Evt)
            ,StateName
            ,#state{announce_on_answer='true', announced='false'}=State
            ) ->
    {'next_state', StateName, maybe_announce_recording(State, CallId, Evt)};
handle_event(?EVENT(CallId, <<"CHANNEL_BRIDGE">>, Evt)
            ,StateName
            ,#state{call_id=CallId}=State
            ) ->
    {'next_state', StateName, handle_channel_bridge(State, CallId, kz_call_event:other_leg_call_id(Evt))};
handle_event(?EVENT(OtherLeg, <<"CHANNEL_BRIDGE">>, Evt)
            ,StateName
            ,#state{other_leg=OtherLeg}=State
            ) ->
    {'next_state', StateName, handle_channel_bridge(State, kz_call_event:other_leg_call_id(Evt), OtherLeg)};
handle_event(?EVENT(CallId, <<"CHANNEL_DESTROY">>, _Evt)
            ,StateName
            ,#state{call_id=CallId}=State
            ) ->
    {'next_state', StateName, handle_channel_destroy(State, CallId)};
handle_event(?EVENT(OtherLeg, <<"CHANNEL_DESTROY">>, _Evt)
            ,StateName
            ,#state{other_leg=OtherLeg}=State
            ) ->
    {'next_state', StateName, handle_channel_destroy(State, OtherLeg)};
%% A leg the a-leg creates (a callee's phone) can start recording on its answer, before konami sees
%% that answer or the bridge, so each one is watched from its creation until it ends.
handle_event(?EVENT(CallId, <<"LEG_CREATED">>, Evt)
            ,StateName
            ,#state{call_id=CallId}=State
            ) ->
    maybe_add_call_event_bindings(kz_call_event:other_leg_call_id(Evt)),
    {'next_state', StateName, State};
handle_event(?EVENT(Leg, <<"CHANNEL_DESTROY">>, _Evt)
            ,StateName
            ,State
            ) ->
    konami_event_listener:rm_call_binding(Leg),
    {'next_state', StateName, State};
handle_event(?EVENT(_UUID, _EventName, _Evt)
            ,StateName
            ,#state{call_id=_CallId
                   ,other_leg=_OtherLeg
                   ,listen_on=_LO
                   }=State
            ) ->
    lager:debug("unhandled event ~s for ~s (~s)"
               ,[_EventName, _UUID, kz_call_event:other_leg_call_id(_Evt)]
               ),
    lager:debug("listen_on: '~s' call id: '~s' other leg: '~s'", [_LO, _CallId, _OtherLeg]),
    {'next_state', StateName, State};
handle_event(_Event
            ,StateName
            ,#state{call_id=_CallId
                   ,other_leg=_OtherLeg
                   ,listen_on=_LO
                   }=State
            ) ->
    lager:debug("unhandled event in ~s: ~p", [StateName, _Event]),
    lager:debug("listen_on: '~s' call id: '~s' other leg: '~s'", [_LO, _CallId, _OtherLeg]),
    {'next_state', StateName, State}.

-spec terminate(any(), atom(), state()) -> 'ok'.
terminate(_Reason, _StateName, #state{call_id=CallId
                                     ,other_leg=OtherLeg
                                     }) ->
    konami_event_listener:rm_call_binding(CallId),
    konami_event_listener:rm_call_binding(OtherLeg),
    konami_event_listener:rm_call_binding(OtherLeg, ?RECORDING_EVENTS),
    konami_event_listener:rm_call_binding(CallId, ?RECORDING_EVENTS),
    konami_event_listener:rm_konami_binding(CallId),
    konami_event_listener:rm_konami_binding(OtherLeg),
    ?WSD_STOP(),
    lager:debug("statem terminating while in ~s: ~p", [_StateName, _Reason]).

-spec code_change(any(), atom(), state(), any()) -> {ok, atom(), state()}.
code_change(_OldVsn, StateName, State, _Extra) ->
    {'ok', StateName, State}.

-spec format_status(map()) -> map().
format_status(#{state := #state{call_id=CallId
                               ,other_leg=OtherLeg
                               }} = Status) ->
    Status#{data=> [{"StateData", {CallId, OtherLeg}}]}.

%%%=============================================================================
%%% Internal functions
%%%=============================================================================

%% A transfer gives the leg a new control queue and starts a new statem for it. Requests go to the
%% oldest statem for the call, whose commands would go to the dead queue, so the older one hands its
%% recordings over and stops. Statems of one callflow (a callee's devices) share a control queue,
%% so they leave each other alone. Casts, so two statems asking each other at once can't block.
-spec ask_older_to_hand_over(state()) -> 'ok'.
ask_older_to_hand_over(#state{call_id=CallId, listen_on=ListenOn, call=Call, started_at=StartedAt}) ->
    Request = {'hand_over', self(), kapps_call:control_queue_direct(Call), StartedAt, CallId, ListenOn},
    lists:foreach(fun(FSM) -> gen_statem:cast(FSM, Request) end
                 ,[FSM || FSM <- konami_event_listener:fsms_for_callid(CallId), FSM =/= self()]
                 ).

-spec maybe_hand_over(pid(), kz_term:api_binary(), integer(), kz_term:ne_binary(), listen_on(), state()) ->
          gen_statem:event_handler_result(atom()).
maybe_hand_over(Newer, <<_/binary>> = ControlQueue, StartedAt, CallId, ListenOn
               ,#state{call_id=CallId, listen_on=ListenOn, call=Call, started_at=Started}=State
               ) when StartedAt > Started ->
    case kapps_call:control_queue_direct(Call) of
        ControlQueue -> 'keep_state_and_data';
        _Moved ->
            lager:debug("leg ~s moved to a newer statem, handing over", [CallId]),
            gen_statem:cast(Newer, {'recordings', 'undefined', recordings(Call), []}),
            _ = State#state.announced
                andalso recording_announced(Newer),
            _ = not State#state.announced
                andalso State#state.notice_timer =/= 'undefined'
                andalso gen_statem:cast(Newer, 'notice_pending'),
            finish_hand_over(disarm_state(cancel_notice_timer(State#state{successor=Newer})))
    end;
maybe_hand_over(_Newer, _ControlQueue, _StartedAt, _CallId, _ListenOn, _State) ->
    'keep_state_and_data'.

-spec finish_hand_over(state()) -> gen_statem:event_handler_result(atom()).
finish_hand_over(#state{metaflows=[]}) ->
    {'stop', 'normal'};
finish_hand_over(#state{metaflows=Metaflows}=State) ->
    lager:debug("waiting on ~p metaflows before stopping", [length(Metaflows)]),
    {'next_state', 'handing_over', State}.

-spec track_metaflow(pid(), state()) -> state().
track_metaflow(Pid, #state{metaflows=Metaflows}=State) ->
    State#state{metaflows=[Pid | Metaflows]}.

-spec recordings(kapps_call:call()) -> [recording_ref()].
recordings(Call) ->
    queue:to_list(kapps_call:get_recordings(Call)).

%% Metaflows run on copies of the call and can overlap, so each reports the recorders it added and
%% removed rather than a snapshot, and recorders the statem already tracks aren't added twice.
-spec merge_recordings([recording_ref()], [recording_ref()], kapps_call:call()) -> kapps_call:call().
merge_recordings(Added, Removed, Call) ->
    Kept = recordings(Call) -- Removed,
    kapps_call:set_recordings(queue:from_list(Kept ++ (Added -- Kept)), Call).

%%------------------------------------------------------------------------------
%% @doc
%% @end
%%------------------------------------------------------------------------------
-spec binding_digit(kapps_call:call(), kz_json:object()) -> kz_term:ne_binary().
binding_digit(Call, JObj) ->
    case kz_json:get_value(<<"Binding-Digit">>, JObj) of
        'undefined' ->
            konami_config:binding_digit(kapps_call:account_id(Call));
        BindingDigit ->
            lager:debug("using custom binding digit '~s'", [BindingDigit]),
            BindingDigit
    end.

-spec numbers(kapps_call:call(), kz_json:object()) -> kz_json:object().
numbers(Call, JObj) ->
    case kz_json:get_value(<<"Numbers">>, JObj) of
        'undefined' ->
            lager:debug("loading default account metaflow numbers"),
            konami_config:numbers(kapps_call:account_id(Call));
        Numbers ->
            lager:debug("loading numbers from api: ~p", [Numbers]),
            Numbers
    end.

-spec patterns(kapps_call:call(), kz_json:object()) -> kz_json:object().
patterns(Call, JObj) ->
    case kz_json:get_value(<<"Patterns">>, JObj) of
        'undefined' -> konami_config:patterns(kapps_call:account_id(Call));
        Patterns ->
            lager:debug("loading patterns from api: ~p", [Patterns]),
            Patterns
    end.

-spec digit_timeout(kapps_call:call(), kz_json:object()) -> pos_integer().
digit_timeout(Call, JObj) ->
    case kz_json:get_integer_value(<<"Digit-Timeout">>, JObj) of
        'undefined' -> konami_config:timeout(kapps_call:account_id(Call));
        Timeout -> Timeout
    end.

-spec is_a_leg(kapps_call:call(), kz_term:api_object() | kz_term:ne_binary()) -> boolean().
is_a_leg(_Call, 'undefined') -> 'true';
is_a_leg(Call, <<_/binary>> = EndpointId) ->
    EndpointId =:= kapps_call:authorizing_id(Call);
is_a_leg(Call, JObj) ->
    is_a_leg(Call, kz_json:get_value(<<"Endpoint-ID">>, JObj)).

%% With the recording events, konami knows when this leg is already recorded.
-define(B_LEG_EVENTS, [<<"DTMF">>, <<"CHANNEL_ANSWER">>
                      ,<<"CHANNEL_BRIDGE">>, <<"CHANNEL_TRANSFEREE">>
                      ,<<"CHANNEL_REPLACED">>
                      ,<<"RECORD_START">>, <<"RECORD_STOP">>
                      ]).

-spec listen_on(kapps_call:call(), kz_json:object()) -> 'a' | 'b' | 'ab'.
listen_on(Call, JObj) ->
    IsALegEndpoint = is_a_leg(Call, JObj),

    case kz_json:get_value(<<"Listen-On">>, JObj) of
        <<"both">> ->
            konami_util:listen_on_other_leg(Call, ?B_LEG_EVENTS),
            'ab';
        <<"self">> when IsALegEndpoint -> 'a';
        <<"self">> ->
            konami_util:listen_on_other_leg(Call, ?B_LEG_EVENTS),
            'b';
        <<"peer">> when IsALegEndpoint ->
            konami_util:listen_on_other_leg(Call, ?B_LEG_EVENTS),
            'b';
        <<"peer">> -> 'a';
        _ when IsALegEndpoint -> 'a';
        _ ->
            konami_util:listen_on_other_leg(Call, ?B_LEG_EVENTS),
            'b'
    end.

-spec has_metaflow(kz_term:ne_binary(), kz_json:object(), kz_json:object()) ->
          'false' |
          {'number', kz_json:object()} |
          {'patterm', kz_json:object()}.
has_metaflow(Collected, Ns, Ps) ->
    case has_number(Collected, Ns) of
        'false' -> has_pattern(Collected, Ps);
        N -> N
    end.

-spec has_number(kz_term:ne_binary(), kz_json:object()) ->
          'false' |
          {'number', kz_json:object()}.
has_number(Collected, Ns) ->
    case kz_json:get_value(Collected, Ns) of
        'undefined' -> 'false';
        N -> {'number', N}
    end.

-spec has_pattern(kz_term:ne_binary(), kz_json:object()) ->
          'false' |
          {'pattern', kz_json:object()}.
has_pattern(Collected, Ps) ->
    Regexes = kz_json:get_keys(Ps),
    has_pattern(Collected, Ps, Regexes).

has_pattern(_Collected, _Ps, []) -> 'false';
has_pattern(Collected, Ps, [Regex|Regexes]) ->
    case re:run(Collected, Regex, [{'capture', 'all_but_first', 'binary'}]) of
        'nomatch' -> has_pattern(Collected, Ps, Regexes);
        {'match', Captured} ->
            P = kz_json:get_value(Regex, Ps),
            {'pattern', kz_json:set_values([{[<<"data">>, <<"collected">>], Collected}
                                           ,{[<<"data">>, <<"captures">>], Captured}
                                           ], P)
            }
    end.

-spec disarm_state(state()) -> state().
disarm_state(#state{a_digit_timeout_ref=ARef
                   ,b_digit_timeout_ref=BRef
                   }=State) ->
    lager:debug("disarming state"),
    maybe_cancel_timer(ARef),
    maybe_cancel_timer(BRef),

    State#state{a_digit_timeout_ref='undefined'
               ,a_collected_dtmf = <<>>
               ,a_leg_armed = 'false'
               ,b_digit_timeout_ref='undefined'
               ,b_collected_dtmf = <<>>
               ,b_leg_armed = 'false'
               }.

-spec maybe_cancel_timer(any()) -> 'ok'.
maybe_cancel_timer(Ref) when is_reference(Ref) ->
    catch erlang:cancel_timer(Ref),
    'ok';
maybe_cancel_timer(_) -> 'ok'.

-spec maybe_handle_aleg_code(state()) -> state().
maybe_handle_aleg_code(#state{numbers=Ns
                             ,patterns=Ps
                             ,a_collected_dtmf = Collected
                             ,call=Call
                             ,call_id=CallId
                             }=State) ->
    lager:debug("a DTMF timeout, let's check '~s'", [Collected]),
    case has_metaflow(Collected, Ns, Ps) of
        'false' ->
            lager:debug("no handler for '~s', unarming", [Collected]),
            State;
        {'number', N} -> track_metaflow(handle_number_metaflow(Call, N, CallId), State);
        {'pattern', P} -> track_metaflow(handle_pattern_metaflow(Call, P, CallId), State)
    end.

-spec maybe_handle_bleg_code(state()) -> state().
maybe_handle_bleg_code(#state{numbers=Ns
                             ,patterns=Ps
                             ,b_collected_dtmf = Collected
                             ,call=Call
                             ,other_leg=OtherLeg
                             }=State) ->
    lager:debug("b DTMF timeout, let's check '~s'", [Collected]),
    case has_metaflow(Collected, Ns, Ps) of
        'false' ->
            lager:debug("no handler for '~s', unarming", [Collected]),
            State;
        {'number', N} -> track_metaflow(handle_number_metaflow(Call, N, OtherLeg), State);
        {'pattern', P} -> track_metaflow(handle_pattern_metaflow(Call, P, OtherLeg), State)
    end.

-spec handle_number_metaflow(kapps_call:call(), kz_json:object(), kz_term:ne_binary()) -> pid().
handle_number_metaflow(Call, N, DTMFLeg) ->
    Metaflow = kz_json:set_values([{[<<"data">>, <<"dtmf_leg">>], DTMFLeg}], N),
    Pid = exec_metaflow(Metaflow, Call),
    ?WSD_NOTE(DTMFLeg, 'right', <<"executing number metaflow">>),
    lager:debug("number exe in ~p: ~p", [Pid, Metaflow]),
    Pid.

-spec handle_pattern_metaflow(kapps_call:call(), kz_json:object(), kz_term:ne_binary()) -> pid().
handle_pattern_metaflow(Call, P, DTMFLeg) ->
    Metaflow = kz_json:set_values([{[<<"data">>, <<"dtmf_leg">>], DTMFLeg}], P),
    Pid = exec_metaflow(Metaflow, Call),
    ?WSD_NOTE(DTMFLeg, 'right', <<"executing pattern metaflow">>),
    lager:debug("pattern exe in ~p: ~p", [Pid, Metaflow]),
    Pid.

%% Only the recordings come back: the statem owns the call's ids and legs. Always reports, so a
%% statem handing over isn't left waiting on it. The metaflow also gets the recordings running on both
%% legs, whoever started them.
-spec exec_metaflow(kz_json:object(), kapps_call:call()) -> pid().
exec_metaflow(Metaflow, Call0) ->
    Statem = self(),
    Running = konami_event_listener:recordings_on([kapps_call:call_id_direct(Call0)
                                                  ,kapps_call:other_leg_call_id(Call0)
                                                  ]),
    Call = kapps_call:kvs_store(?CALL_RECORDINGS_KEY, Running, Call0),
    Before = recordings(Call),
    proc_lib:spawn(fun() ->
                           After = try recordings(konami_code_exe:handle(Metaflow, Call))
                                   catch _:_ -> Before
                                   end,
                           gen_statem:cast(Statem, {'recordings', self(), After -- Before, Before -- After})
                   end).

-spec arm_aleg(state()) -> state().
arm_aleg(#state{digit_timeout=Timeout}=State) ->
    State#state{a_digit_timeout_ref = erlang:start_timer(Timeout, self(), 'digit_timeout')
               ,a_collected_dtmf = <<>>
               ,a_leg_armed='true'
               }.

-spec arm_bleg(state()) -> state().
arm_bleg(#state{digit_timeout=Timeout}=State) ->
    State#state{b_digit_timeout_ref = erlang:start_timer(Timeout, self(), 'digit_timeout')
               ,b_collected_dtmf = <<>>
               ,b_leg_armed='true'
               }.


-spec maybe_fast_rearm(kz_term:ne_binary(), kz_term:ne_binary(), binary()) -> binary().
maybe_fast_rearm(DTMF, BindingDigit, Collected) ->
    maybe_fast_rearm(DTMF, BindingDigit, Collected
                    ,kapps_config:get_is_true(?CONFIG_CAT, <<"use_fast_rearm">>, 'false')
                    ).

-spec maybe_fast_rearm(kz_term:ne_binary(), kz_term:ne_binary(), binary(), boolean()) -> binary().
maybe_fast_rearm(DTMF, _BindingDigit, Collected, 'false') -> <<Collected/binary, DTMF/binary>>;
maybe_fast_rearm(DoubleBindingDigit, DoubleBindingDigit, <<>>, 'true') -> DoubleBindingDigit;
maybe_fast_rearm(DTMFisBindingDigit, DTMFisBindingDigit, _Collected, 'true') -> <<>>;
maybe_fast_rearm(DTMF, _BindingDigit, Collected, 'true') -> <<Collected/binary, DTMF/binary>>.

-spec add_aleg_dtmf(state(), kz_term:ne_binary()) -> state().
add_aleg_dtmf(#state{a_collected_dtmf=Collected
                    ,a_digit_timeout_ref=OldRef
                    ,digit_timeout=Timeout
                    ,binding_digit=BindingDigit
                    }=State, DTMF) ->
    lager:debug("a recv dtmf '~s' while armed, adding to '~s'", [DTMF, Collected]),
    maybe_cancel_timer(OldRef),
    State#state{a_digit_timeout_ref = erlang:start_timer(Timeout, self(), 'digit_timeout')
               ,a_collected_dtmf = maybe_fast_rearm(DTMF, BindingDigit, Collected)
               }.

-spec add_bleg_dtmf(state(), kz_term:ne_binary()) -> state().
add_bleg_dtmf(#state{b_collected_dtmf=Collected
                    ,b_digit_timeout_ref=OldRef
                    ,digit_timeout=Timeout
                    ,binding_digit=BindingDigit
                    }=State, DTMF) ->
    lager:debug("b recv dtmf '~s' while armed, adding to '~s'", [DTMF, Collected]),
    maybe_cancel_timer(OldRef),
    State#state{b_digit_timeout_ref = erlang:start_timer(Timeout, self(), 'digit_timeout')
               ,b_collected_dtmf = maybe_fast_rearm(DTMF, BindingDigit, Collected)
               }.

-spec maybe_add_call_event_bindings(kz_term:api_ne_binary() | kapps_call:call()) -> 'ok'.
maybe_add_call_event_bindings('undefined') -> 'ok';
maybe_add_call_event_bindings(<<_/binary>> = Leg) -> konami_event_listener:add_call_binding(Leg);
maybe_add_call_event_bindings(Call) -> konami_event_listener:add_call_binding(Call).

-spec maybe_add_call_event_bindings(kapps_call:call(), listen_on()) -> 'ok'.
maybe_add_call_event_bindings(Call, 'a') ->
    konami_event_listener:add_konami_binding(kapps_call:call_id(Call)),
    maybe_add_call_event_bindings(Call);
maybe_add_call_event_bindings(Call, 'b') ->
    konami_event_listener:add_konami_binding(kapps_call:other_leg_call_id(Call)),
    maybe_add_call_event_bindings(Call);
maybe_add_call_event_bindings(Call, 'ab') ->
    konami_event_listener:add_konami_binding(kapps_call:call_id(Call)),
    konami_event_listener:add_konami_binding(kapps_call:other_leg_call_id(Call)),
    maybe_add_call_event_bindings(Call).

-spec b_endpoint_id(kz_json:object(), listen_on(), kz_term:ne_binary()) -> kz_term:api_binary().
b_endpoint_id(_JObj, 'a', _AuthorizingId) -> 'undefined';
b_endpoint_id(JObj, _ListenOn, AuthorizingId) ->
    case kz_json:get_value(<<"Endpoint-ID">>, JObj) of
        AuthorizingId -> 'undefined'; %% This is a-leg case
        Value -> Value
    end.

-spec handle_channel_answer(state(), kz_term:ne_binary(), kz_json:object()) -> state().
handle_channel_answer(#state{call_id=CallId}=State, CallId, _Evt) ->
    lager:debug("'a' leg ~s answered", [CallId]),
    State;
handle_channel_answer(#state{other_leg=OtherLeg}=State, OtherLeg, Evt) ->
    lager:debug("'b' leg ~s answered", [OtherLeg]),
    note_callee(State, kz_call_event:authorizing_id(Evt));
handle_channel_answer(#state{other_leg='undefined'}=State
                     ,CallId
                     ,Evt
                     ) ->
    maybe_other_leg_answered(State
                            ,CallId
                            ,kz_call_event:authorizing_id(Evt)
                            );
handle_channel_answer(#state{call_id=_CallId
                            ,other_leg=_OtherLeg
                            }=State
                     ,_AnsweredId
                     ,_Evt
                     ) ->
    lager:debug("channel ~s answered while on ~s and ~s", [_AnsweredId, _CallId, _OtherLeg]),
    State.

-spec maybe_other_leg_answered(state(), kz_term:ne_binary(), kz_term:ne_binary()) -> state().
maybe_other_leg_answered(#state{listen_on='b'
                               ,call_id=CallId
                               }=State
                        ,CallId
                        ,EndpointId
                        ) ->
    lager:debug("ignoring channel -s answering for endpoint ~s", [CallId, EndpointId]),
    State;
%% Each of a callee's endpoints with metaflows gets its own 'b' statem: only its own endpoint's answer counts.
%% A bridge and the answer it follows reach the statem by different routes, in either order, so the
%% legs other endpoints answered are kept until the a-leg bridges.
maybe_other_leg_answered(#state{listen_on='b'
                               ,b_endpoint_id=BEndpointId
                               ,bridged_to=BridgedTo
                               ,answered_elsewhere=Elsewhere
                               }=State
                        ,OtherLeg
                        ,EndpointId
                        ) when BEndpointId =/= 'undefined'
                               andalso BEndpointId =/= EndpointId ->
    lager:debug("ignoring endpoint ~s answering, listening for ~s", [EndpointId, BEndpointId]),
    case OtherLeg =:= BridgedTo of
        'true' ->
            lager:debug("a-leg bridged to ~s, another endpoint's leg...done here", [OtherLeg]),
            exit('normal');
        'false' -> State#state{answered_elsewhere=[OtherLeg | Elsewhere]}
    end;
maybe_other_leg_answered(#state{listen_on='b'
                               ,call_id=CallId
                               ,call=Call
                               ,bridged_to=BridgedTo
                               }=State
                        ,OtherLeg
                        ,EndpointId
                        ) ->
    lager:debug("yay, our endpoint ~s answered on ~s", [EndpointId, OtherLeg]),
    maybe_add_call_event_bindings(OtherLeg),
    State1 = State#state{other_leg=OtherLeg
                        ,call=kapps_call:set_other_leg_call_id(OtherLeg, Call)
                        },
    case OtherLeg =:= BridgedTo of
        'true' -> handle_channel_bridge(State1, CallId, OtherLeg);
        'false' -> State1
    end;
maybe_other_leg_answered(#state{listen_on='a', announce_on_answer='true'}=State, _CallId, EndpointId) ->
    note_callee(State, EndpointId);
maybe_other_leg_answered(State, _CallId, _EndpointId) ->
    lager:debug("ignoring channel ~s answering for endpoint ~s", [_CallId, _EndpointId]),
    State.

-spec endpoint_announces(kz_term:ne_binary(), kapps_call:call()) -> boolean().
endpoint_announces(EndpointId, Call) ->
    case kz_endpoint:get(EndpointId, Call) of
        {'ok', Endpoint} ->
            kzd_metaflows:announce_on_answer(kz_json:get_json_value(<<"metaflows">>, Endpoint, kz_json:new()));
        {'error', _R} -> 'false'
    end.

-spec handle_channel_bridge(state(), kz_term:ne_binary(), kz_term:ne_binary()) -> state().
handle_channel_bridge(#state{call_id=CallId
                            ,listen_on='a'
                            ,call=Call
                            }=State, CallId, OtherLeg) ->
    lager:debug("joy, 'a' is bridged to ~s", [OtherLeg]),
    %% The answering endpoint's leg can be recorded too (the endpoint's auto-recording): track it, so a
    %% stop reaches it.
    konami_event_listener:add_call_binding(OtherLeg, ?RECORDING_EVENTS),
    State#state{call=kapps_call:set_other_leg_call_id(OtherLeg, Call)
               ,other_leg=OtherLeg
               };
handle_channel_bridge(#state{call_id=CallId
                            ,listen_on='b'
                            ,other_leg='undefined'
                            ,answered_elsewhere=Elsewhere
                            }=State, CallId, OtherLeg) ->
    case lists:member(OtherLeg, Elsewhere) of
        'true' ->
            lager:debug("a-leg ~s bridged to another endpoint, ours never answered...done here", [CallId]),
            exit('normal');
        'false' ->
            lager:debug("a-leg ~s bridged to ~s before its answer reached us, waiting for it", [CallId, OtherLeg]),
            State#state{bridged_to=OtherLeg}
    end;
handle_channel_bridge(#state{call_id=CallId
                            ,listen_on='b'
                            }=State, CallId, _OtherLeg) ->
    lager:debug("joy, 'b' is bridged to ~s. Removing binding to a-leg", [CallId]),
    konami_event_listener:watch_recordings_only(CallId),
    konami_event_listener:rm_konami_binding(CallId),
    State;
handle_channel_bridge(#state{call_id=CallId
                            ,other_leg=OtherLeg
                            }=State, CallId, OtherLeg) ->
    lager:debug("joy, 'a' and 'b' legs bridged"),
    State;
handle_channel_bridge(#state{other_leg='undefined'}
                     ,_CallId
                     ,_OtherLeg
                     ) ->
    lager:debug("'a' leg has bridged to other leg ~s...done here", [_OtherLeg]),
    exit('normal');
handle_channel_bridge(#state{call_id=_CallId
                            ,other_leg=OtherLeg
                            ,listen_on='a'
                            }
                     ,UUID
                     ,OtherLeg
                     ) ->
    lager:debug("our 'b' leg ~s bridged to ~s instead of ~s", [OtherLeg, UUID, _CallId]),
    exit('normal');
handle_channel_bridge(#state{call_id=_CallId
                            ,other_leg=OtherLeg
                            ,call=Call
                            }=State
                     ,UUID
                     ,OtherLeg
                     ) ->
    lager:debug("our 'b' leg ~s bridged to ~s instead of ~s", [OtherLeg, UUID, _CallId]),
    State#state{call_id=UUID
               ,call=kapps_call:set_call_id(UUID, Call)
               }.

-spec handle_channel_destroy(state(), kz_term:ne_binary()) -> state().
handle_channel_destroy(#state{call_id=CallId
                             ,listen_on='a'
                             }
                      ,CallId
                      ) ->
    lager:debug("'a' leg has ended, so should we"),
    exit('normal');
handle_channel_destroy(#state{call_id=CallId
                             ,other_leg='undefined'
                             }
                      ,CallId
                      ) ->
    lager:debug("'a' leg has ended and we have no 'b' leg"),
    exit('normal');
handle_channel_destroy(#state{call_id=CallId
                             ,other_leg=_OtherLeg
                             ,call=Call
                             }=State
                      ,CallId
                      ) ->
    lager:debug("'a' leg has ended but we're interested in the 'b' ~s", [_OtherLeg]),
    State#state{call_id='undefined'
               ,call=kapps_call:set_call_id('undefined', Call)
               };
handle_channel_destroy(#state{other_leg=OtherLeg
                             ,listen_on='b'
                             }
                      ,OtherLeg
                      ) ->
    lager:debug("'b' ~s has ended, so should we", [OtherLeg]),
    exit('normal');
handle_channel_destroy(#state{other_leg=OtherLeg
                             ,call=Call
                             }=State
                      ,OtherLeg
                      ) ->
    lager:debug("'b' ~s has ended but we're still interested in the 'a'", [OtherLeg]),
    State#state{other_leg='undefined'
               ,call=kapps_call:set_other_leg_call_id('undefined', Call)
               }.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

is_own_leg_test_() ->
    S = #state{binding_digit= <<"*">>, digit_timeout=1},
    Cases = [{'true', S#state{listen_on='a', call_id= <<"A">>}, <<"A">>, <<"e1">>}
            ,{'false', S#state{listen_on='a', call_id= <<"A">>}, <<"B">>, <<"e1">>}
            ,{'true', S#state{listen_on='b', call_id= <<"A">>, other_leg= <<"B">>}, <<"B">>, <<"e2">>}
            ,{'false', S#state{listen_on='b', call_id= <<"A">>, other_leg= <<"B">>, b_endpoint_id= <<"e1">>}, <<"C">>, <<"e1">>}
            ,{'false', S#state{listen_on='b', call_id= <<"A">>, b_endpoint_id= <<"e1">>}, <<"A">>, <<"e2">>}
            ,{'true', S#state{listen_on='b', call_id= <<"A">>, b_endpoint_id= <<"e1">>}, <<"B">>, <<"e1">>}
            ,{'false', S#state{listen_on='b', call_id= <<"A">>}, <<"B">>, <<"e1">>}
            ,{'true', S#state{listen_on='ab', call_id= <<"A">>}, <<"A">>, <<"e1">>}
            ,{'false', S#state{listen_on='ab', call_id= <<"A">>}, <<"B">>, <<"e1">>}
            ,{'false', S#state{listen_on='ab', call_id= <<"A">>, b_endpoint_id= <<"e1">>}, <<"A">>, <<"e2">>}
            ,{'true', S#state{listen_on='ab', call_id= <<"A">>, other_leg= <<"B">>, b_endpoint_id= <<"e1">>}, <<"B">>, <<"e2">>}
            ,{'true', S#state{listen_on='ab', call_id= <<"A">>, b_endpoint_id= <<"e1">>}, <<"B">>, <<"e1">>}
            ,{'false', S#state{listen_on='ab', call_id= <<"A">>, b_endpoint_id= <<"e1">>}, <<"B">>, <<"e2">>}
            ],
    [?_assertEqual(Expected, is_own_leg(State, Leg, AuthorizingId))
     || {Expected, State, Leg, AuthorizingId} <- Cases
    ].

record_start(AuthorizingId) ->
    kz_json:from_list([{<<"Custom-Channel-Vars">>, kz_json:from_list([{<<"Authorizing-ID">>, AuthorizingId}])}]).

caller_state(CalleeAnnounces) ->
    #state{binding_digit= <<"*">>
          ,digit_timeout=1
          ,listen_on='a'
          ,call_id= <<"A">>
          ,other_leg= <<"B">>
          ,call=kapps_call:set_authorizing_id(<<"caller">>, kapps_call:new())
          ,announce_on_answer='true'
          ,callee_announces=CalleeAnnounces
          }.

caller_waits_for_an_announcing_callee_test_() ->
    State = maybe_announce_recording(caller_state('true'), <<"A">>, record_start(<<"caller">>)),
    _ = cancel_notice_timer(State),
    [?_assertNot(State#state.announced)
    ,?_assertMatch({_, <<"A">>}, State#state.notice_timer)
    ].

callee_recording_is_kept_until_the_callee_is_known_test_() ->
    State = maybe_announce_recording(caller_state('false'), <<"B">>, record_start(<<"callee">>)),
    [?_assertNot(State#state.announced)
    ,?_assertEqual([<<"callee">>], State#state.callee_recorded)
    ,?_assertEqual('undefined', State#state.notice_timer)
    ].

callee_announcing_test_() ->
    S = (caller_state('true'))#state{callee_endpoint= <<"callee">>},
    [?_assertNot(callee_announcing(S))
    ,?_assert(callee_announcing(S#state{callee_recorded=[<<"callee">>]}))
    ,?_assertNot(callee_announcing(S#state{callee_recorded=[<<"other">>]}))
    ,?_assertNot(callee_announcing(S#state{callee_announces='false', callee_recorded=[<<"callee">>]}))
    ].

callee_recording_extends_the_wait_test_() ->
    Waiting = arm_notice_timer((caller_state('true'))#state{callee_endpoint= <<"callee">>}, <<"A">>),
    {Ref, _} = Waiting#state.notice_timer,
    State = maybe_announce_recording(Waiting, <<"B">>, record_start(<<"callee">>)),
    _ = cancel_notice_timer(State),
    [?_assertNot(State#state.announced)
    ,?_assertMatch({_, <<"A">>}, State#state.notice_timer)
    ,?_assertNotEqual(Ref, element(1, State#state.notice_timer))
    ,?_assertEqual('false', erlang:read_timer(Ref))
    ].

caller_ignores_its_own_endpoint_on_another_leg_test_() ->
    State = maybe_announce_recording(caller_state('true'), <<"C">>, record_start(<<"caller">>)),
    [?_assertNot(State#state.announced)
    ,?_assertEqual([], State#state.callee_recorded)
    ].

callee_ignores_the_caller_leg_test_() ->
    Callee = (caller_state('true'))#state{listen_on='b', b_endpoint_id= <<"callee">>},
    State = maybe_announce_recording(Callee, <<"A">>, record_start(<<"caller">>)),
    [?_assertNot(State#state.announced)
    ,?_assertEqual('undefined', State#state.notice_timer)
    ].

notice_timeout_after_the_notice_played_test() ->
    Waiting = arm_notice_timer(caller_state('true'), <<"A">>),
    {Ref, _} = Waiting#state.notice_timer,
    _ = erlang:cancel_timer(Ref),
    {'next_state', 'unarmed', State} = callee_notice_timeout(Ref, 'unarmed', Waiting#state{announced='true'}),
    ?assertEqual('undefined', State#state.notice_timer).

stale_notice_timeout_test() ->
    State = caller_state('true'),
    ?assertEqual({'next_state', 'armed', State}, callee_notice_timeout(make_ref(), 'armed', State)).

executed(Announced) ->
    kz_json:from_list([{<<"Call-ID">>, <<"A">>}
                      ,{<<"Custom-Channel-Vars">>, kz_json:from_list([{<<"Recording-Announced">>, Announced}])}
                      ]).

notice_seen_on_the_leg_test_() ->
    Waiting = arm_notice_timer(caller_state('true'), <<"A">>),
    {Ref, _} = Waiting#state.notice_timer,
    Seen = maybe_seen_notice(Waiting, executed(<<"true">>)),
    NotSeen = maybe_seen_notice(Waiting, executed(<<"false">>)),
    _ = cancel_notice_timer(NotSeen),
    [?_assert(Seen#state.announced)
    ,?_assertEqual('undefined', Seen#state.notice_timer)
    ,?_assertEqual('false', erlang:read_timer(Ref))
    ,?_assertNot(NotSeen#state.announced)
    ].

recording_announced_cancels_the_wait_test() ->
    Waiting = arm_notice_timer(caller_state('true'), <<"A">>),
    {'next_state', 'unarmed', State} = handle_event('recording_announced', 'unarmed', Waiting),
    ?assert(State#state.announced),
    ?assertEqual('undefined', State#state.notice_timer).

successor_takes_over_a_pending_notice_test_() ->
    {'next_state', 'unarmed', Pending} = handle_event('notice_pending', 'unarmed', caller_state('true')),
    _ = cancel_notice_timer(Pending),
    Announced = (caller_state('true'))#state{announced='true'},
    {'next_state', 'unarmed', Done} = handle_event('notice_pending', 'unarmed', Announced),
    [?_assertMatch({_, <<"A">>}, Pending#state.notice_timer)
    ,?_assertEqual('undefined', Done#state.notice_timer)
    ].

announce_legs_test_() ->
    S = caller_state('false'),
    [?_assertEqual([<<"A">>, <<"B">>, <<"B">>], announce_legs(S, <<"B">>))
    ,?_assertEqual([<<"A">>, 'undefined', <<"A">>], announce_legs(S#state{other_leg='undefined'}, <<"A">>))
    ].
-endif.
