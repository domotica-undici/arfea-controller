"""Interfacce dei servizi accessori raggiungibili solo dalla VPN (Redmine #769).

Le pagine web e le API di zwave-js-ui, del websocket di zwave-js, di
zigbee2mqtt, di node-red e di otbr non chiedono password: chi le raggiunge
comanda i dispositivi, legge le chiavi delle reti Z-Wave e Zigbee ed esegue
codice nel container (nodo exec di Node-RED, «driver function» di zwave-js-ui,
estensioni di zigbee2mqtt). Il controllo di sicurezza del 18/11/2026 (#763) le
ha trovate aperte a tutta la LAN. Dal controller 1.9.1 le loro porte si
raggiungono solo dalla VPN (interfacce tun/tap), dall'host e dai container;
dalla LAN no.

Come:
- catena ARFEA-LAN, saltata da DOCKER-USER: il traffico verso una porta
  pubblicata da Docker passa da FORWARD dopo il DNAT, e la porta che il client
  ha chiesto si legge con conntrack (--ctorigdstport);
- catena ARFEA-LAN-IN, saltata da INPUT: i servizi in rete host (otbr) e le
  porte che Docker serve col docker-proxy (IPv6 senza ip6tables di Docker);
- tutte e due in iptables e ip6tables. Le porte nuove si pubblicano solo in
  IPv4 (docker_manager._parse_ports): le regole IPv6 restano per i container
  creati prima, che ascoltano anche su [::].
Le due catene si riscrivono intere con ``iptables-restore -n`` (un colpo solo,
niente finestre aperte); i salti si controllano ogni minuto e si rimettono se
Docker, ufw o un reload del firewall li hanno tolti.

Le porte si chiudono con REJECT (il client riceve subito un reset). REJECT e'
un modulo del kernel (ipt_REJECT, ip6t_REJECT): un kernel aggiornato e non
ancora riavviato non ha piu' su disco i moduli di quello in uso, e se REJECT
non era gia' caricato non si carica piu' (Redmine #805, una ODROID-C4 accesa da
148 giorni). Allora per quella famiglia si usa DROP, che sta nel kernel: la
porta e' chiusa lo stesso, il client aspetta invece di avere un rifiuto.

Eccezioni:
- ``lan_access`` in arfea.yml, per servizio: true = aperto in LAN, false = solo
  VPN. Senza la chiave mosquitto resta aperto, come sugli impianti di
  prima (dispositivi MQTT in LAN), gli altri passano solo VPN; il
  template delle installazioni nuove chiude anche mosquitto;
- apertura temporanea dalla Web UI, con la chiave completa: scade da sola.

Mosquitto aperto in LAN senza password e' un rischio uguale (lo zigbee2mqtt e lo
zwave-js-ui si comandano anche via MQTT), ma sugli impianti in esercizio non si
tocca (in produzione si avvisa): la Web UI lo segnala, con i client LAN visti.
"""

from __future__ import annotations

import ipaddress
import json
import logging
import os
import re
import subprocess
import threading
import time
from pathlib import Path
from typing import Optional

logger = logging.getLogger(__name__)

CHAIN = "ARFEA-LAN"          # da DOCKER-USER: porte pubblicate (FORWARD dopo il DNAT)
CHAIN_IN = "ARFEA-LAN-IN"    # da INPUT: rete host e docker-proxy
# Da qui si passa sempre: host, VPN, container.
ALLOWED_IFACES = ("lo", "tun+", "tap+", "docker0", "br-+")
# Senza lan_access in arfea.yml restano aperti in LAN (impianti esistenti).
LAN_DEFAULT_OPEN = frozenset({"mosquitto"})
# Servizi in rete host: le porte stanno nelle variabili d'ambiente (otbr).
HOST_NET_PORT_ENV = ("OT_WEB_LISTEN_PORT", "OT_REST_LISTEN_PORT")
MAX_OPEN_MINUTES = 8 * 60
CHECK_SECONDS = 60
# Senza NET_ADMIN (controller ricreato col compose di prima) le regole passano
# da systemd-run sull'host: allora il controllo e' piu' raro, per non riempire
# il journal di unita' transitorie.
CHECK_SECONDS_FALLBACK = 30 * 60

