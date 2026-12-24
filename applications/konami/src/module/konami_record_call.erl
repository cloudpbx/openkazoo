%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2010-2022, 2600Hz
%%% @doc Record something
%%% "data":{
%%%   "action":["start","stop"] // one of these
%%%   ,"time_limit":600 // in seconds, how long to record the call
%%%   ,"format":["mp3","wav"] // what format to store the recording in
%%%   ,"url":"http://server.com/path/to/dump/file" // what URL to PUT the file to
%%%   ,"on_demand":true // announce and mark the press; Kazoo's recording is left alone, except one this started
%%%   ,"mark":true // start or stop as usual, and also mark the press
%%% }
%%%
%%% @author James Aimonetti
%%% @end
%%%-----------------------------------------------------------------------------
-module(konami_record_call).

-export([handle/2
        ,announce_start/1
        ,is_announced/1
        ,is_announced_event/1
        ,number_builder/1
        ]).

-ifdef(TEST).
-export([media_name/1, decode/1, skip_notice/2]).
-endif.

-include("konami.hrl").

-define(STOP_WAIT_MS, 2 * ?MILLISECONDS_IN_SECOND).
%% Each on-demand press is a channel variable of its own (Record-On-Demand-<ms> = start | stop), so
%% the leg's CDR lists every press and none has to be read back to append another.
-define(ON_DEMAND_PREFIX, <<"Record-On-Demand-">>).
%% Set on each leg once the call's notice is played. It stays on a
%% leg through a transfer, so the statem the transfer starts, on any node, sees it on its call.
-define(ANNOUNCED_CCV, <<"Recording-Announced">>).

-spec handle(kz_json:object(), kapps_call:call()) ->
          {'continue', kapps_call:call()}.
handle(Data, Call) ->
    Call1 = handle(Data, Call, get_action(kz_json:get_ne_binary_value(<<"action">>, Data))),
    {'continue', Call1}.

-spec handle(kz_json:object(), kapps_call:call(), kz_term:ne_binary()) ->
          kapps_call:call().
handle(_Data, Call, <<"mask">>) ->
    lager:debug("masking recording, see you on the other side"),
    kapps_call:mask_recording(Call);
handle(_Data, Call, <<"unmask">>) ->
    lager:debug("unmasking recording, see you on the other side"),
    kapps_call:unmask_recording(Call);
handle(Data, Call, Action) when Action =:= <<"start">>; Action =:= <<"stop">> ->
    case kz_json:is_true(<<"on_demand">>, Data) of
        'true' -> on_demand(Data, Call, Action);
        'false' ->
            _ = kz_json:is_true(<<"mark">>, Data)
                andalso mark_press(press_leg(Data, Call), Action, Call),
            handle_recording(Data, Call, Action)
    end.

