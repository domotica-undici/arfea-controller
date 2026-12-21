#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Controllo della chiavetta Z-Wave sulle centraline con OpenHAB 2 nativo (Redmine #1231).

È la regola zwave_chiavetta.js degli impianti con OpenHAB 4 e 5, fatta da fuori:
OpenHAB 2 non ha il motore JavaScript che serve. La lancia ogni 30 minuti il timer
arfea-zwave-chiavetta.timer. Parla con OpenHAB solo su 127.0.0.1.

  1. Chiede lo stato (REFRESH) ad alcuni moduli a corrente e ascolta gli eventi. Se
     uno solo risponde, la chiavetta funziona e non fa niente. Con il binding dalla
     2.4 in poi vale anche un modulo che passa da ONLINE a OFFLINE: la chiavetta ha
     trasmesso e il modulo non c'era. Nella 2.3 un modulo va OFFLINE anche quando è
     la chiavetta a non rispondere: lì contano solo le risposte, e servono almeno
     MINIMO_23 moduli muti.
  2. Se per 12 minuti non c'è nessun segno, riprova al giro dopo. Tanta pazienza
     serve: l'heal del binding ritenta per sempre i moduli che non rispondono, e ogni
     tentativo occupa la chiavetta fino a 75 secondi. Con più moduli morti in fila
     resta occupata per minuti, e poi torna da sola.
  3. Dopo due giri falliti di fila: ricerca Z-Wave (un minuto) e riprova.
  4. Se non basta: riavvio di OpenHAB, riprova, e se serve di nuovo la ricerca.

La chiavetta può anche smettere di prendere i dati dalla porta USB (visto coi fili
Java su un impianto il 21/12/2026): la scrittura del binding non finisce più e tiene
ferma la coda dei messaggi. Lì anche la ricerca non torna: si passa al riavvio.

I ripristini che non riescono si diradano (ATTESA_ORE). Scrive solo quando c'è un
problema: si legge con «journalctl -u arfea-zwave-chiavetta».

REFRESH è un comando sull'item. Non cambia niente, ma una regola «received command»
lo vedrebbe: si usano solo item e moduli che nessuna regola, nessuno script e nessun
flusso di Node-RED nomina in quel modo, e senza expire.

Uso:  arfea-zwave-chiavetta.py            controllo, e ripristino se serve
      arfea-zwave-chiavetta.py --prova    solo il controllo, con i dettagli