_FAMILIES = ("iptables", "ip6tables")
_PERM_ERRORS = ("permission denied", "operation not permitted", "you must be root")
_TARGET_REJECT = "-j REJECT --reject-with tcp-reset"
_TARGET_DROP = "-j DROP"


def _error_text(res: subprocess.CompletedProcess) -> str:
    """Le righe utili dell'errore. iptables-restore chiude con «Try
    `iptables-restore -h' ...», che non dice niente: la causa e' nelle righe
    prima (Redmine #805)."""
    lines = [ln.strip() for ln in (res.stderr or res.stdout or "").splitlines()]
    lines = [ln for ln in lines if ln and not ln.startswith("Try `")]
    return " / ".join(lines)[-300:] if lines else f"codice {res.returncode}"


def _kernel_modules_missing() -> bool:
    """True se sull'host manca la cartella dei moduli del kernel in uso (kernel
    aggiornato e non riavviato). Il controller ha ``pid: host``: /proc/1/root
    e' la radice dell'host, e uname e' lo stesso kernel."""
    try:
        root = Path("/proc/1/root")
        if not (root / "lib").is_dir():
            return False
        return not (root / "lib" / "modules" / os.uname().release).is_dir()
    except OSError:
        return False


def parse_host_port(entry: str) -> Optional[int]:
    """Porta sull'host di un mapping ``host:container``, ``ip:host:container``
    (anche con ``/tcp``)."""
    s = str(entry).split("/", 1)[0]
    if s.startswith("["):                     # [::]:8090:8080
        s = s.split("]", 1)[1].lstrip(":")
    parts = s.split(":")
    if len(parts) == 2:
        hp = parts[0]
    elif len(parts) == 3:
        hp = parts[1]
    else:
        return None
    return int(hp) if hp.isdigit() and 0 < int(hp) < 65536 else None


def service_ports(svc) -> list[int]:
    """Porte con cui il servizio si raggiunge da fuori, ricavate da arfea.yml."""
    ports: set[int] = set()
    if (svc.network_mode or "") == "host":
        for key in HOST_NET_PORT_ENV:
            val = str((svc.environment or {}).get(key, "")).strip()
            if val.isdigit() and 0 < int(val) < 65536:
                ports.add(int(val))
    else:
        for entry in svc.ports or []:
            p = parse_host_port(entry)
            if p:
                ports.add(p)
    return sorted(ports)


