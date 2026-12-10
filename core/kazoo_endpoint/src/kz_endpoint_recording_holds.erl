%%%-----------------------------------------------------------------------------
%%% @copyright (C) 2010-2020, 2600Hz
%%% @doc Notes where a hold leaves a gap in an endpoint recording.
%%%
%%% FreeSWITCH writes nothing while the recorded leg is held. An endpoint recording is
%%% stored by `kz_endpoint_recording', which keeps no state per call, so this watches the
%%% recorded leg's holds from RECORD_START to RECORD_STOP and adds `hold_gaps' to the
%%% recording's document once it is stored.
%%% @end
%%%-----------------------------------------------------------------------------
-module(kz_endpoint_recording_holds).

-behaviour(gen_listener).

-export([start_link/2
        ,handle_call_event/2
        ]).

-export([init/1
        ,handle_call/3
        ,handle_cast/2
        ,handle_info/2
        ,handle_event/2
        ,terminate/2
        ,code_change/3
        ]).

-include("kazoo_endpoint.hrl").

-define(BINDINGS(CallId), [{'call', [{'callid', CallId}
                                    ,{'restrict_to', ['CHANNEL_HOLD'
                                                     ,'CHANNEL_UNHOLD'
                                                     ,'RECORD_STOP'
                                                     ,'CHANNEL_DESTROY'
                                                     ]}
                                    ]}
                          ]).
-define(RESPONDERS, [{{?MODULE, 'handle_call_event'}, [{<<"*">>, <<"*">>}]}]).

-define(STOP_AFTER_DESTROY_MS, 30 * ?MILLISECONDS_IN_SECOND).
-define(DOC_ATTEMPTS, 10).
-define(DOC_RETRY_MS, ?MILLISECONDS_IN_SECOND).

-type state() :: #{media := kz_term:ne_binary()
                  ,started_at := integer()
                  ,hold_since := integer() | 'undefined'
                  ,holds := [{integer(), integer()}]
                  }.

-spec start_link(kz_term:ne_binary(), kz_term:ne_binary()) -> kz_types:startlink_ret().
start_link(CallId, MediaName) ->
    gen_listener:start_link(?MODULE
                           ,[{'bindings', ?BINDINGS(CallId)}
                            ,{'responders', ?RESPONDERS}
                            ]
                           ,[CallId, MediaName]
                           ).

-spec handle_call_event(kz_json:object(), kz_term:proplist()) -> 'ok'.
handle_call_event(JObj, Props) ->
    Pid = props:get_value('server', Props),
    case kz_util:get_event_type(JObj) of
        {<<"call_event">>, <<"CHANNEL_HOLD">>} -> gen_listener:cast(Pid, {'hold', now_ms()});
        {<<"call_event">>, <<"CHANNEL_UNHOLD">>} -> gen_listener:cast(Pid, {'unhold', now_ms()});
        {<<"call_event">>, <<"RECORD_STOP">>} -> gen_listener:cast(Pid, {'record_stop', now_ms(), JObj});
        {<<"call_event">>, <<"CHANNEL_DESTROY">>} -> gen_listener:cast(Pid, 'channel_destroyed');
        _ -> 'ok'
    end.

-spec init([kz_term:ne_binary()]) -> {'ok', state()}.
init([CallId, MediaName]) ->
    kz_util:put_callid(CallId),
    _ = erlang:send_after(kz_media_util:max_recording_time_limit() * ?MILLISECONDS_IN_SECOND + ?STOP_AFTER_DESTROY_MS
                         ,self()
                         ,'stop'
                         ),
    {'ok', #{media => MediaName
            ,started_at => now_ms()
            ,hold_since => 'undefined'
            ,holds => []
            }}.

-spec handle_call(any(), kz_term:pid_ref(), state()) -> kz_types:handle_call_ret_state(state()).
handle_call(_Request, _From, State) ->
    {'reply', {'error', 'not_implemented'}, State}.

