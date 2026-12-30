// Correr: node --test tests/
const test=require('node:test'),assert=require('node:assert/strict');
const {criarSync,carimbo}=require('../sync.js');

// Servidor falso com as mesmas regras da base de dados (a versão mais recente vence; hora do servidor em cada escrita).
function servidor(){
  const rows=new Map(),fotos=new Map();let rel=Date.parse('2027-01-01T00:00:00Z');
  const s={rows,fotos,offline:false,limite:50,antesDeGravar:null,
    cliente(){return {
      from(){return {
        select(){const q={cur:null,lim:500};const o={order:()=>o,limit:n=>{q.lim=n;return o},gte:(c,v)=>{q.ge=v;return o},
          or:t=>{const m=t.match(/^updated_at\.gt\."(.+?)",and\(updated_at\.eq\."(.+?)",id\.gt\."(.+?)"\)$/);assert.ok(m,t);q.cur=[m[1],m[3]];return o},
          then:(ok,no)=>Promise.resolve().then(()=>{
            if(s.offline)return {error:{message:'Failed to fetch'},status:0};
            let r=[...rows.values()].sort((a,b)=>a.updated_at<b.updated_at?-1:a.updated_at>b.updated_at?1:a.id<b.id?-1:1);
            if(q.ge)r=r.filter(x=>x.updated_at>=q.ge);
            if(q.cur)r=r.filter(x=>x.updated_at>q.cur[0]||(x.updated_at===q.cur[0]&&x.id>q.cur[1]));
            return {data:structuredClone(r.slice(0,q.lim)),status:200}}).then(ok,no)};return o},
        async upsert(l){
          if(s.offline)return {error:{message:'Failed to fetch'},status:0};
          if(s.antesDeGravar){const f=s.antesDeGravar;s.antesDeGravar=null;f()}
          if(l.some(x=>JSON.stringify(x.data).length>200000))return {error:{code:'23514',message:'item_tamanho'},status:400};
          const t=new Date(rel+=1000).toISOString();
          for(const x of structuredClone(l)){const v=rows.get(x.id);if(v&&(v.data._m||'')>(x.data._m||''))continue;rows.set(x.id,{...x,updated_at:t})}
          return {status:201}}}},
      storage:{from:()=>({
        async upload(p,b){if(s.offline)return {error:{message:'Failed to fetch'}};if(fotos.has(p))return {error:{statusCode:'409',message:'The resource already exists'}};
          if(fotos.size>=s.limite)return {error:{statusCode:'403',message:'new row violates row-level security policy'}};fotos.set(p,b);return {data:{}}},
        async download(p){return fotos.has(p)?{data:fotos.get(p)}:{error:{message:'Object not found'}}},
        async remove(ps){ps.forEach(p=>fotos.delete(p));return {data:[]}}})}}}};
  return s;
}
function aparelho(srv){
  const items=new Map(),kv=new Map(),tumbas=new Map(),blobs=new Map();
  const a={items,blobs,kv,tumbas,mudou:0};
  a.sync=criarSync({sb:srv.cliente(),items,
    kv:{get:async k=>structuredClone(kv.get(k)),set:async(k,v)=>{kv.set(k,structuredClone(v))}},
    tumbas:{todas:async()=>[...tumbas.values()],por:async t=>{tumbas.set(t.id,t)},tirar:async id=>{tumbas.delete(id)}},
    gravar:async i=>{items.set(i.id,i)},apagar:async id=>{items.delete(id)},
    fotos:{tem:id=>blobs.has(id),ler:async id=>blobs.get(id),gravar:async(id,b)=>{blobs.set(id,b)},apagar:async id=>{blobs.delete(id)}},
    comprimir:async b=>b,aoMudar:()=>{a.mudou++}});
  a.save=i=>items.set(i.id,{...i,_m:carimbo(i._m)});
  a.del=async id=>{const i=items.get(id);await a.sync.apagado(i);items.delete(id)};
  return a;
}
const par=async()=>{const s=servidor(),a=aparelho(s),b=aparelho(s);await a.sync.ligar('u1');await b.sync.ligar('u1');return {s,a,b}};
const G=(id,title,x)=>({id,kind:'goal',title,...x});

