// ─────────────────────────────────────────────────────────────
// Controllo della chiavetta Z-Wave (Redmine #1231, 19/12/2026)
//
// Il 18/12/2026 su un impianto la chiavetta ha smesso di accettare comandi e di
// ricevere, ma in OpenHAB i moduli restavano ONLINE: riscaldamento fermo e nessun
// avviso. È ripartita dopo un riavvio di OpenHAB e una ricerca Z-Wave. Questa
// regola lo fa da sola:
//
//   1. ogni 30 minuti chiama quattro moduli a corrente. Se uno solo risponde, la
//      chiavetta funziona e non si fa niente. Funziona anche se un modulo risulta
//      «morto»: vuol dire che la chiavetta ha trasmesso e il modulo non c'era
//      (senza corrente, staccato). Se invece è la chiavetta a rifiutare, il
//      binding lascia i moduli «vivi»;
//   2. se per 12 minuti non succede né una cosa né l'altra, riprova al giro dopo.
//      Tanta pazienza serve: l'heal del binding ritenta per sempre i moduli che
//      non rispondono, e ogni tentativo occupa la chiavetta fino a 75 secondi. Con
//      più moduli morti in fila resta occupata per minuti, e poi torna da sola
//      (visto su un impianto il 19/12/2026);
//   3. dopo due giri falliti di fila lancia la ricerca Z-Wave (un minuto) e riprova;
//   4. se non basta, riavvia OpenHAB. Al ritorno riprova, e se serve lancia di
//      nuovo la ricerca.
//
// Il blocco più brutto (visto coi fili Java su un impianto il 21/12/2026): la
// chiavetta smette di prendere i dati dalla porta USB, la scrittura del binding non
// finisce più (gnu.io.RXTXPort.nativeDrain) e tiene ferma la coda dei messaggi. Chi
// chiama il binding resta lì per sempre. Per questo le chiamate alla chiavetta vanno
// su un filo a parte (aParte): se dopo 12 minuti una non è tornata, la coda è ferma
// di sicuro. Allora non si aspetta un altro giro e si salta la ricerca, che
// resterebbe ferma anche lei: si riavvia OpenHAB.
//
// Se il ripristino non riesce, il tentativo dopo aspetta sempre di più
// (ATTESA_ORE): una chiavetta rotta non deve riavviare OpenHAB di continuo.
// Nel log scrive solo quando c'è un problema. Se non riesce a leggere lo stato
// della chiavetta (per esempio dopo un cambio del binding) avvisa e non tocca niente.
//
// Il riavvio lo fa il controller ARFEA. Dove non c'è, la regola lascia il file
// userdata/arfea/riavvia-openhab e ci pensa l'host (arfea-riavvia-openhab.path).
// Lo stato sta in userdata/arfea/zwave-chiavetta.json.
// ─────────────────────────────────────────────────────────────

// Fuori da org.openhab: su alcuni impianti quel ramo è a ERROR e gli avvisi non si vedrebbero
var logger = Java.type('org.slf4j.LoggerFactory').getLogger('arfea.zwave_chiavetta');
var Files = Java.type('java.nio.file.Files');
var Paths = Java.type('java.nio.file.Paths');

var USERDATA = String(Java.type('java.lang.System').getProperty('openhab.userdata') || '/openhab/userdata');
var FILE_STATO = USERDATA + '/arfea/zwave-chiavetta.json';
var FILE_CHIAVE = USERDATA + '/arfea/controller-api-key';
var FILE_RIAVVIO = USERDATA + '/arfea/riavvia-openhab';
var URL_RIAVVIO = 'http://127.0.0.1:8888/api/services/openhab/restart';

var DURATA_PROVA = 720;               // secondi senza risposte prima di dire che tace
var CHIAMATE = [0, 45, 90, 270, 450, 630];   // quando chiamare altri moduli, in secondi dall'inizio
var MODULI_PER_CHIAMATA = 4;
var DURATA_RICERCA = 60;              // secondi, come la ricerca della Main UI
var AVVIO_MINUTI = 15;                // dopo un avvio OpenHAB interroga tutti i moduli: niente controlli
var DOPO_RIAVVIO_MINUTI = 6;          // dopo un riavvio chiesto da qui, quando riprovare
var ATTESA_ORE = [3, 3, 6, 12, 24, 72, 168];   // ore dall'ultimo ripristino, secondo i ripristini falliti

