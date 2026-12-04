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
    if cfg ? 'tieBreak' and jsonb_typeof(cfg->'tieBreak') is distinct from 'boolean' then raise exception 'INVALID_CONFIG'; end if;
    return jsonb_build_object('rounds',rounds,'kind',kind,'tieBreak',coalesce(cfg->'tieBreak','false'::jsonb));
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
