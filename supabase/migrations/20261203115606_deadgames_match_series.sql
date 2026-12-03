create function deadgames_internal.series_create(game text,code text,nick text,cfg jsonb,ver text) returns uuid
language plpgsql security definer set search_path='' as $$
declare r uuid;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  if jsonb_typeof(cfg) is distinct from 'object' or octet_length(cfg::text)>4096 then raise exception 'INVALID_CONFIG'; end if;
  if game='games' then
    r:=deadgames_internal.draft_create(code,nick,cfg,ver);
  elsif game='budget' then
    if coalesce(cfg->>'budget','') !~ '^[0-9]{4,5}$' or coalesce(cfg->>'max','') !~ '^[0-9]{1,2}$' then
      raise exception 'INVALID_CONFIG';
    end if;
    r:=deadgames_internal.budget_create(code,nick,(cfg->>'budget')::integer,(cfg->>'max')::integer,cfg->>'hm',ver);
  elsif game in ('auctions','cards','guess') then
    r:=deadgames_internal.side_game_create(game,code,nick,cfg,ver);
  else
    raise exception 'WRONG_MODE';
  end if;
  insert into deadgames_internal.match_series(room_id) values(r);
  update public.game_state set snapshot=snapshot where room_id=r;
  return r;
end $$;

create function deadgames_internal.room_action(scope text,room uuid,nonce uuid,expected bigint,p jsonb) returns bigint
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
      and state->'round'=to_jsonb(jsonb_array_length(state->'qs')) then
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

create function public.deadgames_series_create(p_mode text,p_code text,p_nick text,p_cfg jsonb,p_ver text) returns uuid
language sql security invoker set search_path='' as $$
  select deadgames_internal.series_create(p_mode,p_code,p_nick,p_cfg,p_ver)
$$;

create or replace function public.deadgames_draft_action(p_room uuid,p_action uuid,p_revision bigint,p_payload jsonb) returns bigint
language sql security invoker set search_path='' as $$
  select deadgames_internal.room_action('games',p_room,p_action,p_revision,p_payload)
$$;

create or replace function public.deadgames_budget_action(p_room uuid,p_action uuid,p_revision bigint,p_payload jsonb) returns bigint
language sql security invoker set search_path='' as $$
  select deadgames_internal.room_action('budget',p_room,p_action,p_revision,p_payload)
$$;

create or replace function public.deadgames_side_action(p_room uuid,p_action uuid,p_revision bigint,p_payload jsonb) returns bigint
language sql security invoker set search_path='' as $$
  select deadgames_internal.room_action('side',p_room,p_action,p_revision,p_payload)
$$;

revoke all on function deadgames_internal.series_result_available(text,jsonb),deadgames_internal.publish_series(),
  deadgames_internal.series_create(text,text,text,jsonb,text),deadgames_internal.room_action(text,uuid,uuid,bigint,jsonb),
  public.deadgames_series_create(text,text,text,jsonb,text),
  deadgames_internal.draft_play(uuid,uuid,bigint,jsonb),deadgames_internal.budget_action(uuid,uuid,bigint,jsonb),
  deadgames_internal.side_game_action(uuid,uuid,bigint,jsonb) from public,anon,authenticated;
grant execute on function deadgames_internal.series_create(text,text,text,jsonb,text),
  deadgames_internal.room_action(text,uuid,uuid,bigint,jsonb),public.deadgames_series_create(text,text,text,jsonb,text) to authenticated;
