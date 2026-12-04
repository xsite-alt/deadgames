begin;
create table deadgames_internal.team_rooms(
 id uuid primary key default gen_random_uuid(),
 host uuid not null references auth.users(id) on delete cascade,
 mode text not null check(mode in ('draft','auction','budget','cards')),
 size integer not null check(size in (2,3)),
 ver text not null,
 phase text not null default 'lobby',
 turn integer not null default 0,
 secret jsonb not null default '{}',
 records jsonb not null default '{}',
 wallets jsonb not null default '{"A":100,"B":100}',
 outcome text
);
create table deadgames_internal.team_players(
 room uuid references deadgames_internal.team_rooms(id) on delete cascade,
 uid uuid references auth.users(id) on delete cascade,
 side text not null check(side in ('A','B')),
 slot integer not null,
 nick text not null check(length(nick) between 1 and 24),
 primary key(room,uid),unique(room,side,slot)
);
alter table deadgames_internal.team_rooms enable row level security;
alter table deadgames_internal.team_players enable row level security;
revoke all on deadgames_internal.team_rooms,deadgames_internal.team_players from public,anon,authenticated;

create function public.deadgames_team(p_action text,p_room uuid,p jsonb default '{}') returns jsonb
language plpgsql security definer set search_path='' as $$
declare
 me uuid:=auth.uid(); r deadgames_internal.team_rooms%rowtype; member deadgames_internal.team_players%rowtype;
 participant record; side_choice text:=p->>'side'; current_id uuid; slots int; nick text:=left(btrim(coalesce(p->>'nick','')),24);
 options jsonb; chosen text; purchases jsonb; winner text; bid_a int; bid_b int; value_int int; budget int;
