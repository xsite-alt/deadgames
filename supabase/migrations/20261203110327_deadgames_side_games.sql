create table deadgames_internal.guess_catalog (
  version text not null,
  item_id text not null,
  clue jsonb not null,
  primary key(version,item_id),
  foreign key(version,item_id) references deadgames_internal.budget_catalog(version,item_id)
);
alter table deadgames_internal.guess_catalog enable row level security;
revoke all on deadgames_internal.guess_catalog from public,anon,authenticated;

create function deadgames_internal.side_game_config(game text,cfg jsonb) returns jsonb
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
    return jsonb_build_object('rounds',rounds,'budget',budget,'timer',timer,'hm',hm);
  end if;
  if game='guess' then
    kind:=cfg->>'kind';
    if rounds not in (5,10,15,20) or kind is null or kind not in ('all','stats','pixel','fake') then raise exception 'INVALID_CONFIG'; end if;
    return jsonb_build_object('rounds',rounds,'kind',kind);
  end if;
  raise exception 'WRONG_MODE';
end $$;

create function deadgames_internal.guess_questions(ver text,cfg jsonb) returns jsonb
language plpgsql volatile set search_path='' as $$
declare
  picked text[]:='{}'; kind text; expected text:=cfg->>'kind'; target record;
  option_count integer; opts jsonb; variants jsonb; question jsonb; right_id text; result jsonb:='[]';
begin
  for i in 1..(cfg->>'rounds')::integer loop
    kind:=case when expected='all' then (array['pixel','stats','fake'])[(i-1)%3+1] else expected end;
    select g.item_id,g.clue into target from deadgames_internal.guess_catalog g
    where g.version=ver and g.item_id<>all(picked)
      and case kind when 'pixel' then g.clue ? 'pixels'
                    when 'stats' then jsonb_array_length(g.clue->'stats')>=2
                    else jsonb_typeof(g.clue->'fake')='object' end
    order by random() limit 1;
    if not found then raise exception 'QUESTION_POOL_EMPTY'; end if;
    picked:=array_append(picked,target.item_id);
    if kind='fake' then
      select jsonb_object_agg('v'||p.n,p.variant),jsonb_agg('v'||p.n order by p.n),max('v'||p.n) filter(where p.original)
      into variants,opts,right_id
      from (
        select v.*,row_number() over(order by random())-1 n
        from (
          select target.clue->'fake'->'base' as variant,true as original
          union all
          select * from (
            select variant,false from jsonb_array_elements(target.clue->'fake'->'variants') variant order by random() limit 3
          ) alternatives
        ) v
      ) p;
      question:=jsonb_build_object('id',target.item_id,'kind',kind,'opts',opts,'vars',variants,'right',right_id);
    else
      option_count:=case kind when 'pixel' then 5 else 3 end;
      with ranked as (
        select g.item_id,
          (case when g.clue->>'slot'=target.clue->>'slot' then 3 else 0 end)
          +(case when g.clue->>'tier'=target.clue->>'tier' then 3
                  when abs((g.clue->>'tier')::integer-(target.clue->>'tier')::integer)=1 then 1 else 0 end)
          +(case when g.clue->'active'=target.clue->'active' then 2 else 0 end)
          +(case when coalesce(g.clue->>'imbue','')<>'' and g.clue->>'imbue'=target.clue->>'imbue' then 1 else 0 end)
          +least(3,(select count(*) from jsonb_array_elements_text(g.clue->'labels') x where (target.clue->'labels') ? x)) as similarity
        from deadgames_internal.guess_catalog g where g.version=ver and g.item_id<>target.item_id
        order by similarity desc,random() limit 8
      ), distractors as (
        select item_id from ranked order by random() limit option_count
      )
      select jsonb_agg(item_id order by random()) into opts
      from (select item_id from distractors union all select target.item_id) choices;
      question:=jsonb_build_object('id',target.item_id,'kind',kind,'opts',opts);
    end if;
    result:=result||jsonb_build_array(question);
  end loop;
  return result;
