-- Budget mode: all writes are serialized on the room row.
create function deadgames_internal.budget_publish(p_room uuid,p_rev bigint,s jsonb) returns void
language plpgsql security invoker set search_path='' as $$
declare shared jsonb; h jsonb; pl record; own jsonb;
begin
 h:=s->'hero';
 if not coalesce((h->>'done')::boolean,false) then
   h:=(h-'seed'-'pick')||jsonb_build_object('pick',coalesce((select jsonb_object_agg(key,true) from jsonb_each(coalesce(h->'pick','{}'::jsonb))),'{}'::jsonb));
 end if;
 shared:=(s-'picks'-'hero')||jsonb_build_object('hero',h,'picks',case when s->>'phase'='reveal' then s->'picks' else '{}'::jsonb end);
 insert into public.game_state(room_id,revision,snapshot) values(p_room,p_rev,shared)
 on conflict(room_id) do update set revision=excluded.revision,snapshot=excluded.snapshot,updated_at=now();
 for pl in select * from public.game_players where room_id=p_room loop
   own:=jsonb_build_object('picks',coalesce(s->'picks'->pl.seat,'[]'::jsonb),'hero_pick',s->'hero'->'pick'->pl.seat);
   insert into public.game_private_state(room_id,user_id,revision,snapshot) values(p_room,pl.user_id,p_rev,own)
   on conflict(room_id,user_id) do update set revision=excluded.revision,snapshot=excluded.snapshot,updated_at=now();
 end loop;
end $$;
revoke all on function deadgames_internal.budget_publish(uuid,bigint,jsonb) from public,anon,authenticated;
create function deadgames_internal.budget_create(p_code text,p_nick text,p_budget integer,p_max integer,p_hm text,p_ver text) returns uuid
language plpgsql security definer set search_path='' as $$
declare r uuid; s jsonb;
begin
 if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
 if p_budget is null or p_budget not between 3000 and 70000 or p_budget%1000<>0 or p_max is null or p_max not between 4 and 12 or p_hm is null or p_hm not in ('same','diff') or not exists(select 1 from deadgames_internal.budget_catalog where version=p_ver) then raise exception 'INVALID_CONFIG'; end if;
 r:=deadgames_internal.create_room('budget',p_code,p_nick);
 s:=jsonb_build_object('cfg',jsonb_build_object('budget',p_budget,'max',p_max,'hm',p_hm),'ver',p_ver,'phase','lobby','picks','{}'::jsonb,'ready','{}'::jsonb,'score','{"A":0,"B":0}'::jsonb,'hero',jsonb_build_object('mode',p_hm,'seed',gen_random_uuid()::text,'pick','{}'::jsonb));
 insert into deadgames_internal.game_state(room_id,state) values(r,s);
 perform deadgames_internal.budget_publish(r,0,s);
 return r;
end $$;
create function deadgames_internal.budget_join(p_code text,p_nick text,p_ver text) returns uuid
language plpgsql security definer set search_path='' as $$
declare r uuid; s jsonb; rev bigint;
begin
 if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
 r:=deadgames_internal.join_room('budget',p_code,p_nick);
 select state,revision into s,rev from deadgames_internal.game_state where room_id=r for update;
 if not found or p_ver is distinct from s->>'ver' then raise exception 'CATALOG_MISMATCH'; end if;
 if s->>'phase'='lobby' and (select count(*) from public.game_players where room_id=r)=2 then
   s:=jsonb_set(s,'{phase}','"build"'); rev:=rev+1;
   update deadgames_internal.game_state set state=s,revision=rev,updated_at=now() where room_id=r;
   update public.game_rooms set status='playing' where id=r;
   perform deadgames_internal.budget_publish(r,rev,s);
 end if;
 return r;