Scritto per Python 3.5 (Raspbian 9): niente f-string.
"""
import glob
import http.client
import io
import json
import os
import random
import re
import socket
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request

BASE = os.environ.get('ARFEA_OH_URL', 'http://127.0.0.1:8080')
CONF = os.environ.get('ARFEA_OH_CONF', '/etc/openhab2')
STATO = os.environ.get('ARFEA_STATO', '/var/lib/arfea-zwave-chiavetta/stato.json')
SERVIZIO = 'openhab2'

DURATA_PROVA = int(os.environ.get('ARFEA_DURATA', '720'))   # secondi senza risposte prima di dire che tace
CHIAMATE = [DURATA_PROVA * x / 16.0 for x in (0, 1, 2, 6, 10, 14)]   # quando chiamare altri moduli
MODULI_PER_CHIAMATA = 4
MINIMO_23 = 8
DURATA_RICERCA = int(os.environ.get('ARFEA_RICERCA', '65'))
ATTESA_RICERCA = int(os.environ.get('ARFEA_ATTESA_RICERCA', '60'))   # secondi perché OpenHAB dica di averla avviata
AVVIO_MINUTI = 20
ATTESA_ORE = [3, 3, 6, 12, 24, 72, 168]
DOPO_RIAVVIO = int(os.environ.get('ARFEA_DOPO_RIAVVIO', '900'))   # attesa massima del ritorno, in secondi

PROVA = '--prova' in sys.argv[1:]


def scrivi(testo):
    print(testo)
    sys.stdout.flush()


def dettaglio(testo):
    if PROVA:
        scrivi(testo)


def chiama(metodo, percorso, corpo=None, attesa=60):
    dati = corpo.encode('utf8') if corpo is not None else (b'' if metodo == 'POST' else None)
    r = urllib.request.Request(BASE + percorso, data=dati, method=metodo)
    if dati is not None:
        r.add_header('Content-Type', 'text/plain')
    with urllib.request.urlopen(r, timeout=attesa) as risposta:
        return risposta.read().decode('utf8')


def leggi_json(percorso):
    return json.loads(chiama('GET', percorso))


# ── Stato su file ────────────────────────────────────────────

def leggi_stato():
    try:
        with io.open(STATO, encoding='utf8') as f:
            s = json.load(f)
        return {'ultimo': float(s.get('ultimo', 0)), 'falliti': int(s.get('falliti', 0)), 'muta': float(s.get('muta', 0))}
    except (OSError, ValueError, TypeError, AttributeError):
        return {'ultimo': 0.0, 'falliti': 0, 'muta': 0.0}


def scrivi_stato(s):
    os.makedirs(os.path.dirname(STATO), exist_ok=True)
    with io.open(STATO + '.tmp', 'w', encoding='utf8') as f:
        f.write(json.dumps(s))
    os.replace(STATO + '.tmp', STATO)


# ── Moduli che si possono chiamare ───────────────────────────

def leggi_file(modelli):
    testo = []
    for modello in modelli:
        for nome in glob.glob(os.path.join(CONF, modello) if not modello.startswith('/') else modello, recursive=True):
            if os.path.isfile(nome):
                with io.open(nome, encoding='utf8', errors='replace') as f:
                    testo.append(f.read())
    return '\n'.join(testo)


def con_expire(testo):
    """Nomi degli item con expire fra le graffe. In due passi: un'espressione sola per tutta la
    riga, sulle file di spazi degli item incolonnati, non finiva più (visto il 19/12 su una Raspberry)."""
    nomi, da = set(), 0
    for m in re.finditer(r'\{[^{}]*\}', testo):
        if re.search(r'\bexpire\s*=', m.group(0)):
            prima = re.findall(r'(?m)^[ \t]*[A-Z][\w:.]*(?:\([^)\n]*\))?[ \t]+(\w+)', testo[da:m.start()])
            if prima:
                nomi.add(prima[-1])
        da = m.end()
    return nomi


class Esclusi(object):
    """Item che non si toccano, perché qualcuno reagirebbe a un comando o a un aggiornamento."""

    def __init__(self):
        self.modelli = []
        regole = re.sub(r'/\*.*?\*/', '', leggi_file(['rules/**/*.rules']), flags=re.S)
        regole = re.sub(r'(?m)//.*$', '', regole)
        self.item = set(re.findall(r'(?i)\bItem\s+(\w+)\s+received\b', regole))
        # Aggiornati dalle regole: un aggiornamento non dimostrerebbe che il modulo ha risposto
        self.item |= set(re.findall(r'(\w+)\s*\.\s*postUpdate\b', regole))
        self.item |= set(re.findall(r'\bpostUpdate\s*\(\s*"?(\w+)', regole))
        self.gruppi = set(re.findall(r'(?i)\bMember\s+of\s+(\w+)\s+received\b', regole))
        # JavaScript, Groovy e Node-RED: basta che l'item sia nominato
        self.altri = set(re.findall(r'\w+', leggi_file([
            'automation/**/*.js', 'automation/**/*.groovy',
            '/home/*/.node-red/flows*.json', '/root/.node-red/flows*.json'])))
        for nome in glob.glob(os.path.join(CONF, 'automation/**/*.py'), recursive=True):
            if '/core/' not in nome:   # la libreria nomina solo esempi
                self._jython(leggi_file([nome]))
        self.expire = con_expire(leggi_file(['items/**/*.items']))

    def _jython(self, testo):
        """@when("Item X received ...") dice a chi reagisce. Un nome composto mentre gira
        (Z{}_Timer) vale come modello; se non si capisce, valgono tutti i nomi del file."""
        testo = re.sub(r'(?m)#.*$', '', testo)
        for tipo, nome in re.findall(r'(?i)["\'](Item|Member of|Descendent of)\s+(\S+)\s+received\b', testo):
            if re.match(r'\w+$', nome):
                (self.item if tipo.lower() == 'item' else self.gruppi).add(nome)
            elif re.search(r'\w', re.sub(r'\{[^}]*\}|%\w', '', nome)) and tipo.lower() == 'item':
                self.modelli.append(re.compile(''.join(
                    '.*' if re.match(r'\{[^}]*\}$|%\w$', x) else re.escape(x)
                    for x in re.split(r'(\{[^}]*\}|%\w)', nome)) + '$'))
            else:
                self.altri |= set(re.findall(r'\w+', testo))
        self.item |= set(re.findall(r'\bpostUpdate(?:CheckFirst)?\s*\(\s*["\']?(\w+)', testo))
        if re.search(r'Item(Command|StateUpdate|Event)Trigger', testo):
            self.altri |= set(re.findall(r'\w+', testo))

    def vietato(self, nome, item):
        gruppi = set((item or {}).get('groupNames', []))
        return (item is None or nome in self.item or nome in self.altri or nome in self.expire or
                bool(gruppi & self.gruppi) or bool(gruppi & self.altri) or
                any(m.match(nome) for m in self.modelli))


def leggi_zwave():
    cose = leggi_json('/rest/things')
    ponti = [c for c in cose if c['UID'].startswith('zwave:serial_zstick:')]
    return (ponti[0] if ponti else None), [c for c in cose if c['UID'].startswith('zwave:') and
                                           not c['UID'].startswith('zwave:serial_zstick:')]


def stato_di(cosa):
    return (cosa.get('statusInfo') or {}).get('status', '')


def vecchio_binding(cose):
    """Il binding fino alla 2.3 non si riconosce dalle proprietà: si guarda la versione di OpenHAB."""
    for nome in ('/var/lib/openhab2/etc/version.properties', os.path.join(CONF, 'version.properties')):
        try:
            with io.open(nome, encoding='utf8', errors='replace') as f:
                m = re.search(r'openhab-distro\s*:\s*(\d+)\.(\d+)', f.read())
            if m:
                return (int(m.group(1)), int(m.group(2))) < (2, 4)
        except OSError:
            pass
    return True   # nel dubbio, la regola più prudente


def moduli(cose, vecchio):
    """[(uid, item a cui mandare REFRESH, tutti gli item del modulo)]"""
    esclusi = Esclusi()
    item = dict((i['name'], i) for i in leggi_json('/rest/items?recursive=false'))
    fuori = []
    for c in cose:
        if str((c.get('properties') or {}).get('zwave_listening')).lower() != 'true':
            continue
        if stato_di(c) != 'ONLINE' and not (vecchio and stato_di(c) == 'OFFLINE'):
            continue
        nomi = [n for canale in c.get('channels', []) for n in (canale.get('linkedItems') or [])]
        if not nomi or any(esclusi.vietato(n, item.get(n)) for n in nomi):
            continue
        fuori.append((c['UID'], nomi[0], set(nomi)))
    random.shuffle(fuori)
    return fuori


# ── Eventi di OpenHAB ────────────────────────────────────────

class Ascolto(object):
    """Segue /rest/events e segna gli item aggiornati senza che nessuno li abbia comandati."""

    def __init__(self):
        self.aggiornati = {}
        self.comandati = {}
        self.chiuso = False
        indirizzo = urllib.parse.urlsplit(BASE)
        c = http.client.HTTPConnection(indirizzo.hostname, indirizzo.port, timeout=600)
        c.request('GET', '/rest/events?topics=smarthome/items/*/state,smarthome/items/*/command')
        self.presa = c.sock
        self.flusso = c.getresponse()
        if self.flusso.status != 200:
            raise NonSiPuoDire('gli eventi di OpenHAB rispondono %d' % self.flusso.status)
        t = threading.Thread(target=self._leggi)
        t.daemon = True
        t.start()

    def _leggi(self):
        try:
            for riga in self.flusso:
                if not riga.startswith(b'data:'):
                    continue
                e = json.loads(riga[5:].decode('utf8', 'replace'))
                m = re.match(r'smarthome/items/([^/]+)/(state|command)$', e.get('topic', ''))
                if not m:
                    continue
                if m.group(2) == 'state':
                    self.aggiornati[m.group(1)] = time.time()
                elif 'REFRESH' not in str(e.get('payload')):
                    self.comandati[m.group(1)] = time.time()
        except Exception as e:   # la connessione chiusa a fine controllo passa di qui
            if not self.chiuso:
                dettaglio('ascolto interrotto: ' + str(e))
        self.chiuso = True

    def chiudi(self):
        self.chiuso = True
        # Non flusso.close(): aspetterebbe la lettura in corso, cioè il prossimo evento
        try:
            self.presa.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

    def risposto(self, nomi, quando):
        for n in nomi:
            t = self.aggiornati.get(n, 0)
            if t >= quando and self.comandati.get(n, 0) < quando - 5:
                return n
        return None


class NonSiPuoDire(Exception):
    pass


def prova():
    """True: la chiavetta funziona. False: non trasmette. NonSiPuoDire: mancano gli elementi."""
    ponte, cose = leggi_zwave()
    if ponte is None:
        raise NonSiPuoDire('nessuna chiavetta Z-Wave in OpenHAB')
    if stato_di(ponte) != 'ONLINE':
        scrivi('Z-Wave: la chiavetta è ' + stato_di(ponte))
        return False
    vecchio = vecchio_binding(cose)
    tutti = moduli(cose, vecchio)
    dettaglio('moduli Z-Wave %d, da chiamare %d, binding %s' % (len(cose), len(tutti), '2.3' if vecchio else '2.4 o dopo'))
    if not tutti:
        raise NonSiPuoDire('nessun modulo a corrente da chiamare')
    if vecchio and len(tutti) < MINIMO_23:
        dettaglio('meno di %d moduli: se tacciono tutti non basta per dire che è la chiavetta' % MINIMO_23)

    ascolto = Ascolto()
    try:
        time.sleep(1)
        inizio, chiamati = time.time(), []
        for n, quando in enumerate(CHIAMATE):
            for i in range(min(MODULI_PER_CHIAMATA, len(tutti))):
                m = tutti[(n * MODULI_PER_CHIAMATA + i) % len(tutti)]
                if m not in chiamati:
                    chiamati.append(m)
                chiama('POST', '/rest/items/' + m[1], 'REFRESH')
            fine = inizio + (CHIAMATE + [DURATA_PROVA])[n + 1]
            while time.time() < fine:
                time.sleep(1)
                for uid, _, nomi in chiamati:
                    item = ascolto.risposto(nomi, inizio)
                    if item:
                        dettaglio('ha risposto %s (item %s) dopo %d s' % (uid, item, time.time() - inizio))
                        return True
                if ascolto.chiuso:
                    raise NonSiPuoDire('gli eventi di OpenHAB non arrivano')
            if not vecchio:
                adesso = dict((c['UID'], stato_di(c)) for c in leggi_zwave()[1])
                assenti = [uid for uid, _, _ in chiamati if adesso.get(uid) == 'OFFLINE']
                if assenti:
                    dettaglio('la chiavetta ha trasmesso, %s non c\'è' % assenti[0])
                    return True
            dettaglio('dopo %d s nessuna risposta da %d moduli' % (time.time() - inizio, len(chiamati)))
        scrivi('Z-Wave: in %d minuti nessuna risposta da %s' % (
            round((time.time() - inizio) / 60.0), ', '.join(m[0].split(':')[-1] for m in chiamati)))
        if vecchio and len(chiamati) < MINIMO_23:
            raise NonSiPuoDire('hanno taciuto solo %d moduli' % len(chiamati))
        return False
    finally:
        ascolto.chiudi()


# ── Ripristino ───────────────────────────────────────────────

def systemctl(*argomenti):
    return subprocess.run(['systemctl'] + list(argomenti), stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          universal_newlines=True)


def acceso_da_minuti():
    """Minuti da quando OpenHAB è acceso, None se è fermo (fermato apposta: non si tocca)."""
    r = systemctl('show', SERVIZIO, '-p', 'ActiveState', '-p', 'ActiveEnterTimestampMonotonic').stdout
    v = dict(l.split('=', 1) for l in r.splitlines() if '=' in l)
    if v.get('ActiveState') != 'active':
        return None
    with open('/proc/uptime') as f:
        su = float(f.read().split()[0])
    return (su - int(v.get('ActiveEnterTimestampMonotonic') or 0) / 1e6) / 60


def ricerca():
    """False se non parte: con la coda del binding ferma OpenHAB non risponde più alla richiesta."""
    try:
        chiama('POST', '/rest/discovery/bindings/zwave/scan', attesa=ATTESA_RICERCA)
    except Exception as e:
        scrivi('Z-Wave: la ricerca non parte, %s: %s' % (type(e).__name__, e))
        return False
    time.sleep(DURATA_RICERCA + 10)
    return True


def aspetta_chiavetta():
    """Dopo il riavvio: OpenHAB risponde, la chiavetta è ONLINE, e i moduli hanno avuto il tempo di ripartire."""
    fine = time.time() + DOPO_RIAVVIO
    while time.time() < fine:
        time.sleep(min(15, DOPO_RIAVVIO / 10.0))
        try:
            ponte, cose = leggi_zwave()
            if ponte is not None and stato_di(ponte) == 'ONLINE' and any(stato_di(c) == 'ONLINE' for c in cose):
                time.sleep(min(120, DOPO_RIAVVIO / 5.0))
                return
        except Exception:
            pass


def prova_prudente():
    try:
        return prova()
    except NonSiPuoDire as e:
        scrivi('Z-Wave: dopo il ripristino non si può dire se la chiavetta funziona, ' + str(e))
        return False


def chiudi_ripristino(come):
    s = leggi_stato()
    s['falliti'] = 0 if come else s['falliti'] + 1
    if come:
        s['muta'] = 0.0
    scrivi_stato(s)
    if come:
        scrivi('Z-Wave: la chiavetta risponde di nuovo, ' + come)
    else:
        scrivi('Z-Wave: ripristino non riuscito (%d di fila). Se continua, staccare e riattaccare la chiavetta' % s['falliti'])


def ripristina():
    s = leggi_stato()
    prossimo = s['ultimo'] + ATTESA_ORE[min(s['falliti'], len(ATTESA_ORE) - 1)] * 3600 if s['ultimo'] else 0
    if time.time() < prossimo:
        scrivi('Z-Wave: la chiavetta non risponde. Ultimo ripristino %s, il prossimo dopo le %s' % tuple(
            time.strftime('%d/%m %H:%M', time.localtime(t)) for t in (s['ultimo'], prossimo)))
        return
    s['ultimo'] = time.time()
    scrivi_stato(s)   # prima di toccare qualcosa: se il disco non scrive, il limite non vale e ci si ferma
    scrivi('Z-Wave: la chiavetta non risponde, lancio la ricerca Z-Wave')
    if ricerca() and prova_prudente():
        chiudi_ripristino('è bastata la ricerca')
        return
    scrivi('Z-Wave: la ricerca non è bastata, riavvio OpenHAB')
    r = systemctl('restart', SERVIZIO)
    if r.returncode != 0:
        scrivi('Z-Wave: il riavvio di OpenHAB non è riuscito: ' + r.stdout.strip()[:200])
        chiudi_ripristino(None)
        return
    aspetta_chiavetta()
    if prova_prudente():
        chiudi_ripristino('è bastato il riavvio')
        return
    chiudi_ripristino('con il riavvio e la ricerca' if ricerca() and prova_prudente() else None)


def main():
    # Con systemd la lingua può essere C: le lettere accentate fermerebbero lo script
    sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding='utf8', errors='replace', line_buffering=True)
    minuti = acceso_da_minuti()
    if minuti is None or minuti < AVVIO_MINUTI:
        dettaglio('OpenHAB è fermo o appena partito: nessun controllo')
        return 0
    try:
        funziona = prova()
    except NonSiPuoDire as e:
        dettaglio('non si può dire: ' + str(e))
        return 0
    except Exception as e:
        scrivi('Z-Wave: controllo della chiavetta non riuscito, non tocco niente: %s: %s' % (type(e).__name__, e))
        return 0
    if PROVA:
        scrivi('ESITO: ' + ('la chiavetta funziona' if funziona else 'la chiavetta NON trasmette'))
        return 0
    s = leggi_stato()
    if funziona:
        if s['falliti'] or s['muta']:
            chiudi_ripristino('si è ripresa da sola')
    elif s['muta']:
        ripristina()
    else:
        s['muta'] = time.time()
        scrivi_stato(s)
        scrivi('Z-Wave: può essere solo occupata, riprovo al prossimo giro prima di toccare qualcosa')
    return 0


if __name__ == '__main__':
    sys.exit(main())