end $$;

create function deadgames_internal.side_game_init(game text,cfg jsonb,ver text,phase text,first_seat text,hero jsonb default null)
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
    select jsonb_agg(n order by random()) into deck from generate_series(0,17) n;
    return s||jsonb_build_object('deck',deck,'ptr',1,'cur',deck->0,'tgt','A',
      'got','{"A":[],"B":[]}'::jsonb,'tok','{"A":{"r":1,"s":1},"B":{"r":1,"s":1}}'::jsonb);
  end if;
  return s||jsonb_build_object('round',1,'qs',deadgames_internal.guess_questions(ver,cfg),'ans','{}'::jsonb,
    'score','{"A":0,"B":0}'::jsonb,'wrong','[]'::jsonb);
end $$;

create function deadgames_internal.side_game_hero(h jsonb,seat text,p jsonb,server_now bigint) returns jsonb
language plpgsql immutable set search_path='' as $$
declare picked text; a text; b text; coin integer; winner text;
begin
  picked:=btrim(p->>'key');
  if picked is null or char_length(picked) not between 1 and 40 or h->'pick' ? seat then
    raise exception 'INVALID_HERO';
  end if;
  h:=jsonb_set(h,array['pick',seat],to_jsonb(picked));
  a:=h #>> '{pick,A}'; b:=h #>> '{pick,B}';
  if a is not null and b is not null then
    if h->>'mode'='same' and a<>b then
      coin:=(deadgames_internal.draft_hash((h->>'seed')||':hero')%2)::integer;
      winner:=case when coin=0 then a else b end;
      a:=winner; b:=winner;
      h:=h||jsonb_build_object('coin',coin);
    end if;
    h:=h||jsonb_build_object('res',jsonb_build_object('A',a,'B',b),'done',true,'t',server_now);
  end if;
  return h;
end $$;

