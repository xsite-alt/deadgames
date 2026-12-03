/* Supabase client for migrated modes. Firebase is still used by legacy modes. */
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
  return ({ROOM_FULL:'Комната уже заполнена',ROOM_NOT_FOUND:'Комната не найдена',ROOM_STARTED:'Игра уже идёт',CATALOG_MISMATCH:'Версии каталога различаются. Обнови страницу.',INVALID_CONFIG:'Настройки или версия каталога не поддерживаются сервером.',INVALID_BUILD:'Сборка не прошла проверку сервера.',STALE_REVISION:'Состояние изменилось. Попробуй ещё раз.',INVALID_PHASE_OR_ACTION:'Это действие сейчас недоступно.',ROOM_LIMIT:'Слишком много созданных комнат. Попробуй позже.'})[m]||m;
}
async function dgBudgetRead(code,user){
  const r=await dgClient.from('game_rooms').select('id,code').eq('mode','budget').eq('code',code).maybeSingle();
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
    const snapshot={...state.data.snapshot,seats};
    if(snapshot.hero&&!snapshot.hero.done){
      const pick={...(snapshot.hero.pick||{})};
      if(own.data.snapshot.hero_pick) pick[me]=own.data.snapshot.hero_pick;
      snapshot.hero={...snapshot.hero,pick};
    }
    if(snapshot.phase!=='reveal') snapshot.picks={[me]:own.data.snapshot.picks||[]};
    return {id,revision:state.data.revision,me,snapshot};
  }
  throw Error('Состояние обновляется. Повторное подключение…');
}
