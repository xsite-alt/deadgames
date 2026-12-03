create schema if not exists deadgames_internal;
revoke all on schema deadgames_internal from public, anon, authenticated;
grant usage on schema deadgames_internal to authenticated;
create function deadgames_internal.is_member(p_room uuid) returns boolean
language sql stable security definer set search_path = '' as $$
 select auth.uid() is not null and exists(select 1 from public.game_players where room_id=p_room and user_id=auth.uid())
$$;
create function deadgames_internal.create_room(p_mode text,p_code text,p_nickname text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare u uuid := auth.uid(); r uuid;
begin
 if u is null then raise exception 'AUTH_REQUIRED'; end if;
 if p_code is null or p_mode is null or p_nickname is null then raise exception 'INVALID_INPUT'; end if;
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(u::text, 0));
 if (select count(*) from public.game_rooms where host_id=u and created_at > now()-interval '1 hour') >= 30 then raise exception 'ROOM_LIMIT'; end if;
 insert into public.game_rooms(mode,code,host_id) values(p_mode,upper(btrim(p_code)),u) returning id into r;
 insert into public.game_players(room_id,user_id,seat,nickname) values(r,u,'A',btrim(p_nickname));
 return r;
end $$;
create function deadgames_internal.join_room(p_mode text,p_code text,p_nickname text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare u uuid := auth.uid(); r public.game_rooms%rowtype;
begin
 if u is null then raise exception 'AUTH_REQUIRED'; end if;
 if p_code is null or p_mode is null or p_nickname is null then raise exception 'INVALID_INPUT'; end if;
 select * into r from public.game_rooms where mode=p_mode and code=upper(btrim(p_code)) for update;
 if not found then raise exception 'ROOM_NOT_FOUND'; end if;
 if exists(select 1 from public.game_players where room_id=r.id and user_id=u) then return r.id; end if;
 if r.status <> 'lobby' then raise exception 'ROOM_STARTED'; end if;
 if exists(select 1 from public.game_players where room_id=r.id and seat='B') then raise exception 'ROOM_FULL'; end if;
 insert into public.game_players(room_id,user_id,seat,nickname) values(r.id,u,'B',btrim(p_nickname));
 return r.id;
end $$;
revoke all on function deadgames_internal.is_member(uuid), deadgames_internal.create_room(text,text,text), deadgames_internal.join_room(text,text,text) from public, anon, authenticated;
grant execute on function deadgames_internal.is_member(uuid), deadgames_internal.create_room(text,text,text), deadgames_internal.join_room(text,text,text) to authenticated;
create function public.deadgames_create_room(p_mode text,p_code text,p_nickname text) returns uuid language sql security invoker set search_path='' as $$ select deadgames_internal.create_room(p_mode,p_code,p_nickname) $$;
create function public.deadgames_join_room(p_mode text,p_code text,p_nickname text) returns uuid language sql security invoker set search_path='' as $$ select deadgames_internal.join_room(p_mode,p_code,p_nickname) $$;
revoke all on function public.deadgames_create_room(text,text,text),public.deadgames_join_room(text,text,text) from public,anon,authenticated;
grant execute on function public.deadgames_create_room(text,text,text),public.deadgames_join_room(text,text,text) to authenticated;
grant select on public.game_rooms,public.game_players to authenticated;
create policy room_members_read on public.game_rooms for select to authenticated using (deadgames_internal.is_member(id));
create policy player_members_read on public.game_players for select to authenticated using (deadgames_internal.is_member(room_id));
alter publication supabase_realtime add table public.game_rooms, public.game_players;
revoke execute on function public.rls_auto_enable() from public,anon,authenticated;
