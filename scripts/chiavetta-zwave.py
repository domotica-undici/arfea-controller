#!/usr/bin/env python3
"""Controllo della chiavetta Z-Wave e heal notturno, dal PC, per la flotta (Redmine #1231, #1234).

  python3 scripts/chiavetta-zwave.py stato    <bersagli>
  python3 scripts/chiavetta-zwave.py installa <bersagli> [--rifai] [--apply]
  python3 scripts/chiavetta-zwave.py togli    <bersagli> [--apply]
  python3 scripts/chiavetta-zwave.py heal     <bersagli> [--riavvia] [--apply]

bersagli: --centralina <nome> (anche più volte), --tutte (inventario di arfea-manager),
--host <alias di ~/.ssh/config> (anche più volte).

Vale solo per gli impianti col binding Z-Wave di OpenHAB: dove c'è zwave-js-ui dice «non serve».

stato     sola lettura: controllo installato e uguale a quello del repo, heal acceso o spento,
          moduli muti che il binding ritenta senza fermarsi, ultimi avvisi.
installa  mette il controllo ogni 30 minuti. OpenHAB 4 e 5 in docker: la regola
          zwave_chiavetta.js (senza controller anche arfea-riavvia-openhab.path sull'host, che fa
          il riavvio al posto suo). OpenHAB 2 nativo: script e timer arfea-zwave-chiavetta. Fa
          subito un controllo vero; su OpenHAB 2, se nessun modulo risponde, non installa.
          Dove c'è già quello del repo non tocca niente (--rifai: lo rimette).
togli     toglie il controllo.
heal      spegne l'heal notturno del binding (heal_time=-1). L'heal ritenta per sempre i moduli
          che non rispondono e intanto tiene occupata la chiavetta. I tentativi già partiti
          finiscono solo riavviando OpenHAB: lo fa --riavvia, e solo dove ce ne sono.

Senza --apply è sempre una prova a vuoto. I file che vanno sulla centralina stanno in
scripts/chiavetta-zwave/: host.py fa il lavoro sul posto e non resta sulla centralina.

Altre opzioni: --inventario FILE, --ssh-config FILE (per le prove), --insieme N (centraline alla
volta, default 12).
"""
import argparse
import base64
import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path

QUI = Path(__file__).resolve().parent / 'chiavetta-zwave'
INVENTARIO = Path(__file__).resolve().parents[2] / 'arfea-manager' / 'hosts.json'
SSH = ['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15', '-o', 'ServerAliveInterval=15',
       '-o', 'ServerAliveCountMax=4', '-o', 'StrictHostKeyChecking=accept-new', '-o', 'LogLevel=ERROR']
MALE = ('errore', 'non raggiungibile')


def argomenti():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('azione', choices=('stato', 'installa', 'togli', 'heal'))
    p.add_argument('--centralina', action='append', default=[], metavar='NOME')
    p.add_argument('--host', action='append', default=[], metavar='ALIAS')
    p.add_argument('--tutte', action='store_true')
    p.add_argument('--apply', action='store_true')
    p.add_argument('--rifai', action='store_true')
    p.add_argument('--riavvia', action='store_true')
    p.add_argument('--inventario', type=Path, default=INVENTARIO)
    p.add_argument('--ssh-config')
    p.add_argument('--insieme', type=int, default=12)
    a = p.parse_args()
    if not (a.centralina or a.host or a.tutte):
        p.error('serve --centralina, --host o --tutte')
    if a.azione == 'stato' and a.apply:
        p.error('stato è solo lettura: niente --apply')
    if a.rifai and a.azione != 'installa':
        p.error('--rifai vale solo per installa')
    if a.riavvia and a.azione != 'heal':
        p.error('--riavvia vale solo per heal')
    return a