var inCorso = false;
var sospese = [];                    // chiamate al binding non ancora tornate, anche dei giri prima

function minutiAccesa() {
  return Java.type('java.lang.management.ManagementFactory').getRuntimeMXBean().getUptime() / 60000;
}

// ── Stato su file: cache.shared si svuota al riavvio ─────────

function leggiStato() {
  try {
    var s = JSON.parse(String(Files.readString(Paths.get(FILE_STATO))));
    return { ultimo: Number(s.ultimo) || 0, falliti: Number(s.falliti) || 0, riavvio: Number(s.riavvio) || 0, muta: Number(s.muta) || 0 };
  } catch (e) {
    return { ultimo: 0, falliti: 0, riavvio: 0, muta: 0 };
  }
}

// Se lo stato non si può scrivere non si riavvia: il limite ai tentativi sta lì
function scriviStato(s) {
  var tmp = Paths.get(FILE_STATO + '.tmp');
  Files.writeString(tmp, JSON.stringify(s));
  Files.move(tmp, Paths.get(FILE_STATO), Java.type('java.nio.file.StandardCopyOption').REPLACE_EXISTING);
}

// ── Chiavetta e moduli ───────────────────────────────────────

function chiavetta() {
  var b = things.getThings().filter(function (t) { return String(t.uid).indexOf('zwave:serial_zstick:') === 0; })[0];
  if (!b) throw new Error('nessuna chiavetta Z-Wave fra i thing');
  return { uid: String(b.uid), stato: String(b.status), handler: b.rawThing.getHandler() };
}

// Moduli a corrente e vivi: quelli a batteria dormono e non si possono chiamare
function moduli(radio) {
  var out = [], nodi = radio.handler.getNodes();
  if (!nodi) return out;
  var mio = Number(radio.handler.getOwnNodeId()), it = nodi.iterator();
  while (it.hasNext()) {
    var n = it.next();
    if (Number(n.getNodeId()) !== mio && n.isListening() && !n.isDead()) out.push(Number(n.getNodeId()));
  }
  return out;
}

// Chiama un metodo del binding su un filo suo e torna subito. Il filo è solo Java:
// un altro filo non può entrare nel JavaScript di questa regola.
function aParte(oggetto, metodo, argomenti) {
  var m = Java.from(oggetto.getClass().getMethods()).filter(function (x) {
    return String(x.getName()) === metodo && x.getParameterCount() === argomenti.length;
  })[0];
  if (!m) throw new Error('il binding non ha più ' + metodo);
  var MH = Java.type('java.lang.invoke.MethodHandles');
  var pronto = MH.insertArguments(MH.publicLookup().unreflect(m), 0, Java.to([oggetto].concat(argomenti), 'java.lang.Object[]'));
  var lavoro = Java.type('java.lang.invoke.MethodHandleProxies').asInterfaceInstance(Java.type('java.lang.Runnable').class, pronto);
  var compito = new (Java.type('java.util.concurrent.FutureTask'))(lavoro, null);
  var filo = new (Java.type('java.lang.Thread'))(compito, 'arfea-zwave-chiavetta');
  filo.setDaemon(true);
  filo.start();
  return compito;
}

// Toglie quelle tornate. Se una è finita con un errore, get() lo ridà qui
function guardaSospese() {
  var tornate = sospese.filter(function (c) { return c.isDone(); });
  sospese = sospese.filter(function (c) { return tornate.indexOf(c) < 0; });
  tornate.forEach(function (c) { c.get(); });
}

// Un messaggio radio solo, come «ping» nella Main UI. Il binding di OpenHAB 4 non
// ha il ping: lì si chiede lo stato del modulo. Niente passa dagli item, quindi
// nessuna regola se ne accorge.
function chiama(radio, id) {
  if (typeof radio.handler.pingNode === 'function') {
    return [aParte(radio.handler, 'pingNode', [id])];
  }
  var REFRESH = Java.type('org.openhab.core.types.RefreshType').REFRESH, compiti = [];
  things.getThings().forEach(function (t) {
    var raw = t.rawThing;
    if (String(t.uid).indexOf('zwave:device:') !== 0 || String(raw.getBridgeUID()) !== radio.uid) return;
    if (Number(raw.getConfiguration().get('node_id')) !== id || !raw.getHandler() || raw.getChannels().size() === 0) return;
    compiti.push(aParte(raw.getHandler(), 'handleCommand', [raw.getChannels().get(0).getUID(), REFRESH]));
  });
  return compiti;
}

