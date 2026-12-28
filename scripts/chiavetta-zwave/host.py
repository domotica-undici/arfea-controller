# -*- coding: utf-8 -*-
"""Lato centralina di scripts/chiavetta-zwave.py (Redmine #1231, #1234): non si lancia a mano.

Lo manda chiavetta-zwave.py via ssh a python3, da root, e ci mette davanti FILE: il testo della
regola e dello script per OpenHAB 2. L'ultima riga è sempre ESITO|stato|nota.
Scritto per Python 3.5 (Raspbian 9): niente f-string.
"""
import glob
import hashlib
import io
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request

DS = '/opt/docker_store/openhab'
REGOLA = 'zwave_chiavetta.js'
SBIN = '/usr/local/sbin/arfea-zwave-chiavetta'
UNITA = '/etc/systemd/system/arfea-zwave-chiavetta'
RIAVVIO = '/etc/systemd/system/arfea-riavvia-openhab'
COPIE = '/var/backups/arfea-chiavetta-zwave'

TIMER_SERVIZIO = """[Unit]
Description=Controllo della chiavetta Z-Wave di OpenHAB (Redmine #1231)
After=openhab2.service

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I /usr/local/sbin/arfea-zwave-chiavetta
Nice=5
TimeoutStartSec=infinity
"""
TIMER = """[Unit]
Description=Controllo della chiavetta Z-Wave ogni 30 minuti (Redmine #1231)

[Timer]
OnCalendar=*:07/30:20
AccuracySec=1min

[Install]
WantedBy=timers.target
"""
RIAVVIO_PATH = """[Unit]
Description=Riavvio di OpenHAB chiesto dalla regola della chiavetta Z-Wave (Redmine #1231)

[Path]
PathExists=%(file)s

[Install]
WantedBy=multi-user.target
"""
RIAVVIO_SERVIZIO = """[Unit]
Description=Riavvia il container di OpenHAB (Redmine #1231)
After=docker.service

[Service]
Type=oneshot
ExecStart=%(rm)s -f %(file)s
ExecStart=%(docker)s restart -t 120 %(container)s
TimeoutStartSec=300
"""


class Fermo(Exception):
    """Non si fa niente: (stato, nota) per il riepilogo."""


def dico(testo):
    print('   ' + testo)
    sys.stdout.flush()