begin
 if me is null or jsonb_typeof(p) is distinct from 'object' or octet_length(p::text)>5000 then raise exception 'INVALID_ACTION'; end if;
 if p_action='create' then
   if coalesce(p->>'mode','') not in ('draft','auction','budget','cards') or coalesce(p->>'size','') not in ('2','3')
     or not exists(select 1 from deadgames_internal.budget_catalog where version=p->>'ver')
   then raise exception 'INVALID_CONFIG'; end if;
   if (select count(*) from deadgames_internal.team_rooms where host=me and phase='lobby')>=5 then raise exception 'ROOM_LIMIT'; end if;
   insert into deadgames_internal.team_rooms(host,mode,size,ver) values(me,p->>'mode',(p->>'size')::int,p->>'ver') returning id into p_room;
   insert into deadgames_internal.team_players values(p_room,me,'A',0,coalesce(nullif(nick,''),'Игрок A1'));
 end if;
 select * into r from deadgames_internal.team_rooms where id=p_room for update;
 if not found then raise exception 'ROOM_NOT_FOUND'; end if;
 select * into member from deadgames_internal.team_players where room=r.id and uid=me;
 if member.uid is null and p_action='join' then
   if r.phase<>'lobby' then raise exception 'ROOM_STARTED'; end if;
   if p->>'ver' is distinct from r.ver then raise exception 'CATALOG_MISMATCH'; end if;
   if coalesce(side_choice,'') not in ('A','B') then raise exception 'INVALID_CONFIG'; end if;
   select slot_index into slots from generate_series(0,r.size-1) slot_index where not exists(
     select 1 from deadgames_internal.team_players t where t.room=r.id and t.side=side_choice and t.slot=slot_index)
   order by slot_index limit 1;
   if slots is null then raise exception 'ROOM_FULL'; end if;
   insert into deadgames_internal.team_players values(r.id,me,side_choice,slots,coalesce(nullif(nick,''),'Игрок '||side_choice||(slots+1)))
     returning * into member;
 end if;
 if member.uid is null then
   if p_action<>'read' then raise exception 'NOT_MEMBER'; end if;
   return jsonb_build_object('joined',false,'id',r.id,'mode',r.mode,'size',r.size,'phase',r.phase);
 end if;
 if p_action='swap' then
   if r.host<>me or r.phase<>'lobby' or coalesce(side_choice,'') not in ('A','B')
     or coalesce(p->>'slot','') !~ '^[0-2]$' then raise exception 'INVALID_ACTION'; end if;
   slots:=(p->>'slot')::int;
   if slots>=r.size then raise exception 'INVALID_ACTION'; end if;
   select * into participant from deadgames_internal.team_players
     where room=r.id and uid::text=p->>'uid';
   if not found then raise exception 'NOT_MEMBER'; end if;
   select uid into current_id from deadgames_internal.team_players
     where room=r.id and side=side_choice and slot=slots;
   if current_id is distinct from participant.uid then
     update deadgames_internal.team_players set slot=-1 where room=r.id and uid=participant.uid;
     update deadgames_internal.team_players set side=participant.side,slot=participant.slot where room=r.id and uid=current_id;
     update deadgames_internal.team_players set side=side_choice,slot=slots where room=r.id and uid=participant.uid;
   end if;
   select * into member from deadgames_internal.team_players where room=r.id and uid=me;
 elsif p_action='start' then
   if r.host<>me or r.phase<>'lobby' or (select count(*) from deadgames_internal.team_players where room=r.id)<>2*r.size
     then raise exception 'ROOM_NOT_READY'; end if;
   r.phase:='play';
   if r.mode='auction' then
     select jsonb_agg(item_id) into options from (select item_id from deadgames_internal.budget_catalog where version=r.ver order by random() limit 6) lots;
     r.secret:=jsonb_build_object('lots',options,'bids','{}'::jsonb);
   elsif r.mode='cards' then
     for participant in select uid from deadgames_internal.team_players where room=r.id loop
       select jsonb_agg(n) into options from (select n from generate_series(0,17) n order by random() limit 3) cards;
       r.records:=r.records||jsonb_build_object(participant.uid::text,options);
     end loop;
     r.phase:='done';
   end if;
 elsif p_action='choose' then
   if r.mode<>'draft' or r.phase<>'play' or p->'turn' is distinct from to_jsonb(r.turn) then raise exception 'INVALID_ACTION'; end if;
   if member.slot*2+(case member.side when 'B' then 1 else 0 end)<>r.turn%(2*r.size) then raise exception 'INVALID_ACTION'; end if;
   if p->'choice' is null or p->'choice' not in ('0','1','2') then raise exception 'INVALID_CARD'; end if;
   chosen:=r.secret->'offer'->>((p->>'choice')::int);
   if chosen is null then raise exception 'INVALID_CARD'; end if;
   r.records:=r.records||jsonb_build_object(me::text,coalesce(r.records->me::text,'[]')||to_jsonb(chosen));
   r.secret:=r.secret-'offer';
   r.turn:=r.turn+1;
   if r.turn>=6*r.size then r.phase:='done'; end if;
 elsif p_action='build' then
   if r.mode<>'budget' or r.phase<>'play' or r.records ? me::text
     or not deadgames_internal.budget_valid(r.ver,12000,8,p->'ids') then raise exception 'INVALID_BUILD'; end if;
   r.records:=r.records||jsonb_build_object(me::text,p->'ids');
   if (select count(*) from jsonb_object_keys(r.records))=2*r.size then r.phase:='done'; end if;
 elsif p_action='bid' then
   if r.mode<>'auction' or r.phase<>'play' or p->'turn' is distinct from to_jsonb(r.turn)
     or member.slot<>r.turn%r.size or (r.secret->'bids') ? member.side
     or coalesce(p->>'amount','') !~ '^[0-9]{1,3}$' then raise exception 'INVALID_BID'; end if;
   value_int:=(p->>'amount')::int;
   budget:=(r.wallets->>member.side)::int;
   if value_int>budget then raise exception 'INVALID_BID'; end if;
   chosen:=r.secret->'lots'->>r.turn;
   select coalesce(jsonb_agg(jsonb_build_object('id',value)),'[]') into purchases
     from jsonb_array_elements_text(coalesce(r.records->me::text,'[]'));
   if value_int>0 and (coalesce(r.records->me::text,'[]') ? chosen
     or deadgames_internal.auction_conflicts(r.ver,purchases,chosen)<>'[]'::jsonb) then raise exception 'INVALID_ITEM'; end if;
   r.secret:=jsonb_set(r.secret,array['bids',member.side],to_jsonb(value_int));
   if r.secret->'bids' ?& array['A','B'] then
     bid_a:=(r.secret #>> '{bids,A}')::int; bid_b:=(r.secret #>> '{bids,B}')::int;
     if greatest(bid_a,bid_b)>0 then
       winner:=case when bid_a>bid_b then 'A' when bid_b>bid_a then 'B' when r.turn%2=0 then 'A' else 'B' end;
       select uid into current_id from deadgames_internal.team_players where room=r.id and side=winner and slot=r.turn%r.size;
       r.wallets:=jsonb_set(r.wallets,array[winner],to_jsonb((r.wallets->>winner)::int-greatest(bid_a,bid_b)));
       r.records:=r.records||jsonb_build_object(current_id::text,coalesce(r.records->current_id::text,'[]')||to_jsonb(chosen));
     end if;
     r.secret:=jsonb_set(r.secret,'{bids}','{}');
     r.turn:=r.turn+1;
     if r.turn>=2*r.size then r.phase:='done'; end if;
   end if;
 elsif p_action='outcome' then
   if r.host<>me or r.phase<>'done' or coalesce(p->>'value','') not in ('A','B','D') then raise exception 'INVALID_ACTION'; end if;
   r.outcome:=p->>'value';
   insert into deadgames_internal.profile_matches(user_id,match_key,mode,summary)
     select t.uid,'team:'||r.id,r.mode,jsonb_build_object('seat',t.side,'result',r.outcome,'size',r.size)
     from deadgames_internal.team_players t join deadgames_internal.profiles profile on profile.user_id=t.uid
     where t.room=r.id
     on conflict(user_id,match_key) do update set summary=excluded.summary;
 elsif p_action not in ('create','join','read') then raise exception 'INVALID_ACTION';
 end if;
 if r.mode='draft' and r.phase='play' and not r.secret ? 'offer' then
   select uid into current_id from deadgames_internal.team_players where room=r.id and slot=(r.turn%(2*r.size))/2
     and side=case r.turn%2 when 0 then 'A' else 'B' end;
   select coalesce(jsonb_agg(jsonb_build_object('id',value)),'[]') into purchases
     from jsonb_array_elements_text(coalesce(r.records->current_id::text,'[]'));
   select jsonb_agg(item_id) into options from (
     select item_id from deadgames_internal.budget_catalog where version=r.ver
       and not coalesce(r.records->current_id::text,'[]') ? item_id
       and deadgames_internal.auction_conflicts(r.ver,purchases,item_id)='[]'::jsonb
     order by random() limit 3) offers;
   r.secret:=r.secret||jsonb_build_object('offer',options);
 end if;
 if p_action not in ('create','join','read') then
   update deadgames_internal.team_rooms set phase=r.phase,turn=r.turn,secret=r.secret,records=r.records,wallets=r.wallets,outcome=r.outcome where id=r.id;
 end if;
 return jsonb_build_object('joined',true,'id',r.id,'mode',r.mode,'size',r.size,'phase',r.phase,'turn',r.turn,'ver',r.ver,
   'me',me,'host',r.host=me,'side',member.side,'slot',member.slot,'outcome',r.outcome,'wallets',r.wallets,
   'players',(select jsonb_agg(jsonb_build_object('uid',uid,'side',side,'slot',slot,'nick',t.nick) order by side,slot) from deadgames_internal.team_players t where room=r.id),
   'records',case when r.phase='done' then r.records else jsonb_build_object(me::text,coalesce(r.records->me::text,'[]')) end,
   'ready',(select coalesce(jsonb_agg(key),'[]') from jsonb_object_keys(r.records) key),
   'submitted',coalesce(r.secret->'bids' ? member.side,false),
   'offerCount',case when r.mode='draft' and r.phase='play' then jsonb_array_length(r.secret->'offer') end,
   'lot',case when r.mode='auction' and r.phase='play' then r.secret->'lots'->r.turn end);
end $$;
revoke all on function public.deadgames_team(text,uuid,jsonb) from public,anon,authenticated;
grant execute on function public.deadgames_team(text,uuid,jsonb) to authenticated;
commit;
