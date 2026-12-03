create or replace function deadgames_internal.budget_action(p_room uuid,p_action uuid,p_revision bigint,p_payload jsonb) returns bigint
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
       hs:=hs # (hs >> 15);
       hs:=mod(hs::numeric*2246822519,4294967296)::bigint;
       hs:=hs # (hs >> 13);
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