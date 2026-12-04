begin;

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
    if coalesce(cfg->>'deck','solo') not in ('solo','team','chaos') then raise exception 'INVALID_CONFIG'; end if;
    return jsonb_build_object('cards',cards,'hm',hm,'deck',coalesce(cfg->>'deck','solo'));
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
    if exists(select 1 from jsonb_each(cfg) where key in ('secretGoal','lastChance','finalShop') and jsonb_typeof(value)<>'boolean') then
      raise exception 'INVALID_CONFIG';
    end if;
    return jsonb_build_object('rounds',rounds,'budget',budget,'timer',timer,'hm',hm,
      'sealedBids',coalesce(cfg->'sealedBids','false'::jsonb),
      'secretGoal',coalesce(cfg->'secretGoal','false'::jsonb),'lastChance',coalesce(cfg->'lastChance','false'::jsonb),
      'finalShop',coalesce(cfg->'finalShop','false'::jsonb));
  end if;
  if game='guess' then
    kind:=cfg->>'kind';
    if rounds not in (5,10,15,20) or kind is null or kind not in ('all','stats','pixel','fake') then raise exception 'INVALID_CONFIG'; end if;
    if cfg ? 'tieBreak' and jsonb_typeof(cfg->'tieBreak') is distinct from 'boolean' then raise exception 'INVALID_CONFIG'; end if;
    if cfg ? 'risk' and jsonb_typeof(cfg->'risk') is distinct from 'boolean' then raise exception 'INVALID_CONFIG'; end if;
    return jsonb_build_object('rounds',rounds,'kind',kind,
      'tieBreak',coalesce(cfg->'tieBreak','false'::jsonb),'risk',coalesce(cfg->'risk','false'::jsonb));
  end if;
  raise exception 'WRONG_MODE';
end $$;

create or replace function deadgames_internal.guess_step(s jsonb,seat text,p jsonb) returns jsonb
language plpgsql volatile set search_path='' as $$
declare
  action text:=p->>'t'; phase text:=s->>'phase'; n integer:=(s->>'round')::integer;
  q jsonb:=s->'qs'->(n-1); correct text:=coalesce(q->>'right',q->>'id'); item text:=p->>'id';
  answers jsonb:=s->'ans'; wrong jsonb:=s->'wrong'; choice record; extra integer:=1; tiebreak_question jsonb; correct_count integer;
