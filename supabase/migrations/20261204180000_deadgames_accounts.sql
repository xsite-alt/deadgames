begin;

create table deadgames_internal.profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  nickname text not null check (nickname ~ '^[[:alnum:]_.-]{3,24}$'),
  friend_code uuid unique not null default gen_random_uuid(),
  avatar text not null default '🎮' check (avatar in ('🎮','❄️','🔮','🎲','⚡','🌙')),
  visible boolean not null default true,
  invites boolean not null default true,
  preferences jsonb not null default '{}'
);
create unique index profiles_nickname_key on deadgames_internal.profiles(lower(nickname));
create table deadgames_internal.friend_links (
  a uuid references deadgames_internal.profiles(user_id) on delete cascade,
  b uuid references deadgames_internal.profiles(user_id) on delete cascade,
  sender uuid not null,
  accepted boolean not null default false,
  primary key(a,b),
  check(a<b and sender in (a,b))
);
create table deadgames_internal.friend_room_invites (
  sender uuid references deadgames_internal.profiles(user_id) on delete cascade,
  recipient uuid references deadgames_internal.profiles(user_id) on delete cascade,
  room uuid references public.game_rooms(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key(sender,recipient,room)
);
create table deadgames_internal.profile_matches (
  user_id uuid references deadgames_internal.profiles(user_id) on delete cascade,
  match_key text not null,
  mode text not null,
  summary jsonb not null,
  finished_at timestamptz not null default now(),
  primary key(user_id,match_key)
);
revoke all on deadgames_internal.profiles, deadgames_internal.friend_links,
  deadgames_internal.friend_room_invites,deadgames_internal.profile_matches from public,anon,authenticated;
alter table deadgames_internal.profiles enable row level security;
alter table deadgames_internal.friend_links enable row level security;
alter table deadgames_internal.friend_room_invites enable row level security;
alter table deadgames_internal.profile_matches enable row level security;

create function public.deadgames_profile(p_action text,p_data jsonb default '{}') returns jsonb
language plpgsql security definer set search_path='' as $$
declare
  me uuid:=auth.uid(); peer uuid; profile deadgames_internal.profiles%rowtype;
  match_room uuid; room_mode text; snapshot jsonb; match_id text; my_seat text;
  lower_user uuid; upper_user uuid; query text:=btrim(coalesce(p_data->>'query',''));
begin
  if me is null or not exists(select 1 from auth.users u where u.id=me and u.email_confirmed_at is not null and nullif(u.email,'') is not null)
    then raise exception 'ACCOUNT_REQUIRED'; end if;
  if jsonb_typeof(p_data) is distinct from 'object' or octet_length(p_data::text)>6000 then raise exception 'INVALID_ACTION'; end if;

  if p_action='save' then
    if coalesce(p_data->>'nickname','') !~ '^[[:alnum:]_.-]{3,24}$'
      or p_data->>'avatar' is null or p_data->>'avatar' not in ('🎮','❄️','🔮','🎲','⚡','🌙')
      or jsonb_typeof(p_data->'visible') is distinct from 'boolean'
      or jsonb_typeof(p_data->'invites') is distinct from 'boolean' then raise exception 'INVALID_PROFILE'; end if;
    insert into deadgames_internal.profiles(user_id,nickname,avatar,visible,invites)
    values(me,p_data->>'nickname',p_data->>'avatar',(p_data->>'visible')::boolean,(p_data->>'invites')::boolean)
    on conflict(user_id) do update set nickname=excluded.nickname,avatar=excluded.avatar,visible=excluded.visible,invites=excluded.invites;
  end if;

  select * into profile from deadgames_internal.profiles where user_id=me;
  if p_action in ('overview','save') and not found then return '{}'::jsonb; end if;
  if profile.user_id is null then raise exception 'PROFILE_REQUIRED'; end if;
  if p_action='preferences' then
    update deadgames_internal.profiles set preferences=p_data where user_id=me;
    return 'true';
  elsif p_action='friend_request' then
    select user_id into peer from deadgames_internal.profiles
      where user_id<>me and ((visible and lower(nickname)=lower(query)) or friend_code::text=lower(query));
    if peer is null then raise exception 'PLAYER_NOT_FOUND'; end if;
    insert into deadgames_internal.friend_links(a,b,sender)
      values(least(me,peer),greatest(me,peer),me) on conflict do nothing;
  elsif p_action in ('friend_accept','friend_remove','invite','invite_remove') then
    if coalesce(p_data->>'peer','') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then raise exception 'INVALID_ACTION'; end if;
    peer:=(p_data->>'peer')::uuid;
    lower_user:=least(me,peer); upper_user:=greatest(me,peer);
    if p_action='friend_accept' then
      update deadgames_internal.friend_links set accepted=true
      where a=lower_user and b=upper_user and sender=peer and not accepted;
    elsif p_action='friend_remove' then
      delete from deadgames_internal.friend_room_invites where (sender,recipient) in ((me,peer),(peer,me));
      delete from deadgames_internal.friend_links where a=lower_user and b=upper_user;
    elsif p_action='invite_remove' then
      delete from deadgames_internal.friend_room_invites where recipient=me and sender=peer and room::text=p_data->>'room';
    else
      if not exists(select 1 from deadgames_internal.friend_links where a=lower_user and b=upper_user and accepted)
        or not exists(select 1 from deadgames_internal.profiles where user_id=peer and invites)
      then raise exception 'INVITES_DISABLED'; end if;
      select r.id into match_room from public.game_rooms r join public.game_players p on p.room_id=r.id
        where p.user_id=me and r.mode=p_data->>'mode' and r.code=p_data->>'code'
        and (select count(*) from public.game_players where game_players.room_id=r.id)<2;
      if match_room is null then raise exception 'INVITE_ROOM_UNAVAILABLE'; end if;
      insert into deadgames_internal.friend_room_invites values(me,peer,match_room,now())
      on conflict(sender,recipient,room) do update set created_at=excluded.created_at;
    end if;
  elsif p_action='record' then
    select r.id,r.mode,g.snapshot,p.seat into match_room,room_mode,snapshot,my_seat
    from public.game_rooms r join public.game_players p on p.room_id=r.id
      join public.game_state g on g.room_id=r.id
    where p.user_id=me and r.mode=p_data->>'mode' and r.code=p_data->>'code';
    if match_room is null or not (case room_mode
      when 'games' then coalesce(snapshot #>> '{board,phase}'='done',false)
      when 'budget' then coalesce(snapshot->>'phase'='reveal',false)
      else coalesce(snapshot->>'phase'='done',false) end) then return 'false'; end if;
    match_id:=match_room::text||':'||coalesce(snapshot #>> '{series,gameId}',snapshot->>'match',snapshot #>> '{meta,seed}',snapshot #>> '{hero,seed}','first');
    insert into deadgames_internal.profile_matches(user_id,match_key,mode,summary)
    values(me,match_id,room_mode,jsonb_build_object('seat',my_seat,
      'opponent',(select nickname from public.game_players where game_players.room_id=match_room and seat<>my_seat),
      'score',snapshot->'score',
      'result',coalesce(snapshot #> '{series,result}',snapshot->'res'),
      'rules',coalesce(snapshot->'cfg',snapshot->'meta') - array['seed','ver','code']))
    on conflict(user_id,match_key) do update set summary=excluded.summary;
    return 'true';
  elsif p_action not in ('overview','save') then raise exception 'INVALID_ACTION';
  end if;

  return jsonb_build_object(
    'profile',(to_jsonb(profile)-'user_id'),
    'friends',coalesce((select jsonb_agg(jsonb_build_object('id',p.user_id,'nickname',p.nickname,'avatar',p.avatar,
      'status',case when l.accepted then 'accepted' when l.sender=me then 'sent' else 'incoming' end) order by lower(p.nickname))
      from deadgames_internal.friend_links l join deadgames_internal.profiles p on p.user_id=case when l.a=me then l.b else l.a end
      where me in (l.a,l.b)),'[]'::jsonb),
    'invites',coalesce((select jsonb_agg(jsonb_build_object('sender',i.sender,'nickname',p.nickname,'room',r.id,'mode',r.mode,'code',r.code))
      from deadgames_internal.friend_room_invites i join public.game_rooms r on r.id=i.room
      join deadgames_internal.profiles p on p.user_id=i.sender where i.recipient=me and i.created_at>now()-interval '1 day'
      and (select count(*) from public.game_players where game_players.room_id=r.id)<2),'[]'::jsonb),
    'matches',coalesce((select jsonb_agg(to_jsonb(m)-'user_id' order by m.finished_at desc) from
      (select * from deadgames_internal.profile_matches where user_id=me order by finished_at desc limit 50) m),'[]'::jsonb));
end $$;
revoke all on function public.deadgames_profile(text,jsonb) from public,anon,authenticated;
grant execute on function public.deadgames_profile(text,jsonb) to authenticated;
commit;
