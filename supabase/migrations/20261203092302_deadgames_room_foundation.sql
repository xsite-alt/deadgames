-- Applied migration: deadgames_room_foundation (20261203092302)
create table public.game_rooms (
 id uuid primary key default gen_random_uuid(),
 code text not null check (code ~ '^[A-Z0-9]{4,12}$'),
 mode text not null check (mode in ('games','auctions','guess','budget','cards')),
 host_id uuid not null references auth.users(id) on delete cascade,
 status text not null default 'lobby' check (status in ('lobby','playing','finished')),
 created_at timestamptz not null default now(),
 unique(mode,code)
);
create table public.game_players (
 room_id uuid not null references public.game_rooms(id) on delete cascade,
 user_id uuid not null references auth.users(id) on delete cascade,
 seat text not null check (seat in ('A','B')),
 nickname text not null check (char_length(btrim(nickname)) between 1 and 40),
 joined_at timestamptz not null default now(),
 primary key(room_id,user_id), unique(room_id,seat)
);
create index game_rooms_host_idx on public.game_rooms(host_id);
create index game_players_user_idx on public.game_players(user_id);
alter table public.game_rooms enable row level security;
alter table public.game_players enable row level security;
revoke all on public.game_rooms, public.game_players from public, anon, authenticated;