begin
  if action='rematch' and phase='done' then
    return deadgames_internal.side_game_init('guess',s->'cfg',s->>'ver','play','A');
  end if;
  if p->'round' is distinct from to_jsonb(n) then raise exception 'INVALID_ROUND'; end if;
  if action='next' and phase='reveal' then
    if n>=jsonb_array_length(s->'qs') then
      if s #> '{cfg,tieBreak}' is distinct from 'true'::jsonb or s #> '{score,A}' is distinct from s #> '{score,B}' then
        return s||'{"phase":"done"}';
      end if;
      select fresh into tiebreak_question
        from jsonb_array_elements(deadgames_internal.guess_questions(s->>'ver','{"kind":"stats","rounds":5}')) fresh
        order by exists(select 1 from jsonb_array_elements(s->'qs') old where old->>'id'=fresh->>'id')
        limit 1;
      s:=s||jsonb_build_object('qs',(s->'qs')||jsonb_build_array(tiebreak_question),'tieBreak',true);
    end if;
    return (s-'hint')||jsonb_build_object('round',n+1,'ans','{}'::jsonb,'wrong','[]'::jsonb,'phase','play');
  end if;
  if action='hint' and phase='play' and q->>'kind'='pixel' and s #> '{cfg,risk}'='true'::jsonb
    and not coalesce(s->'hint'='true'::jsonb,false) and not answers ? seat then
    return s||'{"hint":true}';
  end if;
  if action is distinct from 'answer' or phase<>'play' or item is null or not q->'opts' ? item then
    raise exception 'INVALID_PHASE_OR_ACTION';
  end if;
  if q->>'kind'='pixel' and s #> '{cfg,risk}'='true'::jsonb then
    if answers ? seat or wrong ? item then raise exception 'INVALID_PHASE_OR_ACTION'; end if;
    answers:=answers||jsonb_build_object(seat,jsonb_build_object('id',item,'n',1));
    s:=s||jsonb_build_object('ans',answers);
    if item=correct then
      s:=jsonb_set(s,array['score',seat],to_jsonb((s->'score'->>seat)::integer+
        case when s->'hint'='true'::jsonb or jsonb_array_length(wrong)>0 then 2 else 3 end));
      return s||'{"phase":"reveal"}';
    end if;
    s:=s||jsonb_build_object('wrong',wrong||to_jsonb(item));
    if answers ? 'A' and answers ? 'B' then return s||'{"phase":"reveal"}'; end if;
    return s;
  end if;
  if q->>'kind'='pixel' then
    if wrong ? item then raise exception 'INVALID_PHASE_OR_ACTION'; end if;
    if item<>correct then return jsonb_set(s,'{wrong}',wrong||to_jsonb(item)); end if;
    s:=jsonb_set(s,array['score',seat],to_jsonb((s->'score'->>seat)::integer+greatest(1,3-jsonb_array_length(wrong))));
    return s||jsonb_build_object('phase','reveal','ans',jsonb_build_object(seat,jsonb_build_object('id',item,'n',1)));
  end if;
  if answers ? seat then raise exception 'INVALID_PHASE_OR_ACTION'; end if;
  answers:=answers||jsonb_build_object(seat,jsonb_build_object('id',item,'n',case when answers='{}' then 1 else 2 end));
  s:=jsonb_set(s,'{ans}',answers);
  if not (answers ? 'A' and answers ? 'B') then return s; end if;
  if s->'tieBreak'='true'::jsonb then
    select count(*) into correct_count from jsonb_each(answers) where value->>'id'=correct;
    if correct_count=1 then
      select key into seat from jsonb_each(answers) where value->>'id'=correct;
      s:=jsonb_set(s,array['score',seat],to_jsonb((s->'score'->>seat)::integer+1));
    end if;
    return s||'{"phase":"reveal"}';
  end if;
  for choice in select key from jsonb_each(answers) where value->>'id'=correct order by (value->>'n')::integer loop
    s:=jsonb_set(s,array['score',choice.key],to_jsonb((s->'score'->>choice.key)::integer+1+extra));
    extra:=0;
  end loop;
  return s||'{"phase":"reveal"}';
end $$;

create or replace function deadgames_internal.side_game_init(game text,cfg jsonb,ver text,phase text,first_seat text,hero jsonb default null)
returns jsonb language plpgsql volatile set search_path='' as $$
declare s jsonb; deck jsonb;
begin
  s:=jsonb_build_object('cfg',cfg,'ver',ver,'phase',phase,'match',gen_random_uuid());
  if game in ('auctions','cards') then
    s:=s||jsonb_build_object('hero',coalesce(hero,jsonb_build_object('mode',cfg->>'hm','seed',gen_random_uuid()::text,'pick','{}'::jsonb)));
  end if;
  if game='auctions' then
    return s||jsonb_build_object('seed',gen_random_uuid()::text,'round',1,'first',first_seat,'nominator',first_seat,
      'item','','turn','','deadline',0,'bid','{"amount":0,"by":""}'::jsonb,
      'money',jsonb_build_object('A',cfg->'budget','B',cfg->'budget'),'won','{"A":[],"B":[]}'::jsonb,'log','[]'::jsonb);
  elsif game='cards' then
    select jsonb_agg(n order by random()) into deck from generate_series(
      case when cfg->>'deck'='team' then 18 else 0 end,
      case when cfg->>'deck' in ('team','chaos') then 31 else 17 end) n;
    return s||jsonb_build_object('deck',deck,'ptr',1,'cur',deck->0,'tgt','A',
      'got','{"A":[],"B":[]}'::jsonb,'tok','{"A":{"r":1,"s":1},"B":{"r":1,"s":1}}'::jsonb);
  end if;
  return s||jsonb_build_object('round',1,'qs',deadgames_internal.guess_questions(ver,cfg),'ans','{}'::jsonb,
    'score','{"A":0,"B":0}'::jsonb,'wrong','[]'::jsonb);