// null: ancora niente. Altrimenti che cosa dimostra che la chiavetta trasmette.
// Conta quello che arriva al binding, non lo stato dell'item: quello cambia anche
// quando il comando non parte.
function segno(radio, id, quando) {
  var nodo = radio.handler.getNode(id);
  if (!nodo) return null;
  var r = nodo.getLastReceived();
  if (r && r.getTime() >= quando) return 'ha risposto il nodo ' + id;
  return nodo.isDead() ? 'il nodo ' + id + ' non c\'è' : null;
}

function mescola(lista) {
  for (var i = lista.length - 1; i > 0; i--) {
    var j = Math.floor(Math.random() * (i + 1)), x = lista[i];
    lista[i] = lista[j];
    lista[j] = x;
  }
  return lista;
}

// Chiama qualche modulo e dice a fine() se la chiavetta funziona, e se no se la coda
// del binding è ferma
function prova(fine) {
  var radio = chiavetta();
  var tutti = mescola(moduli(radio)), chiamati = [], inizio = Date.now();
  if (!tutti.length) {
    // Porta seriale chiusa: è un guasto. Chiavetta accesa e nessun modulo vivo: non è lei che non trasmette
    if (radio.stato !== 'ONLINE') logger.warn('Z-Wave: la chiavetta è ' + radio.stato);
    else logger.debug('Z-Wave: nessun modulo a corrente da chiamare');
    fine(radio.stato === 'ONLINE');
    return;
  }

  var n = 0;
  function chiamaAltri() {
    for (var i = 0; i < Math.min(MODULI_PER_CHIAMATA, tutti.length); i++) {
      var id = tutti[(n * MODULI_PER_CHIAMATA + i) % tutti.length];
      if (chiamati.indexOf(id) < 0) chiamati.push(id);
      sospese = sospese.concat(chiama(radio, id));
    }
    n++;
  }

  function guarda() {
    var passati = (Date.now() - inizio) / 1000;
    radio = chiavetta();
    var segni = chiamati.map(function (id) { return segno(radio, id, inizio); }).filter(function (x) { return x; });
    if (segni.length) {
      logger.debug('Z-Wave: la chiavetta funziona, ' + segni[0] + ' dopo ' + Math.round(passati) + ' s');
      fine(true);
    } else if (passati >= DURATA_PROVA) {
      var coda = sospese.length > 0;
      logger.warn('Z-Wave: in ' + Math.round(passati / 60) + ' minuti nessuna risposta' + (chiamati.length ? ' dai nodi ' + chiamati.join(', ') : '') +
        (coda ? '. La coda dei messaggi del binding è ferma' : ''));
      fine(false, coda);
    } else {
      guardaSospese();
      // Con la coda ferma non se ne aggiungono altre: resterebbero in fila anche loro
      if (!sospese.length && n < CHIAMATE.length && passati >= CHIAMATE[n]) chiamaAltri();
      dopo(3, guarda);
    }
  }
  dopo(0, guarda);
}

// La stessa ricerca della Main UI e di «openhab:discovery start zwave»
function ricerca(poi) {
  var h = chiavetta().handler;
  aParte(h, 'startDeviceDiscovery', []);
  dopo(DURATA_RICERCA, function () {
    aParte(h, 'stopDeviceDiscovery', []);
    dopo(15, poi);
  });
}

// setTimeout che non lascia la regola bloccata su «in corso» se qualcosa va storto
function dopo(secondi, f) {
  setTimeout(function () { protetta(f); }, Math.round(secondi * 1000));   // OpenHAB 4.2 vuole un numero intero
}

function protetta(f) {
  try {
    f();
  } catch (e) {
    inCorso = false;
    logger.warn('Z-Wave: controllo della chiavetta non riuscito, non tocco niente: ' + e);
  }
}

// ── Ripristino ───────────────────────────────────────────────

function ora(ms) {
  var d = new Date(ms);
  function due(n) { return (n < 10 ? '0' : '') + n; }
  return due(d.getDate()) + '/' + due(d.getMonth() + 1) + ' ' + due(d.getHours()) + ':' + due(d.getMinutes());
}

