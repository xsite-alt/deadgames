create function public.deadgames_budget_create_exact(p_code text,p_nick text,p_cfg jsonb,p_ver text)
returns uuid language plpgsql security definer set search_path='' as $$
declare room uuid; snapshot jsonb;
begin
  if auth.uid() is null or jsonb_typeof(p_cfg) is distinct from 'object'
    or octet_length(p_cfg::text)>4096 or p_cfg->'exact' is distinct from 'true'::jsonb
    or coalesce(p_cfg->>'budget','') !~ '^[0-9]{4,5}$'
    or coalesce(p_cfg->>'max','') !~ '^[0-9]{1,2}$'
    or (p_cfg ? 'series' and jsonb_typeof(p_cfg->'series') is distinct from 'boolean')
  then raise exception 'INVALID_CONFIG'; end if;
  room:=deadgames_internal.budget_create(p_code,p_nick,(p_cfg->>'budget')::integer,
    (p_cfg->>'max')::integer,p_cfg->>'hm',p_ver);
  update deadgames_internal.game_state set state=jsonb_set(state,'{cfg,exact}','true')
    where room_id=room returning state into snapshot;
  if p_cfg->'series'='true'::jsonb then
    insert into deadgames_internal.match_series(room_id) values(room);
  end if;
  perform deadgames_internal.budget_publish(room,0,snapshot);
  return room;
end $$;
revoke all on function public.deadgames_budget_create_exact(text,text,jsonb,text) from public,anon,authenticated;
grant execute on function public.deadgames_budget_create_exact(text,text,jsonb,text) to authenticated;