%% For a person who doesn't record by default, at a firm that records every call: Kazoo is already
%% recording, so nothing is stopped (a colleague's recording on the other leg keeps running). The
%% press is announced and marked on the person's own leg; processing keeps only what lies between
%% their starts and stops. A start on a call nothing records (a phone that doesn't auto-record)
%% starts a recording, and a later stop ends that recording, leaving any other running.
-spec on_demand(kz_json:object(), kapps_call:call(), kz_term:ne_binary()) -> kapps_call:call().
on_demand(Data, Call, Action) ->
    Leg = press_leg(Data, Call),
    lager:debug("on-demand ~s on ~s", [Action, Leg]),
    mark_press(Leg, Action, Call),
    on_demand_recording(Data, Call, Action).

-spec on_demand_recording(kz_json:object(), kapps_call:call(), kz_term:ne_binary()) -> kapps_call:call().
on_demand_recording(Data, Call, <<"start">>) ->
    case not_recording(Call) of
        'true' -> handle_recording(Data, Call, <<"start">>);
        'false' ->
            _ = announce_start(Call),
            Call
    end;
on_demand_recording(_Data, Call, <<"stop">>) ->
    Started = live_recorders(Call),
    stop_started(Started, Call),
    case Started =/= [] orelse running(Call) =/= [] of
        'true' -> announce(<<"recording-stop">>, Call);
        'false' -> lager:debug("nothing was recording, on-demand stop without an announcement")
    end,
    track(Call, []).

-spec stop_started([{kz_term:ne_binary(), pid()}], kapps_call:call()) -> 'ok'.
stop_started(Recorders, Call) ->
    lists:foreach(fun({MediaName, _Pid}) ->
                          lager:debug("stopping the on-demand recording ~s", [MediaName]),
                          kapps_call_command:stop_record_call([{<<"Media-Name">>, MediaName}], Call)
                  end
                 ,Recorders
                 ).

-spec press_leg(kz_json:object(), kapps_call:call()) -> kz_term:ne_binary().
press_leg(Data, Call) ->
    kz_json:get_ne_binary_value(<<"dtmf_leg">>, Data, kapps_call:call_id_direct(Call)).

-spec mark_press(kz_term:ne_binary(), kz_term:ne_binary(), kapps_call:call()) -> 'ok'.
mark_press(Leg, Action, Call) ->
    Key = <<?ON_DEMAND_PREFIX/binary, (kz_term:to_binary(erlang:system_time('millisecond')))/binary>>,
    kapps_call_command:set(kz_json:from_list([{Key, Action}]), 'undefined', kapps_call:set_call_id(Leg, Call)).

-spec not_recording(kapps_call:call()) -> boolean().
not_recording(Call) ->
    running(Call) =:= [] andalso live_recorders(Call) =:= [].

-spec handle_recording(kz_json:object(), kapps_call:call(), kz_term:ne_binary()) -> kapps_call:call().
handle_recording(Data, Call, <<"start">>) ->
    case not_recording(Call) of
        'false' ->
            lager:debug("already recording, ignoring start"),
            Call;
        'true' ->
            lager:debug("starting recording, see you on the other side"),
            _ = announce_start(Call),
            kapps_call:start_recording(Data, track(Call, []))
    end;
handle_recording(_Data, Call, <<"stop">>) ->
    Legs = legs(Call),
    Known = running(Call) =/= [] orelse live_recorders(Call) =/= [],
    _ = Known orelse listen_for_stops(Legs),
    stop_each(Legs, Call),
    Call1 = track(Call, []),
    case Known orelse stopped_any(Legs) of
        'true' ->
            lager:debug("sent command to stop recording call"),
            announce(<<"recording-stop">>, Call1);
        'false' ->
            lager:debug("nothing was recording, stopping without an announcement")
    end,
    Call1.

-spec legs(kapps_call:call()) -> kz_term:ne_binaries().
legs(Call) ->
    lists:usort([CallId || CallId <- [kapps_call:call_id_direct(Call), kapps_call:other_leg_call_id(Call)]
                               ,is_binary(CallId)
                ]).

%% konami may not have seen a recording (one that started before it bound to the leg), so whether
%% the stop ended anything is read from the legs' RECORD_STOP events.
-spec listen_for_stops(kz_term:ne_binaries()) -> 'ok'.
listen_for_stops(Legs) ->
    lists:foreach(fun(CallId) -> konami_event_listener:add_call_binding(CallId, [<<"RECORD_STOP">>]) end, Legs).

-spec stopped_any(kz_term:ne_binaries()) -> boolean().
stopped_any(Legs) ->
    Stopped = wait_for_stop(Legs, ?STOP_WAIT_MS),
    lists:foreach(fun(CallId) -> konami_event_listener:rm_call_binding(CallId, [<<"RECORD_STOP">>]) end, Legs),
    Stopped.

-spec wait_for_stop(kz_term:ne_binaries(), timeout()) -> boolean().
wait_for_stop(Legs, Timeout) ->
    Start = os:timestamp(),
    case kapps_call_command:receive_event(Timeout) of
        {'ok', JObj} ->
            case kz_call_event:event_name(JObj) =:= <<"RECORD_STOP">>
                andalso lists:member(kz_call_event:call_id(JObj), Legs)
            of
                'true' -> 'true';
                'false' -> wait_for_stop(Legs, kz_time:decr_timeout(Timeout, Start))
            end;
        {'error', 'timeout'} -> 'false'
    end.

%% Every recording running on the call's legs, whoever started it (the account's or the endpoint's
%% auto-recording, or konami): konami sees each one start on either leg, so one stop can end them all.
-spec running(kapps_call:call()) -> [{kz_term:ne_binary(), kz_term:ne_binary()}].
running(Call) ->
    kapps_call:kvs_fetch(?CALL_RECORDINGS_KEY, [], Call).

%% Each recording konami knows of, by name, on its own leg. A leg where it knows of none gets a stop
%% that names no recording, which ends that leg's latest one.
-spec stop_each(kz_term:ne_binaries(), kapps_call:call()) -> 'ok'.
stop_each(Legs, Call) ->
    Running = running(Call),
    lists:foreach(fun({CallId, Path}) ->
                          lager:debug("stopping recording ~s on ~s", [Path, CallId]),
                          kapps_call_command:stop_record_call([{<<"Media-Name">>, media_name(Path)}]
                                                             ,kapps_call:set_call_id(CallId, Call)
                                                             )
                  end
                 ,Running
                 ),
    lists:foreach(fun(CallId) ->
                          lager:debug("stopping the latest recording on ~s, none known there", [CallId]),
                          kapps_call_command:stop_record_call([], kapps_call:set_call_id(CallId, Call))
                  end
                 ,[CallId || CallId <- Legs, not lists:keymember(CallId, 1, Running)]
                 ).

%% A recording's path has its file name encoded, and ecallmgr encodes the name a stop gives it, so
%% the stop names the path with the file name decoded.
-spec media_name(kz_term:ne_binary()) -> kz_term:ne_binary().
media_name(Path) ->
    Ext = filename:extension(Path),
    filename:join(filename:dirname(Path), <<(decode(filename:basename(Path, Ext)))/binary, Ext/binary>>).

-define(IS_HEX(C), ((C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) orelse (C >= $A andalso C =< $F))).

-spec decode(binary()) -> binary().
decode(<<$%, Hi, Lo, Rest/binary>>) when ?IS_HEX(Hi), ?IS_HEX(Lo) ->
    <<(list_to_integer([Hi, Lo], 16)), (decode(Rest))/binary>>;
decode(<<$+, Rest/binary>>) -> <<$\s, (decode(Rest))/binary>>;
decode(<<C, Rest/binary>>) -> <<C, (decode(Rest))/binary>>;
decode(<<>>) -> <<>>.

%% A recorder exits once its recording is stored, whoever stopped it: konami, its time
%% limit, or another party. Stop drops the one it stops, so only the rest are checked here.
-spec live_recorders(kapps_call:call()) -> [{kz_term:ne_binary(), pid()}].
live_recorders(Call) ->
    [Ref || {_MediaName, Pid}=Ref <- queue:to_list(kapps_call:get_recordings(Call)), is_live(Pid)].

-spec is_live(pid()) -> boolean().
is_live(Pid) when node(Pid) =:= node() -> is_process_alive(Pid);
is_live(Pid) ->
    case rpc:call(node(Pid), 'erlang', 'is_process_alive', [Pid], ?MILLISECONDS_IN_SECOND) of
        IsAlive when is_boolean(IsAlive) -> IsAlive;
        {'badrpc', 'nodedown'} -> 'false';
        %% Unknown: a duplicate recording is worse than a skipped start.
        {'badrpc', _Reason} -> 'true'
    end.

-spec track(kapps_call:call(), [{kz_term:ne_binary(), pid()}]) -> kapps_call:call().
track(Call, Recorders) ->
    kapps_call:set_recordings(queue:from_list(Recorders), Call).

%% The call's statems are told first, so a phone that announces its own recordings doesn't
%% announce this one again when it starts. A notice the account skips marks nothing.
-spec announce_start(kapps_call:call()) -> boolean().
announce_start(Call) ->
    PromptId = <<"recording-start">>,
    case skip_announcement(PromptId, Call) of
        'true' -> 'false';
        'false' ->
            FSMs = lists:usort(lists:flatmap(fun konami_event_listener:fsms_for_callid/1, legs(Call))),
            lists:foreach(fun konami_code_statem:recording_announced/1, FSMs),
            konami_event_listener:mark_announced(legs(Call)),
            lists:foreach(fun(Leg) -> mark_leg_announced(Leg, Call) end, legs(Call)),
            play_notice(PromptId, Call),
            'true'
    end.

-spec mark_leg_announced(kz_term:ne_binary(), kapps_call:call()) -> 'ok'.
mark_leg_announced(Leg, Call) ->
    kapps_call_command:set(kz_json:from_list([{?ANNOUNCED_CCV, <<"true">>}]), 'undefined', kapps_call:set_call_id(Leg, Call)).

-spec is_announced(kapps_call:call()) -> boolean().
is_announced(Call) ->
    kz_term:is_true(kapps_call:custom_channel_var(?ANNOUNCED_CCV, Call)).

-spec is_announced_event(kz_json:object()) -> boolean().
is_announced_event(Evt) ->
    kz_json:is_true([<<"Custom-Channel-Vars">>, ?ANNOUNCED_CCV], Evt).

%% `Leg: "Both"' reaches both parties in one command when ecallmgr's
%% `is_bridged/1' is true at the moment the command runs (the common
%% case). It falls back to self-leg-only when `is_bridged/1' is false
%% (CORV-1986, not yet root-caused). Sending a second explicit command for
%% the other leg was tried as a workaround for that case, but it either
%% double-plays (when "Both" is used on both) or drops audio entirely
%% (when "self" is used on both, confirmed live: nothing played). Until
%% CORV-1986 has a real fix, a single "Both" command is the safer choice:
%% reliable when bridged, and silent only on the far leg in the rarer
%% unbridged case, rather than risking a broken announcement either way.
-spec announce(kz_term:ne_binary(), kapps_call:call()) -> 'ok'.
announce(PromptId, Call) ->
    case skip_announcement(PromptId, Call) of
        'true' -> 'ok';
        'false' -> play_notice(PromptId, Call)
    end.

-spec skip_announcement(kz_term:ne_binary(), kapps_call:call()) -> boolean().
skip_announcement(PromptId, Call) ->
    Setting = recording_notice(kapps_call:account_id(Call)),
    Inbound = is_inbound(Call),
    Skip = skip_notice(Setting, Inbound),
    _ = Skip
        andalso lager:info("skipping ~s on ~s: account ~s has the recording notice ~s (inbound: ~s)"
                          ,[PromptId, kapps_call:call_id_direct(Call), kapps_call:account_id(Call), Setting, Inbound]
                          ),
    Skip.

%% The account's `recording_notice': `all_calls' plays the notice on every call, `off' on none, and
%% `inbound_only' only on calls that came in from outside. Anything else plays it on every call.
-spec skip_notice(kz_term:api_ne_binary(), boolean()) -> boolean().
skip_notice(<<"all_calls">>, _Inbound) -> 'false';
skip_notice(<<"off">>, _Inbound) -> 'true';
skip_notice(<<"inbound_only">>, Inbound) -> not Inbound;
skip_notice(_Setting, _Inbound) -> 'false'.

