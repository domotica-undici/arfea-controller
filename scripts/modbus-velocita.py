#!/usr/bin/env python3
"""Convertitore USB-RS485 con l'orologio impreciso: misura la velocità vera e la corregge.

Certi convertitori economici (visto su un CH340, 1a86:7523) hanno l'orologio fuori di qualche
punto percentuale: a 9600 si lavora sul bordo, ogni tanto si perde un bit e OpenHAB scrive errori
Modbus su tutti gli apparecchi (Redmine #1355). OpenHAB accetta solo le velocità standard, quindi
la correzione la fa un piccolo servizio sull'host. Il rimedio definitivo resta cambiare il
convertitore.

Gira sulla centralina, da root:
  modbus-velocita.py misura --slave 1,2,3,4      prova le letture a velocità vicine (sola lettura)
  modbus-velocita.py installa --corretta 9900    installa e avvia il servizio
  modbus-velocita.py stato                       servizio e velocità della porta
  modbus-velocita.py togli                       toglie il servizio

Per la misura la porta deve essere libera: prima si disabilitano in OpenHAB i bridge modbus:serial
(Main UI, Things, pulsante di pausa) e si ferma il servizio, se c'è.
"""
import argparse
import collections
import fcntl
import os
import random
import select
import shutil
import struct
import subprocess
import sys
import time

PORTA = "/dev/serial/by-id/usb-1a86_USB_Serial-if00-port0"
NOME = "arfea-modbus-velocita"
SCRIPT = "/usr/local/sbin/%s.py" % NOME
UNITA = "/etc/systemd/system/%s.service" % NOME
TCGETS2, TCSETS2, TCFLSH, FMT = 0x802C542A, 0x402C542B, 0x540B, "4IB19B2I"
CBAUD, BOTHER = 0o010017, 0o010000
CS8, CSTOPB, CREAD, PARENB, PARODD, CLOCAL = 0o60, 0o100, 0o200, 0o400, 0o1000, 0o4000

TESTO_UNITA = """[Unit]
Description=ARFEA: velocità corretta del convertitore Modbus USB (Redmine #1355)

[Service]
ExecStart=/usr/bin/python3 -I {script} servizio --baud {baud} --corretta {corretta} --porta {porta} --modello {modello}
Restart=always
RestartSec=10
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateNetwork=yes
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
"""


def modello(porta):
    """idVendor:idProduct del convertitore dietro la porta, o None."""
    d = os.path.realpath("/sys/class/tty/%s/device" % os.path.basename(os.path.realpath(porta)))
    while d != "/":
        try:
            return ":".join(open(os.path.join(d, f)).read().strip() for f in ("idVendor", "idProduct"))
        except OSError:
            d = os.path.dirname(d)
    return None


def leggi_termios(fd):
    return list(struct.unpack(FMT, fcntl.ioctl(fd, TCGETS2, bytes(struct.calcsize(FMT)))))


def apri(porta):
    return os.open(porta, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)


def chi_usa(porta):
    """I processi che hanno la porta aperta, anche dentro i container (stesso numero di device)."""
    vero, trovati = os.stat(porta).st_rdev, []
    for p in os.listdir("/proc"):
        if not p.isdigit() or int(p) == os.getpid():
            continue
        try:
            for f in os.listdir("/proc/%s/fd" % p):
                percorso = "/proc/%s/fd/%s" % (p, f)
                if os.readlink(percorso).startswith("/dev/tty") and os.stat(percorso).st_rdev == vero:
                    trovati.append("%s (%s)" % (p, open("/proc/%s/comm" % p).read().strip()))
                    break
        except OSError:
            pass
    return trovati


# --- servizio -------------------------------------------------------------------------------

def correggi(fd, baud, corretta):
    t = leggi_termios(fd)
    if t[-1] != baud:
        return False
    t[2] = (t[2] & ~(CBAUD | CBAUD << 16)) | BOTHER
    t[-2] = t[-1] = corretta
    fcntl.ioctl(fd, TCSETS2, struct.pack(FMT, *t))
    return True


