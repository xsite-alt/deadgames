-- Preserve the order of the in-browser catalog when drawing a random replacement.
alter table deadgames_internal.budget_catalog add column draft_order integer;
update deadgames_internal.budget_catalog c set draft_order=x.pos
from unnest(array[
  'upgrade_close_range','upgrade_clip_size','upgrade_extra_charge','upgrade_health','upgrade_endurance',
  'upgrade_improved_spirit','upgrade_improved_stamina','upgrade_goose_egg','upgrade_grit','upgrade_headshot_booster',
  'upgrade_health_stimpak','upgrade_high_velocity_mag','upgrade_lifestrike_gauntlets','upgrade_non_player_bonus','upgrade_magic_burst',
  'upgrade_magic_reach','upgrade_mystic_regeneration','upgrade_rapid_rounds','upgrade_melee_rebuttal','upgrade_medic_bullets',
  'upgrade_withering_whip','upgrade_acolytes_glove','upgrade_sprint_booster','upgrade_active_reload','upgrade_arcane_surge',
  'upgrade_regenerating_bullet_shield','upgrade_vampire','upgrade_bullet_resist_shredder','upgrade_cold_front','upgrade_magic_tempo',
  'upgrade_debuff_reducer','upgrade_arcane_extension','upgrade_magic_shield','upgrade_cardio_calibrator','upgrade_fleetfoot_boots',
  'upgrade_guardian_ward','upgrade_healbane','upgrade_healing_booster','upgrade_soaring_spirit','upgrade_intensifying_clip',
  'upgrade_kinetic_sash','upgrade_long_range','upgrade_melee_charge','upgrade_crackshot','upgrade_magic_slow',
  'upgrade_magic_vulnerability','upgrade_pristine_emblem','upgrade_quick_silver','upgrade_vex_barrier','upgrade_rechargingbullets',
  'upgrade_restorative_locket','upgrade_return_fire','upgrade_slowing_bullets','upgrade_containment','upgrade_health_stealing_magic',
  'upgrade_spirit_sap','upgrade_spirit_bubble','upgrade_tech_defense_shredders','upgrade_split_shot','upgrade_weapon_backstabber',
  'upgrade_suppressor','upgrade_blitz_bullets','upgrade_titan_round','upgrade_trophy_collector','upgrade_headshot_booster2',
  'upgrade_weapon_shielding','upgrade_thermal_detonator','upgrade_bulletshredimbue','upgrade_berserker','upgrade_blood_tribute',
  'upgrade_improved_bullet_armor','upgrade_burst_fire','upgrade_counterspell','upgrade_non_player_bonus_sacrifice','upgrade_rupture',
  'upgrade_greater_withering_whip','upgrade_reduce_debuff_duration','upgrade_reinforcing_casings','upgrade_express_shot','upgrade_chonky',
  'upgrade_fury_trance','upgrade_tech_range','upgrade_headhunter','upgrade_health_nova','upgrade_dps_aura',
  'upgrade_hollow_point_rounds','upgrade_bullet_armor_reduction_aura','upgrade_target_stun','upgrade_boxing_glove','upgrade_rocket_booster',
  'upgrade_metal_skin','upgrade_close_quarter_combat','upgrade_resonant_healing','upgrade_rapid_recharge','upgrade_rescue_beam',
  'upgrade_cloaking_device_active','upgrade_sharpshooter','upgrade_targeted_silence','upgrade_spellslinger_headshots','upgrade_tech_purge',
  'upgrade_spirit_snatch','upgrade_superior_stamina','upgrade_cooldown_reduction','upgrade_imbued_duration_extender','upgrade_magic_storm',
  'upgrade_magic_shock','upgrade_chain_lightning','upgrade_tech_damage_pulse','upgrade_toxic_bullets','upgrade_veil_walker',
  'upgrade_warp_stone','upgrade_weighted_shots','upgrade_arctic_blast','upgrade_aprounds','upgrade_boundless_spirit',
  'upgrade_capacitor','upgrade_cheat_death','upgrade_colossus','upgrade_banshee_slugs','upgrade_crushing_fists',
  'upgrade_glitch','upgrade_divine_barrier','upgrade_diviners_kevlar','upgrade_ability_power_shard','upgrade_escalating_exposure',
  'upgrade_self_bubble','upgrade_focus_lens','upgrade_fervor','upgrade_glass_cannon','upgrade_healbuff',
  'upgrade_auto_cleanse','upgrade_infuser','upgrade_inhibitor','upgrade_juggernaut','upgrade_damage_recycler',
  'upgrade_ultimate_burst','upgrade_critshot','upgrade_magic_carpet','upgrade_ethereal_bullets','upgrade_mystic_reverb',
  'upgrade_phantom_strike','upgrade_deflecting_armor','upgrade_ability_refresher','upgrade_ricochet','upgrade_discord',
  'upgrade_proc_silence','upgrade_siphon_bullets','upgrade_spellbreaker','upgrade_enchanted_holsters','upgrade_spirit_burn',
  'upgrade_tech_overflow','upgrade_transcendent_cooldown','upgrade_unstoppable','upgrade_surging_power','upgrade_aoe_root',
  'upgrade_absorbing_armor'
]) with ordinality as x(item_id,pos)
where c.version='ft7lge' and c.item_id=x.item_id;

