// Prove della regola zwave_chiavetta.js con tempo e OpenHAB finti (Redmine #1231): node prova_regola.cjs
const fs=require('fs'),vm=require('vm');const src=fs.readFileSync(__dirname+'/../zwave_chiavetta.js','utf8');
let ko=0;const ok=(n,c,x)=>{console.log(c?'ok ':'KO ',n,c?'':JSON.stringify(x));if(!c)ko++;};
// mondo: un OpenHAB finto. modo: 'ok' | 'bloccata' (nessuno risponde) | 'coda' (chi chiama il binding non torna più)
function mondo(opz={}){
  const m={t:Date.parse('2026-12-20T10:00:00'),disco:opz.disco||{},log:[],ricerche:0,riavvii:0,domande:0,modo:opz.modo||'ok',
    sblocca:opz.sblocca||(()=>{}),stato:'ONLINE',avvio:0,coda:[],nodi:{},postOk:opz.postOk!==false,rotto:false,scriviKo:false};
  m.avvio=m.t-60*60000;
  const ids=opz.ids||[3,4,5,6,7,9,11,12,13,14,15,16,17,18,19,20,21,28,29,49];
  [1,...ids,38,63].forEach(i=>m.nodi[i]={rx:m.t-3600e3,asc:i!==38&&i!==63});
  const data=ms=>({getTime:()=>ms});
  const nodo=i=>{const n=m.nodi[i];return{getNodeId:()=>i,isListening:()=>n.asc,isDead:()=>!!n.morto,getLastReceived:()=>n.rx?data(n.rx):null};};
  // Ciò che accoda messaggi può non tornare: sul filo della regola è un errore, su un filo a parte resta fermo
  const FERMO={};const accoda=f=>(...a)=>{if(!m.sulFilo)throw Error('REGOLA APPESA');if(m.modo==='coda')throw FERMO;if(m.chiamataKo)throw Error('NullPointerException');return f(...a);};
  const conMetodi=(o)=>{o.getClass=()=>({getMethods:()=>Object.keys(o).filter(k=>k!=='getClass').map(k=>({getName:()=>k,getParameterCount:()=>({pingNode:1,handleCommand:2})[k]||0,k}))});return o;};
  const manda=i=>{m.domande++;if(!m.nodi[i].asc)throw Error('chiamato un nodo a batteria');if(m.modo!=='ok')return;
    if((opz.muti||[]).includes(i))m.coda.push({t:m.t+9000,f:()=>{m.nodi[i].morto=true;}});else m.coda.push({t:m.t+1500,f:()=>{m.nodi[i].rx=m.t;m.nodi[i].morto=false;}});};
  const bh=conMetodi({getNode:i=>m.nodi[i]?nodo(i):null,getOwnNodeId:()=>1,
    getNodes:()=>{if(m.rotto)throw new TypeError('getNodes is not a function');if(m.stato!=='ONLINE')return null;const k=Object.keys(m.nodi).map(Number);return{iterator:()=>({hasNext:()=>k.length>0,next:()=>nodo(k.shift())})};},
    ...(opz.vecchio?{}:{pingNode:accoda(manda)}),
    startDeviceDiscovery:()=>{m.ricerche++;m.inizioRicerca=m.t;accoda(()=>{})();},stopDeviceDiscovery:accoda(()=>{m.durata=m.t-m.inizioRicerca;m.sblocca('ricerca',m);})});
  const tutti=[{uid:'zwave:serial_zstick:b',get status(){return m.stato;},rawThing:{getHandler:()=>bh}}];
  [...ids,38,63].forEach(i=>tutti.push({uid:'zwave:device:b:node'+i,rawThing:{getBridgeUID:()=>'zwave:serial_zstick:b',getConfiguration:()=>({get:()=>i}),
    getChannels:()=>({size:()=>3,get:()=>({getUID:()=>'c'+i})}),getHandler:()=>conMetodi({handleCommand:accoda((c,r)=>{if(r!=='REFRESH')throw Error('comando!');if(!opz.vecchio)throw Error('REFRESH col ping disponibile');manda(i);})})}}));
  tutti.push({uid:'mqtt:broker:x',rawThing:{}});
  const J={'org.slf4j.LoggerFactory':{getLogger:()=>({warn:x=>m.log.push(x),debug:()=>{},info:()=>{}})},
    'java.nio.file.Files':{exists:p=>p in m.disco,readString:p=>{if(!(p in m.disco))throw Error('NoSuchFile');return m.disco[p];},writeString:(p,x)=>{if(m.scriviKo)throw Error('disco pieno');if(/riavvia-openhab$/.test(p)){m.file=x;if(m.postOk){m.riavvii++;m.riavvia=true;}return;}m.disco[p]=x;},move:(a,b)=>{m.disco[b]=m.disco[a];delete m.disco[a];}},
    'java.nio.file.Paths':{get:p=>p},'java.lang.System':{getProperty:()=>'/u'},'java.nio.file.StandardCopyOption':{REPLACE_EXISTING:1},
    'java.util.HashMap':class{constructor(){this.m={};}put(a,b){this.m[a]=b;}},'org.openhab.core.types.RefreshType':{REFRESH:'REFRESH'},
    'java.lang.invoke.MethodHandles':{publicLookup:()=>({unreflect:x=>x}),insertArguments:(x,n,a)=>()=>a[0][x.k](...a.slice(1))},
    'java.lang.invoke.MethodHandleProxies':{asInterfaceInstance:(t,f)=>f},'java.lang.Runnable':{class:1},
    'java.util.concurrent.FutureTask':class{constructor(f){this.f=f;m.compiti.push(this);}run(){m.sulFilo=true;try{this.f();this.fatto=true;}catch(e){if(e!==FERMO){this.fatto=true;this.ko=e;}}finally{m.sulFilo=false;}}isDone(){return !!this.fatto;}get(){if(!this.fatto)throw Error('REGOLA APPESA in get');if(this.ko)throw this.ko;return null;}},
    'java.lang.Thread':class{constructor(c){this.c=c;}setDaemon(){}start(){this.c.run();}},
    'java.lang.management.ManagementFactory':{getRuntimeMXBean:()=>({getUptime:()=>m.t-m.avvio})}};
  if(!opz.senzaController)m.disco['/u/arfea/controller-api-key']='chiave\n';
  class D extends Date{constructor(...a){a.length?super(...a):super(m.t);}static now(){return m.t;}}
  m.libera=()=>{m.modo='ok';m.compiti.filter(x=>!x.fatto).forEach(x=>x.run());};
  m.carica=()=>{m.coda=[];m.compiti=[];const c={Java:{from:x=>x,to:x=>x,type:x=>{if(!J[x])throw Error('tipo '+x);return J[x];}},things:{getThings:()=>tutti},Date:D,Math,JSON,Number,String,Error,
    setTimeout:(f,ms)=>m.coda.push({t:m.t+ms,f}),triggers:{GenericCronTrigger:x=>x},
    actions:{HTTP:{sendHttpPostRequest:(u,a,b,h)=>{m.post={u,h:h.m};if(!m.postOk)return null;m.riavvii++;m.riavvia=true;return null;}}},
    rules:{JSRule:r=>{m.regola=r;}}};vm.runInNewContext(src,c);};
  m.avanti=(min)=>{const fine=m.t+min*60000;for(;;){
      if(m.riavvia){m.riavvia=false;m.t+=240000;m.avvio=m.t;m.sblocca('riavvio',m);m.carica();}
      const g=Math.floor(m.t/60000);let cr=g*60000+20000;while(cr<=m.ultimoCron||new Date(cr).getMinutes()%30!==7)cr+=60000;
      m.coda.sort((a,b)=>a.t-b.t);const p=m.coda[0];const tt=Math.min(p?p.t:Infinity,cr);
      if(tt>fine){m.t=Math.max(m.t,fine);return;}
      m.t=Math.max(m.t,tt);if(p&&p.t<=cr){m.coda.shift();p.f();}else{m.ultimoCron=cr;m.regola.execute();}}};
  m.ultimoCron=0;m.statoFile=()=>JSON.parse(m.disco['/u/arfea/zwave-chiavetta.json']||'null');
  m.carica();return m;}