def servizio(a):
    """Guarda ogni secondo la velocità della porta: se è quella standard mette quella corretta.
    Non legge e non scrive dati. Con un convertitore di un altro modello non fa niente."""
    volte, detto = 0, None
    while True:
        try:
            if not os.path.exists(a.porta) or modello(a.porta) != a.modello:
                time.sleep(10)
                continue
            fd = apri(a.porta)
        except OSError:
            time.sleep(10)
            continue
        try:
            p = select.poll()
            p.register(fd, 0)           # solo la fine del collegamento
            while not p.poll(1000):
                if correggi(fd, a.baud, a.corretta):
                    volte += 1
                    if detto is None or time.monotonic() - detto > 3600:
                        print("porta da %d a %d (volte dall'avvio: %d)" % (a.baud, a.corretta, volte), flush=True)
                        detto = time.monotonic()
        except OSError as e:
            print("porta persa: %s" % e, flush=True)
        finally:
            os.close(fd)                # subito, se no il convertitore ricollegato cambia nome
        time.sleep(2)


# --- misura ---------------------------------------------------------------------------------

def crc(b):
    c = 0xFFFF
    for x in b:
        c ^= x
        for _ in range(8):
            c = (c >> 1) ^ 0xA001 if c & 1 else c >> 1
    return bytes((c & 255, c >> 8))


def imposta(fd, baud, parita, stop):
    c = BOTHER | CS8 | CREAD | CLOCAL
    c |= {"N": 0, "E": PARENB, "O": PARENB | PARODD}[parita] | (CSTOPB if stop == 2 else 0)
    fcntl.ioctl(fd, TCSETS2, struct.pack(FMT, 0, 0, c, 0, 0, *([0] * 19), baud, baud))
    time.sleep(0.15)
    fcntl.ioctl(fd, TCFLSH, 2)


def leggi(fd, slave, inizio, quanti):
    """Una lettura (funzione 3). Vero se la risposta è giusta fino all'ultimo byte."""
    q = struct.pack(">BBHH", slave, 3, inizio, quanti)
    q += crc(q)
    fcntl.ioctl(fd, TCFLSH, 0)
    os.write(fd, q)
    d, fine = b"", time.monotonic() + 1
    while time.monotonic() < fine:
        if not select.select([fd], [], [], 0.03 if d else 0.4)[0]:
            break
        d += os.read(fd, 256)
    return len(d) == 5 + 2 * quanti and d[:3] == bytes((slave, 3, 2 * quanti)) and crc(d[:-2]) == d[-2:]


def misura(a):
    usata = chi_usa(a.porta)
    if usata:
        sys.exit("La porta è in uso da: %s.\nPrima si disabilitano i bridge modbus:serial in OpenHAB e, se c'è,"
                 "\nsi ferma il servizio: sudo systemctl stop %s" % (", ".join(usata), NOME))
    slave = [int(x) for x in a.slave.split(",")]
    inizio, quanti = (int(x) for x in a.registri.split(":"))
    velocita = [round(a.baud * (1 + k * 0.0065)) for k in range(-14, 15)]
    fatte, giuste, scartate = collections.Counter(), collections.Counter(), set()
    print("Sola lettura: slave %s, %d registri dal %d. Due o tre minuti." % (a.slave, quanti, inizio), flush=True)
    fd = apri(a.porta)
    prima = leggi_termios(fd)
    try:
        for giro in range(a.giri):
            for v in random.sample(velocita, len(velocita)):    # ordine a caso: il tempo non falsa il confronto
                if v in scartate:
                    continue
                imposta(fd, v, a.parita, a.stop)
                leggi(fd, slave[0], inizio, quanti)             # la prima dopo il cambio può andare persa
                for s in slave * 2:
                    time.sleep(0.035)
                    fatte[v] += 1
                    giuste[v] += leggi(fd, s, inizio, quanti)
                if giro and not giuste[v]:
                    scartate.add(v)
    finally:
        fcntl.ioctl(fd, TCSETS2, struct.pack(FMT, *prima))
        os.close(fd)
    for v in velocita:
        print("%7d  %5.1f%%  %d/%d%s" % (v, 100 * giuste[v] / fatte[v], giuste[v], fatte[v],
                                         "   <- velocità di OpenHAB" if v == a.baud else ""))
    # il tratto più lungo di velocità senza nemmeno un errore
    tratti, ora = [], []
    for v in velocita:
        if giuste[v] == fatte[v]:
            ora.append(v)
        else:
            tratti, ora = tratti + [ora], []
    tratto = max(tratti + [ora], key=len)
    if not tratto:
        print("Nessuna velocità senza errori: il guasto non è (solo) l'orologio del convertitore.")
    elif tratto[0] in velocita[:1] or tratto[-1] in velocita[-1:]:
        print("Il tratto buono esce dalla misura: centro non affidabile (%d-%d)." % (tratto[0], tratto[-1]))
    else:
        centro = round((tratto[0] + tratto[-1]) / 2, -1)
        print("Senza errori da %d a %d, centro %d." % (tratto[0], tratto[-1], centro))
        if min(a.baud - tratto[0], tratto[-1] - a.baud) >= a.baud * 0.012:
            print("%d sta bene dentro il tratto: la velocità non è il problema." % a.baud)
        else:
            print("%d è sul bordo o fuori: installa --baud %d --corretta %d" % (a.baud, a.baud, centro))


