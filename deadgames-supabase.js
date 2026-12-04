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
  if(m==='SERIES_NOT_READY') return 'Состояние серии обновилось. Проверь счёт и продолжи с экрана серии.';
  if(m==='SERIES_ACTION_REQUIRED') return 'Подтвердите результат и продолжите игру с экрана серии.';
  if(m==='INVALID_BAN') return 'Этот предмет недоступен для бана или решение уже принято.';
  if(m==='INVALID_SEALED_BID') return 'Укажи целую сумму от $1 до оставшегося бюджета.';
  if(m==='ROOM_PAUSED') return 'Матч на паузе.';
  if(m==='ROOM_NOT_READY') return 'Оба игрока должны подтвердить готовность.';
  if(m==='ROOM_HOST_ONLY') return 'Настройки комнаты меняет хост.';
  if(m==='ROOM_SETTINGS_LOCKED') return 'Матч уже начался. Настройки можно изменить перед реваншем.';
  if(!navigator.onLine) return 'Нет подключения к интернету';
  if(e instanceof TypeError||/failed to fetch|networkerror|load failed|aborterror/i.test(m)) return 'Не удалось связаться с сервером. Попробуй ещё раз.';
  return ({ROOM_FULL:'Комната уже заполнена',ROOM_NOT_FOUND:'Комната не найдена',ROOM_STARTED:'Матч уже идёт. В него могут вернуться только участники.',NOT_MEMBER:'Эта сессия не входит в комнату.',AUTH_REQUIRED:'Не удалось восстановить гостевую сессию. Обнови страницу.',INVALID_HERO:'Выбор героя уже принят или недоступен.',INVALID_RESULT:'Результат уже записан или недоступен.',INVALID_REPLACEMENT:'Эта замена уже недоступна.',INVALID_CARD:'Эта карта уже недоступна.',INVALID_VOTE:'Этот голос недоступен.',CATALOG_MISMATCH:'Версии каталога различаются. Обнови страницу.',INVALID_CONFIG:'Настройки или версия каталога не поддерживаются сервером.',INVALID_BUILD:'Сборка не прошла проверку сервера.',SHARED_LOT_REQUIRED:'Добавь общий лот в сборку.',EXACT_BUDGET_REQUIRED:'Для точного бюджета потрать все души.',INVALID_CARDS:'Выбери три доступные карты.',INVALID_BID:'Ставка должна быть выше текущей и укладываться в бюджет.',INVALID_ITEM:'Этот предмет уже участвовал в торгах или недоступен.',QUESTION_POOL_EMPTY:'Не удалось подобрать вопросы из каталога.',INVALID_ROUND:'Раунд уже сменился.',STALE_REVISION:'Состояние изменилось. Попробуй ещё раз.',INVALID_PHASE_OR_ACTION:'Это действие сейчас недоступно.',ROOM_LIMIT:'Слишком много созданных комнат. Попробуй позже.'})[m]||(e?.code?'Сервер не принял запрос. Попробуй ещё раз.':m);
}
async function dgRoomRead(mode,code,user){
  const r=await dgClient.from('game_rooms').select('id').eq('mode',mode).eq('code',code).maybeSingle();
  if(r.error) throw r.error;
  const found=r.data||await dgRpc('deadgames_resolve_my_room',{p_mode:mode,p_code:code});
  if(!found)return null;
  const id=found.id;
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
  if(snapshot.roomControl&&snapshot.roomControl.mode!=='budget')return room;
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
  if(snapshot.roomControl&&snapshot.roomControl.mode!=='games')return room;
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

async function dgSideRead(mode,code,user){
  const room=await dgRoomRead(mode,code,user);
  if(!room) return null;
  const {snapshot,own,me}=room;
  if(snapshot.roomControl&&snapshot.roomControl.mode!==mode)return room;
  if(own.hero_pick && snapshot.hero && !snapshot.hero.done){
    snapshot.hero={...snapshot.hero,pick:{...snapshot.hero.pick,[me]:own.hero_pick}};
  }
  if(own.answer && snapshot.phase==='play') snapshot.ans={[me]:own.answer};
  if(snapshot.phase==='sealed_bid') snapshot.mySealedAmount=own.sealed_amount;
  if(Number.isInteger(own.auctionGoal))snapshot.myAuctionGoal=own.auctionGoal;
  return room;
}

async function dgEnter(kind,code,nick,cfg,mode){
  await dgUser();
  const params={p_nick:nick,p_ver:CAT_VER};
  if(mode) params.p_mode=mode;
  if(code){
    await dgRpc('deadgames_'+kind+'_join',{...params,p_code:code});
    return code;
  }
  for(let i=0;i<6;i++){
    const next=genCode();
    try{
      const game=mode||(kind==='draft'?'games':'budget');
      await dgRpc('deadgames_create_controlled',{...params,p_mode:game,p_code:next,p_cfg:cfg});
      return next;
    }catch(e){
      if(e.code!=='23505'||i===5) throw e;
    }
  }
}

function dgDraftEnter(code,nick,cfg){
  return dgEnter('draft',code,nick,cfg);
}

function dgBudgetEnter(code,nick,cfg){
  return dgEnter('budget',code,nick,cfg);
}
