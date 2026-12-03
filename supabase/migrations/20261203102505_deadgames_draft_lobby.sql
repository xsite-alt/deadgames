create function deadgames_internal.draft_config(p jsonb) returns jsonb language plpgsql immutable set search_path='' as $$
declare n integer; m text; o text; h text;
begin
 n:=(p->>'rounds')::integer; m:=p->>'mode'; o:=p->>'order'; h:=p->>'hm';
 if n is null or n not between 4 and 12 or m is null or m not in ('balance','chaos') or o is null or o not in ('ramp','cycle') or h is null or h not in ('same','diff') then raise exception 'INVALID_CONFIG'; end if;
 return jsonb_build_object('rounds',n,'mode',m,'order',o,'hm',h);
end $$;
create function deadgames_internal.draft_publish(r uuid,v bigint,s jsonb) returns void language plpgsql set search_path='' as $$
declare shared jsonb; pl record; own jsonb; hp jsonb;
begin
 hp:=coalesce(s->'hero','{}'::jsonb);
 if s->'meta'->>'status'='heroes' and not (hp ? 'A' and hp ? 'B') then
 hp:=coalesce((select jsonb_object_agg(key,true) from jsonb_each(hp)),'{}'::jsonb);
 end if;
 -- Never expose raw moves until a phase-aware projection has been implemented.
 shared:=jsonb_build_object('meta',s->'meta','hero',hp);
 insert into public.game_state(room_id,revision,snapshot) values(r,v,shared)
 on conflict(room_id) do update set revision=excluded.revision,snapshot=excluded.snapshot,updated_at=now();
 for pl in select * from public.game_players where room_id=r loop
 own:=jsonb_build_object('hero_pick',s->'hero'->pl.seat);
 insert into public.game_private_state(room_id,user_id,revision,snapshot) values(r,pl.user_id,v,own)
 on conflict(room_id,user_id) do update set revision=excluded.revision,snapshot=excluded.snapshot,updated_at=now();
 end loop;
end $$;
create function deadgames_internal.draft_create(p_code text,p_nick text,p_cfg jsonb,p_ver text) returns uuid language plpgsql security definer set search_path='' as $$
declare r uuid; s jsonb; cfg jsonb;
begin
 if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
 cfg:=deadgames_internal.draft_config(p_cfg);
 if not exists(select 1 from deadgames_internal.budget_catalog where version=p_ver) then raise exception 'CATALOG_MISMATCH'; end if;
 r:=deadgames_internal.create_room('games',p_code,p_nick);
 s:=jsonb_build_object('meta',cfg||jsonb_build_object('code',upper(btrim(p_code)),'ver',p_ver,'seed',gen_random_uuid()::text,'status','lobby'),'hero','{}'::jsonb,'moves','{"A":{},"B":{}}'::jsonb);
 insert into deadgames_internal.game_state(room_id,state) values(r,s);
 perform deadgames_internal.draft_publish(r,0,s);return r;
end $$;
create function deadgames_internal.draft_join(p_code text,p_nick text,p_ver text) returns uuid language plpgsql security definer set search_path='' as $$
declare r uuid; s jsonb; v bigint;
begin
 if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
 r:=deadgames_internal.join_room('games',p_code,p_nick);
 select state,revision into s,v from deadgames_internal.game_state where room_id=r for update;
 if not found or p_ver is distinct from s->'meta'->>'ver' then raise exception 'CATALOG_MISMATCH'; end if;
 v:=v+1;
 update deadgames_internal.game_state set revision=v,updated_at=now() where room_id=r;
 perform deadgames_internal.draft_publish(r,v,s);return r;
end $$;
create function deadgames_internal.draft_lobby_action(p_room uuid,p_action uuid,p_revision bigint,p_payload jsonb) returns bigint language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); seat text; s jsonb; v bigint; t text; k text; a text; b text; w text; h bigint:=2166136261; seed text;
begin
 if u is null or p_action is null or p_revision is null or p_payload is null or jsonb_typeof(p_payload)<>'object' or octet_length(p_payload::text)>32768 then raise exception 'INVALID_ACTION'; end if;
 select gp.seat into seat from public.game_players gp where gp.room_id=p_room and gp.user_id=u;
 if seat is null then raise exception 'NOT_MEMBER'; end if;
 perform 1 from public.game_rooms where id=p_room and mode='games' for update;
 if not found then raise exception 'WRONG_MODE'; end if;
 select revision into v from deadgames_internal.game_moves where room_id=p_room and actor_id=u and action_id=p_action;
 if found then return v; end if;
 select state,revision into s,v from deadgames_internal.game_state where room_id=p_room for update;
 if not found then raise exception 'STATE_MISSING'; end if;
 if v<>p_revision then raise exception 'STALE_REVISION'; end if;
 t:=p_payload->>'t';
 if t='config' and seat='A' and s->'meta'->>'status'='lobby' then
 s:=jsonb_set(s,'{meta}',s->'meta'||deadgames_internal.draft_config(p_payload->'cfg'));
 elsif t='start' and seat='A' and s->'meta'->>'status'='lobby' and (select count(*) from public.game_players where room_id=p_room)=2 then
 s:=jsonb_set(s,'{meta}',s->'meta'||deadgames_internal.draft_config(p_payload->'cfg')||'{"status":"heroes"}'::jsonb);
 update public.game_rooms set status='playing' where id=p_room;
 elsif t='hero' and s->'meta'->>'status'='heroes' then
 k:=btrim(p_payload->>'key');
 if k is null or char_length(k) not between 1 and 40 or s->'hero' ? seat then raise exception 'INVALID_HERO'; end if;
 s:=jsonb_set(s,array['hero',seat],to_jsonb(k));
 elsif t='begin' and s->'meta'->>'status'='heroes' and s->'hero' ? 'A' and s->'hero' ? 'B' then
 a:=s->'hero'->>'A';b:=s->'hero'->>'B';
 if s->'meta'->>'hm'='same' then
 seed:=(s->'meta'->>'seed')||':hero';
 for i in 1..length(seed) loop h:=((h # ascii(substr(seed,i,1))::bigint)*16777619)%4294967296;end loop;
 h:=h # (h>>15);h:=mod(h::numeric*2246822519,4294967296)::bigint;h:=h # (h>>13);
 w:=case when h%2=0 then a else b end;a:=w;b:=w;
 end if;
 s:=jsonb_set(s,'{meta}',s->'meta'||jsonb_build_object('status','playing','hA',a,'hB',b));
 else raise exception 'INVALID_PHASE_OR_ACTION';end if;
 v:=v+1;
 update deadgames_internal.game_state set state=s,revision=v,updated_at=now() where room_id=p_room;
 insert into deadgames_internal.game_moves(room_id,revision,actor_id,action_id,payload) values(p_room,v,u,p_action,p_payload);
 perform deadgames_internal.draft_publish(p_room,v,s);return v;
end $$;
revoke all on function deadgames_internal.draft_config(jsonb),deadgames_internal.draft_publish(uuid,bigint,jsonb),deadgames_internal.draft_create(text,text,jsonb,text),deadgames_internal.draft_join(text,text,text),deadgames_internal.draft_lobby_action(uuid,uuid,bigint,jsonb) from public,anon,authenticated;
-- Keep incomplete draft endpoints inaccessible to clients until the game reducer is ready.
