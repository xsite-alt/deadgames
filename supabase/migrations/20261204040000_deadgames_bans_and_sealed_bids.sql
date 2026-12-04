-- Optional draft bans and sealed auction bids. Existing matches keep their saved rules.
begin;

create or replace function deadgames_internal.draft_config(p jsonb) returns jsonb language plpgsql immutable set search_path='' as $$
declare n integer; m text; o text; h text;
begin
 n:=(p->>'rounds')::integer; m:=p->>'mode'; o:=p->>'order'; h:=p->>'hm';
 if n is null or n not between 4 and 12 or m is null or m not in ('balance','chaos') or o is null or o not in ('ramp','cycle') or h is null or h not in ('same','diff') then raise exception 'INVALID_CONFIG'; end if;
 if p ? 'itemBans' and jsonb_typeof(p->'itemBans') is distinct from 'boolean' then
   raise exception 'INVALID_CONFIG';
 end if;
 return jsonb_build_object('rounds',n,'mode',m,'order',o,'hm',h,
   'itemBans',coalesce(p->'itemBans','false'::jsonb));
end $$;

create or replace function deadgames_internal.draft_bans(s jsonb) returns jsonb
language sql immutable set search_path='' as $$
  select coalesce(jsonb_agg(distinct id order by id),'[]'::jsonb)
  from jsonb_each_text(case when s #> '{meta,itemBans}'='true'::jsonb
    then coalesce(s->'bans','{}'::jsonb) else '{}'::jsonb end) as bans(seat,id)
  where id<>''
$$;

create or replace function deadgames_internal.draft_replacements(p_ver text,p_inv jsonb,p_victim text,p_limit boolean,p_banned jsonb)
returns jsonb language sql stable set search_path='' as $$
  with owned as (
    select c.* from jsonb_array_elements(p_inv) x
    join deadgames_internal.budget_catalog c on c.version=p_ver and c.item_id=x->>'id'
  ), victim as (
    select c.price,c.active from deadgames_internal.budget_catalog c
    where c.version=p_ver and c.item_id=p_victim
  ), options as (
    select c.item_id,c.draft_order,c.active=(v.active and not p_limit) as same_type
    from deadgames_internal.budget_catalog c cross join victim v
    where c.version=p_ver and c.price=v.price and c.item_id<>p_victim
      and not (p_banned ? c.item_id)
      and not exists (select 1 from owned o where o.components && c.components)
      and (not c.active or (select count(*) from owned where active)<4)
  )
  select coalesce(jsonb_agg(item_id order by draft_order,item_id) filter(where same_type),
                  jsonb_agg(item_id order by draft_order,item_id),'[]'::jsonb)
  from options
$$;

create or replace function deadgames_internal.draft_board(p_state jsonb) returns jsonb
language plpgsql stable set search_path='' as $$
declare
  cfg jsonb:=p_state->'meta'; moves jsonb:=p_state->'moves'; ver text:=cfg->>'ver'; seed text:=cfg->>'seed';
  inv jsonb:='{"A":[],"B":[]}'; history jsonb:='[]'; phase text:='hide'; round_no integer;
  move_a jsonb; move_b jsonb; seat text; owner text; chooser text; cur jsonb; next_inv jsonb;
  pick text; victim record; victims jsonb; own_victims jsonb; rejected boolean;
  votes jsonb; method text; coin integer; pending jsonb; resolved jsonb; dispute jsonb;
  banned jsonb:=deadgames_internal.draft_bans(p_state); options jsonb; replacement text; replacement_key text; waiting boolean;