-spec recording_notice(kz_term:api_ne_binary()) -> kz_term:api_ne_binary().
recording_notice('undefined') -> 'undefined';
recording_notice(AccountId) ->
    case kzd_accounts:fetch(AccountId) of
        {'ok', Account} -> kz_json:get_ne_binary_value(<<"recording_notice">>, Account);
        {'error', _Reason} ->
            lager:debug("unable to read account ~s, playing the recording notice: ~p", [AccountId, _Reason]),
            'undefined'
    end.

%% A call that came in from outside (a carrier) carries its inception on every leg.
-spec is_inbound(kapps_call:call()) -> boolean().
is_inbound(Call) ->
    kapps_call:inception(Call) =/= 'undefined'.

-spec play_notice(kz_term:ne_binary(), kapps_call:call()) -> 'ok'.
play_notice(PromptId, Call) ->
    Media = kz_media_util:get_prompt(PromptId, kapps_call:language(Call), kapps_call:account_id(Call)),
    PlayCommand = kapps_call_command:play_command(Media, ?ANY_DIGIT, <<"Both">>, Call),
    kapps_call_command:send_command(kz_json:set_value(<<"Insert-At">>, <<"now">>, PlayCommand), Call).

-spec get_action(kz_term:api_ne_binary()) -> kz_term:ne_binary().
get_action('undefined') -> <<"start">>;
get_action(<<"mask">>) -> <<"mask">>;
get_action(<<"unmask">>) -> <<"unmask">>;
get_action(<<"stop">>) -> <<"stop">>;
get_action(_) -> <<"start">>.

