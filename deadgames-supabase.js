/* Supabase client for online rooms. */
const dgClient = window.supabase?.createClient('https://yehzsfgnivmheyipsefc.supabase.co','sb_publishable_OYHGcS_ROSCuz5_IKZ4K2w_HS9bDCBd');
let dgAuthPromise;
async function dgUser(){
  if(!dgClient) throw Error('Supabase не загрузился. Обнови страницу.');
  if(!dgAuthPromise) dgAuthPromise=(async()=>{
    const {data,error}=await dgClient.auth.getSession();
    if(error) throw error;
    if(data.session?.user) return data.session.user;
    const result=await dgClient.auth.signInAnonymously();
    if(result.error) throw result.error;
    if(!result.data.user) throw Error('Не удалось войти как гость');
    return result.data.user;
  })().finally(()=>{dgAuthPromise=null;});
  return dgAuthPromise;
}
async function dgRpc(name,args){
  const {data,error}=await dgClient.rpc(name,args);
  if(error) throw error;
  return data;
}
function dgError(e){
  const m=e?.message||String(e);
  return ({ROOM_FULL:'Комната уже заполнена',ROOM_NOT_FOUND:'Комната не найдена',ROOM_STARTED:'Игра уже идёт',CATALOG_MISMATCH:'Версии каталога различаются. Обнови страницу.',INVALID_CONFIG:'Настройки или версия каталога не поддерживаются сервером.',INVALID_BUILD:'Сборка не прошла проверку сервера.',INVALID_CARDS:'Выбери три доступные карты.',INVALID_ROUND:'Раунд уже сменился.',STALE_REVISION:'Состояние изменилось. Попробуй ещё раз.',INVALID_PHASE_OR_ACTION:'Это действие сейчас недоступно.',ROOM_LIMIT:'Слишком много созданных комнат. Попробуй позже.'})[m]||m;
}
async function dgRoomRead(mode,code,user){
  const r=await dgClient.from('game_rooms').select('id').eq('mode',mode).eq('code',code).maybeSingle();
  if(r.error) throw r.error;
  if(!r.data) return null;
  const id=r.data.id;
  for(let attempt=0;attempt<3;attempt++){
    const [state,own,players]=await Promise.all([
      dgClient.from('game_state').select('revision,snapshot').eq('room_id',id).single(),
      dgClient.from('game_private_state').select('revision,snapshot').eq('room_id',id).eq('user_id',user.id).single(),
      dgClient.from('game_players').select('user_id,seat,nickname').eq('room_id',id)
    ]);
    for(const q of [state,own,players]) if(q.error) throw q.error;
    if(state.data.revision!==own.data.revision) continue;
    const seats=Object.fromEntries(players.data.map(p=>[p.seat,{uid:p.user_id,name:p.nickname}]));
    const me=players.data.find(p=>p.user_id===user.id)?.seat;
    if(!me) return null;
    return {id,revision:state.data.revision,me,snapshot:{...state.data.snapshot,seats},own:own.data.snapshot};
  }
  throw Error('Состояние обновляется. Повторное подключение…');
}

async function dgBudgetRead(code,user){
  const room=await dgRoomRead('budget',code,user);
  if(!room) return null;
  const {snapshot,own,me}=room;
  if(snapshot.hero&&!snapshot.hero.done){
    const pick={...(snapshot.hero.pick||{})};
    if(own.hero_pick) pick[me]=own.hero_pick;
    snapshot.hero={...snapshot.hero,pick};
  }
  if(snapshot.phase!=='reveal') snapshot.picks={[me]:own.picks||[]};
  return room;
}

async function dgDraftRead(code,user){
  const room=await dgRoomRead('games',code,user);
  if(!room) return null;
  const {snapshot,own,me}=room;
  if(own.hero_pick) snapshot.hero={...snapshot.hero,[me]:own.hero_pick};
  if(own.move && snapshot.board){
    const {round}=snapshot.board;
    snapshot.moves[me][round]=own.move;
    if(own.move.pick){
      const peer=me==='A'?'B':'A';
      snapshot.moves[peer][round].hide[own.move.pick.idx]=own.move.pick.id;
      snapshot.board.inv[me].push({id:own.move.pick.id,round});
    }
  }
  return room;
}

async function dgDraftEnter(code,nick,cfg){
  await dgUser();
  if(code){
    await dgRpc('deadgames_draft_join',{p_code:code,p_nick:nick,p_ver:CAT_VER});
    return code;
  }
  for(let i=0;i<6;i++){
    const next=genCode();
    try{
      await dgRpc('deadgames_draft_create',{p_code:next,p_nick:nick,p_cfg:cfg,p_ver:CAT_VER});
      return next;
    }catch(e){
      if(e.code!=='23505'||i===5) throw e;
    }
  }
}