begin
  if cfg->'itemBans'='true'::jsonb and not (coalesce(p_state->'bans','{}'::jsonb) ?& array['A','B']) then
    return jsonb_build_object('round',1,'phase','ban','inv',inv,'finished',false,
      'dispute',null,'history',history);
  end if;
  for r in 1..(cfg->>'rounds')::integer loop
    round_no:=r;
    dispute:=null;
    move_a:=coalesce(moves #> array['A',r::text],'{}');
    move_b:=coalesce(moves #> array['B',r::text],'{}');
    if not (move_a ? 'hide' and move_b ? 'hide') then
      phase:='hide';
      exit;
    end if;
    if not (move_a ? 'pick' and move_b ? 'pick') then
      phase:='pick';
      -- The selected card is merged into the player's own view by draft_publish.
      exit;
    end if;

    victims:='{"A":[],"B":[]}';
    foreach seat in array array['A','B'] loop
      pick:=moves #>> array[seat,r::text,'pick','id'];
      with owned as (
        select c.* from jsonb_array_elements(inv->seat) x
        join deadgames_internal.budget_catalog c on c.version=ver and c.item_id=x->>'id'
      ), candidate as (
        select c.* from deadgames_internal.budget_catalog c where c.version=ver and c.item_id=pick
      ), conflicts as (
        select case when o.item_id=any(c.components) then o.item_id else c.item_id end as id,
               not (o.item_id=any(c.components)) as is_pick, false as limited
        from owned o cross join candidate c where o.components && c.components and o.item_id<>c.item_id
      ), limit_conflict as (
        select c.item_id as id, true as is_pick, true as limited from candidate c
        where c.active and not exists(select 1 from conflicts where is_pick)
          and (select count(*) from owned o where o.active and not exists(select 1 from conflicts f where f.id=o.item_id))>=4
      )
      select coalesce(jsonb_agg(jsonb_build_object('id',id,'isPick',is_pick,'limit',limited) order by is_pick,id collate "C"),'[]')
      into own_victims from (select distinct * from conflicts union all select * from limit_conflict) c;
      victims:=jsonb_set(victims,array[seat],own_victims);
    end loop;

    votes:=jsonb_build_object('A',move_a->'vote','B',move_b->'vote');
    waiting:=false;
    method:=null;
    coin:=null;
    if victims<>'{"A":[],"B":[]}' then
      waiting:=not (move_a ? 'vote' and move_b ? 'vote');
      if not waiting then
        if move_a->>'vote'=move_b->>'vote' then
          method:=move_a->>'vote';
        else
          coin:=(deadgames_internal.draft_hash(seed||':coin:'||r)%2)::integer;
          method:=case when coin=0 then move_a->>'vote' else move_b->>'vote' end;
        end if;
      end if;
    end if;

    next_inv:=inv;
    pending:='[]';
    resolved:='[]';
    if not waiting then
      foreach owner in array array['A','B'] loop
        pick:=moves #>> array[owner,r::text,'pick','id'];
        cur:=inv->owner;
        rejected:=exists(select 1 from jsonb_array_elements(victims->owner) x where (x->>'isPick')::boolean);
        if not rejected then
          cur:=cur||jsonb_build_array(jsonb_build_object('id',pick,'round',r));
        end if;
        for victim in select x->>'id' id,(x->>'isPick')::boolean is_pick,(x->>'limit')::boolean limited
                      from jsonb_array_elements(victims->owner) x loop
          if not victim.is_pick then
            select coalesce(jsonb_agg(x order by n),'[]') into cur
            from jsonb_array_elements(cur) with ordinality as e(x,n) where x->>'id'<>victim.id;
          end if;
          options:=deadgames_internal.draft_replacements(ver,cur,victim.id,victim.limited,banned);
          chooser:=case method when 'O' then owner when 'X' then case owner when 'A' then 'B' else 'A' end end;
          replacement_key:=owner||'_'||victim.id;
          replacement:=null;
          if jsonb_array_length(options)>0 then
            if method='R' then
              replacement:=options->>((deadgames_internal.draft_hash(seed||':'||r||':'||replacement_key)%jsonb_array_length(options))::integer);
            else
              replacement:=moves #>> array[chooser,r::text,'repl',replacement_key];
              if replacement is null or not options ? replacement then
                pending:=pending||jsonb_build_array(jsonb_build_object('owner',owner,'victim',victim.id,'chooser',chooser,'key',replacement_key,'eligible',options));
                continue;
              end if;
            end if;
          end if;
          if replacement is not null then
            cur:=cur||jsonb_build_array(jsonb_build_object('id',replacement,'round',r,'from',victim.id,'repl',true));
          end if;
          resolved:=resolved||jsonb_build_array(jsonb_build_object('owner',owner,'victim',victim.id,'isPick',victim.is_pick,
              'limit',victim.limited,'replacement',replacement,'method',method,'chooser',chooser,'coin',coin,'round',r));
        end loop;
        next_inv:=jsonb_set(next_inv,array[owner],cur);
      end loop;
    end if;

    if waiting or jsonb_array_length(pending)>0 then
      phase:=case when waiting then 'vote' else 'choose' end;
      foreach seat in array array['A','B'] loop
        inv:=jsonb_set(inv,array[seat],(inv->seat)||jsonb_build_array(jsonb_build_object('id',moves #>> array[seat,r::text,'pick','id'],'round',r)));
      end loop;
    else
      phase:='recap';
      inv:=next_inv;
      history:=history||resolved;
    end if;
    if victims<>'{"A":[],"B":[]}' then
      dispute:=jsonb_build_object('stage',case when phase='recap' then 'done' else phase end,
        'victims',victims,'votes',votes,'method',method,'coin',coin,'pending',pending,'resolved',resolved);
    end if;
    exit when phase<>'recap' or not (move_a ? 'ready' and move_b ? 'ready');
    if r=(cfg->>'rounds')::integer then phase:='done'; end if;
  end loop;
  return jsonb_build_object('round',round_no,'phase',phase,'inv',inv,'finished',phase='done','dispute',dispute,'history',history);
end $$;

create or replace function deadgames_internal.draft_publish(r uuid,v bigint,s jsonb) returns void
language plpgsql set search_path='' as $$
declare shared jsonb; pl record; own jsonb; hp jsonb; board jsonb; visible_moves jsonb; last_round text; phase text; seat text; m jsonb;
begin
  hp:=coalesce(s->'hero','{}');
  if s->'meta'->>'status'='heroes' and not (hp ? 'A' and hp ? 'B') then
    hp:=coalesce((select jsonb_object_agg(key,true) from jsonb_each(hp)),'{}');
  end if;
  shared:=jsonb_build_object('meta',s->'meta','hero',hp);
  if s #> '{meta,itemBans}'='true'::jsonb then
    shared:=shared||jsonb_build_object('banReady',jsonb_build_object(
      'A',coalesce((s->'bans') ? 'A',false),'B',coalesce((s->'bans') ? 'B',false)));
    if (s->'bans') ?& array['A','B'] then
      shared:=shared||jsonb_build_object('bannedItems',deadgames_internal.draft_bans(s));
    end if;
  end if;
  if s->'meta'->>'status'='playing' then
    board:=coalesce(s->'board',deadgames_internal.draft_board(s));
    visible_moves:=s->'moves';
    last_round:=board->>'round';
    phase:=board->>'phase';
    foreach seat in array array['A','B'] loop
      m:=visible_moves #> array[seat,last_round];
      if phase in ('hide','pick') and m ? 'hide' then
        m:='{"hide":[null,null,null]}'::jsonb||case when m ? 'pick' then '{"pick":{"idx":-1}}'::jsonb else '{}'::jsonb end;
        visible_moves:=jsonb_set(visible_moves,array[seat,last_round],m);
      elsif phase='vote' and m ? 'vote' then
        visible_moves:=jsonb_set(visible_moves,array[seat,last_round,'vote'],'true');
        board:=jsonb_set(board,array['dispute','votes',seat],'true');
      end if;
    end loop;
    shared:=shared||jsonb_build_object('board',board,'moves',visible_moves);
  end if;
  insert into public.game_state(room_id,revision,snapshot) values(r,v,shared)
  on conflict(room_id) do update set revision=excluded.revision,snapshot=excluded.snapshot,updated_at=now();
  for pl in select * from public.game_players where room_id=r loop
    own:=jsonb_build_object('hero_pick',s->'hero'->pl.seat);
    if phase in ('hide','pick') then
      own:=own||jsonb_build_object('move',s #> array['moves',pl.seat,last_round]);
    end if;
    insert into public.game_private_state(room_id,user_id,revision,snapshot) values(r,pl.user_id,v,own)
    on conflict(room_id,user_id) do update set revision=excluded.revision,snapshot=excluded.snapshot,updated_at=now();
  end loop;
end $$;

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
    s:=jsonb_set(s-'board'-'bans','{moves}','{"A":{},"B":{}}');
    s:=jsonb_set(s,'{meta,seed}',to_jsonb(gen_random_uuid()::text));
    update public.game_rooms set status='playing' where id=p_room;
  elsif phase='ban' and action='ban' then
    if p_payload->>'match' is distinct from cfg->>'seed' then raise exception 'INVALID_ROUND'; end if;
    if (s->'bans') ? seat or jsonb_typeof(p_payload->'id') is distinct from 'string' then
      raise exception 'INVALID_BAN';
    end if;
    target:=p_payload->>'id';
    if target<>'' and not exists(select 1 from deadgames_internal.budget_catalog c
      where c.version=cfg->>'ver' and c.item_id=target) then raise exception 'INVALID_BAN'; end if;
    s:=s||jsonb_build_object('bans',coalesce(s->'bans','{}'::jsonb)||jsonb_build_object(seat,target));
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
            and not (deadgames_internal.draft_bans(s) ? c.item_id)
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

create or replace function deadgames_internal.side_game_config(game text,cfg jsonb) returns jsonb
language plpgsql immutable set search_path='' as $$
declare rounds integer; budget integer; timer integer; cards integer; kind text; hm text;
begin
  if jsonb_typeof(cfg) is distinct from 'object' then raise exception 'INVALID_CONFIG'; end if;
  hm:=cfg->>'hm';
  if game in ('cards','auctions') and (hm is null or hm not in ('same','diff')) then raise exception 'INVALID_CONFIG'; end if;
  if game='cards' then
    if coalesce(cfg->>'cards','') !~ '^[1-5]$' then raise exception 'INVALID_CONFIG'; end if;
    cards:=(cfg->>'cards')::integer;
    return jsonb_build_object('cards',cards,'hm',hm);
  end if;
  if coalesce(cfg->>'rounds','') !~ '^[0-9]{1,2}$' then raise exception 'INVALID_CONFIG'; end if;
  rounds:=(cfg->>'rounds')::integer;
  if game='auctions' then
    if coalesce(cfg->>'budget','') !~ '^[0-9]{2,3}$' or coalesce(cfg->>'timer','') !~ '^[0-9]{1,2}$' then
      raise exception 'INVALID_CONFIG';
    end if;
    budget:=(cfg->>'budget')::integer;
    timer:=(cfg->>'timer')::integer;
    if rounds not between 2 and 12 or rounds%2<>0 or budget not between 20 and 500 or budget%10<>0 or timer not in (0,15,30,60) then
      raise exception 'INVALID_CONFIG';
    end if;
    if cfg ? 'sealedBids' and jsonb_typeof(cfg->'sealedBids') is distinct from 'boolean' then
      raise exception 'INVALID_CONFIG';
    end if;
    return jsonb_build_object('rounds',rounds,'budget',budget,'timer',timer,'hm',hm,
      'sealedBids',coalesce(cfg->'sealedBids','false'::jsonb));
  end if;
  if game='guess' then
    kind:=cfg->>'kind';
    if rounds not in (5,10,15,20) or kind is null or kind not in ('all','stats','pixel','fake') then raise exception 'INVALID_CONFIG'; end if;
    return jsonb_build_object('rounds',rounds,'kind',kind);
  end if;
  raise exception 'WRONG_MODE';
end $$;

create or replace function deadgames_internal.auction_settle(s jsonb) returns jsonb
language plpgsql stable set search_path='' as $$
declare
  buyer text:=coalesce(nullif(s #>> '{bid,by}',''),s->>'nominator');
  cost integer:=(s #>> '{bid,amount}')::integer; inventory jsonb:=s->'won'->buyer;
  entry jsonb:=jsonb_build_object('round',s->'round','id',s->>'item','price',cost);
  victims jsonb:=deadgames_internal.auction_conflicts(s->>'ver',inventory,s->>'item');
begin
  if s ? 'sealed' then
    entry:=entry||jsonb_build_object('offers',jsonb_build_object(
      'A',coalesce(s #> '{sealed,A}','0'::jsonb),'B',coalesce(s #> '{sealed,B}','0'::jsonb)));
    s:=s-'sealed';
  end if;
  s:=jsonb_set(s,array['money',buyer],to_jsonb((s->'money'->>buyer)::integer-cost));
  s:=jsonb_set(s,array['won',buyer],inventory||jsonb_build_array(entry));
  s:=jsonb_set(s,'{log}',(s->'log')||jsonb_build_array(entry||jsonb_build_object('winner',buyer)))-'rep';
  if victims='[]' then return deadgames_internal.auction_advance(s); end if;
  return s||jsonb_build_object('phase','dispute','turn','','deadline',0,'bid','{"amount":0,"by":""}'::jsonb,
    'dp',jsonb_build_object('owner',buyer,'item',s->>'item','before',inventory,'bought',entry,
      'round',s->'round','victims',victims,'votes','{}'::jsonb,'repl','{}'::jsonb));
end $$;

create or replace function deadgames_internal.auction_sealed_step(s jsonb,seat text,p jsonb,server_now bigint)
returns jsonb language plpgsql stable set search_path='' as $$
declare
  action text:=p->>'t'; deadline bigint:=(s->>'deadline')::bigint;
  offers jsonb:=s->'sealed'; a integer; b integer; amount integer; buyer text;
begin
  if p->'round' is distinct from s->'round' then raise exception 'INVALID_ROUND'; end if;
  if action is null or action not in ('sealed_bid','pass','timeout') then raise exception 'INVALID_PHASE_OR_ACTION'; end if;
  -- Once the timer expires, resolve only the offers already accepted.
  if deadline=0 or server_now<deadline then
    if action='timeout' then raise exception 'TIMER_PENDING'; end if;
    if offers ? seat then raise exception 'INVALID_PHASE_OR_ACTION'; end if;
    if action='pass' then
      amount:=0;
    else
      if jsonb_typeof(p->'amount') is distinct from 'number'
        or coalesce(p->>'amount','') !~ '^[1-9][0-9]{0,2}$' then raise exception 'INVALID_SEALED_BID'; end if;
      amount:=(p->>'amount')::integer;
      if amount>(s->'money'->>seat)::integer then raise exception 'INVALID_SEALED_BID'; end if;
    end if;
    offers:=jsonb_set(offers,array[seat],to_jsonb(amount));
    s:=jsonb_set(s,'{sealed}',offers);
    if not (offers ?& array['A','B']) then return s; end if;
  end if;
  a:=coalesce((offers->>'A')::integer,0);
  b:=coalesce((offers->>'B')::integer,0);
  buyer:=case when a>b then 'A' when b>a then 'B' else s->>'nominator' end;
  return deadgames_internal.auction_settle(s||jsonb_build_object(
    'bid',jsonb_build_object('amount',greatest(a,b),'by',buyer)));
end $$;

create or replace function deadgames_internal.auction_step(s jsonb,seat text,p jsonb,server_now bigint) returns jsonb
language plpgsql volatile set search_path='' as $$
declare
  action text:=p->>'t'; phase text:=s->>'phase'; other_seat text:=case seat when 'A' then 'B' else 'A' end;
  amount integer; item text:=p->>'id'; vote text:=p->>'v'; key text:=p->>'key'; next_deadline bigint;
  dp jsonb:=s->'dp'; plan jsonb; owner text; repl jsonb; deadline bigint:=(s->>'deadline')::bigint;
begin
  if action='rematch' and phase='done' then
    return deadgames_internal.side_game_init('auctions',s->'cfg',s->>'ver','nominate',
      case s->>'first' when 'A' then 'B' else 'A' end,s->'hero');
  end if;
  next_deadline:=case when (s #>> '{cfg,timer}')::integer=0 then 0 else server_now+(s #>> '{cfg,timer}')::integer*1000 end;
  if action='nominate' and phase='nominate' and seat=s->>'nominator' then
    if not exists(select 1 from deadgames_internal.budget_catalog c where c.version=s->>'ver' and c.item_id=item)
      or exists(select 1 from jsonb_array_elements(s->'log') l where l->>'id'=item) then raise exception 'INVALID_ITEM'; end if;
    if s #> '{cfg,sealedBids}'='true'::jsonb then
      return (s-'rep')||jsonb_build_object('phase','sealed_bid','item',item,'turn','',
        'deadline',next_deadline,'sealed','{}'::jsonb);
    end if;
    return (s-'rep')||jsonb_build_object('phase','bid','item',item,'turn',other_seat,'deadline',next_deadline);
  end if;
  if phase='sealed_bid' then
    return deadgames_internal.auction_sealed_step(s,seat,p,server_now);
  end if;
  if phase='bid' and action='timeout' then
    if deadline>0 and server_now>=deadline then return deadgames_internal.auction_settle(s); end if;
    raise exception 'TIMER_PENDING';
  end if;
  if phase='bid' and action in ('bid','pass') and seat=s->>'turn' then
    if action='pass' or (deadline>0 and server_now>=deadline) then return deadgames_internal.auction_settle(s); end if;
    if coalesce(p->>'amount','') !~ '^[0-9]{1,3}(\.[0-9]{1,10})?$' then raise exception 'INVALID_BID'; end if;
    amount:=floor((p->>'amount')::numeric);
    if amount<=(s #>> '{bid,amount}')::integer or amount>(s->'money'->>seat)::integer then raise exception 'INVALID_BID'; end if;
    return s||jsonb_build_object('bid',jsonb_build_object('amount',amount,'by',seat),'turn',other_seat,'deadline',next_deadline);
  end if;

  if phase<>'dispute' or action is null or action not in ('vote','choose') then raise exception 'INVALID_PHASE_OR_ACTION'; end if;
  if action='vote' then
    if vote is null or vote not in ('R','O','X') or dp->'votes' ? seat then raise exception 'INVALID_PHASE_OR_ACTION'; end if;
    s:=jsonb_set(s,array['dp','votes',seat],to_jsonb(vote));
  else
    plan:=deadgames_internal.auction_plan(s);
    if item is null or not exists(select 1 from jsonb_array_elements(plan->'pend') x
      where x->>'key'=key and x->>'chooser'=seat and (x->'eligible') ? item) then raise exception 'INVALID_REPLACEMENT'; end if;
    s:=jsonb_set(s,array['dp','repl',key],to_jsonb(item));
  end if;
  plan:=deadgames_internal.auction_plan(s);
  if (plan->>'waitVote')::boolean or jsonb_array_length(plan->'pend')>0 then return s; end if;

  owner:=dp->>'owner';
  s:=jsonb_set(s,array['won',owner],plan->'inventory');
  for repl in select value from jsonb_array_elements(plan->'resolved') where value->>'replacement' is not null loop
    s:=jsonb_set(s,'{log}', (s->'log')||jsonb_build_array(jsonb_build_object('round',s->'round','price',0,'winner',owner,
      'id',repl->>'replacement','from',repl->>'victim')));
  end loop;
  return deadgames_internal.auction_advance(s||jsonb_build_object('rep',plan->'resolved'));
end $$;

create or replace function deadgames_internal.side_game_publish(room uuid,rev bigint,game text,s jsonb) returns void
language plpgsql volatile set search_path='' as $$
declare
  shared jsonb:=s-'sealed'; own jsonb; player record; phase text:=s->>'phase'; slot_hero jsonb:=s->'hero';
  hero_picks jsonb; q jsonb; clue jsonb; matchup jsonb; pos integer;
begin
  if slot_hero is not null and not coalesce((slot_hero->>'done')::boolean,false) then
    select coalesce(jsonb_object_agg(key,true),'{}') into hero_picks from jsonb_each(slot_hero->'pick');
    shared:=jsonb_set(shared,'{hero,pick}',hero_picks);
  end if;
  if game='cards' then
    shared:=shared-'deck'-'ptr';
    if phase='lobby' or not coalesce((slot_hero->>'done')::boolean,false) then shared:=shared-'cur'; end if;
  elsif game='guess' then
    shared:=(shared-'qs')||jsonb_build_object('total',jsonb_array_length(s->'qs'));
    if phase='play' then shared:=shared-'ans'; end if;
    if phase in ('play','reveal') then
      q:=s->'qs'->((s->>'round')::integer-1);
      matchup:=q;
      if phase='play' then
        matchup:=matchup-'right';
        if q->>'kind'<>'fake' then matchup:=matchup-'id'; end if;
      end if;
      if phase='play' and q->>'kind'<>'fake' then
        select g.clue into clue from deadgames_internal.guess_catalog g where g.version=s->>'ver' and g.item_id=q->>'id';
        if q->>'kind'='pixel' then
          pos:=least(5,jsonb_array_length(s->'wrong'));
          matchup:=matchup||jsonb_build_object('pixels',clue->'pixels'->pos);
        else
          matchup:=matchup||jsonb_build_object('stats',clue->'stats','slot',clue->>'slot','tier',clue->'tier');
        end if;
      end if;
      shared:=shared||jsonb_build_object('question',matchup);
    end if;
  elsif phase='sealed_bid' then
    shared:=(shared-'seed')||jsonb_build_object('bidReady',jsonb_build_object(
      'A',(s->'sealed') ? 'A','B',(s->'sealed') ? 'B'));
  elsif phase='dispute' then
    shared:=(shared||jsonb_build_object('plan',deadgames_internal.auction_plan(s)))-'seed';
    if not (s->'dp'->'votes' ? 'A' and s->'dp'->'votes' ? 'B') then
      select coalesce(jsonb_object_agg(key,true),'{}') into hero_picks from jsonb_each(s->'dp'->'votes');
      shared:=jsonb_set(shared,'{dp,votes}',hero_picks);
    end if;
  else
    shared:=shared-'seed';
  end if;

  insert into public.game_state(room_id,revision,snapshot) values(room,rev,shared)
    on conflict(room_id) do update set revision=excluded.revision,snapshot=excluded.snapshot,updated_at=now();
  for player in select * from public.game_players where room_id=room loop
    own:='{}';
    if slot_hero is not null then own:=jsonb_build_object('hero_pick',slot_hero->'pick'->player.seat); end if;
    if game='guess' and phase='play' then own:=jsonb_build_object('answer',s->'ans'->player.seat); end if;
    if game='auctions' and phase='sealed_bid' and (s->'sealed') ? player.seat then
      own:=own||jsonb_build_object('sealed_amount',s->'sealed'->player.seat);
    end if;
    insert into public.game_private_state(room_id,user_id,revision,snapshot) values(room,player.user_id,rev,own)
      on conflict(room_id,user_id) do update set revision=excluded.revision,snapshot=excluded.snapshot,updated_at=now();
  end loop;
end $$;

revoke all on function deadgames_internal.draft_bans(jsonb),
  deadgames_internal.draft_replacements(text,jsonb,text,boolean,jsonb),
  deadgames_internal.auction_sealed_step(jsonb,text,jsonb,bigint) from public,anon,authenticated;

commit;