create function deadgames_internal.cards_step(s jsonb,seat text,p jsonb) returns jsonb
language plpgsql volatile set search_path='' as $$
declare action text:=p->>'t'; next_seat text:=case seat when 'A' then 'B' else 'A' end; n integer:=(s #>> '{cfg,cards}')::integer;
  ptr integer:=(s->>'ptr')::integer; token text;
begin
  if action='rematch' and s->>'phase'='done' then
    return deadgames_internal.side_game_init('cards',s->'cfg',s->>'ver','play','A',s->'hero');
  end if;
  if s->>'phase'<>'play' or seat<>s->>'tgt' or action is null or action not in ('accept','reroll','shield') then
    raise exception 'INVALID_PHASE_OR_ACTION';
  end if;
  if action='accept' then
    s:=jsonb_set(s,array['got',seat],(s->'got'->seat)||jsonb_build_array(s->'cur'));
  else
    token:=case action when 'reroll' then 'r' else 's' end;
    if (s #>> array['tok',seat,token])::integer<>1 then raise exception 'INVALID_PHASE_OR_ACTION'; end if;
    s:=jsonb_set(s,array['tok',seat,token],'0');
  end if;
  if action<>'reroll' then
    if jsonb_array_length(s->'got'->next_seat)>=n then next_seat:=seat; end if;
    if jsonb_array_length(s->'got'->next_seat)>=n then return s||'{"phase":"done","cur":-1}'; end if;
    s:=jsonb_set(s,'{tgt}',to_jsonb(next_seat));
  end if;
  return s||jsonb_build_object('cur',s->'deck'->(ptr%jsonb_array_length(s->'deck')),'ptr',ptr+1);
end $$;

create function deadgames_internal.guess_step(s jsonb,seat text,p jsonb) returns jsonb
language plpgsql volatile set search_path='' as $$
declare
  action text:=p->>'t'; phase text:=s->>'phase'; n integer:=(s->>'round')::integer;
  q jsonb:=s->'qs'->(n-1); correct text:=coalesce(q->>'right',q->>'id'); item text:=p->>'id';
  answers jsonb:=s->'ans'; wrong jsonb:=s->'wrong'; choice record; extra integer:=1;
begin
  if action='rematch' and phase='done' then
    return deadgames_internal.side_game_init('guess',s->'cfg',s->>'ver','play','A');
  end if;
  if p->'round' is distinct from to_jsonb(n) then raise exception 'INVALID_ROUND'; end if;
  if action='next' and phase='reveal' then
    if n>=jsonb_array_length(s->'qs') then return s||'{"phase":"done"}'; end if;
    return s||jsonb_build_object('round',n+1,'ans','{}'::jsonb,'wrong','[]'::jsonb,'phase','play');
  end if;
  if action is distinct from 'answer' or phase<>'play' or item is null or not q->'opts' ? item then
    raise exception 'INVALID_PHASE_OR_ACTION';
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
  for choice in select key from jsonb_each(answers) where value->>'id'=correct order by (value->>'n')::integer loop
    s:=jsonb_set(s,array['score',choice.key],to_jsonb((s->'score'->>choice.key)::integer+1+extra));
    extra:=0;
  end loop;
  return s||'{"phase":"reveal"}';
end $$;

create function deadgames_internal.auction_conflicts(ver text,inventory jsonb,item text) returns jsonb
language sql stable set search_path='' as $$
  with owned as (
    select c.* from jsonb_array_elements(inventory) x
    join deadgames_internal.budget_catalog c on c.version=ver and c.item_id=x->>'id'
  ), candidate as (
    select * from deadgames_internal.budget_catalog c where c.version=ver and c.item_id=item
  ), conflicts as (
    select distinct case when o.item_id=any(c.components) then o.item_id else c.item_id end as id,
      not (o.item_id=any(c.components)) as is_pick,false as limited
    from owned o cross join candidate c where o.components && c.components
  ), limit_conflict as (
    select c.item_id as id,true as is_pick,true as limited from candidate c
    where c.active and not exists(select 1 from conflicts where is_pick)
      and (select count(*) from owned o where o.active and not exists(select 1 from conflicts f where f.id=o.item_id))>=4
  )
  select coalesce(jsonb_agg(jsonb_build_object('id',id,'isPick',is_pick,'limit',limited) order by is_pick,id collate "C"),'[]')
  from (select * from conflicts union all select * from limit_conflict) all_conflicts
$$;

create function deadgames_internal.auction_options(ver text,inventory jsonb,victim text,limited boolean,sold jsonb) returns jsonb
language sql stable set search_path='' as $$
  with owned as (
    select c.* from jsonb_array_elements(inventory) x
    join deadgames_internal.budget_catalog c on c.version=ver and c.item_id=x->>'id'
  ), victim_def as (
    select c.price,c.active from deadgames_internal.budget_catalog c where c.version=ver and c.item_id=victim
  ), options as (
    select c.item_id,c.draft_order,c.active=(v.active and not limited) as same_type
    from deadgames_internal.budget_catalog c cross join victim_def v
    where c.version=ver and c.price=v.price and c.item_id<>victim
      and not exists(select 1 from jsonb_array_elements(sold) x where x->>'id'=c.item_id)
      and not exists(select 1 from owned o where o.components && c.components)
      and (not c.active or (select count(*) from owned where active)<4)
  )
  select coalesce(jsonb_agg(item_id order by draft_order,item_id) filter(where same_type),
                  jsonb_agg(item_id order by draft_order,item_id),'[]'::jsonb)
  from options
$$;

create function deadgames_internal.auction_plan(s jsonb) returns jsonb
language plpgsql stable set search_path='' as $$
declare
  dp jsonb:=s->'dp'; votes jsonb:=dp->'votes'; owner text:=dp->>'owner'; n text:=s->>'round';
  seed text:=s->>'seed'; inventory jsonb:=dp->'before'; bought jsonb:=dp->'bought';
  coin integer; method text; chooser text; key text; victim jsonb; id text; options jsonb; replacement text;
  pending jsonb:='[]'; resolved jsonb:='[]';
begin
  if not (votes ? 'A' and votes ? 'B') then return '{"waitVote":true,"pend":[]}'; end if;
  if votes->>'A'<>votes->>'B' then
    coin:=(deadgames_internal.draft_hash(seed||':coin:'||n)%2)::integer;
  end if;
  method:=votes->>case when coin=1 then 'B' else 'A' end;
  chooser:=case method when 'O' then owner when 'X' then case owner when 'A' then 'B' else 'A' end end;
  if not exists(select 1 from jsonb_array_elements(dp->'victims') v where (v->>'isPick')::boolean) then
    inventory:=inventory||jsonb_build_array(bought);
  end if;
  for victim in select value from jsonb_array_elements(dp->'victims') loop
    id:=victim->>'id';
    if not (victim->>'isPick')::boolean then
      select coalesce(jsonb_agg(x order by pos),'[]') into inventory
      from jsonb_array_elements(inventory) with ordinality as e(x,pos) where x->>'id'<>id;
    end if;
    key:=owner||'_'||id;
    options:=deadgames_internal.auction_options(s->>'ver',inventory,id,(victim->>'limit')::boolean,s->'log');
    replacement:=null;
    if jsonb_array_length(options)>0 then
      if method='R' then
        replacement:=options->>((deadgames_internal.draft_hash(seed||':'||n||':'||key)%jsonb_array_length(options))::integer);
      else
        replacement:=dp #>> array['repl',key];
        if replacement is null or not options ? replacement then
          pending:=pending||jsonb_build_array(jsonb_build_object('owner',owner,'victim',id,'key',key,'chooser',chooser,'eligible',options));
          continue;
        end if;
      end if;
    end if;
    if replacement is not null then
      inventory:=inventory||jsonb_build_array(jsonb_build_object('id',replacement,'price',0,'round',(s->'round')::integer,'from',id));
    end if;
    resolved:=resolved||jsonb_build_array(jsonb_build_object('owner',owner,'victim',id,'replacement',replacement,
      'method',method,'isPick',victim->'isPick'));
  end loop;
  return jsonb_build_object('waitVote',false,'pend',pending,'resolved',resolved,'inventory',inventory,'method',method,'coin',coin);
end $$;

create function deadgames_internal.auction_advance(s jsonb) returns jsonb
language sql immutable set search_path='' as $$
  select (s-'dp')||jsonb_build_object(
    'phase',case when (s->>'round')::integer>=(s #>> '{cfg,rounds}')::integer then 'done' else 'nominate' end,
    'round',least((s->>'round')::integer+1,(s #>> '{cfg,rounds}')::integer),
    'nominator',case s->>'nominator' when 'A' then 'B' else 'A' end,
    'item','','turn','','deadline',0,'bid','{"amount":0,"by":""}'::jsonb)
$$;

create function deadgames_internal.auction_settle(s jsonb) returns jsonb
language plpgsql stable set search_path='' as $$
declare
  buyer text:=coalesce(nullif(s #>> '{bid,by}',''),s->>'nominator');
  cost integer:=(s #>> '{bid,amount}')::integer; inventory jsonb:=s->'won'->buyer;
  entry jsonb:=jsonb_build_object('round',s->'round','id',s->>'item','price',cost);
  victims jsonb:=deadgames_internal.auction_conflicts(s->>'ver',inventory,s->>'item');
begin
  s:=jsonb_set(s,array['money',buyer],to_jsonb((s->'money'->>buyer)::integer-cost));
  s:=jsonb_set(s,array['won',buyer],inventory||jsonb_build_array(entry));
  s:=jsonb_set(s,'{log}',(s->'log')||jsonb_build_array(entry||jsonb_build_object('winner',buyer)))-'rep';
  if victims='[]' then return deadgames_internal.auction_advance(s); end if;
  return s||jsonb_build_object('phase','dispute','turn','','deadline',0,'bid','{"amount":0,"by":""}'::jsonb,
    'dp',jsonb_build_object('owner',buyer,'item',s->>'item','before',inventory,'bought',entry,
      'round',s->'round','victims',victims,'votes','{}'::jsonb,'repl','{}'::jsonb));
end $$;

create function deadgames_internal.auction_step(s jsonb,seat text,p jsonb,server_now bigint) returns jsonb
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
    return (s-'rep')||jsonb_build_object('phase','bid','item',item,'turn',other_seat,'deadline',next_deadline);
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

create function deadgames_internal.side_game_publish(room uuid,rev bigint,game text,s jsonb) returns void
language plpgsql volatile set search_path='' as $$
declare
  shared jsonb:=s; own jsonb; player record; phase text:=s->>'phase'; slot_hero jsonb:=s->'hero';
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
    insert into public.game_private_state(room_id,user_id,revision,snapshot) values(room,player.user_id,rev,own)
      on conflict(room_id,user_id) do update set revision=excluded.revision,snapshot=excluded.snapshot,updated_at=now();
  end loop;
end $$;

create function deadgames_internal.side_game_create(game text,code text,nick text,cfg jsonb,ver text) returns uuid
language plpgsql security definer set search_path='' as $$
declare r uuid; s jsonb;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  cfg:=deadgames_internal.side_game_config(game,cfg);
  if not exists(select 1 from deadgames_internal.budget_catalog c where c.version=ver) then raise exception 'CATALOG_MISMATCH'; end if;
  r:=deadgames_internal.create_room(game,code,nick);
  s:=deadgames_internal.side_game_init(game,cfg,ver,'lobby','A');
  insert into deadgames_internal.game_state(room_id,state) values(r,s);
  perform deadgames_internal.side_game_publish(r,0,game,s);
  return r;
end $$;

create function deadgames_internal.side_game_join(game text,code text,nick text,ver text) returns uuid
language plpgsql security definer set search_path='' as $$
declare r uuid; s jsonb; rev bigint;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  if game is null or game not in ('auctions','guess','cards') then raise exception 'WRONG_MODE'; end if;
  r:=deadgames_internal.join_room(game,code,nick);
  select state,revision into s,rev from deadgames_internal.game_state where room_id=r for update;
  if not found or s->>'ver' is distinct from ver then raise exception 'CATALOG_MISMATCH'; end if;
  if s->>'phase'='lobby' and (select count(*) from public.game_players where room_id=r)=2 then
    s:=s||jsonb_build_object('phase',case game when 'auctions' then 'nominate' else 'play' end);
    rev:=rev+1;
    update public.game_rooms set status='playing' where id=r;
    update deadgames_internal.game_state set state=s,revision=rev,updated_at=now() where room_id=r;
    perform deadgames_internal.side_game_publish(r,rev,game,s);
  end if;
  return r;
end $$;

create function deadgames_internal.side_game_action(room uuid,nonce uuid,expected bigint,p jsonb) returns bigint
language plpgsql security definer set search_path='' as $$
declare
  u uuid:=auth.uid(); seat text; game text; rev bigint; s jsonb; phase text; action text; server_now bigint;
begin
  if u is null or nonce is null or expected is null or p is null or jsonb_typeof(p)<>'object' or octet_length(p::text)>4096 then
    raise exception 'INVALID_ACTION';
  end if;
  select gp.seat into seat from public.game_players gp where gp.room_id=room and gp.user_id=u;
  if seat is null then raise exception 'NOT_MEMBER'; end if;
  select mode into game from public.game_rooms where id=room for update;
  if not found or game not in ('auctions','guess','cards') then raise exception 'WRONG_MODE'; end if;
  select revision into rev from deadgames_internal.game_moves where room_id=room and actor_id=u and action_id=nonce;
  if found then return rev; end if;
  select state,revision into s,rev from deadgames_internal.game_state where room_id=room for update;
  if not found then raise exception 'STATE_MISSING'; end if;
  if rev<>expected then raise exception 'STALE_REVISION'; end if;
  action:=p->>'t';
  phase:=s->>'phase';
  server_now:=(extract(epoch from clock_timestamp())*1000)::bigint;
  if phase='lobby' then raise exception 'INVALID_PHASE_OR_ACTION'; end if;
  if p->'match' is distinct from s->'match' then raise exception 'INVALID_ROUND'; end if;
  if s ? 'hero' and not coalesce((s #>> '{hero,done}')::boolean,false) then
    if action is distinct from 'hero' then raise exception 'INVALID_PHASE_OR_ACTION'; end if;
    s:=jsonb_set(s,'{hero}',deadgames_internal.side_game_hero(s->'hero',seat,p,server_now));
  elsif game='cards' then s:=deadgames_internal.cards_step(s,seat,p);
  elsif game='guess' then s:=deadgames_internal.guess_step(s,seat,p);
  else s:=deadgames_internal.auction_step(s,seat,p,server_now);
  end if;
  if phase is distinct from (s->>'phase') and 'done' in (phase,s->>'phase') then
    update public.game_rooms set status=case s->>'phase' when 'done' then 'finished' else 'playing' end where id=room;
  end if;
  rev:=rev+1;
  update deadgames_internal.game_state set state=s,revision=rev,updated_at=now() where room_id=room;
  insert into deadgames_internal.game_moves(room_id,revision,actor_id,action_id,payload) values(room,rev,u,nonce,p);
  perform deadgames_internal.side_game_publish(room,rev,game,s);
  return rev;
end $$;

create function public.deadgames_side_create(p_mode text,p_code text,p_nick text,p_cfg jsonb,p_ver text) returns uuid
language sql security invoker set search_path='' as $$ select deadgames_internal.side_game_create(p_mode,p_code,p_nick,p_cfg,p_ver) $$;
create function public.deadgames_side_join(p_mode text,p_code text,p_nick text,p_ver text) returns uuid
language sql security invoker set search_path='' as $$ select deadgames_internal.side_game_join(p_mode,p_code,p_nick,p_ver) $$;
create function public.deadgames_side_action(p_room uuid,p_action uuid,p_revision bigint,p_payload jsonb) returns bigint
language sql security invoker set search_path='' as $$ select deadgames_internal.side_game_action(p_room,p_action,p_revision,p_payload) $$;

revoke all on function deadgames_internal.side_game_config(text,jsonb),deadgames_internal.guess_questions(text,jsonb),
  deadgames_internal.side_game_init(text,jsonb,text,text,text,jsonb),deadgames_internal.side_game_hero(jsonb,text,jsonb,bigint),
  deadgames_internal.cards_step(jsonb,text,jsonb),deadgames_internal.guess_step(jsonb,text,jsonb),
  deadgames_internal.auction_conflicts(text,jsonb,text),deadgames_internal.auction_options(text,jsonb,text,boolean,jsonb),
  deadgames_internal.auction_plan(jsonb),deadgames_internal.auction_advance(jsonb),deadgames_internal.auction_settle(jsonb),
  deadgames_internal.auction_step(jsonb,text,jsonb,bigint),deadgames_internal.side_game_publish(uuid,bigint,text,jsonb),
  deadgames_internal.side_game_create(text,text,text,jsonb,text),deadgames_internal.side_game_join(text,text,text,text),
  deadgames_internal.side_game_action(uuid,uuid,bigint,jsonb),public.deadgames_side_create(text,text,text,jsonb,text),
  public.deadgames_side_join(text,text,text,text),public.deadgames_side_action(uuid,uuid,bigint,jsonb) from public,anon,authenticated;
grant execute on function deadgames_internal.side_game_create(text,text,text,jsonb,text),deadgames_internal.side_game_join(text,text,text,text),
  deadgames_internal.side_game_action(uuid,uuid,bigint,jsonb),public.deadgames_side_create(text,text,text,jsonb,text),
  public.deadgames_side_join(text,text,text,text),public.deadgames_side_action(uuid,uuid,bigint,jsonb) to authenticated;
