begin;

create table deadgames_internal.room_controls (
  room_id uuid primary key references public.game_rooms(id) on delete cascade,
  started boolean not null default false,
  ready_a boolean not null default false,
  ready_b boolean not null default false,
  paused_at bigint,
  watch_token uuid unique,
  aliases text[] not null default '{}'
);
alter table deadgames_internal.room_controls enable row level security;
revoke all on deadgames_internal.room_controls from public, anon, authenticated;

create function deadgames_internal.publish_room_controls() returns trigger
language plpgsql security definer set search_path='' as $$
declare controls deadgames_internal.room_controls%rowtype; room_mode text;
begin
  select * into controls from deadgames_internal.room_controls where room_id=new.room_id;
  if not found then return new; end if;
  select mode into room_mode from public.game_rooms where id=new.room_id;
  new.snapshot:=new.snapshot||jsonb_build_object('roomControl',jsonb_build_object(
    'mode',room_mode,'started',controls.started,'ready',jsonb_build_object('A',controls.ready_a,'B',controls.ready_b),
    'paused',controls.paused_at is not null,'watchToken',controls.watch_token));
  return new;
end $$;
create trigger game_state_room_controls before insert or update on public.game_state
  for each row execute function deadgames_internal.publish_room_controls();
revoke all on function deadgames_internal.publish_room_controls() from public, anon, authenticated;

create function public.deadgames_create_controlled(p_mode text,p_code text,p_nick text,p_cfg jsonb,p_ver text)
returns uuid language plpgsql security definer set search_path='' as $$
declare target uuid;
begin
  if auth.uid() is null or jsonb_typeof(p_cfg) is distinct from 'object' or octet_length(p_cfg::text)>4096
    or (p_cfg ? 'series' and jsonb_typeof(p_cfg->'series') is distinct from 'boolean')
  then raise exception 'INVALID_CONFIG'; end if;
  if p_mode='budget' and (p_cfg->'exact'='true'::jsonb or p_cfg->'sharedLot'='true'::jsonb) then
    target:=public.deadgames_budget_create_exact(p_code,p_nick,p_cfg,p_ver);
  elsif p_cfg->'series'='true'::jsonb then
    target:=deadgames_internal.series_create(p_mode,p_code,p_nick,p_cfg,p_ver);
  elsif p_mode='games' then
    target:=deadgames_internal.draft_create(p_code,p_nick,p_cfg,p_ver);
  elsif p_mode='budget' then
    if coalesce(p_cfg->>'budget','') !~ '^[0-9]{4,5}$' or coalesce(p_cfg->>'max','') !~ '^[0-9]{1,2}$'
    then raise exception 'INVALID_CONFIG'; end if;
    target:=deadgames_internal.budget_create(p_code,p_nick,(p_cfg->>'budget')::integer,
      (p_cfg->>'max')::integer,p_cfg->>'hm',p_ver);
  else
    target:=deadgames_internal.side_game_create(p_mode,p_code,p_nick,p_cfg,p_ver);
  end if;
  insert into deadgames_internal.room_controls(room_id) values(target);
  update public.game_state set snapshot=snapshot where room_id=target;
  return target;
end $$;

create function public.deadgames_resolve_my_room(p_mode text,p_code text)
returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object('id',r.id,'mode',r.mode)
  from public.game_rooms r
    join deadgames_internal.room_controls c on c.room_id=r.id
    join public.game_players p on p.room_id=r.id and p.user_id=auth.uid()
  where r.code=p_code and (r.mode=p_mode or p_mode=any(c.aliases))
  order by (r.mode=p_mode) desc, r.created_at desc limit 1
$$;

create function public.deadgames_room_control(p_room uuid,p_revision bigint,p_payload jsonb)
returns bigint language plpgsql security definer set search_path='' as $$
declare
  actor text; game text; code text; target text:=p_payload->>'mode'; verb text:=p_payload->>'t';
  controls deadgames_internal.room_controls%rowtype; s jsonb; rev bigint;
  now_ms bigint:=(extract(epoch from clock_timestamp())*1000)::bigint;
  config jsonb; ver text; phase text; complete boolean;