end $$;

create function deadgames_internal.auction_goal(s jsonb,player text) returns integer
language sql immutable set search_path='' as $$
  select (get_byte(decode(md5(s->>'seed'),'hex'),0) + case player when 'A' then 0 else 1 end)%2
$$;
revoke all on function deadgames_internal.auction_goal(jsonb,text) from public,anon,authenticated;

create or replace function deadgames_internal.auction_advance(s jsonb) returns jsonb
language plpgsql stable set search_path='' as $$
declare
  finished boolean:=(s->>'round')::integer >= (s #>> '{cfg,rounds}')::integer;
  player text; target integer; success boolean;
begin
  s:=(s-'dp'-'sealed')||jsonb_build_object(
    'phase','nominate','round',least((s->>'round')::integer+1,(s #>> '{cfg,rounds}')::integer),
    'nominator',case s->>'nominator' when 'A' then 'B' else 'A' end,
    'item','','turn','','deadline',0,'bid','{"amount":0,"by":""}'::jsonb);
  if not finished then return s; end if;
  if jsonb_array_length(coalesce(s->'unsold','[]'))>0 and s->'lastRound' is null then
    return s||jsonb_build_object('phase','last_chance');
  end if;
  if s #> '{cfg,secretGoal}'='true'::jsonb then
    s:=s||'{"goals":{}}';
    foreach player in array array['A','B'] loop
      target:=deadgames_internal.auction_goal(s,player);
      select case target when 0 then count(*) filter(where (entry->>'price')::integer between 1 and 5)>=1
        else count(*) filter(where (entry->>'price')::integer>0)>=2 end into success
        from jsonb_array_elements(s->'log') entry where entry->>'winner'=player and not entry ? 'from';
      s:=jsonb_set(s,array['goals',player],jsonb_build_object('id',target,'earned',success));
      if success then s:=jsonb_set(s,array['money',player],to_jsonb((s->'money'->>player)::integer+10)); end if;
    end loop;
  end if;
  return s||case when s #> '{cfg,finalShop}'='true'::jsonb then '{"phase":"shop","shopReady":{}}'::jsonb else '{"phase":"done"}'::jsonb end;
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
          pos:=least(5,greatest(jsonb_array_length(s->'wrong'),case when s->'hint'='true'::jsonb then 1 else 0 end));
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
    if game='auctions' and s #> '{cfg,secretGoal}'='true'::jsonb then
      own:=own||jsonb_build_object('auctionGoal',deadgames_internal.auction_goal(s,player.seat));
    end if;
    if slot_hero is not null then own:=own||jsonb_build_object('hero_pick',slot_hero->'pick'->player.seat); end if;
    if game='guess' and phase='play' then own:=jsonb_build_object('answer',s->'ans'->player.seat); end if;
    if game='auctions' and phase='sealed_bid' and (s->'sealed') ? player.seat then
      own:=own||jsonb_build_object('sealed_amount',s->'sealed'->player.seat);
    end if;
    insert into public.game_private_state(room_id,user_id,revision,snapshot) values(room,player.user_id,rev,own)
      on conflict(room_id,user_id) do update set revision=excluded.revision,snapshot=excluded.snapshot,updated_at=now();
  end loop;
end $$;

create or replace function deadgames_internal.guess_settings_open(s jsonb) returns boolean
language sql immutable set search_path='' as $$
  select coalesce(s->>'phase'='lobby' or (s->>'phase'='play' and s->>'round'='1'
    and s->'hint' is distinct from 'true'::jsonb and s->'ans'='{}'::jsonb and s->'wrong'='[]'::jsonb),false)
$$;


create or replace function deadgames_internal.auction_settle(s jsonb) returns jsonb
language plpgsql stable set search_path='' as $$
declare
  buyer text:=coalesce(nullif(s #>> '{bid,by}',''),s->>'nominator');
  cost integer:=(s #>> '{bid,amount}')::integer; inventory jsonb:=s->'won'->buyer;
  entry jsonb:=jsonb_build_object('round',s->'round','id',s->>'item','price',cost);
  victims jsonb:=deadgames_internal.auction_conflicts(s->>'ver',inventory,s->>'item');
begin
  if cost=0 and s #> '{cfg,lastChance}'='true'::jsonb then
    s:=s||jsonb_build_object('unsold',coalesce(s->'unsold','[]')||jsonb_build_array(s->>'item'));
    return deadgames_internal.auction_advance(s);
  end if;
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

create or replace function deadgames_internal.auction_step(s jsonb,seat text,p jsonb,server_now bigint) returns jsonb
language plpgsql volatile set search_path='' as $$
declare
  action text:=p->>'t'; phase text:=s->>'phase'; other_seat text:=case seat when 'A' then 'B' else 'A' end;
  amount integer; inventory jsonb; entry jsonb; item text:=p->>'id'; vote text:=p->>'v'; key text:=p->>'key'; next_deadline bigint;
  dp jsonb:=s->'dp'; plan jsonb; owner text; repl jsonb; deadline bigint:=(s->>'deadline')::bigint;
begin
  if action='rematch' and phase='done' then
    return deadgames_internal.side_game_init('auctions',s->'cfg',s->>'ver','nominate',
      case s->>'first' when 'A' then 'B' else 'A' end,s->'hero');
  end if;
  next_deadline:=case when (s #>> '{cfg,timer}')::integer=0 then 0 else server_now+(s #>> '{cfg,timer}')::integer*1000 end;
  if phase='last_chance' and seat=s->>'nominator' then
    if action='skip_last' then return deadgames_internal.auction_advance(s||'{"lastRound":true}'); end if;
    if action='last_lot' and s->'unsold' ? item then
      s:=s||jsonb_build_object('lastRound',true,'round',(s->>'round')::integer+1);
      if s #> '{cfg,sealedBids}'='true'::jsonb then
        return s||jsonb_build_object('phase','sealed_bid','item',item,'turn','','deadline',next_deadline,'sealed','{}'::jsonb);
      end if;
      return s||jsonb_build_object('phase','bid','item',item,'turn',other_seat,'deadline',next_deadline);
    end if;
  end if;
  if phase='shop' and not s->'shopReady' ? seat then
    if action='shop_done' then
      s:=jsonb_set(s,array['shopReady',seat],'true');
      if s->'shopReady' ?& array['A','B'] then s:=s||'{"phase":"done"}'; end if;
      return s;
    end if;
    if action='shop_buy' then
      inventory:=s->'won'->seat;
      select price/100 into amount from deadgames_internal.budget_catalog
        where version=s->>'ver' and item_id=item;
      if amount is null or amount>(s->'money'->>seat)::integer or jsonb_array_length(inventory)>=12
        or exists(select 1 from jsonb_array_elements(inventory) owned where owned->>'id'=item)
        or deadgames_internal.auction_conflicts(s->>'ver',inventory,item)<>'[]'::jsonb then raise exception 'INVALID_ITEM'; end if;
      entry:=jsonb_build_object('id',item,'price',amount,'round',s->'round','shop',true);
      s:=jsonb_set(s,array['money',seat],to_jsonb((s->'money'->>seat)::integer-amount));
      s:=jsonb_set(s,array['won',seat],inventory||jsonb_build_array(entry));
      return jsonb_set(s,'{log}',s->'log'||jsonb_build_array(entry||jsonb_build_object('winner',seat)));
    end if;
  end if;
  if action='nominate' and phase='nominate' and seat=s->>'nominator' then
    if not exists(select 1 from deadgames_internal.budget_catalog c where c.version=s->>'ver' and c.item_id=item)
      or coalesce(s->'unsold','[]') ? item or exists(select 1 from jsonb_array_elements(s->'log') l where l->>'id'=item) then raise exception 'INVALID_ITEM'; end if;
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

create function deadgames_internal.budget_common_lot(catalog_version text) returns text
language plpgsql volatile set search_path='' as $$
declare result text;
begin
  select item_id into result from deadgames_internal.budget_catalog
  where version=catalog_version and price=800 and not active order by random() limit 1;
  if result is null then raise exception 'INVALID_CONFIG'; end if;
  return result;
end $$;
revoke all on function deadgames_internal.budget_common_lot(text) from public,anon,authenticated;

create or replace function public.deadgames_budget_create_exact(p_code text,p_nick text,p_cfg jsonb,p_ver text)
returns uuid language plpgsql security definer set search_path='' as $$
declare room uuid; snapshot jsonb; mode jsonb;
begin
  if auth.uid() is null or jsonb_typeof(p_cfg) is distinct from 'object'
    or octet_length(p_cfg::text)>4096
    or (p_cfg ? 'exact' and jsonb_typeof(p_cfg->'exact') is distinct from 'boolean')
    or (p_cfg ? 'sharedLot' and jsonb_typeof(p_cfg->'sharedLot') is distinct from 'boolean')
    or not (coalesce(p_cfg->'exact'='true'::jsonb,false) or coalesce(p_cfg->'sharedLot'='true'::jsonb,false))
    or coalesce(p_cfg->>'budget','') !~ '^[0-9]{4,5}$'
    or coalesce(p_cfg->>'max','') !~ '^[0-9]{1,2}$'
    or (p_cfg ? 'series' and jsonb_typeof(p_cfg->'series') is distinct from 'boolean')
  then raise exception 'INVALID_CONFIG'; end if;
  room:=deadgames_internal.budget_create(p_code,p_nick,(p_cfg->>'budget')::integer,
    (p_cfg->>'max')::integer,p_cfg->>'hm',p_ver);
  mode:=jsonb_build_object('exact',coalesce(p_cfg->'exact','false'),'sharedLot',coalesce(p_cfg->'sharedLot','false'));
  if mode->'sharedLot'='true'::jsonb then
    mode:=mode||jsonb_build_object('lot',deadgames_internal.budget_common_lot(p_ver));
  end if;
  update deadgames_internal.game_state set state=jsonb_set(state,'{cfg}',(state->'cfg')||mode)
    where room_id=room returning state into snapshot;
  if p_cfg->'series'='true'::jsonb then
    insert into deadgames_internal.match_series(room_id) values(room);
  end if;
  perform deadgames_internal.budget_publish(room,0,snapshot);
  return room;
end $$;
revoke all on function public.deadgames_budget_create_exact(text,text,jsonb,text) from public,anon,authenticated;
grant execute on function public.deadgames_budget_create_exact(text,text,jsonb,text) to authenticated;

create or replace function deadgames_internal.validate_exact_budget() returns trigger
language plpgsql set search_path='' as $$
declare seat text; total bigint;
begin
  if new.state #> '{cfg,exact}' is distinct from 'true'::jsonb
    and new.state #> '{cfg,sharedLot}' is distinct from 'true'::jsonb then return new; end if;
  foreach seat in array array['A','B'] loop
    if new.state #> array['ready',seat]='true'::jsonb
      and old.state #> array['ready',seat] is distinct from 'true'::jsonb then
      if new.state #> '{cfg,sharedLot}'='true'::jsonb and
        not coalesce((new.state #> array['picks',seat]) ? (new.state #>> '{cfg,lot}'),false)
      then raise exception 'SHARED_LOT_REQUIRED'; end if;
      if new.state #> '{cfg,exact}'='true'::jsonb then
      select coalesce(sum(c.price),0) into total
          from jsonb_array_elements_text(new.state #> array['picks',seat]) as item(id)
          join deadgames_internal.budget_catalog c on c.item_id=item.id and c.version=new.state->>'ver';
        if total<>(new.state #>> '{cfg,budget}')::integer then raise exception 'EXACT_BUDGET_REQUIRED'; end if;
      end if;
    end if;
  end loop;
  return new;
end $$;
revoke all on function deadgames_internal.validate_exact_budget() from public,anon,authenticated;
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
    if cfg ? 'sharedLot' and jsonb_typeof(cfg->'sharedLot') is distinct from 'boolean' then raise exception 'INVALID_CONFIG'; end if;
    if cfg ? 'exact' and jsonb_typeof(cfg->'exact') is distinct from 'boolean' then raise exception 'INVALID_CONFIG'; end if;
    cfg:=jsonb_build_object('budget',budget,'max',(cfg->>'max')::integer,'hm',cfg->>'hm',
      'exact',coalesce(cfg->'exact',s #> '{cfg,exact}','false'::jsonb),
      'sharedLot',coalesce(cfg->'sharedLot',s #> '{cfg,sharedLot}','false'::jsonb));
    if cfg->'sharedLot'='true'::jsonb then
      cfg:=cfg||jsonb_build_object('lot',deadgames_internal.budget_common_lot(s->>'ver'));
    end if;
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


create or replace function deadgames_internal.draft_config(p jsonb) returns jsonb language plpgsql immutable set search_path='' as $$
declare n integer; m text; o text; h text;
begin
 n:=(p->>'rounds')::integer; m:=p->>'mode'; o:=p->>'order'; h:=p->>'hm';
 if n is null or n not between 4 and 12 or m is null or m not in ('balance','chaos') or o is null or o not in ('ramp','cycle') or h is null or h not in ('same','diff') then raise exception 'INVALID_CONFIG'; end if;
 if p ? 'mirror' and jsonb_typeof(p->'mirror') is distinct from 'boolean' then raise exception 'INVALID_CONFIG'; end if;
 if p ? 'itemBans' and jsonb_typeof(p->'itemBans') is distinct from 'boolean' then
   raise exception 'INVALID_CONFIG';
 end if;
 return jsonb_build_object('rounds',n,'mode',m,'order',o,'hm',h,
   'itemBans',coalesce(p->'itemBans','false'::jsonb),'mirror',coalesce(p->'mirror','false'::jsonb));
end $$;

create or replace function deadgames_internal.draft_board(p_state jsonb) returns jsonb
language plpgsql stable set search_path='' as $$
declare
  cfg jsonb:=p_state->'meta'; moves jsonb:=p_state->'moves'; ver text:=cfg->>'ver'; seed text:=cfg->>'seed';
  inv jsonb:='{"A":[],"B":[]}'; history jsonb:='[]'; phase text:='hide'; round_no integer;
  move_a jsonb; move_b jsonb; seat text; owner text; chooser text; cur jsonb; next_inv jsonb;
  swapped jsonb:='[]'; pick_a text; pick_b text; pick text; victim record; victims jsonb; own_victims jsonb; rejected boolean;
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

    if cfg->'mirror'='true'::jsonb and
      coalesce(move_a #> '{pick,mirror}'='true'::jsonb,false) <> coalesce(move_b #> '{pick,mirror}'='true'::jsonb,false) then
      pick_a:=move_a #>> '{pick,id}';
      pick_b:=move_b #>> '{pick,id}';
      if not exists(select 1 from jsonb_array_elements(inv->'A') i where i->>'id'=pick_b)
        and not exists(select 1 from jsonb_array_elements(inv->'B') i where i->>'id'=pick_a) then
        moves:=jsonb_set(moves,array['A',r::text,'pick','id'],to_jsonb(pick_b));
        moves:=jsonb_set(moves,array['B',r::text,'pick','id'],to_jsonb(pick_a));
        swapped:=swapped||to_jsonb(r);
      end if;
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
  return jsonb_build_object('round',round_no,'phase',phase,'inv',inv,'finished',phase='done','dispute',dispute,'history',history,'mirrorRounds',swapped);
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
      if p_payload->'mirror'='true'::jsonb then
        if cfg->'mirror' is distinct from 'true'::jsonb or exists(
          select 1 from jsonb_each(s #> array['moves',seat]) previous
          where previous.value #> '{pick,mirror}'='true'::jsonb)
        then raise exception 'INVALID_CARD'; end if;
        current_move:=jsonb_set(current_move,'{pick,mirror}','true');
      end if;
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

commit;
