create table deadgames_internal.match_series (
  room_id uuid primary key references public.game_rooms(id) on delete cascade,
  game_id uuid not null default gen_random_uuid(),
  game_number integer not null default 1 check(game_number>0),
  wins_a integer not null default 0 check(wins_a between 0 and 2),
  wins_b integer not null default 0 check(wins_b between 0 and 2),
  vote_a text check(vote_a in ('A','B','D')),
  vote_b text check(vote_b in ('A','B','D')),
  result text check(result in ('A','B','D'))
);
alter table deadgames_internal.match_series enable row level security;
revoke all on deadgames_internal.match_series from public,anon,authenticated;

create function deadgames_internal.series_result_available(game text,s jsonb) returns boolean
language sql immutable set search_path='' as $$
  select coalesce(case game
    when 'games' then s #>> '{board,phase}'='done'
    when 'budget' then s->>'phase'='reveal'
    else s->>'phase'='done'
  end,false)
$$;

-- All existing publishers pass through this projection, including rejoining a room.
-- Game state and private revisions keep their existing synchronization contract.
create function deadgames_internal.publish_series() returns trigger
language plpgsql set search_path='' as $$
declare s deadgames_internal.match_series%rowtype; game text; winner text;
begin
  select * into s from deadgames_internal.match_series where room_id=new.room_id;
  if not found then return new; end if;
  select mode into game from public.game_rooms where id=new.room_id;
  winner:=case when s.wins_a=2 then 'A' when s.wins_b=2 then 'B' end;
  new.snapshot:=new.snapshot||jsonb_build_object('series',jsonb_build_object(
    'gameId',s.game_id,'gameNumber',s.game_number,'wins',jsonb_build_object('A',s.wins_a,'B',s.wins_b),
    'votes',jsonb_build_object('A',s.vote_a,'B',s.vote_b),'result',s.result,'winner',winner,
    'ready',deadgames_internal.series_result_available(game,new.snapshot)));
  return new;
end $$;
create trigger game_state_series_projection
  before insert or update on public.game_state
  for each row execute function deadgames_internal.publish_series();