begin
  if auth.uid() is null or jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text)>1024
  then raise exception 'INVALID_ACTION'; end if;
  select r.mode,p.seat,r.code into game,actor,code from public.game_rooms r join public.game_players p on p.room_id=r.id
    where r.id=p_room and p.user_id=auth.uid() for update of r;
  if not found then raise exception 'NOT_MEMBER'; end if;
  select state,revision into s,rev from deadgames_internal.game_state where room_id=p_room for update;
  if not found or rev<>p_revision then raise exception 'STALE_REVISION'; end if;
  -- Rooms made with an earlier client already use their original start rules.
  insert into deadgames_internal.room_controls(room_id,started) values(p_room,true) on conflict do nothing;
  select * into controls from deadgames_internal.room_controls where room_id=p_room;
  phase:=coalesce(s #>> '{meta,status}',s->>'phase');
  complete:=deadgames_internal.series_result_available(game,s);
  if verb='room_ready' then
    if controls.started or jsonb_typeof(p_payload->'ready') is distinct from 'boolean'
      or (select count(*) from public.game_players where room_id=p_room)<>2 then raise exception 'ROOM_SETTINGS_LOCKED'; end if;
    if actor='A' then controls.ready_a:=(p_payload->>'ready')::boolean;
    else controls.ready_b:=(p_payload->>'ready')::boolean; end if;
    controls.started:=controls.ready_a and controls.ready_b;
  elsif verb='room_pause' then
    if not controls.started or phase='lobby' or complete or controls.paused_at is not null
    then raise exception 'ROOM_SETTINGS_LOCKED'; end if;
    controls.paused_at:=now_ms;
  elsif verb='room_resume' then
    if controls.paused_at is null then raise exception 'ROOM_SETTINGS_LOCKED'; end if;
    if game='auctions' and coalesce((s->>'deadline')::bigint,0)>0 then
      s:=jsonb_set(s,'{deadline}',to_jsonb((s->>'deadline')::bigint+greatest(0,now_ms-controls.paused_at)));
    end if;
    controls.paused_at:=null;
  elsif verb in ('room_watch_on','room_watch_off') then
    if actor<>'A' then raise exception 'ROOM_HOST_ONLY'; end if;
    controls.watch_token:=case when verb='room_watch_on' then coalesce(controls.watch_token,gen_random_uuid()) end;
  elsif verb='room_switch' then
    if actor<>'A' then raise exception 'ROOM_HOST_ONLY'; end if;
    if controls.paused_at is not null or (controls.started and phase<>'lobby' and not complete)
      or exists(select 1 from deadgames_internal.match_series where room_id=p_room and result is null and complete)
    then raise exception 'ROOM_SETTINGS_LOCKED'; end if;
    if target is null or target not in ('games','budget','auctions','cards','guess') or target=game
    then raise exception 'INVALID_CONFIG'; end if;
    if (select count(*) from public.game_players where room_id=p_room)<>2
    then raise exception 'ROOM_SETTINGS_LOCKED'; end if;
    ver:=coalesce(s #>> '{meta,ver}',s->>'ver');
    delete from deadgames_internal.match_series where room_id=p_room;
    config:=case target
      when 'games' then '{"rounds":8,"mode":"balance","order":"ramp","hm":"same"}'
      when 'budget' then '{"budget":12000,"max":8,"hm":"same"}'
      when 'auctions' then '{"rounds":6,"budget":100,"timer":30,"hm":"same"}'
      when 'cards' then '{"cards":3,"deck":"solo","hm":"same"}'
      else '{"rounds":10,"kind":"all"}' end::jsonb;
    if target='games' then
      s:=jsonb_build_object('meta',deadgames_internal.draft_config(config)||jsonb_build_object(
        'status','lobby','seed',gen_random_uuid()::text,'ver',ver,'code',code),'hero','{}'::jsonb,'moves','{"A":{},"B":{}}'::jsonb);
    elsif target='budget' then
      s:=jsonb_build_object('cfg',config,'phase','build','ver',ver,'match',gen_random_uuid(),
        'picks','{}'::jsonb,'ready','{}'::jsonb,'score','{"A":0,"B":0}'::jsonb,
        'hero',jsonb_build_object('mode','same','seed',gen_random_uuid()::text,'pick','{}'::jsonb));
    else
      s:=deadgames_internal.side_game_init(target,deadgames_internal.side_game_config(target,config),ver,
        case target when 'auctions' then 'nominate' else 'play' end,'A');
    end if;
    update public.game_rooms set mode=target,status=case target when 'games' then 'lobby' else 'playing' end where id=p_room;
    controls.aliases:=array_append(array_remove(controls.aliases,game),game);
    controls.started:=false; controls.ready_a:=false; controls.ready_b:=false;
    game:=target;
  else
    raise exception 'INVALID_ACTION';
  end if;

  rev:=rev+1;
  update deadgames_internal.room_controls set started=controls.started,ready_a=controls.ready_a,ready_b=controls.ready_b,
    paused_at=controls.paused_at,watch_token=controls.watch_token,aliases=controls.aliases where room_id=p_room;
  update deadgames_internal.game_state set state=s,revision=rev,updated_at=now() where room_id=p_room;
  case game
    when 'games' then perform deadgames_internal.draft_publish(p_room,rev,s);
    when 'budget' then perform deadgames_internal.budget_publish(p_room,rev,s);
    else perform deadgames_internal.side_game_publish(p_room,rev,game,s);
  end case;
  return rev;
end $$;

create function deadgames_internal.reject_paused_state_changes() returns trigger
language plpgsql set search_path='' as $$
begin
  if new.state is distinct from old.state and exists(
    select 1 from deadgames_internal.room_controls where room_id=new.room_id and paused_at is not null
  ) then raise exception 'ROOM_PAUSED'; end if;
  return new;
end $$;
revoke all on function deadgames_internal.reject_paused_state_changes() from public, anon, authenticated;
create trigger game_state_reject_paused_changes before update of state on deadgames_internal.game_state
  for each row execute function deadgames_internal.reject_paused_state_changes();

create function public.deadgames_watch(p_token uuid)
returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object('mode',r.mode,'code',r.code,'revision',g.revision,
    'players',(select jsonb_object_agg(p.seat,p.nickname) from public.game_players p where p.room_id=r.id),
    'paused',c.paused_at is not null,'started',c.started,
    'phase',case when g.state ? 'hero' and r.mode<>'games' and g.state->>'phase'<>'lobby'
      and g.state #> '{hero,done}' is distinct from 'true'::jsonb then 'heroes'
      else coalesce(g.state #>> '{board,phase}',g.state #>> '{meta,status}',g.state->>'phase') end,
    'score',case when r.mode='guess' then g.state->'score' end,
    'lot',case when r.mode='auctions' and g.state->>'phase' in ('bid','sealed_bid')
      then (select item_id from deadgames_internal.budget_catalog
        where version=g.state->>'ver' and item_id=g.state->>'item') end,
    'bid',case when r.mode='auctions' and g.state->>'phase'='bid' then g.state #> '{bid,amount}' end,
    'round',coalesce(g.state #> '{board,round}',g.state->'round'),
    'finished',deadgames_internal.series_result_available(r.mode,g.state),
    'result',case when deadgames_internal.series_result_available(r.mode,g.state)
      then coalesce(ms.result,g.state->>'res',
        case when r.mode='guess' and g.state #>> '{score,A}' is not null then case
          when (g.state #>> '{score,A}')::int>(g.state #>> '{score,B}')::int then 'A'
          when (g.state #>> '{score,A}')::int<(g.state #>> '{score,B}')::int then 'B' else 'D' end end)
      end)
  from deadgames_internal.room_controls c join public.game_rooms r on r.id=c.room_id
    join deadgames_internal.game_state g on g.room_id=r.id
    left join deadgames_internal.match_series ms on ms.room_id=r.id
  where c.watch_token=p_token and auth.uid() is not null
$$;

revoke all on function public.deadgames_create_controlled(text,text,text,jsonb,text),
  public.deadgames_resolve_my_room(text,text), public.deadgames_room_control(uuid,bigint,jsonb), public.deadgames_watch(uuid)
  from public, anon, authenticated;
grant execute on function public.deadgames_create_controlled(text,text,text,jsonb,text),
  public.deadgames_resolve_my_room(text,text), public.deadgames_room_control(uuid,bigint,jsonb), public.deadgames_watch(uuid)
  to authenticated;

create or replace function deadgames_internal.room_action(scope text,room uuid,nonce uuid,expected bigint,p jsonb) returns bigint
language plpgsql security definer set search_path='' as $$
declare
  u uuid:=auth.uid(); seat text; game text; rev bigint; state jsonb; action text; report text;
  series deadgames_internal.match_series%rowtype; has_series boolean;
begin
  if u is null or nonce is null or expected is null or jsonb_typeof(p) is distinct from 'object'
    or octet_length(p::text)>32768 then raise exception 'INVALID_ACTION'; end if;
  select r.mode,g.seat into game,seat
    from public.game_rooms r join public.game_players g on g.room_id=r.id
    where r.id=room and g.user_id=u for update of r;
  if not found then raise exception 'NOT_MEMBER'; end if;
  if scope is null or not (scope=game or (scope='side' and game in ('auctions','cards','guess'))) then
    raise exception 'WRONG_MODE';
  end if;

  if exists(select 1 from deadgames_internal.room_controls c where c.room_id=room and c.paused_at is not null)
    then raise exception 'ROOM_PAUSED'; end if;
  if coalesce(p->>'t','')<>'config' and exists(select 1 from deadgames_internal.room_controls c where c.room_id=room and not c.started)
    then raise exception 'ROOM_NOT_READY'; end if;

  select * into series from deadgames_internal.match_series where room_id=room;
  has_series:=found;
  action:=p->>'t';
  if has_series then
    select revision into rev from deadgames_internal.game_moves where room_id=room and actor_id=u and action_id=nonce;
    if found then return rev; end if;
    select g.state,g.revision into state,rev from deadgames_internal.game_state g where g.room_id=room for update;
    if not found then raise exception 'STATE_MISSING'; end if;
    if rev<>expected then raise exception 'STALE_REVISION'; end if;
    if action in ('win','rematch') then raise exception 'SERIES_ACTION_REQUIRED'; end if;

    if action in ('series_report','series_next','series_restart') then
      if p->>'gameId' is distinct from series.game_id::text or not deadgames_internal.series_result_available(game,state) then
        raise exception 'SERIES_NOT_READY';
      end if;
      if action='series_report' then
        report:=p->>'result';
        if game='guess' or series.result is not null or report is null or report not in ('A','B','D') then
          raise exception 'SERIES_NOT_READY';
        end if;
        if seat='A' then series.vote_a:=report; else series.vote_b:=report; end if;
        if series.vote_a=series.vote_b then series.result:=report; end if;
        update deadgames_internal.match_series set
          vote_a=series.vote_a,vote_b=series.vote_b,result=series.result,
          wins_a=wins_a+case when series.result='A' then 1 else 0 end,
          wins_b=wins_b+case when series.result='B' then 1 else 0 end
          where room_id=room;
        rev:=rev+1;
        update deadgames_internal.game_state set revision=rev,updated_at=now() where room_id=room;
        update public.game_private_state set revision=rev,updated_at=now() where room_id=room;
        update public.game_state set revision=rev,updated_at=now() where room_id=room;
        insert into deadgames_internal.game_moves(room_id,revision,actor_id,action_id,payload) values(room,rev,u,nonce,p);
        return rev;
      end if;

      if series.result is null or ((action='series_restart') is distinct from (series.wins_a=2 or series.wins_b=2)) then
        raise exception 'SERIES_NOT_READY';
      end if;
      update deadgames_internal.match_series set game_id=gen_random_uuid(),
        game_number=case when action='series_restart' then 1 else game_number+1 end,
        wins_a=case when action='series_restart' then 0 else wins_a end,
        wins_b=case when action='series_restart' then 0 else wins_b end,
        vote_a=null,vote_b=null,result=null
        where room_id=room;
      -- Start the next game through the existing rematch rules with the same seats and settings.
      p:=jsonb_build_object('t','rematch','match',state->'match');
    elsif game='guess' and action='next' and state->>'phase'='reveal'
      and state->'round'=to_jsonb(jsonb_array_length(state->'qs'))
      and not (coalesce(state #> '{cfg,tieBreak}'='true'::jsonb,false) and state #> '{score,A}'=state #> '{score,B}') then
      -- If the underlying game action fails, its transaction also rolls back this result.
      report:=case
        when (state #>> '{score,A}')::integer > (state #>> '{score,B}')::integer then 'A'
        when (state #>> '{score,B}')::integer > (state #>> '{score,A}')::integer then 'B'
        else 'D' end;
      update deadgames_internal.match_series set result=report,
        wins_a=wins_a+case when report='A' then 1 else 0 end,
        wins_b=wins_b+case when report='B' then 1 else 0 end
        where room_id=room;
    end if;
  end if;

  if game='games' then return deadgames_internal.draft_play(room,nonce,expected,p); end if;
  if game='budget' then return deadgames_internal.budget_action(room,nonce,expected,p); end if;
  return deadgames_internal.side_game_action(room,nonce,expected,p);
end $$;

commit;