let m;
m=mondo();m.avanti(24*60);ok('chiavetta sana, un giorno: niente ricerche, riavvii, log o scritture',!m.ricerche&&!m.riavvii&&!m.log.length&&!m.statoFile(),m);console.log('     domande in un giorno:',m.domande);
m=mondo({muti:[3,4,5,6,7,9,11,12,13,14,15]});m.avanti(24*60);ok('11 moduli muti su 20: nessun ripristino',!m.ricerche&&!m.riavvii,m.log);
m=mondo({modo:'bloccata',sblocca:(c,m)=>{if(c==='ricerca')m.modo='ok';}});m.avanti(150);ok('basta la ricerca: nessun riavvio',m.ricerche===1&&!m.riavvii&&m.durata===60000&&m.statoFile().falliti===0,m.log);console.log('     '+m.log.join('\n     '));
m=mondo({modo:'bloccata',sblocca:(c,m)=>{if(c==='riavvio')m.modo='ok';}});m.avanti(150);ok('basta il riavvio: uno solo, una ricerca',m.ricerche===1&&m.riavvii===1&&m.statoFile().riavvio===0&&m.statoFile().falliti===0,m.log);
ok('riavvio chiesto con la chiave al controller giusto',m.post.u==='http://127.0.0.1:8888/api/services/openhab/restart'&&m.post.h['X-API-Key']==='chiave',m.post);
m=mondo({modo:'bloccata',sblocca:(c,m)=>{if(c==='riavvio')m.r=1;if(c==='ricerca'&&m.r)m.modo='ok';}});m.avanti(150);ok('serve riavvio e poi ricerca (come il 19/12)',m.ricerche===2&&m.riavvii===1&&/con il riavvio e la ricerca/.test(m.log.at(-1)),m.log);console.log('     '+m.log.join('\n     '));
m=mondo({modo:'bloccata'});const r=[];let pr=0;for(let i=0;i<7*24*60;i++){m.avanti(1);if(m.riavvii>pr){pr=m.riavvii;r.push(+((m.t-Date.parse('2026-12-20T10:00:00'))/3600e3).toFixed(1));}}ok('chiavetta rotta per 7 giorni: riavvii sempre più radi',r.length<=7&&r.slice(1).every((x,i)=>x-r[i]>=2.95),r);console.log('     riavvii alle ore:',r.join(' '));
m.modo='ok';m.avanti(60);ok('poi si riprende da sola: conto azzerato',m.statoFile().falliti===0,m.log.slice(-2));
m=mondo({modo:'bloccata',postOk:false});m.avanti(24*60);ok('il controller non riavvia: avviso, non resta bloccata',!m.riavvii&&m.log.some(x=>/non è stato riavviato/.test(x))&&m.ricerche>=3&&m.ricerche<=5,[m.ricerche,m.log.length]);
m=mondo({modo:'bloccata',sblocca:(c,m)=>{if(c==='ricerca')m.modo='ok';}});let n=0;for(let i=0;i<24*60;i++){m.avanti(1);if(m.modo==='ok'&&m.log.length&&/risponde di nuovo/.test(m.log.at(-1)))m.modo='bloccata',n++;}ok('si ripianta ogni volta: al massimo un ripristino ogni 3 ore',m.ricerche<=8,m.ricerche);
m=mondo();m.stato='OFFLINE';m.avanti(60);ok('porta seriale chiusa: si passa al riavvio',m.riavvii===1,m.log);
m=mondo();m.rotto=true;m.avanti(120);ok('binding cambiato: avvisa e non tocca niente',!m.ricerche&&!m.riavvii&&m.log.length===4&&/non tocco niente/.test(m.log[0]),m.log);
m=mondo({ids:[]});m.avanti(120);ok('nessun modulo a corrente: non tocca niente',!m.ricerche&&!m.riavvii&&!m.log.length,m.log);
m=mondo({modo:'bloccata'});m.scriviKo=true;m.avanti(120);ok('stato non scrivibile: niente riavvii',!m.ricerche&&!m.riavvii,m.log);
m=mondo({modo:'bloccata'});m.avvio=m.t;m.avanti(14);ok('primi 15 minuti dall\'avvio: nessun controllo',!m.domande,m.domande);
m=mondo({ids:[3,4],muti:[3,4]});m.avanti(24*60);ok('due moduli soli, tutti e due senza corrente: nessun ripristino',!m.ricerche&&!m.riavvii&&!m.log.length,m.log);
m=mondo({ids:[3,4,5,6,7,9],muti:[3,4,5,6,7,9]});m.avanti(24*60);ok('casa intera senza corrente: nessun ripristino',!m.ricerche&&!m.riavvii&&!m.log.length,m.log);
m=mondo({ids:[3],modo:'bloccata',sblocca:(c,m)=>{if(c==='ricerca')m.modo='ok';}});m.avanti(150);ok('un modulo solo e chiavetta bloccata: si ripristina',m.ricerche===1&&!m.riavvii&&m.statoFile().falliti===0,m.log);
m=mondo({vecchio:true});m.avanti(24*60);ok('OpenHAB 4 sano: niente',!m.ricerche&&!m.riavvii&&!m.log.length&&m.domande>=192,m.log);
m=mondo({vecchio:true,senzaController:true,modo:'bloccata',sblocca:(c,m)=>{if(c==='riavvio')m.modo='ok';}});m.avanti(150);ok('senza controller: riavvio chiesto col file',m.riavvii===1&&m.file&&!m.post&&m.statoFile().falliti===0,m.log);
m=mondo({senzaController:true,modo:'bloccata',postOk:false});m.avanti(150);ok('senza controller e host fermo: avviso',!m.riavvii&&m.log.some(x=>/non è stato riavviato/.test(x)),m.log);
const occupata=(min)=>{const m=mondo({ids:[3,4]});m.avanti(5);m.modo='bloccata';m.avanti(min);m.modo='ok';m.avanti(24*60);return m;};
m=occupata(10);ok('occupata per 10 minuti (heal): nessun avviso e niente ripristino',!m.ricerche&&!m.riavvii&&!m.log.length,m.log);
m=occupata(20);ok('occupata per 20 minuti: un avviso, poi «ripresa da sola», niente ripristino',!m.ricerche&&!m.riavvii&&m.log.length===3&&/ripresa da sola/.test(m.log[2])&&m.statoFile().muta===0,m.log);console.log('     '+m.log.join('\n     '));
m=mondo({ids:[3,4],modo:'bloccata'});let minuti=0;while(!m.ricerche&&minuti<300){m.avanti(1);minuti++;}ok('bloccata davvero: ricerca entro 75 minuti',minuti>30&&minuti<=75,minuti);console.log('     ricerca dopo minuti:',minuti);
m=mondo({modo:'bloccata'});m.avanti(24*60);ok('domande a una chiavetta bloccata: al massimo 24 per controllo',m.domande<=24*60,m.domande);console.log('     domande in un giorno:',m.domande);
// ── La coda del binding ferma (21/12): chi lo chiama non torna più ──
m=mondo({modo:'coda',sblocca:(c,m)=>{if(c==='riavvio')m.modo='ok';}});m.avanti(100);ok('coda ferma: riavvio al primo giro, senza ricerca',m.riavvii===1&&!m.ricerche&&m.statoFile().falliti===0&&/bastato il riavvio/.test(m.log.at(-1)),[m.riavvii,m.ricerche,m.log]);console.log('     '+m.log.join('\n     '));
m=mondo({modo:'coda',vecchio:true,senzaController:true,sblocca:(c,m)=>{if(c==='riavvio')m.modo='ok';}});m.avanti(100);ok('coda ferma su OpenHAB 4 senza controller: come sopra',m.riavvii===1&&!m.ricerche&&m.file&&m.statoFile().falliti===0,m.log);
m=mondo({modo:'coda'});const q=[];pr=0;let mx=0;for(let i=0;i<7*24*60;i++){m.avanti(1);mx=Math.max(mx,m.compiti.filter(x=>!x.fatto).length);if(m.riavvii>pr){pr=m.riavvii;q.push(+((m.t-Date.parse('2026-12-20T10:00:00'))/3600e3).toFixed(1));}}ok('coda ferma per 7 giorni: riavvii sempre più radi, nessuna ricerca',q.length<=7&&!m.ricerche&&q.slice(1).every((x,i)=>x-q[i]>=2.95)&&mx<=4&&!m.log.some(x=>/APPESA/.test(x)),[q,m.ricerche,mx]);console.log('     riavvii alle ore:',q.join(' '),' fili fermi al massimo:',mx);
m=mondo();m.avanti(5);m.modo='coda';m.avanti(8);m.libera();m.avanti(24*60);ok('coda ferma per pochi minuti: niente',!m.riavvii&&!m.ricerche&&!m.log.length,m.log);
m=mondo({modo:'bloccata',sblocca:(c,m)=>{if(c==='ricerca')m.modo='coda';if(c==='riavvio')m.modo='ok';}});m.avanti(150);ok('la coda si ferma con la ricerca: riavvio',m.ricerche===1&&m.riavvii===1&&m.statoFile().falliti===0,m.log);
m=mondo();m.chiamataKo=true;m.avanti(120);ok('la chiamata al binding dà errore: avvisa e non tocca niente',!m.ricerche&&!m.riavvii&&m.log.length===4&&/non tocco niente/.test(m.log[0]),m.log);
process.exit(ko?1:0);