create function deadgames_internal.validate_exact_budget() returns trigger
language plpgsql set search_path='' as $$
declare seat text; total bigint;
begin
  if new.state #> '{cfg,exact}' is distinct from 'true'::jsonb then return new; end if;
  foreach seat in array array['A','B'] loop
    if new.state #> array['ready',seat]='true'::jsonb
      and old.state #> array['ready',seat] is distinct from 'true'::jsonb then
      select coalesce(sum(c.price),0) into total
        from jsonb_array_elements_text(new.state #> array['picks',seat]) as item(id)
        join deadgames_internal.budget_catalog c on c.item_id=item.id and c.version=new.state->>'ver';
      if total<>(new.state #>> '{cfg,budget}')::integer then raise exception 'EXACT_BUDGET_REQUIRED'; end if;
    end if;
  end loop;
  return new;
end $$;
revoke all on function deadgames_internal.validate_exact_budget() from public,anon,authenticated;
create trigger enforce_exact_budget before update of state on deadgames_internal.game_state
  for each row execute function deadgames_internal.validate_exact_budget();

create or replace function public.deadgames_room_configure(
  p_room uuid, p_action uuid, p_revision bigint, p_payload jsonb
) returns bigint
language plpgsql security definer set search_path='' as $$
declare
  actor uuid := auth.uid();
  game text;
  seat text;
  rev bigint;
  s jsonb;
  cfg jsonb := p_payload->'cfg';
  phase text;
  replay boolean := p_payload->>'t' = 'room_replay';
  series deadgames_internal.match_series%rowtype;
  has_series boolean;
  restart_series boolean;
  hero jsonb;
  first_seat text;
  budget integer;
begin
  if actor is null or p_action is null or p_revision is null
    or jsonb_typeof(cfg) is distinct from 'object' or octet_length(p_payload::text)>4096
    or coalesce(p_payload->>'t','') not in ('room_config','room_replay')
  then raise exception 'INVALID_CONFIG'; end if;

  select r.mode,g.seat into game,seat
    from public.game_rooms r join public.game_players g on g.room_id=r.id
    where r.id=p_room and g.user_id=actor for update of r;
  if not found then raise exception 'NOT_MEMBER'; end if;
  if seat<>'A' then raise exception 'ROOM_HOST_ONLY'; end if;

  select revision into rev from deadgames_internal.game_moves
    where room_id=p_room and actor_id=actor and action_id=p_action;
  if found then return rev; end if;
  select state,revision into s,rev from deadgames_internal.game_state where room_id=p_room for update;
  if not found then raise exception 'STATE_MISSING'; end if;
  if rev<>p_revision then raise exception 'STALE_REVISION'; end if;
  phase:=s->>'phase';
  select * into series from deadgames_internal.match_series where room_id=p_room;
  has_series:=found;
  if replay then
    if not deadgames_internal.series_result_available(game,s) then raise exception 'ROOM_SETTINGS_LOCKED'; end if;
    if has_series and (series.result is null or p_payload->>'gameId' is distinct from series.game_id::text)
    then raise exception 'SERIES_NOT_READY'; end if;
  elsif not coalesce(case game
    when 'games' then s #>> '{meta,status}'='lobby'
      or (s #>> '{meta,status}'='heroes' and s->'hero'='{}'::jsonb)
    when 'guess' then deadgames_internal.guess_settings_open(s)
    else phase='lobby' or (phase in ('nominate','build','play')
      and s #> '{hero,pick}'='{}'::jsonb and coalesce(s #>> '{hero,done}','false')='false')
    end,false) then raise exception 'ROOM_SETTINGS_LOCKED';
  end if;

  if not replay and cfg ? 'series' then
    if jsonb_typeof(cfg->'series') is distinct from 'boolean' then raise exception 'INVALID_CONFIG'; end if;
    if cfg->'series'='true'::jsonb then
      insert into deadgames_internal.match_series(room_id) values(p_room) on conflict do nothing;
    elsif has_series then
      delete from deadgames_internal.match_series where room_id=p_room;
    end if;
  elsif replay and has_series then
    restart_series:=series.wins_a=2 or series.wins_b=2;
    update deadgames_internal.match_series set game_id=gen_random_uuid(),
      game_number=case when restart_series then 1 else game_number+1 end,
      wins_a=case when restart_series then 0 else wins_a end,
      wins_b=case when restart_series then 0 else wins_b end,
      vote_a=null,vote_b=null,result=null where room_id=p_room;
  end if;

  if game='games' then
    if coalesce(cfg->>'rounds','') !~ '^[0-9]{1,2}$' then raise exception 'INVALID_CONFIG'; end if;
    cfg:=deadgames_internal.draft_config(cfg);
    if replay then
      s:=(s-'board'-'bans')||jsonb_build_object(
        'meta',((s->'meta')-array['hA','hB'])||jsonb_build_object('status','heroes','seed',gen_random_uuid()::text),
        'hero','{}'::jsonb,'moves','{"A":{},"B":{}}'::jsonb);
    end if;
    s:=jsonb_set(s,'{meta}',s->'meta'||cfg);
  elsif game='budget' then
    if coalesce(cfg->>'budget','') !~ '^[0-9]{4,5}$' or coalesce(cfg->>'max','') !~ '^[0-9]{1,2}$'
      or coalesce(cfg->>'hm','') not in ('same','diff') then raise exception 'INVALID_CONFIG'; end if;
    budget:=(cfg->>'budget')::integer;
    if budget not between 3200 and 69600 or budget%800<>0 or (cfg->>'max')::integer not between 4 and 12
    then raise exception 'INVALID_CONFIG'; end if;
    if cfg ? 'exact' and jsonb_typeof(cfg->'exact') is distinct from 'boolean' then raise exception 'INVALID_CONFIG'; end if;
    cfg:=jsonb_build_object('budget',budget,'max',(cfg->>'max')::integer,'hm',cfg->>'hm',
      'exact',coalesce(cfg->'exact',s #> '{cfg,exact}','false'::jsonb));
    hero:=jsonb_build_object('mode',cfg->>'hm','seed',gen_random_uuid()::text,'pick','{}'::jsonb);
    s:=(s-'res')||jsonb_build_object('cfg',cfg,'phase',case when replay then 'build' else phase end,
      'hero',hero,'picks','{}'::jsonb,'ready','{}'::jsonb);
    if replay then s:=s||jsonb_build_object('match',gen_random_uuid()); end if;
  else
    cfg:=deadgames_internal.side_game_config(game,cfg);
    first_seat:=case when game='auctions' and replay and s->>'first'='A' then 'B'
      else coalesce(case when not replay then s->>'first' end,'A') end;
    if replay then phase:=case when game='auctions' then 'nominate' else 'play' end; end if;
    s:=deadgames_internal.side_game_init(game,cfg,s->>'ver',phase,first_seat);
  end if;

  if replay then update public.game_rooms set status='playing' where id=p_room; end if;
  rev:=rev+1;
  update deadgames_internal.game_state set state=s,revision=rev,updated_at=now() where room_id=p_room;
  insert into deadgames_internal.game_moves(room_id,revision,actor_id,action_id,payload)
    values(p_room,rev,actor,p_action,p_payload);
  case game
    when 'games' then perform deadgames_internal.draft_publish(p_room,rev,s);
    when 'budget' then perform deadgames_internal.budget_publish(p_room,rev,s);
    else perform deadgames_internal.side_game_publish(p_room,rev,game,s);
  end case;
  return rev;
end $$;