create function deadgames_internal.draft_hash(p text) returns bigint
language plpgsql immutable strict set search_path='' as $$
declare h bigint:=2166136261;
begin
  for i in 1..length(p) loop
    h:=((h # ascii(substr(p,i,1))::bigint)*16777619)%4294967296;
  end loop;
  h:=h # (h >> 15);
  h:=mod(h::numeric*2246822519,4294967296)::bigint;
  return h # (h >> 13);
end $$;

create function deadgames_internal.draft_replacements(p_ver text,p_inv jsonb,p_victim text,p_limit boolean)
returns jsonb language sql stable set search_path='' as $$
  with owned as (
    select c.* from jsonb_array_elements(p_inv) x
    join deadgames_internal.budget_catalog c on c.version=p_ver and c.item_id=x->>'id'
  ), victim as (
    select c.price,c.active from deadgames_internal.budget_catalog c
    where c.version=p_ver and c.item_id=p_victim
  ), options as (
    select c.item_id,c.draft_order,c.active=(v.active and not p_limit) as same_type
    from deadgames_internal.budget_catalog c cross join victim v
    where c.version=p_ver and c.price=v.price and c.item_id<>p_victim
      and not exists (select 1 from owned o where o.components && c.components)
      and (not c.active or (select count(*) from owned where active)<4)
  )
  select coalesce(jsonb_agg(item_id order by draft_order,item_id) filter(where same_type),
                  jsonb_agg(item_id order by draft_order,item_id),'[]'::jsonb)
  from options
$$;

create function deadgames_internal.draft_board(p_state jsonb) returns jsonb
language plpgsql stable set search_path='' as $$
declare
  cfg jsonb:=p_state->'meta'; moves jsonb:=p_state->'moves'; ver text:=cfg->>'ver'; seed text:=cfg->>'seed';
  inv jsonb:='{"A":[],"B":[]}'; history jsonb:='[]'; phase text:='hide'; round_no integer;
  move_a jsonb; move_b jsonb; seat text; owner text; chooser text; cur jsonb; next_inv jsonb;
  pick text; victim record; victims jsonb; own_victims jsonb; rejected boolean;
  votes jsonb; method text; coin integer; pending jsonb; resolved jsonb; dispute jsonb;
  options jsonb; replacement text; replacement_key text; waiting boolean;
begin
  for r in 1..(cfg->>'rounds')::integer loop
    round_no:=r;
    dispute:=null;
    move_a:=coalesce(moves #> array['A',r::text],'{}');
    move_b:=coalesce(moves #> array['B',r::text],'{}');
    if not (move_a ? 'hide' and move_b ? 'hide') then
      phase:='hide';
      exit;
    end if;
    if not (move_a ? 'pick' and move_b ? 'pick') then
      phase:='pick';
      -- The selected card is merged into the player's own view by draft_publish.
      exit;
    end if;

    victims:='{"A":[],"B":[]}';
    foreach seat in array array['A','B'] loop
      pick:=moves #>> array[seat,r::text,'pick','id'];
      with owned as (
        select c.* from jsonb_array_elements(inv->seat) x
        join deadgames_internal.budget_catalog c on c.version=ver and c.item_id=x->>'id'
      ), candidate as (
        select c.* from deadgames_internal.budget_catalog c where c.version=ver and c.item_id=pick
      ), conflicts as (
        select case when o.item_id=any(c.components) then o.item_id else c.item_id end as id,
               not (o.item_id=any(c.components)) as is_pick, false as limited
        from owned o cross join candidate c where o.components && c.components and o.item_id<>c.item_id
      ), limit_conflict as (
        select c.item_id as id, true as is_pick, true as limited from candidate c
        where c.active and not exists(select 1 from conflicts where is_pick)
          and (select count(*) from owned o where o.active and not exists(select 1 from conflicts f where f.id=o.item_id))>=4
      )
      select coalesce(jsonb_agg(jsonb_build_object('id',id,'isPick',is_pick,'limit',limited) order by is_pick,id collate "C"),'[]')
      into own_victims from (select distinct * from conflicts union all select * from limit_conflict) c;
      victims:=jsonb_set(victims,array[seat],own_victims);
    end loop;

    votes:=jsonb_build_object('A',move_a->'vote','B',move_b->'vote');
    waiting:=false;
    method:=null;
    coin:=null;
    if victims<>'{"A":[],"B":[]}' then
      waiting:=not (move_a ? 'vote' and move_b ? 'vote');
      if not waiting then
        if move_a->>'vote'=move_b->>'vote' then
          method:=move_a->>'vote';
        else
          coin:=(deadgames_internal.draft_hash(seed||':coin:'||r)%2)::integer;
          method:=case when coin=0 then move_a->>'vote' else move_b->>'vote' end;
        end if;
      end if;
    end if;

    next_inv:=inv;
    pending:='[]';
    resolved:='[]';
    if not waiting then
      foreach owner in array array['A','B'] loop
        pick:=moves #>> array[owner,r::text,'pick','id'];
        cur:=inv->owner;
        rejected:=exists(select 1 from jsonb_array_elements(victims->owner) x where (x->>'isPick')::boolean);
        if not rejected then
          cur:=cur||jsonb_build_array(jsonb_build_object('id',pick,'round',r));
        end if;
        for victim in select x->>'id' id,(x->>'isPick')::boolean is_pick,(x->>'limit')::boolean limited
                      from jsonb_array_elements(victims->owner) x loop
          if not victim.is_pick then
            select coalesce(jsonb_agg(x order by n),'[]') into cur
            from jsonb_array_elements(cur) with ordinality as e(x,n) where x->>'id'<>victim.id;
          end if;
          options:=deadgames_internal.draft_replacements(ver,cur,victim.id,victim.limited);
          chooser:=case method when 'O' then owner when 'X' then case owner when 'A' then 'B' else 'A' end end;
          replacement_key:=owner||'_'||victim.id;
          replacement:=null;
          if jsonb_array_length(options)>0 then
            if method='R' then
              replacement:=options->>((deadgames_internal.draft_hash(seed||':'||r||':'||replacement_key)%jsonb_array_length(options))::integer);
            else
              replacement:=moves #>> array[chooser,r::text,'repl',replacement_key];
              if replacement is null or not options ? replacement then
                pending:=pending||jsonb_build_array(jsonb_build_object('owner',owner,'victim',victim.id,'chooser',chooser,'key',replacement_key,'eligible',options));
                continue;
              end if;
            end if;
          end if;
          if replacement is not null then
            cur:=cur||jsonb_build_array(jsonb_build_object('id',replacement,'round',r,'from',victim.id,'repl',true));
          end if;
          resolved:=resolved||jsonb_build_array(jsonb_build_object('owner',owner,'victim',victim.id,'isPick',victim.is_pick,
              'limit',victim.limited,'replacement',replacement,'method',method,'chooser',chooser,'coin',coin,'round',r));
        end loop;
        next_inv:=jsonb_set(next_inv,array[owner],cur);
      end loop;
    end if;

    if waiting or jsonb_array_length(pending)>0 then
      phase:=case when waiting then 'vote' else 'choose' end;
      foreach seat in array array['A','B'] loop
        inv:=jsonb_set(inv,array[seat],(inv->seat)||jsonb_build_array(jsonb_build_object('id',moves #>> array[seat,r::text,'pick','id'],'round',r)));
      end loop;
    else
      phase:='recap';
      inv:=next_inv;
      history:=history||resolved;
    end if;
    if victims<>'{"A":[],"B":[]}' then
      dispute:=jsonb_build_object('stage',case when phase='recap' then 'done' else phase end,
        'victims',victims,'votes',votes,'method',method,'coin',coin,'pending',pending,'resolved',resolved);
    end if;
    exit when phase<>'recap' or not (move_a ? 'ready' and move_b ? 'ready');
    if r=(cfg->>'rounds')::integer then phase:='done'; end if;
  end loop;
  return jsonb_build_object('round',round_no,'phase',phase,'inv',inv,'finished',phase='done','dispute',dispute,'history',history);
end $$;

create or replace function deadgames_internal.draft_publish(r uuid,v bigint,s jsonb) returns void
language plpgsql set search_path='' as $$
declare shared jsonb; pl record; own jsonb; hp jsonb; board jsonb; visible_moves jsonb; last_round text; phase text; seat text; m jsonb;
begin
  hp:=coalesce(s->'hero','{}');
  if s->'meta'->>'status'='heroes' and not (hp ? 'A' and hp ? 'B') then
    hp:=coalesce((select jsonb_object_agg(key,true) from jsonb_each(hp)),'{}');
  end if;
  shared:=jsonb_build_object('meta',s->'meta','hero',hp);
  if s->'meta'->>'status'='playing' then
    board:=coalesce(s->'board',deadgames_internal.draft_board(s));
    visible_moves:=s->'moves';
    last_round:=board->>'round';
    phase:=board->>'phase';
    foreach seat in array array['A','B'] loop
      m:=visible_moves #> array[seat,last_round];
      if phase in ('hide','pick') and m ? 'hide' then
        m:='{"hide":[null,null,null]}'::jsonb||case when m ? 'pick' then '{"pick":{"idx":-1}}'::jsonb else '{}'::jsonb end;
        visible_moves:=jsonb_set(visible_moves,array[seat,last_round],m);
      elsif phase='vote' and m ? 'vote' then
        visible_moves:=jsonb_set(visible_moves,array[seat,last_round,'vote'],'true');
        board:=jsonb_set(board,array['dispute','votes',seat],'true');
      end if;
    end loop;
    shared:=shared||jsonb_build_object('board',board,'moves',visible_moves);
  end if;
  insert into public.game_state(room_id,revision,snapshot) values(r,v,shared)
  on conflict(room_id) do update set revision=excluded.revision,snapshot=excluded.snapshot,updated_at=now();
  for pl in select * from public.game_players where room_id=r loop
    own:=jsonb_build_object('hero_pick',s->'hero'->pl.seat);
    if phase in ('hide','pick') then
      own:=own||jsonb_build_object('move',s #> array['moves',pl.seat,last_round]);
    end if;
    insert into public.game_private_state(room_id,user_id,revision,snapshot) values(r,pl.user_id,v,own)
    on conflict(room_id,user_id) do update set revision=excluded.revision,snapshot=excluded.snapshot,updated_at=now();
  end loop;
end $$;

create function deadgames_internal.draft_play(p_room uuid,p_action uuid,p_revision bigint,p_payload jsonb) returns bigint
language plpgsql security definer set search_path='' as $$
declare
  u uuid:=auth.uid(); seat text; peer text; s jsonb; rev bigint; mode text; action text; phase text;
  board jsonb; tok text; round_no integer; current_move jsonb; cfg jsonb; ids jsonb; target text; idx integer; replace_key text;
begin
  if u is null or p_action is null or p_revision is null or p_payload is null
    or jsonb_typeof(p_payload)<>'object' or octet_length(p_payload::text)>32768 then
    raise exception 'INVALID_ACTION';
  end if;
  select gp.seat into seat from public.game_players gp where gp.room_id=p_room and gp.user_id=u;
  if seat is null then raise exception 'NOT_MEMBER'; end if;
  peer:=case seat when 'A' then 'B' else 'A' end;
  perform 1 from public.game_rooms where id=p_room and game_rooms.mode='games' for update;
  if not found then raise exception 'WRONG_MODE'; end if;
  select revision into rev from deadgames_internal.game_moves where room_id=p_room and actor_id=u and action_id=p_action;
  if found then return rev; end if;
  select state,revision into s,rev from deadgames_internal.game_state where room_id=p_room for update;
  if not found then raise exception 'STATE_MISSING'; end if;
  if rev<>p_revision then raise exception 'STALE_REVISION'; end if;

  cfg:=s->'meta';
  action:=p_payload->>'t';
  if cfg->>'status'<>'playing' then
    return deadgames_internal.draft_lobby_action(p_room,p_action,p_revision,p_payload);
  end if;
  board:=coalesce(s->'board',deadgames_internal.draft_board(s));
  phase:=board->>'phase';
  round_no:=(board->>'round')::integer;
  tok:=round_no::text;
  if (p_payload->'round') is distinct from to_jsonb(round_no) then raise exception 'INVALID_ROUND'; end if;
  current_move:=coalesce(s #> array['moves',seat,tok],'{}');
  if phase='hide' and action='hide' and not current_move ? 'hide' then
    ids:=p_payload->'ids';
    if jsonb_typeof(ids) is distinct from 'array' then raise exception 'INVALID_CARDS'; end if;
    if jsonb_array_length(ids)<>3 or (select count(distinct id) from jsonb_array_elements_text(ids) x(id))<>3 then
      raise exception 'INVALID_CARDS';
    end if;
    mode:=cfg->>'mode';
    if mode='balance' then
      idx:=case when cfg->>'order'='cycle' then (round_no-1)%4+1 else ceil(round_no*4.0/(cfg->>'rounds')::integer)::integer end;
    end if;
    if (select count(*) from jsonb_array_elements(ids) x
        join deadgames_internal.budget_catalog c on c.version=cfg->>'ver' and x=to_jsonb(c.item_id)
        where (mode='chaos' or c.price=(array[800,1600,3200,6400])[idx])
          and not exists(select 1 from jsonb_array_elements(board->'inv'->peer) i where i->>'id'=c.item_id))<>3 then
      raise exception 'INVALID_CARDS';
    end if;
    current_move:=current_move||jsonb_build_object('hide',ids);
  elsif phase='pick' and action='pick' and not current_move ? 'pick' then
    if (p_payload->'idx') is null or (p_payload->'idx') not in ('0'::jsonb,'1'::jsonb,'2'::jsonb) then raise exception 'INVALID_CARD'; end if;
    idx:=(p_payload->>'idx')::integer;
    target:=(s #> array['moves',peer,tok,'hide'])->>idx;
    current_move:=current_move||jsonb_build_object('pick',jsonb_build_object('idx',idx,'id',target));
  elsif phase='vote' and action='vote' and not current_move ? 'vote' then
    target:=p_payload->>'vote';
    if target is null or target not in ('R','O','X') then raise exception 'INVALID_VOTE'; end if;
    current_move:=current_move||jsonb_build_object('vote',target);
  elsif phase='choose' and action='choose' then
    replace_key:=p_payload->>'key';
    target:=p_payload->>'id';
    if target is null or not exists(select 1 from jsonb_array_elements(board->'dispute'->'pending') p
      where p->>'key'=replace_key and p->>'chooser'=seat and (p->'eligible') ? target) then raise exception 'INVALID_REPLACEMENT'; end if;
    current_move:=current_move||jsonb_build_object('repl',coalesce(current_move->'repl','{}')||jsonb_build_object(replace_key,target));
  elsif phase='recap' and action='ready' and not current_move ? 'ready' then
    current_move:=current_move||'{"ready":true}';
  else
    raise exception 'INVALID_PHASE_OR_ACTION';
  end if;

  s:=jsonb_set(s,array['moves',seat,tok],current_move);
  board:=deadgames_internal.draft_board(s);
  s:=jsonb_set(s,'{board}',board);
  if board->>'phase'='done' then update public.game_rooms set status='finished' where id=p_room; end if;
  rev:=rev+1;
  update deadgames_internal.game_state set state=s,revision=rev,updated_at=now() where room_id=p_room;
  insert into deadgames_internal.game_moves(room_id,revision,actor_id,action_id,payload) values(p_room,rev,u,p_action,p_payload);
  perform deadgames_internal.draft_publish(p_room,rev,s);
  return rev;
end $$;

create function public.deadgames_draft_create(p_code text,p_nick text,p_cfg jsonb,p_ver text) returns uuid
language sql security invoker set search_path='' as $$ select deadgames_internal.draft_create(p_code,p_nick,p_cfg,p_ver) $$;
create function public.deadgames_draft_join(p_code text,p_nick text,p_ver text) returns uuid
language sql security invoker set search_path='' as $$ select deadgames_internal.draft_join(p_code,p_nick,p_ver) $$;
create function public.deadgames_draft_action(p_room uuid,p_action uuid,p_revision bigint,p_payload jsonb) returns bigint
language sql security invoker set search_path='' as $$ select deadgames_internal.draft_play(p_room,p_action,p_revision,p_payload) $$;

revoke all on function deadgames_internal.draft_hash(text),deadgames_internal.draft_replacements(text,jsonb,text,boolean),
  deadgames_internal.draft_board(jsonb),deadgames_internal.draft_play(uuid,uuid,bigint,jsonb),
  public.deadgames_draft_create(text,text,jsonb,text),public.deadgames_draft_join(text,text,text),
  public.deadgames_draft_action(uuid,uuid,bigint,jsonb) from public,anon,authenticated;
grant execute on function deadgames_internal.draft_create(text,text,jsonb,text),deadgames_internal.draft_join(text,text,text),
  deadgames_internal.draft_play(uuid,uuid,bigint,jsonb),public.deadgames_draft_create(text,text,jsonb,text),
  public.deadgames_draft_join(text,text,text),public.deadgames_draft_action(uuid,uuid,bigint,jsonb) to authenticated;