def bersagli(a):
    """[(nome, pezzi del comando ssh)] e nomi che non ci sono nell'inventario"""
    fuori = [(h, [h]) for h in a.host]
    if not (a.centralina or a.tutte):
        return fuori, []
    inv = json.loads(a.inventario.read_text(encoding='utf8'))
    inv = inv.get('hosts', inv) if isinstance(inv, dict) else inv
    inv = list(inv.values()) if isinstance(inv, dict) else inv
    trovati = set()
    for h in inv:
        nomi = {h.get('name'), h.get('id')} - {None, ''}
        if not a.tutte and not nomi & set(a.centralina):
            continue
        trovati |= nomi
        pezzi = []
        if h.get('identity_file'):
            pezzi += ['-i', os.path.expanduser(h['identity_file']), '-o', 'IdentitiesOnly=yes',
                      '-o', 'PubkeyAuthentication=yes']   # ~/.ssh/config può averla spenta per gli indirizzi senza alias
        if h.get('port'):
            pezzi += ['-p', str(h['port'])]
        fuori.append((h.get('name') or h['id'], pezzi + ['%s@%s' % (h.get('user') or 'openhab', h.get('ip') or '')]))
    return fuori, [c for c in a.centralina if c not in trovati]


def corpo():
    """Un programma solo per python3, tutto ASCII: la lingua della centralina non conta."""
    file = {'regola': (QUI / 'zwave_chiavetta.js').read_text(encoding='utf8'),
            'oh2': (QUI / 'arfea-zwave-chiavetta.py').read_text(encoding='utf8')}
    host = base64.b64encode((QUI / 'host.py').read_bytes()).decode()
    return 'import base64, json\nFILE = json.loads(%r)\nexec(compile(base64.b64decode(%r).decode("utf8"), "host.py", "exec"))\n' % (
        json.dumps(file), host)


def lancia(a, programma, nome, pezzi):
    opzioni = ' '.join([a.azione] + ['--' + x for x, si in (('applica', a.apply), ('rifai', a.rifai), ('riavvia', a.riavvia)) if si])
    comando = 'if [ "$(id -u)" = 0 ]; then exec python3 -I - %s; else exec sudo -n python3 -I - %s; fi' % (opzioni, opzioni)
    ssh = SSH + (['-F', a.ssh_config] if a.ssh_config else [])
    try:
        r = subprocess.run(ssh + pezzi + [comando], input=programma, capture_output=True, text=True, errors='replace', timeout=2400)
    except subprocess.TimeoutExpired:
        return nome, '', 'errore', 'tempo scaduto (40 minuti)'
    righe = r.stdout.splitlines()
    esito = [x for x in righe if x.startswith('ESITO|')]
    testo = '\n'.join(x for x in righe if not x.startswith('ESITO|'))
    if esito:
        _, stato, nota = esito[-1].split('|', 2)
        return nome, testo, stato, nota
    errori = [x for x in r.stderr.splitlines() if x and not x.startswith('**')]
    nota = (errori or ['nessuna risposta'])[-1][:120]
    return nome, testo, 'non raggiungibile' if r.returncode == 255 and not righe else 'errore', nota


def main():
    a = argomenti()
    lista, assenti = bersagli(a)
    for c in assenti:
        print('%s: non c\'è nell\'inventario (per un alias di ~/.ssh/config: --host)' % c)
    if a.azione != 'stato':
        print('APPLY' if a.apply else 'PROVA A VUOTO: non cambio niente (--apply per farlo)', flush=True)
    programma, esiti = corpo(), []
    with ThreadPoolExecutor(max(1, a.insieme)) as ex:
        for f in as_completed([ex.submit(lancia, a, programma, n, p) for n, p in lista]):
            nome, testo, stato, nota = f.result()
            esiti.append((nome, stato, nota))
            print('\n== %s\n%s   -> %s%s' % (nome, testo + '\n' if testo else '', stato, ': ' + nota if nota else ''), flush=True)
    if len(esiti) > 1:
        print('\nRIEPILOGO')
        for nome, stato, nota in sorted(esiti, key=lambda e: (e[1], e[0].lower())):
            print('  %-32s %-18s %s' % (nome, stato, nota))
    return 1 if assenti or not esiti or any(e[1] in MALE for e in esiti) else 0


if __name__ == '__main__':
    sys.exit(main())