test('um item criado num aparelho aparece no outro, e as edições voltam',async()=>{
  const {a,b}=await par();
  a.save(G('g1','Correr'));await a.sync.correr();await b.sync.correr();
  assert.equal(b.items.get('g1').title,'Correr');assert.ok(b.mudou);
  b.save({...b.items.get('g1'),title:'Correr 10 km'});await b.sync.correr();await a.sync.correr();
  assert.equal(a.items.get('g1').title,'Correr 10 km');
});
test('apagar passa para o outro aparelho e não ressuscita',async()=>{
  const {a,b}=await par();
  a.save(G('g1','x'));await a.sync.correr();await b.sync.correr();
  await a.del('g1');await a.sync.correr();await b.sync.correr();await a.sync.correr();
  assert.equal(b.items.has('g1'),false);assert.equal(a.items.has('g1'),false);assert.equal(a.tumbas.size,0);
});
test('alterações ao mesmo tempo: vale a mais recente, nos dois lados',async()=>{
  const {a,b}=await par();
  a.save(G('g1','base'));await a.sync.correr();await b.sync.correr();
  a.items.set('g1',{...G('g1','antiga'),_m:'2090-01-01T00:00:00.000Z'});
  b.items.set('g1',{...G('g1','recente'),_m:'2090-01-01T00:00:05.000Z'});
  await b.sync.correr();await a.sync.correr();await b.sync.correr();
  assert.equal(a.items.get('g1').title,'recente');assert.equal(b.items.get('g1').title,'recente');
});
test('uma edição mais nova vence um apagar mais antigo',async()=>{
  const {a,b}=await par();
  a.save(G('g1','x'));await a.sync.correr();await b.sync.correr();
  await a.del('g1');await a.sync.correr();
  b.items.set('g1',{...b.items.get('g1'),title:'editado depois',_m:'2090-01-01T00:00:00.000Z'});
  await b.sync.correr();await a.sync.correr();
  assert.equal(a.items.get('g1').title,'editado depois');
});
test('sem internet nada se perde e segue tudo quando volta',async()=>{
  const {s,a,b}=await par();
  s.offline=true;a.save(G('g1','offline'));
  await assert.rejects(a.sync.correr());assert.equal(a.items.get('g1').title,'offline');
  s.offline=false;await a.sync.correr();await b.sync.correr();
  assert.equal(b.items.get('g1').title,'offline');
});
test('base local vazia nunca apaga a nuvem',async()=>{
  const {s,a}=await par();
  a.save(G('g1','x'));await a.sync.correr();
  a.items.clear();await a.sync.correr();
  assert.equal(s.rows.get('g1').deleted,false);
  const novo=aparelho(s);await novo.sync.ligar('u1');assert.equal(novo.items.size,1);
});
test('edição feita durante o envio também chega',async()=>{
  const {s,a}=await par();
  a.save(G('g1','v1'));s.antesDeGravar=()=>a.save({...a.items.get('g1'),title:'v2'});
  await a.sync.correr();await a.sync.correr();
  assert.equal(s.rows.get('g1').data.title,'v2');
});
test('mais de 500 itens chegam todos, mesmo gravados na mesma hora',async()=>{
  const {a,b}=await par();
  for(let i=0;i<1234;i++)a.save(G('g'+i,'t'+i));
  await a.sync.correr();await b.sync.correr();assert.equal(b.items.size,1234);
});
test('um item grande demais não bloqueia os outros',async()=>{
  const {s,a}=await par();
  a.save(G('g1','ok'));a.save(G('g2','x'.repeat(200001)));a.save(G('g3','ok'));
  const r=await a.sync.correr();
  assert.ok(s.rows.has('g1')&&s.rows.has('g3'));assert.equal(r.recusados,1);
});
test('primeira ligação: junta o diário do mesmo dia e as definições sem perder nada',async()=>{
  const s=servidor(),a=aparelho(s),b=aparelho(s);
  a.items.set('d-1',{id:'d-1',kind:'diary',date:'1',mood:0,text:'De manhã',grat:['sol','','']});
  a.items.set('settings',{id:'settings',kind:'settings',palavra:'coragem',tema:'azul'});
  b.items.set('d-1',{id:'d-1',kind:'diary',date:'1',mood:2,text:'À noite',grat:['','mar','']});
  b.items.set('settings',{id:'settings',kind:'settings',tema:'verde',meta:12});
  await a.sync.ligar('u1');await b.sync.ligar('u1');await a.sync.correr();
  for(const x of [a,b]){
    const d=x.items.get('d-1');assert.equal(d.text,'De manhã\n\nÀ noite');assert.equal(d.mood,2);assert.deepEqual(d.grat,['sol','mar','']);
    const c=x.items.get('settings');assert.equal(c.palavra,'coragem');assert.equal(c.meta,12);assert.equal(c.tema,'azul');
  }
});
test('ligar de novo com os mesmos dados não duplica o texto do diário',async()=>{
  const s=servidor(),a=aparelho(s);
  a.save({id:'d-1',kind:'diary',date:'1',text:'Olá'});await a.sync.ligar('u1');await a.sync.ligar('u1');
  assert.equal(a.items.get('d-1').text,'Olá');
});
test('fotos: sobem, descem no outro aparelho e saem da nuvem quando são apagadas',async()=>{
  const {s,a,b}=await par();
  a.blobs.set('b1','img');a.save({id:'p1',kind:'photo',blob:'b1'});
  a.blobs.set('b2','img2');a.save(G('g1','x',{subs:[{t:'s',proof:['b2']}]}));
  await a.sync.correr();await b.sync.correr();
  assert.deepEqual([...s.fotos.keys()].sort(),['u1/b1','u1/b2']);assert.equal(b.blobs.get('b2'),'img2');
  await b.del('p1');await b.sync.correr();await a.sync.correr();
  assert.equal(s.fotos.has('u1/b1'),false);assert.equal(a.blobs.has('b1'),false);assert.ok(a.blobs.has('b2'));
});
test('passar do limite de fotos avisa, mas guarda a foto no aparelho e sincroniza o resto',async()=>{
  const {s,a}=await par();s.limite=1;
  for(const i of [1,2,3]){a.blobs.set('b'+i,'x');a.save({id:'p'+i,kind:'photo',blob:'b'+i})}
  const r=await a.sync.correr();
  assert.equal(r.fotosFora,2);assert.equal(a.blobs.size,3);assert.equal(s.rows.size,3);
});
test('importar um backup com conta ligada junta, sem apagar o que está na nuvem',async()=>{
  const {s,a}=await par();
  a.save(G('g1','nuvem'));a.save(G('g2','atual'));await a.sync.correr();
  const ant=a.items.get('g2')._m;a.items.clear();a.save(G('g2','do backup',{_m:ant}));await a.sync.importado();await a.sync.correr();
  assert.equal(a.items.get('g1').title,'nuvem');assert.equal(s.rows.get('g2').data.title,'do backup');
});
test('conta apagada: os dados ficam no aparelho e nada mais é enviado',async()=>{
  const {s,a}=await par();a.save(G('g1','x'));await a.sync.correr();await a.del('g1');a.save(G('g2','y'));
  await a.sync.desligar();s.rows.clear();
  assert.equal(await a.sync.correr(),null);assert.equal(a.sync.uid(),null);assert.equal(a.tumbas.size,0);assert.ok(a.items.has('g2'));assert.equal(s.rows.size,0);
});
test('sem conta ligada não envia nada nem guarda marcas de apagado',async()=>{
  const s=servidor(),a=aparelho(s);a.save(G('g1','x'));await a.sync.iniciar();
  assert.equal(await a.sync.correr(),null);await a.del('g1');assert.equal(s.rows.size,0);assert.equal(a.tumbas.size,0);
});
test('carimbo anda sempre para a frente, mesmo com relógio atrasado',()=>{
  assert.ok(carimbo('2090-01-01T00:00:00.000Z')>'2090-01-01T00:00:00.000Z');assert.ok(carimbo()<'2090');
});