function riuscito(come) {
  var s = leggiStato();
  s.falliti = 0;
  s.riavvio = 0;
  s.muta = 0;
  scriviStato(s);
  inCorso = false;
  logger.warn('Z-Wave: la chiavetta risponde di nuovo, ' + come);
}

function fallito(perche) {
  var s = leggiStato();
  s.falliti += 1;
  s.riavvio = 0;
  scriviStato(s);
  inCorso = false;
  logger.warn('Z-Wave: ripristino non riuscito (' + s.falliti + ' di fila), ' + perche +
    '. Se continua, staccare e riattaccare la chiavetta');
}

function riavviaOpenHAB(perche) {
  var s = leggiStato(), risposta = 'nessuna';
  s.riavvio = Date.now();
  scriviStato(s);
  logger.warn('Z-Wave: ' + perche + ', riavvio OpenHAB');
  if (Files.exists(Paths.get(FILE_CHIAVE))) {
    var testa = new (Java.type('java.util.HashMap'))();
    testa.put('X-API-Key', String(Files.readString(Paths.get(FILE_CHIAVE))).trim());
    risposta = actions.HTTP.sendHttpPostRequest(URL_RIAVVIO, 'application/json', '', testa, 15000);
  } else {
    Files.writeString(Paths.get(FILE_RIAVVIO), 'zwave_chiavetta.js');
  }
  // Se il riavvio parte, da qui in poi non si esegue più niente
  dopo(180, function () { fallito('OpenHAB non è stato riavviato (risposta: ' + risposta + ')'); });
}

function ripristina(coda) {
  var s = leggiStato();
  var prossimo = s.ultimo ? s.ultimo + ATTESA_ORE[Math.min(s.falliti, ATTESA_ORE.length - 1)] * 3600000 : 0;
  if (Date.now() < prossimo) {
    inCorso = false;
    logger.warn('Z-Wave: la chiavetta non risponde. Ultimo ripristino ' + ora(s.ultimo) + ', il prossimo dopo le ' + ora(prossimo));
    return;
  }
  s.ultimo = Date.now();
  scriviStato(s);
  if (coda) {
    riavviaOpenHAB('la ricerca resterebbe ferma anche lei');
    return;
  }
  logger.warn('Z-Wave: la chiavetta non risponde, lancio la ricerca Z-Wave');
  ricerca(function () {
    prova(function (ok) {
      if (ok) riuscito('è bastata la ricerca');
      else riavviaOpenHAB('la ricerca non è bastata');
    });
  });
}

function controlla() {
  if (inCorso || minutiAccesa() < AVVIO_MINUTI) return;
  inCorso = true;
  protetta(function () {
    prova(function (ok, coda) {
      var s = leggiStato();
      if (ok) {
        inCorso = false;
        if (s.falliti || s.muta) riuscito('si è ripresa da sola');
      } else if (s.muta || coda) {
        ripristina(coda);
      } else {
        s.muta = Date.now();
        scriviStato(s);
        inCorso = false;
        logger.warn('Z-Wave: può essere solo occupata, riprovo al prossimo giro prima di toccare qualcosa');
      }
    });
  });
}

// Al ritorno da un riavvio chiesto da questa regola
function dopoIlRiavvio() {
  prova(function (ok, coda) {
    if (ok) { riuscito('è bastato il riavvio'); return; }
    if (coda) { fallito('dopo il riavvio la chiavetta si è fermata di nuovo'); return; }
    ricerca(function () {
      prova(function (ok2) {
        if (ok2) riuscito('con il riavvio e la ricerca');
        else fallito('riavvio e ricerca non sono bastati');
      });
    });
  });
}

rules.JSRule({
  name: 'Controllo chiavetta Z-Wave',
  description: 'Ogni 30 minuti chiama alcuni moduli; se per due giri di fila la chiavetta non trasmette lancia la ricerca Z-Wave e, se serve, riavvia OpenHAB',
  id: 'zwave_controllo_chiavetta',
  tags: ['Z-Wave'],
  triggers: [triggers.GenericCronTrigger('20 7/30 * ? * * *')],
  execute: function () { controlla(); }
});

(function () {
  var s = leggiStato();
  if (!s.riavvio || Date.now() - s.riavvio > 2 * 3600000) return;
  inCorso = true;
  dopo(Math.max(10, (DOPO_RIAVVIO_MINUTI - minutiAccesa()) * 60), dopoIlRiavvio);
})();
