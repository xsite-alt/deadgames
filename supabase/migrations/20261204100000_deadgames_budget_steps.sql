create or replace function deadgames_internal.budget_create(
  p_code text, p_nick text, p_budget integer, p_max integer, p_hm text, p_ver text
) returns uuid
language plpgsql security definer set search_path='' as $$
declare
  r uuid;
  s jsonb;
begin
  if auth.uid() is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_budget is null or p_budget not between 3200 and 69600 or p_budget % 800 <> 0
    or p_max is null or p_max not between 4 and 12
    or p_hm is null or p_hm not in ('same','diff')
    or not exists(select 1 from deadgames_internal.budget_catalog where version=p_ver)
  then raise exception 'INVALID_CONFIG'; end if;

  r:=deadgames_internal.create_room('budget',p_code,p_nick);
  s:=jsonb_build_object(
    'cfg',jsonb_build_object('budget',p_budget,'max',p_max,'hm',p_hm),
    'ver',p_ver,'phase','lobby','picks','{}'::jsonb,'ready','{}'::jsonb,
    'score','{"A":0,"B":0}'::jsonb,
    'hero',jsonb_build_object('mode',p_hm,'seed',gen_random_uuid()::text,'pick','{}'::jsonb)
  );
  insert into deadgames_internal.game_state(room_id,state) values(r,s);
  perform deadgames_internal.budget_publish(r,0,s);
  return r;
end $$;