-spec number_builder(kz_json:object()) -> kz_json:object().
number_builder(DefaultJObj) ->
    io:format("Let's configure a 'record_call' metaflow~n", []),

    {'ok', [Number]} = io:fread("What number should invoke 'record_call'? ", "~d"),

    K = [<<"numbers">>, kz_term:to_binary(Number)],

    case number_builder_check(kz_json:get_value(K, DefaultJObj)) of
        'undefined' -> kz_json:delete_key(K, DefaultJObj);
        NumberJObj -> kz_json:set_value(K, NumberJObj, DefaultJObj)
    end.

-spec number_builder_check(kz_term:api_object()) -> kz_term:api_object().
number_builder_check('undefined') ->
    number_builder_action(kz_json:new());
number_builder_check(NumberJObj) ->
    io:format("  Existing config for this number: ~s~n", [kz_json:encode(NumberJObj)]),
    io:format("  e. Edit Number~n", []),
    io:format("  d. Delete Number~n", []),
    {'ok', [Option]} = io:fread("What would you like to do: ", "~s"),
    number_builder_check_option(NumberJObj, Option).

-spec number_builder_check_option(kz_json:object(), string()) -> kz_term:api_object().
number_builder_check_option(NumberJObj, "e") ->
    number_builder_action(NumberJObj);
