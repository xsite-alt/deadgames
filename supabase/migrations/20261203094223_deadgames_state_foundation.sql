-- Server-owned state: never publish raw game state or action payloads.
create table deadgames_internal.game_state (
 room_id uuid primary key references public.game_rooms(id) on delete cascade,
 revision bigint not null default 0 check (revision >= 0),
 state jsonb not null default '{}'::jsonb check (jsonb_typeof(state)='object' and octet_length(state::text)<=524288),
 updated_at timestamptz not null default now()
);
create table deadgames_internal.game_moves (
 room_id uuid not null references public.game_rooms(id) on delete cascade,
 revision bigint not null check (revision > 0),
 actor_id uuid not null,
 action_id uuid not null,
 payload jsonb not null check (jsonb_typeof(payload)='object' and octet_length(payload::text)<=32768),
 created_at timestamptz not null default now(),
 primary key(room_id,revision),
 unique(room_id,actor_id,action_id),
 foreign key(room_id,actor_id) references public.game_players(room_id,user_id) on delete cascade
);
create table public.game_state (
 room_id uuid primary key references public.game_rooms(id) on delete cascade,
 revision bigint not null default 0 check (revision >= 0),
 snapshot jsonb not null default '{}'::jsonb check (jsonb_typeof(snapshot)='object' and octet_length(snapshot::text)<=524288),
 updated_at timestamptz not null default now()
);
create table public.game_private_state (
 room_id uuid not null,
 user_id uuid not null,
 revision bigint not null default 0 check (revision >= 0),
 snapshot jsonb not null default '{}'::jsonb check (jsonb_typeof(snapshot)='object' and octet_length(snapshot::text)<=524288),
 updated_at timestamptz not null default now(),
 primary key(room_id,user_id),
 foreign key(room_id,user_id) references public.game_players(room_id,user_id) on delete cascade
);
alter table deadgames_internal.game_state enable row level security;
alter table deadgames_internal.game_moves enable row level security;
alter table public.game_state enable row level security;
alter table public.game_private_state enable row level security;
revoke all on deadgames_internal.game_state,deadgames_internal.game_moves,public.game_state,public.game_private_state from public,anon,authenticated;
grant select on public.game_state,public.game_private_state to authenticated;
create policy game_state_members_read on public.game_state for select to authenticated using (deadgames_internal.is_member(room_id));
create policy game_private_owner_read on public.game_private_state for select to authenticated using (user_id=(select auth.uid()) and deadgames_internal.is_member(room_id));
create index game_private_state_user_idx on public.game_private_state(user_id);
-- Only sanitized shared snapshots are eligible for realtime publication.
-- Private snapshots are fetched on demand, never replicated to clients.
alter publication supabase_realtime add table public.game_state;