-spec handle_cast(any(), state()) -> kz_types:handle_cast_ret_state(state()).
handle_cast({'hold', At}, #{hold_since := 'undefined'}=State) ->
    {'noreply', State#{hold_since => At}};
handle_cast({'unhold', At}, State) ->
    {'noreply', end_hold(At, State)};
handle_cast({'record_stop', StopAt, JObj}, #{media := MediaName}=State) ->
    case filename:basename(kz_call_event:application_response(JObj)) of
        MediaName ->
            #{holds := Holds, started_at := StartedAt} = end_hold(StopAt, State),
            Gaps = kzc_recording:file_gaps(Holds, StopAt, StartedAt, kz_call_event:recording_length(JObj)),
            maybe_note_gaps(Gaps, JObj, State);
        _Other -> {'noreply', State}
    end;
handle_cast('channel_destroyed', State) ->
    _ = erlang:send_after(?STOP_AFTER_DESTROY_MS, self(), 'stop'),
    {'noreply', State};
handle_cast(_Msg, State) ->
    {'noreply', State}.

-spec handle_info(any(), state()) -> kz_types:handle_info_ret_state(state()).
handle_info('stop', State) ->
    {'stop', 'normal', State};
handle_info({'note_gaps', Db, DocId, Gaps, Attempts}, State) ->
    note_gaps(Db, DocId, Gaps, Attempts, State);
handle_info(_Info, State) ->
    {'noreply', State}.

-spec handle_event(kz_json:object(), state()) -> gen_listener:handle_event_return().
handle_event(_JObj, _State) ->
    {'reply', []}.

-spec terminate(any(), state()) -> 'ok'.
terminate(_Reason, _State) -> 'ok'.

-spec code_change(any(), state(), any()) -> {'ok', state()}.
code_change(_OldVsn, State, _Extra) ->
    {'ok', State}.

-spec end_hold(integer(), state()) -> state().
end_hold(_At, #{hold_since := 'undefined'}=State) -> State;
end_hold(At, #{hold_since := Since, holds := Holds}=State) ->
    State#{hold_since => 'undefined'
          ,holds => [{Since, At} || At > Since] ++ Holds
          }.

-spec maybe_note_gaps([{non_neg_integer(), non_neg_integer()}], kz_json:object(), state()) ->
                             kz_types:handle_cast_ret_state(state()).
maybe_note_gaps([], _JObj, State) -> {'stop', 'normal', State};
maybe_note_gaps(Gaps, JObj, State) ->
    AccountId = kz_call_event:account_id(JObj),
    {Year, Month, _} = erlang:date(),
    Db = kz_util:format_account_modb(kazoo_modb:get_modb(AccountId, Year, Month), 'encoded'),
    DocId = kz_call_event:custom_channel_var(JObj, <<"Media-Recording-ID">>),
    note_gaps(Db, DocId, kzc_recording:hold_gaps_json(Gaps), ?DOC_ATTEMPTS, State).

%% kz_endpoint_recording stores the document on the same RECORD_STOP, maybe on another node.
%% Wait for it rather than create it: it isn't stored over a document that already exists.
-spec note_gaps(kz_term:ne_binary(), kz_term:api_ne_binary(), kz_json:objects(), non_neg_integer(), state()) ->
                       {'noreply', state()} | {'stop', 'normal', state()}.
note_gaps(_Db, 'undefined', _Gaps, _Attempts, State) -> {'stop', 'normal', State};
note_gaps(_Db, DocId, _Gaps, 0, State) ->
    lager:info("recording ~s was not stored in time to note its holds", [DocId]),
    {'stop', 'normal', State};
note_gaps(Db, DocId, Gaps, Attempts, State) ->
    case kz_datamgr:open_doc(Db, DocId) of
        {'ok', _Doc} ->
            Update = [{'update', [{<<"hold_gaps">>, Gaps}]}
                     ,{'ensure_saved', 'true'}
                     ],
            case kz_datamgr:update_doc(Db, DocId, Update) of
                {'ok', _} -> lager:debug("noted ~b holds on recording ~s", [length(Gaps), DocId]);
                {'error', _E} -> lager:info("failed to note holds on recording ~s: ~p", [DocId, _E])
            end,
            {'stop', 'normal', State};
        {'error', 'not_found'} ->
            _ = erlang:send_after(?DOC_RETRY_MS, self(), {'note_gaps', Db, DocId, Gaps, Attempts - 1}),
            {'noreply', State};
        {'error', _E} ->
            lager:info("failed to open recording ~s to note its holds: ~p", [DocId, _E]),
            {'stop', 'normal', State}
    end.

-spec now_ms() -> integer().
now_ms() -> erlang:monotonic_time('millisecond').