def _run_host(cmd: list[str], stdin: Optional[str] = None, timeout: int = 30) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(["nsenter", "-t", "1", "-m", "-n", "--", *cmd],
                              input=stdin, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(cmd, 124, "", f"timeout dopo {timeout}s")
    except OSError as exc:
        return subprocess.CompletedProcess(cmd, 127, "", str(exc))


def _run_host_systemd(script: str, stdin: Optional[str], timeout: int = 60) -> subprocess.CompletedProcess:
    """Stesso comando, ma eseguito da systemd sull'host (root con tutte le
    capability): serve quando il controller non ha NET_ADMIN."""
    cmd = ["systemd-run", "--quiet", "--wait", "--pipe", "--collect",
           "--unit", f"arfea-lan-guard-{int(time.time())}", "/bin/sh", "-c", script]
    try:
        return subprocess.run(["nsenter", "-t", "1", "-m", "-u", "-i", "-n", "-p", "--", *cmd],
                              input=stdin, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(cmd, 124, "", f"timeout dopo {timeout}s")
    except OSError as exc:
        return subprocess.CompletedProcess(cmd, 127, "", str(exc))


def _is_perm_error(res: subprocess.CompletedProcess) -> bool:
    text = f"{res.stdout}\n{res.stderr}".lower()
    return res.returncode != 0 and any(e in text for e in _PERM_ERRORS)


class LanGuard:
    def __init__(self, config_manager, docker_manager=None):
        self.cfg = config_manager
        self.docker = docker_manager
        self._lock = threading.RLock()
        self._thread: Optional[threading.Thread] = None
        self._state_path = (Path(self.cfg.config.controller.data_path)
                            / "arfea-controller" / "lan-aperture.json")
        self._openings: dict[str, float] = self._load_openings()
        self._applied_text: dict[str, str] = {}
        self._fallback = False
        # Famiglie in cui REJECT non si carica: si chiude con DROP fino al
        # prossimo avvio del controller (Redmine #805).
        self._drop: set[str] = set()
        self.status: dict = {"applied": False, "mode": "", "error": "", "ipv6": "",
                             "drop": [], "note": "", "checked": 0.0, "last_apply": 0.0}

    # ---------------------------------------------------------------- politica

    def _load_openings(self) -> dict[str, float]:
        try:
            raw = json.loads(self._state_path.read_text())
            now = time.time()
            return {k: float(v) for k, v in raw.items() if float(v) > now}
        except (OSError, ValueError, AttributeError):
            return {}

    def _save_openings(self) -> None:
        try:
            self._state_path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self._state_path.with_suffix(".tmp")
            tmp.write_text(json.dumps(self._openings))
            tmp.replace(self._state_path)
        except OSError as exc:
            logger.warning("Aperture temporanee in LAN non salvate: %s", exc)

    def _expire(self) -> bool:
        now = time.time()
        gone = [k for k, v in self._openings.items() if v <= now]
        for k in gone:
            del self._openings[k]
            logger.info("Apertura temporanea in LAN di '%s' scaduta: di nuovo solo VPN", k)
        if gone:
            self._save_openings()
        return bool(gone)

    def _effective(self) -> dict[str, bool]:
        """Servizi accesi davvero, dipendenze comprese (mosquitto acceso da
        zwave-js-ui o zigbee2mqtt ha enabled: false in arfea.yml)."""
        try:
            return self.cfg.resolve_effective_enabled()
        except Exception:
            return {n: bool(s.enabled) for n, s in self.cfg.config.services.items()}

    def policy(self) -> list[dict]:
        """Per ogni servizio con porte: aperto in LAN o solo VPN, e perché."""
        out = []
        effective = self._effective()
        for name, svc in self.cfg.config.services.items():
            if svc.core:
                continue
            ports = service_ports(svc)
            if not ports:
                continue
            until = self._openings.get(name, 0.0)
            explicit = getattr(svc, "lan_access", None)
            if until > time.time():
                lan, reason = True, "aperto in LAN per un tempo limitato"
            elif explicit is True:
                lan, reason = True, "eccezione in arfea.yml (lan_access: true)"
            elif explicit is False:
                lan, reason = False, "solo VPN (lan_access: false)"
            elif name in LAN_DEFAULT_OPEN:
                lan, reason = True, "aperto in LAN come sugli impianti di prima"
            else:
                lan, reason = False, "solo VPN"
            out.append({"name": name, "ports": ports, "lan": lan, "reason": reason,
                        "lan_access": explicit, "enabled": bool(effective.get(name, svc.enabled)),
                        "open_until": until if until > time.time() else None,
                        "host_network": (svc.network_mode or "") == "host"})
        return out

    def closed_ports(self) -> list[int]:
        return sorted({p for item in self.policy() if not item["lan"] for p in item["ports"]})

    def rules_text(self, family: str = "iptables") -> str:
        """Contenuto per ``iptables-restore -n``: le due catene, intere."""
        ports = self.closed_ports()
        target = _TARGET_DROP if family in self._drop else _TARGET_REJECT
        lines = ["*filter", f":{CHAIN} - [0:0]", f":{CHAIN_IN} - [0:0]"]
        # In ARFEA-LAN-IN --syn al posto di conntrack (Redmine #792): si
        # rifiutano solo i tentativi di connessione nuova, quelle gia' aperte
        # continuano come con RELATED,ESTABLISHED. Non basta per il kernel 4.9
        # (vedi _apply_script): con iptables-nft prima della 1.8.10 anche
        # --dport e --syn sono match xt.
        lines.append(f"-A {CHAIN} -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN")
        for chain in (CHAIN, CHAIN_IN):
            for iface in ALLOWED_IFACES:
                lines.append(f"-A {chain} -i {iface} -j RETURN")
        for p in ports:
            lines.append(f"-A {CHAIN} -p tcp -m conntrack --ctstate NEW --ctorigdstport {p} {target}")
            lines.append(f"-A {CHAIN_IN} -p tcp --dport {p} --syn {target}")
        lines += [f"-A {CHAIN} -j RETURN", f"-A {CHAIN_IN} -j RETURN", "COMMIT", ""]
        return "\n".join(lines)

    # ---------------------------------------------------------------- firewall

    @staticmethod
    def _apply_script(family: str) -> str:
        # Il salto da INPUT si mette PRIMA delle regole, verso la catena vuota
        # (Redmine #805). Il kernel 4.9 delle ODROID-C4, con iptables su
        # nf_tables, controlla i match xt di una catena quando ci si salta da una
        # catena base (INPUT) e li rifiuta tutti: conntrack, tcp (--dport,
        # --syn), multiport. «RULE_INSERT failed (Invalid argument): rule in
        # chain INPUT», e le porte restavano aperte (provato su un impianto). Le
        # regole aggiunte dopo, in una catena non base, non le ricontrolla: e'
        # lo stesso ordine che segue Docker per le sue catene con conntrack.
        # I kernel nuovi controllano a ogni modifica e i match li accettano.
        # Poi le catene da stdin e il salto da DOCKER-USER, che non e' una
        # catena base. Senza DOCKER-USER (ip6tables di Docker spento) quel salto
        # non serve: le porte IPv6 passano dal docker-proxy, cioè da INPUT.
        # Per lo stesso motivo, col kernel 4.9 il salto FORWARD -> DOCKER-USER
        # che Docker toglie e rimette quando riparte non rientra se DOCKER-USER
        # porta gia' ad ARFEA-LAN (conntrack): allora le regole restano li' ma
        # nessun pacchetto ci passa. Se manca, si toglie il nostro salto, si
        # rimette quello di Docker in testa (dove lo mette Docker) e poi il nostro.
        return (
            f"if ! {family} -C INPUT -j {CHAIN_IN} 2>/dev/null; then\n"
            f"  {family} -N {CHAIN_IN} 2>/dev/null\n"
            f"  {family} -F {CHAIN_IN} && {family} -I INPUT 1 -j {CHAIN_IN} || exit 4\n"
            f"fi\n"
            f"{family}-restore -n || exit 2\n"
            f"if {family} -S DOCKER-USER >/dev/null 2>&1; then\n"
            f"  if ! {family} -C FORWARD -j DOCKER-USER 2>/dev/null; then\n"
            f"    while {family} -D DOCKER-USER -j {CHAIN} 2>/dev/null; do :; done\n"
            f"    {family} -I FORWARD 1 -j DOCKER-USER || exit 5\n"
            f"  fi\n"
            f"  {family} -C DOCKER-USER -j {CHAIN} 2>/dev/null || {family} -I DOCKER-USER 1 -j {CHAIN} || exit 3\n"
            f"fi\n"
        )

    def _exec(self, script: str, stdin: Optional[str] = None) -> subprocess.CompletedProcess:
        if not self._fallback:
            res = _run_host(["/bin/sh", "-c", script], stdin=stdin)
            if not _is_perm_error(res):
                return res
            self._fallback = True
            logger.warning("Il controller non ha NET_ADMIN: le regole del firewall passano da "
                           "systemd-run sull'host (va ricreato col docker-compose.yml nuovo)")
        return _run_host_systemd(script, stdin)

    def _apply_family(self, family: str) -> subprocess.CompletedProcess:
        text = self.rules_text(family)
        res = self._exec(self._apply_script(family), stdin=text)
        # Codice 2 = iptables-restore fallito. Se con REJECT fallisce e con DROP
        # (l'unica differenza) passa, il kernel non ha REJECT (Redmine #805).
        if res.returncode == 2 and family not in self._drop and self.closed_ports():
            self._drop.add(family)
            text = self.rules_text(family)
            res_drop = self._exec(self._apply_script(family), stdin=text)
            if res_drop.returncode != 0:
                self._drop.discard(family)
                return res
            logger.warning("Interfacce solo VPN: %s non accetta REJECT (%s): porte chiuse con DROP%s",
                           family, _error_text(res),
                           " (i moduli del kernel in uso non sono su disco: kernel aggiornato, "
                           "va riavviata la centralina)" if _kernel_modules_missing() else "")
            res = res_drop
        if res.returncode == 0:
            self._applied_text[family] = text
        return res

    def apply(self, why: str = "") -> bool:
        """Scrive le catene e i salti in tutte e due le famiglie."""
        with self._lock:
            self._expire()
            errors, v6 = [], ""
            for family in _FAMILIES:
                res = self._apply_family(family)
                if res.returncode == 0:
                    continue
                msg = _error_text(res)
                if family == "ip6tables" and ("can't initialize" in msg.lower()
                                              or "not supported" in msg.lower()
                                              or "no such file" in msg.lower()):
                    v6 = "IPv6 senza firewall sull'host: nessuna porta IPv6 da chiudere"
                    self._applied_text.pop(family, None)
                    continue
                errors.append(f"{family}: {msg}")
            drop = [f for f in _FAMILIES if f in self._drop and f in self._applied_text]
            note = ""
            if drop:
                note = ("REJECT non disponibile nel kernel (" + ", ".join(drop) + "): le porte "
                        "sono chiuse con DROP, chi prova dalla LAN aspetta invece di avere un rifiuto.")
                if _kernel_modules_missing():
                    note += (" I moduli del kernel in uso non sono su disco (kernel aggiornato "
                             "senza riavvio): dopo un riavvio torna REJECT.")
            self.status.update({
                "applied": not errors,
                "mode": "systemd-run" if self._fallback else "diretto",
                "error": "; ".join(errors),
                "ipv6": v6,
                "drop": drop,
                "note": note,
                "last_apply": time.time(),
            })
            closed = self.closed_ports()
            if errors:
                logger.error("Interfacce solo VPN: regole non applicate (%s)%s",
                             "; ".join(errors), f" [{why}]" if why else "")
            else:
                logger.info("Interfacce solo VPN: porte chiuse alla LAN %s%s",
                            closed or "nessuna", f" [{why}]" if why else "")
            return not errors

    def _check_script(self) -> str:
        parts = []
        for family in _FAMILIES:
            parts.append(
                f"printf '{family} '; "
                f"if {family} -S DOCKER-USER >/dev/null 2>&1; then "
                f"{family} -C DOCKER-USER -j {CHAIN} >/dev/null 2>&1 && printf 'du=1 ' || printf 'du=0 '; "
                f"{family} -C FORWARD -j DOCKER-USER >/dev/null 2>&1 && printf 'fw=1 ' || printf 'fw=0 '; "
                f"else printf 'du=- fw=- '; fi; "
                f"{family} -C INPUT -j {CHAIN_IN} >/dev/null 2>&1 && printf 'in=1 ' || printf 'in=0 '; "
                f"printf 'n=%s ' $({family} -S {CHAIN} 2>/dev/null | wc -l); "
                f"printf 'nin=%s\\n' $({family} -S {CHAIN_IN} 2>/dev/null | wc -l)"
            )
        return "; ".join(parts)

    def check(self) -> bool:
        """Rimette le regole se mancano, se sono cambiate o se un'apertura e'
        scaduta. True se ha dovuto riapplicarle."""
        with self._lock:
            reason = "aperture scadute" if self._expire() else ""
            text = self.rules_text()
            if not self._applied_text:
                # Dopo un errore si riprova ogni 10 minuti, non a ogni giro.
                if (not reason and self.status.get("error")
                        and time.time() - self.status.get("last_apply", 0) < 600):
                    return False
                reason = reason or "mai applicate"
            elif any(t != self.rules_text(f) for f, t in self._applied_text.items()):
                reason = reason or "politica cambiata"
            if not reason:
                res = self._exec(self._check_script())
                self.status["checked"] = time.time()
                if res.returncode != 0:
                    reason = f"controllo fallito ({(res.stderr or '').strip()[:80]})"
                else:
                    # righe di `-S catena`: la -N e una per ogni -A
                    expect_n = str(1 + text.count(f"-A {CHAIN} "))
                    expect_nin = str(1 + text.count(f"-A {CHAIN_IN} "))
                    for line in res.stdout.splitlines():
                        words = line.split()
                        if not words or words[0] not in self._applied_text:
                            continue          # famiglia mai scritta (IPv6 senza firewall)
                        f = dict(w.split("=", 1) for w in words[1:] if "=" in w)
                        if f.get("du") == "0" or f.get("in") == "0":
                            reason = reason or f"{words[0]}: salto mancante"
                        elif f.get("fw") == "0":
                            reason = reason or f"{words[0]}: salto FORWARD -> DOCKER-USER di Docker mancante"
                        elif f.get("n") != expect_n or f.get("nin") != expect_nin:
                            reason = reason or f"{words[0]}: catene diverse dall'atteso"
            if reason:
                self.apply(reason)
                return True
            return False

    # ---------------------------------------------------------------- aperture

    def open_temporarily(self, name: str, minutes: int) -> float:
        if name not in self.cfg.config.services:
            raise KeyError(name)
        minutes = max(1, min(int(minutes), MAX_OPEN_MINUTES))
        with self._lock:
            self._openings[name] = time.time() + minutes * 60
            self._save_openings()
            logger.warning("Interfaccia di '%s' aperta in LAN per %d minuti", name, minutes)
            self.apply(f"apertura temporanea di {name}")
            return self._openings[name]

    def close(self, name: str) -> None:
        with self._lock:
            if self._openings.pop(name, None) is not None:
                self._save_openings()
                logger.info("Interfaccia di '%s' di nuovo solo VPN", name)
            self.apply(f"chiusura di {name}")

    # ---------------------------------------------------------------- mosquitto

    def mqtt_exposure(self) -> dict:
        """Mosquitto: aperto in LAN? senza password? quali client LAN si sono visti
        nelle ultime 24 ore (dal log del container)."""
        svc = self.cfg.config.services.get("mosquitto")
        if svc is None:
            return {"present": False}
        item = next((p for p in self.policy() if p["name"] == "mosquitto"), None)
        conf = Path(self.cfg.config.controller.data_path) / "mosquitto" / "config" / "mosquitto.conf"
        anonymous: Optional[bool] = None
        try:
            text = conf.read_text(errors="replace")
            active = [ln.split("#", 1)[0].strip() for ln in text.splitlines()]
            active = [ln for ln in active if ln]
            if any(re.match(r"allow_anonymous\s+true\b", ln) for ln in active):
                anonymous = True
            elif any(re.match(r"(password_file|plugin|auth_plugin)\s", ln) for ln in active):
                anonymous = False
            elif any(ln.startswith("include_dir") for ln in active):
                anonymous = None          # dipende dai file inclusi
            else:
                anonymous = False         # mosquitto 2: senza allow_anonymous, niente anonimi
        except OSError:
            anonymous = None
        enabled = bool(self._effective().get("mosquitto", svc.enabled))
        return {
            "present": True,
            "enabled": enabled,
            "lan": bool(item and item["lan"]),
            "ports": item["ports"] if item else [],
            "anonymous": anonymous,
            "lan_clients": self._mqtt_lan_clients() if enabled else [],
        }

    def _docker_subnets(self) -> list:
        nets = []
        try:
            for n in self.docker.client.networks.list():
                for c in (n.attrs.get("IPAM") or {}).get("Config") or []:
                    try:
                        nets.append(ipaddress.ip_network(c.get("Subnet", ""), strict=False))
                    except ValueError:
                        pass
        except Exception:
            pass
        return nets

    def _mqtt_lan_clients(self) -> list[dict]:
        if self.docker is None:
            return []
        try:
            c = self.docker.client.containers.get(self.cfg.config.services["mosquitto"].container_name)
            raw = c.logs(since=int(time.time()) - 86400, tail=20000).decode(errors="replace")
        except Exception:
            return []
        docker_nets = self._docker_subnets()
        seen: dict[str, dict] = {}
        pat = re.compile(r"^(\d+):\s+New client connected from \[?([0-9a-fA-F.:]+?)\]?:(\d+) as (\S+)")
        for line in raw.splitlines():
            m = pat.match(line.strip())
            if not m:
                continue
            ts, ip, _port, client = m.groups()
            try:
                addr = ipaddress.ip_address(ip)
            except ValueError:
                continue
            if addr.is_loopback or any(addr in n for n in docker_nets):
                continue
            seen[ip] = {"ip": ip, "client": client, "last": int(ts)}
        return sorted(seen.values(), key=lambda x: -x["last"])

    # ---------------------------------------------------------------- ciclo

    def snapshot(self) -> dict:
        with self._lock:
            return {**self.status, "services": self.policy(), "max_open_minutes": MAX_OPEN_MINUTES}

    def start(self) -> None:
        if self._thread and self._thread.is_alive():
            return

        def loop():
            while True:
                try:
                    self.check()
                except Exception as exc:          # il ciclo non deve morire
                    logger.warning("Interfacce solo VPN: controllo fallito: %s", exc)
                time.sleep(CHECK_SECONDS_FALLBACK if self._fallback else CHECK_SECONDS)

        self._thread = threading.Thread(target=loop, name="lan-guard", daemon=True)
        self._thread.start()