number_builder_check_option(_NumberJObj, "d") ->
    'undefined';
number_builder_check_option(NumberJObj, _Option) ->
    io:format("invalid selection~n", []),
    number_builder_check(NumberJObj).

-spec number_builder_action(kz_json:object()) -> kz_json:object().
number_builder_action(NumberJObj) ->
    {'ok', [Action]} = io:fread("What action: 'start' or 'stop': ", "~s"),
    number_builder_time_limit(NumberJObj, kz_term:to_binary(Action)).

-spec number_builder_time_limit(kz_json:object(), kz_term:ne_binary()) -> kz_json:object().
number_builder_time_limit(NumberJObj, Action) ->
    {'ok', [TimeLimit]} = io:fread("How many seconds to limit the recording to: ", "~d"),
    number_builder_format(NumberJObj, Action, TimeLimit).

-spec number_builder_format(kz_json:object(), kz_term:ne_binary(), pos_integer()) -> kz_json:object().
number_builder_format(NumberJObj, Action, TimeLimit) ->
    {'ok', [Format]} = io:fread("What format would you like the recording? ('wav' or 'mp3'): ", "~3s"),
    number_builder_url(NumberJObj, Action, TimeLimit, kz_term:to_binary(Format)).

-spec number_builder_url(kz_json:object(), kz_term:ne_binary(), pos_integer(), kz_term:ne_binary()) -> kz_json:object().
number_builder_url(NumberJObj, Action, TimeLimit, Format) ->
    {'ok', [URL]} = io:fread("What URL to send the recording to at the end: ", "~s"),
    metaflow_jobj(NumberJObj, Action, TimeLimit, Format, kz_term:to_binary(URL)).

-spec metaflow_jobj(kz_json:object(), kz_term:ne_binary(), pos_integer(), kz_term:ne_binary(), kz_term:ne_binary()) -> kz_json:object().
metaflow_jobj(NumberJObj, Action, TimeLimit, Format, URL) ->
    kz_json:set_values([{<<"module">>, <<"record_call">>}
                       ,{<<"data">>, data(Action, TimeLimit, Format, URL)}
                       ], NumberJObj).

-spec data(kz_term:ne_binary(), pos_integer(), kz_term:ne_binary(), kz_term:ne_binary()) -> kz_json:object().
data(Action, TimeLimit, Format, URL) ->
    kz_json:from_list([{<<"action">>, Action}
                      ,{<<"time_limit">>, TimeLimit}
                      ,{<<"format">>, Format}
                      ,{<<"url">>, URL}
                      ]).