def run(comando, dati=None, attesa=120):
    p = subprocess.Popen(comando, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    try:
        testo = p.communicate(dati.encode('utf8') if dati is not None else None, timeout=attesa)[0]
    except subprocess.TimeoutExpired:
        p.kill()
        testo = p.communicate()[0]
    return p.returncode, testo.decode('utf8', 'replace').strip()


def leggi(nome):
    try:
        with io.open(nome, encoding='utf8', errors='replace') as f:
            return f.read()
    except OSError:
        return ''


def scrivi(nome, testo, permessi):
    with io.open(nome + '.nuovo', 'w', encoding='utf8') as f:
        f.write(testo)
    os.chmod(nome + '.nuovo', permessi)
    os.replace(nome + '.nuovo', nome)


def impronta(testo):
    return hashlib.sha256(testo.encode('utf8')).hexdigest()[:12]


# ── Che impianto è ───────────────────────────────────────────

class Impianto(object):
    def __init__(self):
        self.docker = os.path.isdir(DS + '/userdata')
        self.container = self.controller = None
        if self.docker:
            vivi = [r.split() for r in run(['docker', 'ps', '--format', '{{.Names}} {{.Image}}'])[1].splitlines()]
            nomi = [r[0] for r in vivi if len(r) == 2 and 'openhab/openhab' in r[1].lower()]
            self.container = nomi[0] if nomi else None
            self.controller = any(r and r[0] == 'arfea-controller' for r in vivi)
            self.dati, self.log = DS + '/userdata', DS + '/userdata/logs/openhab.log'
            self.cose = self.dati + '/jsondb/org.openhab.core.thing.Thing.json'
        elif os.path.isdir('/etc/openhab2'):
            self.dati, self.log = '/var/lib/openhab2', '/var/log/openhab2/openhab.log'
            self.cose = self.dati + '/jsondb/org.eclipse.smarthome.core.thing.Thing.json'
        else:
            raise Fermo('non serve', 'niente OpenHAB qui')
        v = re.findall(r'openhab-distro\s*:\s*(\S+)', leggi(self.dati + '/etc/version.properties'))
        self.versione = v[0] if v else '?'
        self._zwave()

    def _zwave(self):
        """Ponte e moduli dal database di OpenHAB: si legge anche a OpenHAB fermo, senza chiave."""
        try:
            cose = json.loads(leggi(self.cose) or '{}')
        except ValueError:
            cose = {}
        self.moduli = sum(k.startswith('zwave:') and not k.startswith('zwave:serial_zstick:') for k in cose)
        # I moduli a batteria dormono: il controllo può chiamare solo quelli a corrente
        self.corrente = sum(k.startswith('zwave:') and str((v['value'].get('properties') or {}).get('zwave_listening')).lower() == 'true'
                            for k, v in cose.items() if not k.startswith('zwave:serial_zstick:'))
        self.ponte, self.heal, self.porta, self.su_file = None, None, None, False
        for k, v in cose.items():
            if k.startswith('zwave:serial_zstick:'):
                c = v['value'].get('configuration') or {}
                c = c.get('properties', c)
                self.ponte, self.heal, self.porta = k, c.get('heal_time'), c.get('port')
        if self.ponte is None:   # definito in un file .things
            conf = DS + '/conf' if self.docker else '/etc/openhab2'
            testo = '\n'.join(leggi(f) for f in glob.glob(conf + '/things/**/*.things', recursive=True))
            m = re.search(r'(?m)^\s*Bridge\s+(zwave:serial_zstick:\S+)[^\[]*\[([^\]]*)', testo)
            if m:
                self.ponte, self.su_file = m.group(1), True
                h = re.search(r'heal_time\s*=\s*"?(-?\d+)', m.group(2))
                p = re.search(r'port\s*=\s*"([^"]+)', m.group(2))
                self.heal, self.porta = int(h.group(1)) if h else None, p.group(1) if p else None
                self.moduli += len(re.findall(r'(?m)^\s*(?:Thing\s+)?(?:zwave:)?\w+\s+\w+.*node_id\s*=', testo))

    def riga(self):
        return 'OpenHAB %s %s' % (self.versione, 'nativo' if not self.docker else
                                  'in docker, ' + ('col controller' if self.controller else 'senza controller'))

    def serve(self):
        """Fermo se qui il controllo non si mette."""
        if self.ponte is None or not self.moduli:
            raise Fermo('non serve', 'nessun modulo col binding Z-Wave di OpenHAB')
        if not self.corrente and not self.su_file:
            raise Fermo('non serve', 'nessun modulo a corrente da chiamare')
        m = re.match(r'\d+', self.versione)
        grande = int(m.group(0)) if m else 0
        if self.docker and grande < 4 or not self.docker and grande != 2:
            raise Fermo('da vedere', 'OpenHAB %s: il controllo c\'è solo per 2 (nativo), 4 e 5 (docker)' % self.versione)
        if self.docker and not self.container:
            raise Fermo('da vedere', 'il container di OpenHAB è fermo')

    def acceso_da(self):
        """Ora di avvio di OpenHAB (secondi), None se è fermo."""
        su = float(leggi('/proc/uptime').split()[0])
        for f in glob.glob('/proc/[0-9]*/cmdline'):
            if 'org.apache.karaf.main.Main' in leggi(f):
                try:
                    return time.time() - su + int(leggi(f[:-7] + 'stat').rsplit(')', 1)[1].split()[19]) / float(os.sysconf('SC_CLK_TCK'))
                except (IndexError, ValueError):
                    pass
        return None


def tentativi(acceso):
    """Moduli che il binding sta ancora ritentando. C'è un filo ZWaveNode<n>Init per ogni modulo in
    lavorazione: quelli nati con OpenHAB sono l'interrogazione dell'avvio, quelli nati dopo sono
    l'heal della notte (o un modulo aggiunto che non ha mai finito)."""
    trovati, su = {}, float(leggi('/proc/uptime').split()[0])
    for f in glob.glob('/proc/[0-9]*/task/*/comm'):
        m = re.match(r'ZWaveNode(\d+)Init', leggi(f))
        if m:
            try:
                nato = time.time() - su + int(leggi(f[:-4] + 'stat').rsplit(')', 1)[1].split()[19]) / float(os.sysconf('SC_CLK_TCK'))
            except (IndexError, ValueError):
                continue
            if acceso and nato > acceso + 3600:
                trovati[int(m.group(1))] = time.strftime('%d/%m %H:%M', time.localtime(nato))
    return trovati


def installata(i):
    """(c'è, è quella del repo)"""
    c = leggi(DS + '/conf/automation/js/' + REGOLA) if i.docker else leggi(SBIN)
    return bool(c), impronta(c) == impronta(FILE['regola'] if i.docker else FILE['oh2'])


def avvisi(i, quanti=5):
    if i.docker:
        righe = run(['sh', '-c', 'ls -tr %s* | grep -v gz | tail -3 | xargs grep -ah "arfea.zwave_chiavetta" | grep -a "\\[WARN"' % i.log])[1]
        return [re.sub(r'\.\d+ \[WARN *\] \[[^]]*\] - ', ' ', r) for r in righe.splitlines() if r.strip()][-quanti:]
    righe = run(['journalctl', '-u', 'arfea-zwave-chiavetta.service', '--no-pager', '-o', 'short-iso'])[1]
    return [re.sub(r'^(\S+) \S+ \S+: ', r'\1 ', r) for r in righe.splitlines() if 'Z-Wave:' in r][-quanti:]


def stato(i):
    dico(i.riga() + ', %d moduli Z-Wave (%d a corrente), chiavetta %s' % (i.moduli, i.corrente, i.porta))
    if i.ponte is None or not i.moduli:
        raise Fermo('non serve', 'nessun modulo col binding Z-Wave di OpenHAB')
    note = []
    c, uguale = installata(i)
    if not c and not i.corrente and not i.su_file:
        dico('nessun modulo a corrente da chiamare: il controllo non serve')
    elif not c:
        note.append('controllo non installato')
    elif not uguale:
        note.append('controllo installato, ma diverso da quello del repo')
    elif not i.docker and run(['systemctl', 'is-active', 'arfea-zwave-chiavetta.timer'])[1] != 'active':
        note.append('timer spento')
    elif i.docker and not i.controller and run(['systemctl', 'is-active', 'arfea-riavvia-openhab.path'])[1] != 'active':
        note.append('manca arfea-riavvia-openhab.path: la regola non può riavviare OpenHAB')
    if c or note:
        dico(note[0] if note else 'controllo ogni 30 minuti: a posto')
    dico('heal notturno: ' + ('spento' if i.heal == -1 else 'acceso, alle %s' % ('2' if i.heal is None else i.heal)))
    if i.heal != -1:
        note.append('heal acceso')
    acceso = i.acceso_da()
    if acceso is None:
        note.append('OpenHAB è fermo')
    else:
        t = tentativi(acceso)
        dico('OpenHAB acceso dal ' + time.strftime('%d/%m %H:%M', time.localtime(acceso)))
        if t:
            dico('moduli muti che il binding ritenta senza fermarsi: ' + ', '.join('nodo %d dal %s' % x for x in sorted(t.items())))
            note.append('%d moduli muti ritentati senza fine: finisce solo con un riavvio di OpenHAB' % len(t))
    for r in avvisi(i):
        dico(r[:200])
    return ('da vedere', '; '.join(note)) if note else ('a posto', '')


# ── Installare e togliere ────────────────────────────────────

def karaf(i, comando):
    t = run(['docker', 'exec', '-i', i.container, '/openhab/runtime/bin/client', '-p', 'habopen'], comando + '\nlogout\n')[1]
    return re.sub(r'\x1b\[[0-9;?]*[a-zA-Z]|\r', '', t)


def in_openhab(i, comando, dati=None):
    """Nelle cartelle di OpenHAB si scrive da dentro il container, col suo utente: mai da root."""
    rc, t = run(['docker', 'exec', '-i', '-u', '9001:9001', i.container, 'sh', '-c', comando], dati)
    if rc:
        raise Fermo('errore', 'nel container: ' + t[:120])


def metti(i, nome, testo):
    in_openhab(i, 'cd /openhab/conf/automation/js && cat > .arfea.tmp && mv .arfea.tmp ' + nome, testo)


# OpenHAB può ricaricare la regola appena copiata, e il controllo già partito si perde (visto su un
# impianto): lo si richiede ogni minuto per tre minuti. Con un controllo in corso non fa niente.
PROVA_VIVA = """// temporaneo (Redmine #1231): fa fare subito un controllo alla regola
(function () {
  var LOG = Java.type('org.slf4j.LoggerFactory').getLogger('arfea.zwave_chiavetta'), n = 0, volte = 0;
  function via() {
    try { rules.runRule('zwave_controllo_chiavetta'); if (++volte < 4) setTimeout(via, 60000); }
    catch (e) { if (++n < 45) setTimeout(via, 2000); else LOG.warn('PROVA la regola non parte: ' + e); }
  }
  via();
})();
"""


def nuovo_nel_log(i, da):
    try:
        if os.path.getsize(i.log) < da:   # log ruotato
            da = 0
        with open(i.log, 'rb') as f:
            f.seek(da)
            return f.read().decode('utf8', 'replace')
    except OSError:
        return ''


def installa_regola(i):
    acceso = i.acceso_da()
    if acceso is None or time.time() - acceso < 16 * 60:
        raise Fermo('saltato', 'OpenHAB è appena partito: riprova fra un quarto d\'ora')
    if not i.controller:
        f = i.dati + '/arfea/riavvia-openhab'
        d = {'file': f, 'rm': shutil.which('rm'), 'docker': shutil.which('docker'), 'container': i.container}
        scrivi(RIAVVIO + '.service', RIAVVIO_SERVIZIO % d, 0o644)
        scrivi(RIAVVIO + '.path', RIAVVIO_PATH % d, 0o644)
        run(['systemctl', 'daemon-reload'])
        run(['systemctl', 'enable', '--now', 'arfea-riavvia-openhab.path'])
        dico('riavvio di OpenHAB fatto dall\'host: ' + run(['systemctl', 'is-active', 'arfea-riavvia-openhab.path'])[1])
    in_openhab(i, 'mkdir -p /openhab/userdata/arfea /openhab/conf/automation/js')
    da = os.path.getsize(i.log)
    karaf(i, 'log:set DEBUG arfea.zwave_chiavetta')
    esito = ''
    try:
        metti(i, REGOLA, FILE['regola'])
        metti(i, 't1231.js', PROVA_VIVA)
        dico('regola copiata, aspetto il primo controllo (di solito pochi secondi, al massimo 14 minuti)')
        fine = time.time() + 840
        while time.time() < fine and not esito:
            time.sleep(2)
            for r in nuovo_nel_log(i, da).splitlines():
                if 'zwave_chiavetta' in r and re.search(r'funziona,|non tocco niente|solo occupata|PROVA|nessuna risposta|nessun modulo|chiavetta è ', r):
                    esito = r.split(' - ', 1)[-1]
    finally:
        in_openhab(i, 'rm -f /openhab/conf/automation/js/t1231.js')
        karaf(i, 'log:set DEFAULT arfea.zwave_chiavetta')
    livello = [r for r in karaf(i, 'log:get').splitlines() if 'zwave_chiavetta' in r]
    dico('primo controllo: ' + (esito or 'nessuna notizia nel log'))
    if livello:
        dico('ATTENZIONE: livello di log rimasto: ' + livello[0].strip())
    if 'funziona' in esito:
        return 'installato', ''
    if 'nessun modulo' in esito:
        return 'installato', 'ora non c\'è nessun modulo a corrente acceso: finché è così il controllo non può dire niente'
    return 'da vedere', 'regola installata, ma il primo controllo dice: ' + (esito or 'niente')[:120]


def installa_script(i):
    scrivi(SBIN + '.prova', FILE['oh2'], 0o755)
    try:
        t = run(['env', 'LC_ALL=C', 'ARFEA_DURATA=300', 'python3', '-I', SBIN + '.prova', '--prova'], attesa=420)[1]
        for r in t.splitlines():
            dico(r)
        if 'ESITO: la chiavetta funziona' not in t:
            return 'saltato', 'non installato: ' + (t.splitlines() or ['nessuna risposta'])[-1][:120]
        os.replace(SBIN + '.prova', SBIN)
    finally:
        if os.path.exists(SBIN + '.prova'):
            os.remove(SBIN + '.prova')
    scrivi(UNITA + '.service', TIMER_SERVIZIO, 0o644)
    scrivi(UNITA + '.timer', TIMER, 0o644)
    run(['systemctl', 'daemon-reload'])
    # separati: su Debian 9 «enable --now» e «disable --now» non sempre fanno tutte e due le cose
    run(['systemctl', 'enable', 'arfea-zwave-chiavetta.timer'])
    run(['systemctl', 'start', 'arfea-zwave-chiavetta.timer'])
    t = [run(['systemctl', x, 'arfea-zwave-chiavetta.timer'])[1] for x in ('is-active', 'is-enabled')]
    dico('timer: ' + ', '.join(t))
    return ('installato', '') if t == ['active', 'enabled'] else ('errore', 'il timer non è partito')


def installa(i):
    dico(i.riga() + ', %d moduli Z-Wave' % i.moduli)
    i.serve()
    c, uguale = installata(i)
    if uguale and not RIFAI:
        return 'già a posto', 'è già quella del repo'
    cosa = 'la regola ' + REGOLA if i.docker else 'lo script ' + SBIN + ' col suo timer'
    if i.docker and not i.controller:
        cosa += ' e arfea-riavvia-openhab.path'
    if not APPLICA:
        return 'da fare', ('aggiorno ' if c else 'installo ') + cosa
    return installa_regola(i) if i.docker else installa_script(i)


def togli(i):
    dico(i.riga())
    if not installata(i)[0]:
        return 'già a posto', 'il controllo non c\'è'
    if not APPLICA:
        return 'da fare', 'tolgo ' + ('la regola' if i.docker else 'script e timer')
    if i.docker:
        if not i.container:
            raise Fermo('da vedere', 'il container di OpenHAB è fermo')
        in_openhab(i, 'rm -f /openhab/conf/automation/js/%s /openhab/userdata/arfea/zwave-chiavetta.json /openhab/userdata/arfea/riavvia-openhab' % REGOLA)
        unita, file = 'arfea-riavvia-openhab.path', [RIAVVIO + '.path', RIAVVIO + '.service']
    else:
        unita, file = 'arfea-zwave-chiavetta.timer', [UNITA + '.timer', UNITA + '.service', SBIN, '/var/lib/arfea-zwave-chiavetta/stato.json']
    if os.path.exists(file[0]):
        run(['systemctl', 'disable', unita])
        run(['systemctl', 'stop', unita])
    for f in file:
        if os.path.exists(f):
            os.remove(f)
    run(['systemctl', 'daemon-reload'])
    return 'tolto', ''


# ── Heal notturno ────────────────────────────────────────────

class Rest(object):
    """REST di OpenHAB. Su OpenHAB 4 e 5 vuole un token: se ne fa uno e a fine lavoro si toglie."""

    def __init__(self, i):
        self.i, self.token, self.utente = i, None, None

    def __enter__(self):
        if self.i.docker:
            u = re.findall(r'(?m)^\s*(\S+) \(.*administrator', karaf(self.i, 'openhab:users list'))
            if not u:
                raise Fermo('da vedere', 'nessun utente amministratore in OpenHAB')
            self.utente = u[0]
            m = re.search(r'oh\.arfeaheal\.[A-Za-z0-9]+', karaf(self.i, 'openhab:users addApiToken %s arfeaheal admin' % self.utente))
            if not m:
                raise Fermo('errore', 'OpenHAB non dà il token')
            self.token = m.group(0)
        return self

    def __exit__(self, *_):
        if self.token:
            karaf(self.i, 'openhab:users rmApiToken %s arfeaheal' % self.utente)
            if re.search(r'name=arfeaheal|^\s*arfeaheal', karaf(self.i, 'openhab:users listApiTokens %s' % self.utente), re.M):
                dico('ATTENZIONE: il token arfeaheal di %s non si è tolto' % self.utente)

    def __call__(self, metodo, percorso, corpo=None):
        r = urllib.request.Request('http://127.0.0.1:8080/rest/' + percorso, method=metodo,
                                   data=json.dumps(corpo).encode('utf8') if corpo is not None else None)
        r.add_header('Content-Type', 'application/json')
        if self.token:
            r.add_header('Authorization', 'Bearer ' + self.token)
        return urllib.request.urlopen(r, timeout=40).read().decode('utf8', 'replace')


def spegni_heal(i):
    if not os.path.isdir(COPIE):
        os.makedirs(COPIE, 0o700)
    copia = '%s/Thing-%s.json' % (COPIE, time.strftime('%Y%m%d-%H%M%S'))
    shutil.copy2(i.cose, copia)
    dico('copia dei thing in ' + copia)
    with Rest(i) as rest:
        prima = json.loads(rest('GET', 'things/' + i.ponte))['configuration']
        # OpenHAB 2 cambia solo il campo dato; il 4 e il 5 rifiutano la richiesta senza la porta
        rest('PUT', 'things/%s/config' % i.ponte, {'heal_time': -1, 'port': prima['port']} if i.docker else {'heal_time': -1})
        for _ in range(12):
            time.sleep(5)
            c = json.loads(rest('GET', 'things/' + i.ponte))
            if c['statusInfo']['status'] == 'ONLINE':
                break
        dopo = c['configuration']
        uguali = {k: v for k, v in prima.items() if k != 'heal_time'} == {k: v for k, v in dopo.items() if k != 'heal_time'}
        dico('heal_time %s -> %s, resto della configurazione %s, chiavetta %s' % (
            prima.get('heal_time'), dopo.get('heal_time'), 'uguale' if uguali else 'DIVERSO', c['statusInfo']['status']))
        if dopo.get('heal_time') != -1 or not uguali or c['statusInfo']['status'] != 'ONLINE':
            raise Fermo('errore', 'controllare la chiavetta in OpenHAB; la copia di prima è in ' + copia)


def riavvia(i):
    """In un'unità a parte: se la connessione cade il riavvio finisce lo stesso."""
    if not i.docker:
        c = 'systemctl restart openhab2'
    elif i.controller:
        k = re.search(r'(?m)^\s*api_key:\s*["\']?([^"\'\s]+)', leggi('/opt/docker_store/arfea-controller/config/arfea.yml'))
        f = os.open('/run/arfea-riavvio.curl', os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        os.write(f, ('header = "X-API-Key: %s"\n' % (k.group(1) if k else '')).encode('utf8'))
        os.close(f)
        c = 'curl -sf -m 600 -X POST -K /run/arfea-riavvio.curl http://127.0.0.1:8888/api/services/openhab/restart; r=$?; rm -f /run/arfea-riavvio.curl; exit $r'
    else:
        c = 'docker restart -t 120 ' + i.container
    rc, t = run(['systemd-run', '--unit=arfea-riavvio-%d' % time.time(), '/bin/sh', '-c', c])
    if rc:
        raise Fermo('errore', 'il riavvio non parte: ' + t[:120])


def heal(i):
    dico(i.riga() + ', %d moduli Z-Wave' % i.moduli)
    if i.ponte is None or not i.moduli:
        raise Fermo('non serve', 'nessun modulo col binding Z-Wave di OpenHAB')
    prima = i.acceso_da()
    if prima is None:
        raise Fermo('da vedere', 'OpenHAB è fermo')
    t = tentativi(prima)
    dico('heal notturno: ' + ('spento' if i.heal == -1 else 'acceso'))
    if t:
        dico('moduli muti che il binding ritenta senza fermarsi: ' + ', '.join('nodo %d dal %s' % x for x in sorted(t.items())))
    if i.heal != -1 and i.su_file:
        raise Fermo('da vedere', 'la chiavetta è definita in un file .things: heal_time=-1 si scrive lì')
    if i.heal == -1 and not t:
        return 'già a posto', ''
    if not APPLICA:
        return 'da fare', '; '.join((['spengo l\'heal'] if i.heal != -1 else []) +
                                   (['serve un riavvio di OpenHAB (--riavvia)'] if t else []))
    if i.heal != -1:
        spegni_heal(i)
    if not t:
        return 'fatto', 'heal spento, nessun riavvio necessario'
    if not RIAVVIA:
        return 'da vedere', 'heal spento; i %d tentativi già partiti finiscono solo riavviando OpenHAB (--riavvia)' % len(t)
    riavvia(i)
    dico('riavvio di OpenHAB in corso')
    fine = time.time() + 900
    while time.time() < fine:
        time.sleep(10)
        a = i.acceso_da()
        if a and a > prima + 30:
            try:
                urllib.request.urlopen('http://127.0.0.1:8080/rest/', timeout=20).read()
                return 'fatto', 'heal spento, OpenHAB riavviato alle ' + time.strftime('%H:%M', time.localtime(a))
            except (OSError, ValueError):
                pass
    return 'errore', 'dopo 15 minuti OpenHAB non risponde'


def main():
    sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding='utf8', errors='replace', line_buffering=True)
    # connessione caduta: si esce passando dai finally (regola di prova, livello del log, token)
    for s in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(s, lambda *_: sys.exit(1))
    try:
        e = {'stato': stato, 'installa': installa, 'togli': togli, 'heal': heal}[sys.argv[1]](Impianto())
    except Fermo as f:
        e = f.args
    except Exception as x:
        e = 'errore', '%s: %s' % (type(x).__name__, x)
    print('ESITO|%s|%s' % (e[0], ' '.join(str(e[1]).split())))


APPLICA, RIFAI, RIAVVIA = ['--' + x in sys.argv for x in ('applica', 'rifai', 'riavvia')]
main()