end $$;
create function deadgames_internal.budget_action(p_room uuid,p_action uuid,p_revision bigint,p_payload jsonb) returns bigint
language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); seat text; s jsonb; rev bigint; t text; k text; w text; a text; b text; coin integer; hs bigint:=2166136261; ch text; seed text;
begin
 if u is null or p_action is null or p_revision is null or p_payload is null or jsonb_typeof(p_payload)<>'object' or octet_length(p_payload::text)>32768 then raise exception 'INVALID_ACTION'; end if;
 select gp.seat into seat from public.game_players gp where gp.room_id=p_room and gp.user_id=u;
 if seat is null then raise exception 'NOT_MEMBER'; end if;
 perform 1 from public.game_rooms where id=p_room and mode='budget' for update;
 if not found then raise exception 'WRONG_MODE'; end if;
 select revision into rev from deadgames_internal.game_moves where room_id=p_room and actor_id=u and action_id=p_action;
 if found then return rev; end if;
 select state,revision into s,rev from deadgames_internal.game_state where room_id=p_room for update;
 if not found then raise exception 'STATE_MISSING'; end if;
 if rev<>p_revision then raise exception 'STALE_REVISION'; end if;
 t:=p_payload->>'t';
 if t='hero' and s->>'phase'='build' and not coalesce((s->'hero'->>'done')::boolean,false) then
   k:=btrim(p_payload->>'key');
   if k is null or char_length(k) not between 1 and 40 or s->'hero'->'pick' ? seat then raise exception 'INVALID_HERO'; end if;
   s:=jsonb_set(s,array['hero','pick',seat],to_jsonb(k));
   a:=s->'hero'->'pick'->>'A'; b:=s->'hero'->'pick'->>'B';
   if a is not null and b is not null then
     if s->'hero'->>'mode'='diff' then
       s:=jsonb_set(s,'{hero,res}',jsonb_build_object('A',a,'B',b));
     else
       -- FNV-1a over the ASCII seed, matching the original client hash32.
       seed:=(s->'hero'->>'seed')||':hero';
       for i in 1..length(seed) loop ch:=substr(seed,i,1); hs:=((hs # ascii(ch)::bigint)*16777619)%4294967296; end loop;
       coin:=(hs%2)::integer; w:=case when coin=0 then a else b end;
       s:=jsonb_set(s,'{hero,res}',jsonb_build_object('A',w,'B',w));
       if a<>b then s:=jsonb_set(s,'{hero,coin}',to_jsonb(coin)); end if;
     end if;
     s:=jsonb_set(s,'{hero,done}','true');
     s:=jsonb_set(s,'{hero,t}',to_jsonb((extract(epoch from clock_timestamp())*1000)::bigint));
   end if;
 elsif t='ready' and s->>'phase'='build' and coalesce((s->'hero'->>'done')::boolean,false) then
   if s->'ready' ? seat or not deadgames_internal.budget_valid(s->>'ver',(s->'cfg'->>'budget')::integer,(s->'cfg'->>'max')::integer,p_payload->'ids') then raise exception 'INVALID_BUILD'; end if;
   s:=jsonb_set(s,array['picks',seat],p_payload->'ids');
   s:=jsonb_set(s,array['ready',seat],'true');
   if s->'ready' ? 'A' and s->'ready' ? 'B' then s:=jsonb_set(s,'{phase}','"reveal"'); end if;
 elsif t='win' and s->>'phase'='reveal' and not (s ? 'res') then
   w:=p_payload->>'w'; if w is null or w not in ('A','B','D') then raise exception 'INVALID_RESULT'; end if;
   s:=jsonb_set(s,'{res}',to_jsonb(w));
   if w<>'D' then s:=jsonb_set(s,array['score',w],to_jsonb((s->'score'->>w)::integer+1)); end if;
 elsif t='rematch' and s->>'phase'='reveal' then
   s:=(s-'res')||'{"phase":"build","picks":{},"ready":{}}'::jsonb;
 else raise exception 'INVALID_PHASE_OR_ACTION'; end if;
 rev:=rev+1;
 update deadgames_internal.game_state set state=s,revision=rev,updated_at=now() where room_id=p_room;
 insert into deadgames_internal.game_moves(room_id,revision,actor_id,action_id,payload) values(p_room,rev,u,p_action,p_payload);
 perform deadgames_internal.budget_publish(p_room,rev,s);
 return rev;
end $$;
revoke all on function deadgames_internal.budget_create(text,text,integer,integer,text,text),deadgames_internal.budget_join(text,text,text),deadgames_internal.budget_action(uuid,uuid,bigint,jsonb) from public,anon,authenticated;
grant execute on function deadgames_internal.budget_create(text,text,integer,integer,text,text),deadgames_internal.budget_join(text,text,text),deadgames_internal.budget_action(uuid,uuid,bigint,jsonb) to authenticated;
create function public.deadgames_budget_create(p_code text,p_nick text,p_budget integer,p_max integer,p_hm text,p_ver text) returns uuid language sql security invoker set search_path='' as $$ select deadgames_internal.budget_create(p_code,p_nick,p_budget,p_max,p_hm,p_ver) $$;
create function public.deadgames_budget_join(p_code text,p_nick text,p_ver text) returns uuid language sql security invoker set search_path='' as $$ select deadgames_internal.budget_join(p_code,p_nick,p_ver) $$;
create function public.deadgames_budget_action(p_room uuid,p_action uuid,p_revision bigint,p_payload jsonb) returns bigint language sql security invoker set search_path='' as $$ select deadgames_internal.budget_action(p_room,p_action,p_revision,p_payload) $$;
revoke all on function public.deadgames_budget_create(text,text,integer,integer,text,text),public.deadgames_budget_join(text,text,text),public.deadgames_budget_action(uuid,uuid,bigint,jsonb) from public,anon,authenticated;
grant execute on function public.deadgames_budget_create(text,text,integer,integer,text,text),public.deadgames_budget_join(text,text,text),public.deadgames_budget_action(uuid,uuid,bigint,jsonb) to authenticated;