# --- installazione --------------------------------------------------------------------------

def installa(a):
    m = modello(a.porta)
    if not m:
        sys.exit("Convertitore non trovato: %s" % a.porta)
    if not a.corretta or abs(a.corretta / a.baud - 1) > 0.08:
        sys.exit("Serve --corretta, la velocità trovata da «misura» (al massimo l'8%% da %d)." % a.baud)
    if os.path.realpath(__file__) != SCRIPT:
        shutil.copyfile(os.path.realpath(__file__), SCRIPT)
    os.chmod(SCRIPT, 0o755)
    with open(UNITA, "w") as f:
        f.write(TESTO_UNITA.format(script=SCRIPT, baud=a.baud, corretta=a.corretta, porta=a.porta, modello=m))
    for c in (["daemon-reload"], ["enable", NOME], ["restart", NOME]):
        subprocess.run(["systemctl", "--quiet"] + c, check=True)
    time.sleep(3)
    stato(a)


def stato(a):
    s = subprocess.run(["systemctl", "is-active", NOME], stdout=subprocess.PIPE, universal_newlines=True).stdout.strip()
    print("servizio:", s if os.path.exists(UNITA) else "non installato")
    if not os.path.exists(a.porta):
        sys.exit("porta: non c'è (%s)" % a.porta)
    fd = apri(a.porta)
    print("porta: %s, %d baud, modello %s, in uso da %s" % (
        os.path.realpath(a.porta), leggi_termios(fd)[-1], modello(a.porta), ", ".join(chi_usa(a.porta)) or "nessuno"))
    os.close(fd)


def togli(a):
    subprocess.run(["systemctl", "--quiet", "disable", "--now", NOME], check=False)
    for f in (UNITA, SCRIPT):
        if os.path.exists(f):
            os.unlink(f)
    subprocess.run(["systemctl", "daemon-reload"], check=True)
    print("Tolto. OpenHAB rimette la sua velocità quando riapre la porta (al più tardi al riavvio).")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("azione", choices=["misura", "installa", "stato", "togli", "servizio"])
    p.add_argument("--porta", default=PORTA, help="di serie il CH340, per by-id")
    p.add_argument("--baud", type=int, default=9600, help="la velocità scritta in OpenHAB")
    p.add_argument("--corretta", type=int, help="la velocità trovata da «misura»")
    p.add_argument("--slave", default="1", help="indirizzi Modbus da leggere, separati da virgola")
    p.add_argument("--registri", default="0:6", help="primo registro e quanti (holding), per esempio 0:6")
    p.add_argument("--parita", choices=["N", "E", "O"], default="N")
    p.add_argument("--stop", type=int, choices=[1, 2], default=1)
    p.add_argument("--giri", type=int, default=6)
    p.add_argument("--modello", help=argparse.SUPPRESS)
    a = p.parse_args()
    if os.geteuid():
        sys.exit("Va lanciato da root: sudo python3 %s ..." % sys.argv[0])
    globals()[a.azione](a)


if __name__ == "__main__":
    main()
