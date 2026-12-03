create or replace function deadgames_internal.draft_play(p_room uuid,p_action uuid,p_revision bigint,p_payload jsonb) returns bigint
language plpgsql security definer set search_path='' as $$
declare
  u uuid:=auth.uid(); seat text; peer text; s jsonb; rev bigint; mode text; action text; phase text;
  board jsonb; tok text; round_no integer; current_move jsonb; cfg jsonb; ids jsonb; target text; idx integer; replace_key text;
begin
  if u is null or p_action is null or p_revision is null or p_payload is null
    or jsonb_typeof(p_payload)<>'object' or octet_length(p_payload::text)>32768 then
    raise exception 'INVALID_ACTION';
  end if;
  select gp.seat into seat from public.game_players gp where gp.room_id=p_room and gp.user_id=u;
  if seat is null then raise exception 'NOT_MEMBER'; end if;
  peer:=case seat when 'A' then 'B' else 'A' end;
  perform 1 from public.game_rooms where id=p_room and game_rooms.mode='games' for update;
  if not found then raise exception 'WRONG_MODE'; end if;
  select revision into rev from deadgames_internal.game_moves where room_id=p_room and actor_id=u and action_id=p_action;
  if found then return rev; end if;
  select state,revision into s,rev from deadgames_internal.game_state where room_id=p_room for update;
  if not found then raise exception 'STATE_MISSING'; end if;
  if rev<>p_revision then raise exception 'STALE_REVISION'; end if;

  cfg:=s->'meta';
  action:=p_payload->>'t';
  if cfg->>'status'<>'playing' then
    return deadgames_internal.draft_lobby_action(p_room,p_action,p_revision,p_payload);
  end if;
  board:=coalesce(s->'board',deadgames_internal.draft_board(s));
  phase:=board->>'phase';
  if action='rematch' then
    if phase is distinct from 'done' then raise exception 'INVALID_PHASE_OR_ACTION'; end if;
    s:=jsonb_set(s-'board','{moves}','{"A":{},"B":{}}');
    s:=jsonb_set(s,'{meta,seed}',to_jsonb(gen_random_uuid()::text));
    update public.game_rooms set status='playing' where id=p_room;
  else
    round_no:=(board->>'round')::integer;
    tok:=round_no::text;
    if (p_payload->'round') is distinct from to_jsonb(round_no) then raise exception 'INVALID_ROUND'; end if;
    current_move:=coalesce(s #> array['moves',seat,tok],'{}');
    if phase='hide' and action='hide' and not current_move ? 'hide' then
      ids:=p_payload->'ids';
      if jsonb_typeof(ids) is distinct from 'array' then raise exception 'INVALID_CARDS'; end if;
      if jsonb_array_length(ids)<>3 or (select count(distinct id) from jsonb_array_elements_text(ids) x(id))<>3 then
        raise exception 'INVALID_CARDS';
      end if;
      mode:=cfg->>'mode';
      if mode='balance' then
        idx:=case when cfg->>'order'='cycle' then (round_no-1)%4+1 else ceil(round_no*4.0/(cfg->>'rounds')::integer)::integer end;
      end if;
      if (select count(*) from jsonb_array_elements(ids) x
          join deadgames_internal.budget_catalog c on c.version=cfg->>'ver' and x=to_jsonb(c.item_id)
          where (mode='chaos' or c.price=(array[800,1600,3200,6400])[idx])
            and not exists(select 1 from jsonb_array_elements(board->'inv'->peer) i where i->>'id'=c.item_id))<>3 then
        raise exception 'INVALID_CARDS';
      end if;
      current_move:=current_move||jsonb_build_object('hide',ids);
    elsif phase='pick' and action='pick' and not current_move ? 'pick' then
      if (p_payload->'idx') is null or (p_payload->'idx') not in ('0'::jsonb,'1'::jsonb,'2'::jsonb) then raise exception 'INVALID_CARD'; end if;
      idx:=(p_payload->>'idx')::integer;
      target:=(s #> array['moves',peer,tok,'hide'])->>idx;
      current_move:=current_move||jsonb_build_object('pick',jsonb_build_object('idx',idx,'id',target));
    elsif phase='vote' and action='vote' and not current_move ? 'vote' then
      target:=p_payload->>'vote';
      if target is null or target not in ('R','O','X') then raise exception 'INVALID_VOTE'; end if;
      current_move:=current_move||jsonb_build_object('vote',target);
    elsif phase='choose' and action='choose' then
      replace_key:=p_payload->>'key';
      target:=p_payload->>'id';
      if target is null or not exists(select 1 from jsonb_array_elements(board->'dispute'->'pending') p
        where p->>'key'=replace_key and p->>'chooser'=seat and (p->'eligible') ? target) then raise exception 'INVALID_REPLACEMENT'; end if;
      current_move:=current_move||jsonb_build_object('repl',coalesce(current_move->'repl','{}')||jsonb_build_object(replace_key,target));
    elsif phase='recap' and action='ready' and not current_move ? 'ready' then
      current_move:=current_move||'{"ready":true}';
    else
      raise exception 'INVALID_PHASE_OR_ACTION';
    end if;

    s:=jsonb_set(s,array['moves',seat,tok],current_move);
  end if;

  board:=deadgames_internal.draft_board(s);
  s:=jsonb_set(s,'{board}',board);
  if board->>'phase'='done' then update public.game_rooms set status='finished' where id=p_room; end if;
  rev:=rev+1;
  update deadgames_internal.game_state set state=s,revision=rev,updated_at=now() where room_id=p_room;
  insert into deadgames_internal.game_moves(room_id,revision,actor_id,action_id,payload) values(p_room,rev,u,p_action,p_payload);
  perform deadgames_internal.draft_publish(p_room,rev,s);
  return rev;
end $$;

