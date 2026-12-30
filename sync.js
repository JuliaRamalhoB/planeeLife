/* Sincronização entre este aparelho e a conta (opcional).
   Regras: o aparelho tem sempre a cópia completa; um item em falta aqui nunca é apagado na nuvem
   (só se apaga com uma marca explícita, a "tumba"); numa alteração ao mesmo tempo vale a mais recente (_m). */
(function(g){
const M=i=>(i&&i._m)||'';
// Hora da alteração. Anda sempre para a frente, mesmo que o relógio deste aparelho esteja atrasado.
function carimbo(ant){const n=new Date().toISOString();return !ant||n>ant?n:new Date(Date.parse(ant)+1).toISOString()}
function fotosDe(items){
  const s=new Set(),p=x=>(x.proof||[]).forEach(b=>s.add(b));
  for(const i of items.values()){if(i.blob)s.add(i.blob);p(i);(i.subs||[]).forEach(p)}
  return s;
}
const igual=(a,b)=>{const f=o=>o&&typeof o==='object'?(Array.isArray(o)?o.map(f):Object.keys(o).filter(k=>k!=='_m').sort().map(k=>[k,f(o[k])])):o;return JSON.stringify(f(a))===JSON.stringify(f(b))};
// Só na primeira ligação: junta o que dois aparelhos escreveram antes de haver conta.
function juntar(l,r){
  let j;
  if(l.kind==='settings')j={...l,...r};
  else if(l.kind==='diary'){
    const a=r.text||'',b=l.text||'',ga=r.grat||[],gb=l.grat||[];
    j={...l,...r,mood:r.mood||l.mood||0,text:a.includes(b)?a:b.includes(a)?b:a+'\n\n'+b,grat:[0,1,2].map(i=>ga[i]||gb[i]||'')};
  }else return M(l)>M(r)?l:r;
  if(igual(j,r))return r;
  j._m=carimbo(M(l)>M(r)?M(l):M(r));return j;
}
function criarSync(d){
  const {sb,items,kv,tumbas,fotos}=d,PAG=500,LOTE=100;
  const vazio=()=>({uid:null,known:{},cursor:null,up:[]});
  let S=vazio(),aCorrer=null,outraVez=false;
  const recusados=new Map(),falhou=new Map();
  const guardar=()=>kv.set('estado',S);
  const erro=r=>{const e=new Error(r.error.message||'erro');e.status=r.status;e.code=r.error.code;return e};

  async function receber(juntarTudo){
    const T=new Map((await tumbas.todas()).map(t=>[t.id,t]));
    // recua 2 minutos: uma gravação lenta de outro aparelho pode aparecer com hora anterior
    const desde=S.cursor?new Date(Date.parse(S.cursor)-120000).toISOString():null;
    let ult=null,mudou=false;
    for(;;){
      let q=sb.from('items').select('id,kind,data,deleted,updated_at').order('updated_at').order('id').limit(PAG);
      if(ult)q=q.or(`updated_at.gt."${ult.updated_at}",and(updated_at.eq."${ult.updated_at}",id.gt."${ult.id}")`);
      else if(desde)q=q.gte('updated_at',desde);
      const r=await q;if(r.error)throw erro(r);
      for(const x of r.data){
        const rm=M(x.data),l=items.get(x.id),t=T.get(x.id);
        if(x.deleted){
          if(l&&(rm>=M(l))){await d.apagar(x.id);mudou=true}
          if(!l||rm>=M(l))delete S.known[x.id];
          continue;
        }
        if(t){if(M(t)>=rm)continue;await tumbas.tirar(x.id)}
        const rem={...x.data,id:x.id,kind:x.kind};
        if(!l){await d.gravar(rem);S.known[x.id]=rm;mudou=true}
        else if(juntarTudo&&!igual(l,rem)){
          const j=juntar(l,rem);
          if(j!==l){await d.gravar(j);mudou=true}
          if(M(j)===rm&&j!==l)S.known[x.id]=rm;else delete S.known[x.id];
        }
        else if(rm>M(l)||(rm===M(l)&&S.known[x.id]!==rm)){
          if(!igual(l,rem)||rm!==M(l)){await d.gravar(rem);mudou=true}
          S.known[x.id]=rm;
        }
      }
      if(r.data.length)ult=r.data[r.data.length-1];
      if(r.data.length<PAG)break;
    }
    if(ult&&(!S.cursor||ult.updated_at>S.cursor))S.cursor=ult.updated_at;
    return mudou;
  }

  async function enviar(){
    const env=[];
    for(const t of await tumbas.todas()){
      if(items.has(t.id)){await tumbas.tirar(t.id);continue}
      env.push({id:t.id,kind:t.kind,data:{_m:M(t)},deleted:true});
    }
    for(const i of items.values())
      if(S.known[i.id]!==M(i)&&recusados.get(i.id)!==M(i))env.push({id:i.id,kind:i.kind,data:JSON.parse(JSON.stringify(i)),deleted:false});
    const feito=async l=>{for(const x of l){if(x.deleted)await tumbas.tirar(x.id);else{S.known[x.id]=M(x.data);recusados.delete(x.id)}}};
    const por=async l=>{
      const r=await sb.from('items').upsert(l,{onConflict:'user_id,id'});
      if(!r.error)return feito(l);
      const e=erro(r),mau=e.status>=400&&e.status<500&&![401,403,408,429].includes(e.status)&&e.code!=='23503'; // 23503: a conta já não existe
      if(!mau)throw e;
      if(l.length===1){recusados.set(l[0].id,M(l[0].data));return}
      for(const x of l)await por([x]); // um item recusado não pode bloquear os outros
    };
    for(let i=0;i<env.length;i+=LOTE){await por(env.slice(i,i+LOTE));await guardar()}
    return [...recusados.keys()].filter(id=>items.has(id)).length;
  }

  async function tratarFotos(){
    const B=sb.storage.from('fotos'),refs=fotosDe(items),up=new Set(S.up),cam=id=>S.uid+'/'+id;
    let fora=0,mudou=false;
    const lixo=[...up].filter(id=>!refs.has(id));
    if(lixo.length){
      const r=await B.remove(lixo.map(cam));if(r.error)throw erro(r);
      for(const id of lixo){up.delete(id);await fotos.apagar(id)}
      S.up=[...up];await guardar();
    }
    for(const id of refs){
      const aqui=fotos.tem(id);
      if(aqui&&up.has(id))continue;
      if(aqui&&fora){fora++;continue}
      if(!aqui&&Date.now()-(falhou.get(id)||0)<6e5)continue;
      if(aqui){
        const b=await fotos.ler(id);if(!b)continue;
        const c=await d.comprimir(b);
        const r=await B.upload(cam(id),c,{contentType:c.type||'image/jpeg'});
        if(r.error&&!(String(r.error.statusCode)==='409'||/exists/i.test(r.error.message))){
          if(/row-level/i.test(r.error.message)){fora++;continue}
          throw erro(r);
        }
      }else{
        const r=await B.download(cam(id));
        if(r.error||!r.data){falhou.set(id,Date.now());continue} // o outro aparelho ainda não a enviou
        await fotos.gravar(id,r.data);mudou=true;
      }
      up.add(id);S.up=[...up];await guardar();
    }
    return {fora,mudou};
  }

  async function volta(juntarTudo){
    if(await receber(juntarTudo))d.aoMudar();
    await guardar();
    const rec=await enviar();await guardar();
    const f=await tratarFotos();if(f.mudou)d.aoMudar();
    return {recusados:rec,fotosFora:f.fora};
  }
  function correr(juntarTudo){
    if(!S.uid)return Promise.resolve(null);
    if(aCorrer){outraVez=true;return aCorrer}
    aCorrer=(async()=>{try{let r;do{outraVez=false;r=await volta(juntarTudo);juntarTudo=false}while(outraVez);return r}finally{aCorrer=null}})();
    return aCorrer;
  }
  return {
    correr:()=>correr(false),
    uid:()=>S.uid,
    async iniciar(){
      S={...vazio(),...(await kv.get('estado')||{})};
      // se faltar aqui algo que já esteve sincronizado, volta a descarregar tudo (nunca apaga na nuvem)
      if(Object.keys(S.known).some(id=>!items.has(id)))S.cursor=null;
    },
    // Liga este aparelho a uma conta, juntando os dados dos dois lados.
    async ligar(uid){
      if(aCorrer)await aCorrer.catch(()=>{});
      for(const t of await tumbas.todas())await tumbas.tirar(t.id);
      const ant=S;S={...vazio(),uid};
      try{const r=await correr(true);return r}
      catch(e){S=ant;await guardar();throw e}
    },
    async apagado(i){if(!S.uid||!i)return;await tumbas.por({id:i.id,kind:i.kind,_m:carimbo(M(i))});delete S.known[i.id]},
    // Conta apagada: este aparelho fica com os dados e deixa de estar ligado.
    async desligar(){
      if(aCorrer)await aCorrer.catch(()=>{});
      S=vazio();recusados.clear();falhou.clear();for(const t of await tumbas.todas())await tumbas.tirar(t.id);await guardar();
    },
    async importado(){if(!S.uid)return;S.known={};S.cursor=null;await guardar()}
  };
}
const api={criarSync,carimbo};
if(typeof module!=='undefined'&&module.exports)module.exports=api;else g.PlaneeSync=api;
})(typeof window!=='undefined'?window:globalThis);
