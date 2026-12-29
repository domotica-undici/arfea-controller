"""Schede wifi della centralina: a cosa servono, e il ripristino di quella che la
tiene in rete (Redmine #1352).

Una scheda wifi puo' avere due mestieri opposti, e il controller deve saperlo
prima di toccarla:

  client  collega la centralina al router di casa. Spesso e' la sua unica strada
          (VPN compresa): se la rete cade e non torna, si ripristina da qui.
          La gestisce NetworkManager ("nm"), systemd-networkd con netplan
          ("networkd"), wpa_supplicant@ ("wpa") o altro ("other");
  ap      fa da access point per altri dispositivi (hostapd, create_ap, un
          profilo di NetworkManager fatto a mano). La centralina e' in LAN col
          cavo: la scheda non si tocca mai, e l'access point di emergenza non
          parte nemmeno se il cavo si stacca;
  free    non serve a nessuno dei due: e' a disposizione dell'access point di
          emergenza.

Il mestiere si legge dalla CONFIGURAZIONE, non da come sta la scheda in quel
momento. Fino al 1.9.15 un wifi di netplan si riconosceva solo mentre aveva un
indirizzo: proprio quando lo perdeva, il controller lo credeva libero.

Ripristino di una scheda client (WifiGuard). Il caso che l'ha fatto nascere: una
chiavetta si e' ricollegata al router ma non ha piu' ricevuto un indirizzo, per
35 minuti, finche' qualcuno non ha tolto la corrente (Redmine #1347).
  1. senza indirizzo da STEP1_AFTER, o col router muto da NO_GW_AFTER: si rifa'
     il collegamento;
  2. se dopo STEP2_AFTER non e' tornata: si fa ripartire la scheda (solo USB). La
     prima volta solo la parte wifi, dalla seconda tutta la chiavetta;
  3. poi si ripete tutto, sempre piu' di rado (WAITS).
Se la rete non si vede proprio (router spento, centralina spostata) non si tocca
niente: non e' un guasto della scheda. Se la scheda non vede nessuna rete, la si
fa ripartire dopo DEAF_AFTER. La centralina non si riavvia mai da sola.
"""
from __future__ import annotations

import logging
import os
import re
import subprocess
import threading
import time
from dataclasses import dataclass, field
from typing import Optional

from . import heal

logger = logging.getLogger(__name__)

AP_CON = "arfea-ap"          # access point di emergenza (vedi host_network.py)
WIFI_CON = "arfea-wifi"

STEP1_AFTER = 180            # senza collegamento o senza indirizzo: si rifa' il collegamento
NO_GW_AFTER = 600            # indirizzo si', router muto: puo' essere lui che riparte
STEP2_AFTER = 180            # dopo il collegamento rifatto: riparte la scheda
DEAF_AFTER = 900             # la scheda non vede nessuna rete
MISSING_AFTER = 120          # la scheda e' sparita dal sistema
WAITS = (1800, 3600, 7200, 14400, 21600)   # fra un giro e il successivo
CALM_AFTER = 3600            # in rete da un'ora: le attese fra due ripartenze tornano corte
SETTLE = 120                 # dopo una ripartenza, tempo per rientrare in rete
CHECK_SECONDS = 60           # ogni quanto si prova il router quando tutto va bene
ROLE_SECONDS = 60            # quanto vale il mestiere letto dalla configurazione

RESET_UNIT = "arfea-wifi-reset"
_ROOT = "/proc/1/root"       # file dell'host (il container ha pid: host)


def _host(cmd: list[str], timeout: int = 30) -> subprocess.CompletedProcess:
    """Esegue cmd con i binari e la rete dell'host (mount + network namespace)."""
    try:
        return subprocess.run(
            ["nsenter", "-t", "1", "-m", "-n", "--", *cmd],
            capture_output=True, text=True, errors="replace", timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(cmd, 124, "", f"timeout dopo {timeout}s")


def _read(path: str) -> str:
    """File dell'host; vuoto se non c'e'."""
    try:
        with open(_ROOT + path, errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def _exists(path: str) -> bool:
    return os.path.lexists(_ROOT + path)


# ---------------------------------------------------------------------------
# Schede e mestieri
# ---------------------------------------------------------------------------

@dataclass
class WifiCard:
    device: str
    role: str = "free"                  # client | ap | free
    manager: str = ""                   # nm | networkd | wpa | hostapd | create_ap | other
    networks: list[dict] = field(default_factory=list)   # [{"ssid", "hidden", "name"}]

    @property
    def external(self) -> bool:
        """In uso, ma non di NetworkManager (o access point di altri): il
        controller non la usa ne' per l'access point ne' per collegarsi."""
        return self.role == "ap" or (self.role == "client" and self.manager != "nm")

    def describe(self) -> str:
        if self.role == "ap":
            return (f"La wifi {self.device} fa da access point per altri dispositivi: il controller "
                    "non la tocca, e l'access point di emergenza non parte")
        who = {"networkd": "netplan (systemd-networkd)", "wpa": "wpa_supplicant"}.get(
            self.manager, "un altro programma")
        return (f"La wifi {self.device} collega la centralina al router e la gestisce {who}, non "
                "NetworkManager: l'access point di emergenza non parte")


def wifi_devices() -> list[str]:
    """Schede wifi dell'host, da sysfs: valgono anche senza NetworkManager."""
    base = _ROOT + "/sys/class/net"
    try:
        names = sorted(os.listdir(base))
    except OSError:
        return []
    return [n for n in names if os.path.exists(f"{base}/{n}/phy80211") or os.path.exists(f"{base}/{n}/wireless")]


def _iw_type(dev: str) -> str:
    m = re.search(r"^\s*type (\S+)", _host(["iw", "dev", dev, "info"], timeout=10).stdout, re.M)
    return m.group(1) if m else ""


def _unit_in_use(unit: str) -> bool:
    """Servizio acceso, o che si accende all'avvio."""
    for verb in ("is-active", "is-enabled"):
        if _host(["systemctl", verb, "--quiet", unit], timeout=10).returncode == 0:
            return True
    return False


def _ap_service(dev: str) -> str:
    """Servizio che fa della scheda un access point; conta la configurazione,
    perche' col servizio fermo la scheda e' ferma ma resta sua."""
    if re.search(rf"^WIFI_IFACE=[\"']?{re.escape(dev)}[\"']?\s*$", _read("/etc/create_ap.conf"), re.M) \
            and _unit_in_use("create_ap"):
        return "create_ap"
    confs = ["/etc/hostapd.conf"]
    try:
        confs += [f"/etc/hostapd/{n}" for n in sorted(os.listdir(_ROOT + "/etc/hostapd")) if n.endswith(".conf")]
    except OSError:
        pass
    for path in confs:
        if re.search(rf"^interface={re.escape(dev)}\s*$", _read(path), re.M):
            instance = os.path.basename(path)[:-len(".conf")]
            if _unit_in_use("hostapd") or _unit_in_use(f"hostapd@{instance}"):
                return "hostapd"
    return ""


_P_ESCAPES = {"n": b"\n", "r": b"\r", "t": b"\t", "e": b"\x1b", '"': b'"', "\\": b"\\"}


def _wpa_ssid(raw: str) -> str:
    """Nome di una rete come lo scrive wpa_supplicant: "nome", P"nome con \\x20" o hex."""
    if raw.startswith('P"') and raw.endswith('"'):
        out = b""
        for m in re.finditer(r"\\x([0-9a-fA-F]{2})|\\(.)|([^\\]+)", raw[2:-1]):
            if m.group(1):
                out += bytes([int(m.group(1), 16)])
            elif m.group(2):
                out += _P_ESCAPES.get(m.group(2), m.group(2).encode())
            else:
                out += m.group(3).encode()
        return out.decode(errors="replace")
    if raw.startswith('"') and raw.endswith('"') and len(raw) > 1:
        return raw[1:-1]
    try:
        return bytes.fromhex(raw).decode(errors="replace")
    except ValueError:
        return raw


def _wpa_networks(text: str) -> list[dict]:
    """Reti di un file di wpa_supplicant: solo i nomi, mai le password."""
    out = []
    for block in re.findall(r"^\s*network=\{(.*?)^\s*\}", text, re.M | re.S):
        ssid = re.search(r"^\s*ssid=(.+?)\s*$", block, re.M)
        if ssid:
            out.append({"ssid": _wpa_ssid(ssid.group(1)), "name": "",
                        "hidden": bool(re.search(r"^\s*scan_ssid=1", block, re.M))})
    return out


def _nm_wifi_profiles() -> list[dict]:
    """Profili wifi di NetworkManager: nome, scheda, modo, reti."""
    res = _host(["nmcli", "-t", "-f", "UUID,TYPE", "connection", "show"], timeout=10)
    out = []
    for line in res.stdout.splitlines():
        uuid, _, kind = line.partition(":")
        if kind != "802-11-wireless":
            continue
        show = _host(["nmcli", "-e", "no", "-t", "-f",
                      "connection.id,connection.interface-name,connection.autoconnect,"
                      "802-11-wireless.mode,802-11-wireless.ssid,802-11-wireless.hidden",
                      "connection", "show", uuid], timeout=10)
        kv = dict(ln.split(":", 1) for ln in show.stdout.splitlines() if ":" in ln)
        out.append({
            "name": kv.get("connection.id", ""),
            "device": kv.get("connection.interface-name", "").replace("--", ""),
            "autoconnect": kv.get("connection.autoconnect") == "yes",
            "mode": kv.get("802-11-wireless.mode", ""),
            "ssid": kv.get("802-11-wireless.ssid", ""),
            "hidden": kv.get("802-11-wireless.hidden") == "yes",
        })
    return out


def _nm_connection(dev: str) -> str:
    """Profilo di NetworkManager attivo sulla scheda; vuoto se nessuno."""
    res = _host(["nmcli", "-e", "no", "-g", "GENERAL.CONNECTION", "device", "show", dev], timeout=10)
    return res.stdout.strip().replace("--", "") if res.returncode == 0 else ""


def _nm_state(dev: str) -> int:
    """Stato della scheda per NetworkManager (10 = non sua); 0 se NetworkManager non c'e'."""
    res = _host(["nmcli", "-g", "GENERAL.STATE", "device", "show", dev], timeout=10)
    m = re.match(r"(\d+)", res.stdout.strip()) if res.returncode == 0 else None
    return int(m.group(1)) if m else 0


_NM_UNMANAGED = 10
_WPA_BUS = ["busctl", "--auto-start=no", "call", "fi.w1.wpa_supplicant1", "/fi/w1/wpa_supplicant1",
            "fi.w1.wpa_supplicant1"]


def _take_from_nm(dev: str) -> None:
    """Toglie a NetworkManager una scheda che collega un altro programma. Da Ubuntu
    23.10 NetworkManager salva i suoi profili in netplan: con quello dell'access
    point di emergenza netplan scrive per la stessa scheda due regole opposte, e
    vince «e' di NetworkManager». Quando la scheda riparte (o il suo servizio si
    ferma un attimo) la prende lui, il servizio trova il posto occupato ed esce, e
    la centralina resta fuori rete (Redmine #1364). Vale finche' la scheda non
    riparte: quindi si rifa' ogni volta."""
    state = _nm_state(dev)
    if state:
        if state != _NM_UNMANAGED:
            logger.info("Wifi %s: la tolgo a NetworkManager, non e' sua", dev)
        # Anche se adesso non e' sua: una scheda appena ripartita se la prende dopo un attimo
        _host(["nmcli", "device", "set", dev, "managed", "no"], timeout=20)
        for _ in range(10):
            if _nm_state(dev) in (0, _NM_UNMANAGED):
                break
            time.sleep(0.5)
    # Anche quando l'ha lasciata, il suo wpa_supplicant puo' tenerla aperta. Su
    # D-Bus c'e' solo quello: chi collega la scheda (netplan, wpa_supplicant@) no.
    m = re.search(r'"(/[^"]+)"', _host([*_WPA_BUS, "GetInterface", "s", dev], timeout=10).stdout)
    if m:
        _host([*_WPA_BUS, "RemoveInterface", "o", m.group(1)], timeout=10)


def pmf_supported(dev: str) -> bool:
    """La scheda sa proteggere i pacchetti di servizio (802.11w)? Serve il cifrario
    CMAC (00-0f-ac:6). Senza, un collegamento che la chiede si aggancia e cade
    subito: «Failed to configure IGTK to the driver». Nel dubbio: si'."""
    phy = _read(f"/sys/class/net/{dev}/phy80211/name").strip()
    out = _host(["iw", "phy", phy, "info"], timeout=10).stdout if phy else ""
    return "Supported Ciphers" not in out or "(00-0f-ac:6)" in out


def _without_pmf(text: str) -> str:
    """Configurazione di wpa_supplicant senza 802.11w, dove la rete non lo pretende
    (ieee80211w=2 e le reti solo WPA3 restano com'erano)."""
    def block(m: re.Match) -> str:
        net = m.group(0)
        mgmt = re.search(r"^(\s*key_mgmt=)(.+)$", net, re.M)
        plain = [w for w in mgmt.group(2).split() if w != "SAE" and not w.endswith("-SHA256")] if mgmt else []
        if not re.search(r"^\s*ieee80211w=1\s*$", net, re.M) or (mgmt and not plain):
            return net
        if mgmt:
            net = net.replace(mgmt.group(0), mgmt.group(1) + " ".join(plain), 1)
        return re.sub(r"^(\s*ieee80211w=)1\s*$", r"\g<1>0", net, flags=re.M)

    return re.sub(r"^\s*network=\{.*?^\s*\}", block, text, flags=re.M | re.S)


def _fix_netplan_pmf(dev: str) -> None:
    """netplan chiede 802.11w a tutte le schede. Il file sta in /run: netplan lo
    riscrive a ogni avvio (e quando NetworkManager gli fa rileggere i profili),
    quindi si guarda prima di ogni collegamento (Redmine #1364)."""
    path = f"/run/netplan/wpa-{dev}.conf"
    old = _read(path)
    new = _without_pmf(old)
    if new == old or pmf_supported(dev):
        return
    logger.info("Wifi %s: la scheda non sa proteggere i pacchetti di servizio (802.11w), "
                "mi collego senza", dev)
    tmp = f"{_ROOT}/run/netplan/.wpa-{dev}.arfea"
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(new)
        os.rename(tmp, _ROOT + path)
    except OSError as exc:
        logger.error("Wifi %s: %s non modificato: %s", dev, path, exc)


def _link_unit(card: WifiCard) -> str:
    """Servizio che collega al router una scheda non di NetworkManager."""
    return f"netplan-wpa-{card.device}.service" if card.manager == "networkd" \
        else f"wpa_supplicant@{card.device}.service"


def _is_active(unit: str) -> bool:
    return _host(["systemctl", "is-active", "--quiet", unit], timeout=10).returncode == 0


# Schede viste in rete per mano di un programma che non sappiamo riconoscere: il
# mestiere resta anche quando perdono l'indirizzo, finche' il controller gira.
_seen_external: set[str] = set()


def _read_role(dev: str, profiles: list[dict]) -> WifiCard:
    mine = [p for p in profiles if p["device"] in ("", dev)]
    svc = _ap_service(dev)
    if svc:
        return WifiCard(dev, "ap", svc)
    active = _nm_connection(dev)
    if _iw_type(dev) == "AP" and active != AP_CON:
        return WifiCard(dev, "ap", "nm" if active else "other")
    if any(p["mode"] == "ap" and p["name"] != AP_CON and (p["autoconnect"] or p["name"] == active) for p in mine):
        return WifiCard(dev, "ap", "nm")
    # netplan: il file c'e' solo se la rete wifi e' scritta li' e la tiene networkd
    if _exists(f"/run/netplan/wpa-{dev}.conf"):
        return WifiCard(dev, "client", "networkd", _wpa_networks(_read(f"/run/netplan/wpa-{dev}.conf")))
    conf = f"/etc/wpa_supplicant/wpa_supplicant-{dev}.conf"
    if _exists(conf) and _unit_in_use(f"wpa_supplicant@{dev}"):
        return WifiCard(dev, "client", "wpa", _wpa_networks(_read(conf)))
    # Un profilo che non si collega da solo qualcuno l'ha voluto spento: conta solo se e' in uso
    clients = [{k: p[k] for k in ("ssid", "hidden", "name")} for p in mine
               if p["mode"] in ("", "infrastructure") and p["name"] != AP_CON
               and (p["autoconnect"] or p["name"] == active)]
    if active and active != AP_CON and any(c["name"] == active for c in clients):
        _seen_external.discard(dev)
        return WifiCard(dev, "client", "nm", clients)
    # In rete senza un profilo di NetworkManager: ifupdown, iwd, un programma del cliente
    if not active and operstate(dev) == "up" and kernel_ipv4(dev):
        _seen_external.add(dev)
    if dev in _seen_external or re.search(rf"^\s*iface\s+{re.escape(dev)}\s", _read("/etc/network/interfaces"), re.M):
        return WifiCard(dev, "client", "other")
    if clients:
        return WifiCard(dev, "client", "nm", clients)
    return WifiCard(dev)


_cards: dict[str, WifiCard] = {}
_cards_at = 0.0
_cards_lock = threading.Lock()


def cards(refresh: bool = False) -> list[WifiCard]:
    """Le schede wifi col loro mestiere (riletto ogni ROLE_SECONDS)."""
    global _cards, _cards_at
    with _cards_lock:
        devs = wifi_devices()
        now = time.monotonic()
        if refresh or not _cards_at or now - _cards_at > ROLE_SECONDS or set(devs) != set(_cards):
            profiles = _nm_wifi_profiles() if devs else []
            _cards = {d: _read_role(d, profiles) for d in devs}
            _cards_at = now
        return list(_cards.values())


def main_card(refresh: bool = False) -> Optional[WifiCard]:
    """La scheda di cui si occupano watchdog e Web UI: con piu' schede quella che
    collega la centralina, poi una libera, per ultima quella degli altri dispositivi."""
    order = {"client": 0, "free": 1, "ap": 2}
    return min(cards(refresh), key=lambda c: order[c.role], default=None)


def permanent_ap() -> Optional[WifiCard]:
    return next((c for c in cards() if c.role == "ap"), None)


# arfea-network-nm.sh al lavoro: lanciato dalla Web UI, a mano, o la verifica al
# primo avvio dopo --boot. Ha le sue prove e il suo ritorno indietro.
_SWITCH_UNITS = ("arfea-network-install", "arfea-network-migrate", "arfea-network-verifica")


def network_switching() -> bool:
    """La rete sta passando a NetworkManager (o tornando indietro)?"""
    res = _host(["systemctl", "is-active", *_SWITCH_UNITS], timeout=10)
    return any(ln in ("active", "activating", "deactivating") for ln in res.stdout.split())


# ---------------------------------------------------------------------------
# Stato della rete visto dal kernel
# ---------------------------------------------------------------------------

def operstate(dev: str) -> str:
    """'up', 'down', 'dormant' (collegata, chiavi non ancora scambiate); vuoto se non si legge."""
    return _read(f"/sys/class/net/{dev}/operstate").strip()


def kernel_ipv4(dev: str) -> list[str]:
    """Indirizzi IPv4 globali della scheda, chiunque la gestisca."""
    res = _host(["ip", "-4", "-o", "addr", "show", "dev", dev, "scope", "global"], timeout=10)
    return re.findall(r"\sinet (\S+)", res.stdout)


def gateway_ok(dev: str) -> bool:
    """Il router risponde dalla scheda? Molti non rispondono al ping: basta che
    rispondano alla richiesta ARP che il ping fa partire. Senza un router (rete
    senza uscita) non c'e' niente da provare."""
    m = re.search(r"default via (\S+)", _host(["ip", "-4", "route", "show", "default", "dev", dev], timeout=10).stdout)
    if not m:
        return True
    gw = m.group(1)
    if _host(["ping", "-c1", "-W2", "-I", dev, gw], timeout=10).returncode == 0:
        return True
    neigh = _host(["ip", "-4", "neigh", "show", gw, "dev", dev], timeout=10).stdout
    return bool(re.search(r"lladdr .*(REACHABLE|DELAY)", neigh))


def visible_ssids(dev: str) -> Optional[set[str]]:
    """Nomi delle reti che la scheda vede adesso; None se la scansione non riesce."""
    for _ in range(3):                    # "Device or resource busy": sta gia' scansionando
        res = _host(["iw", "dev", dev, "scan"], timeout=25)
        if res.returncode == 0:
            break
        if "busy" not in (res.stderr or "").lower():
            return None
        time.sleep(3)
    else:
        res = _host(["iw", "dev", dev, "scan", "dump"], timeout=10)
        if res.returncode != 0:
            return None
    out = set()
    for raw in re.findall(r"^\tSSID: (.*)$", res.stdout, re.M):
        data = re.sub(rb"\\x([0-9a-fA-F]{2})", lambda m: bytes([int(m.group(1), 16)]), raw.encode())
        out.add(data.decode(errors="replace"))
    return out


def usb_path(dev: str) -> tuple[str, str]:
    """(chiavetta, sua parte wifi) in /sys/bus/usb/devices, es. ("1-1.1", "1-1.1:1.2");
    vuoti se la scheda non e' USB."""
    try:
        name = os.path.basename(os.readlink(f"{_ROOT}/sys/class/net/{dev}/device"))
    except OSError:
        return "", ""
    m = re.fullmatch(r"(\d+-\d+(?:\.\d+)*):\d+\.\d+", name)
    return (m.group(1), name) if m else ("", "")


# Gira sull'host in un'unita' sua: fra lo spegnere e il riaccendere la scheda il
# controller puo' essere fermato, e la scheda resterebbe spenta. Niente ${...}: le
# parentesi graffe le interpreta systemd-run, prima della shell.
_RESET_SH = r"""
all=$1 usb=$2 intf=$3 dev=$4; s=/sys/bus/usb/devices
drv=$(basename "$(readlink "$s/$intf/driver")")
if [ "$all" = no ] && [ -n "$drv" ]; then
  echo "$intf" > "/sys/bus/usb/drivers/$drv/unbind"; sleep 3
  echo "$intf" > "/sys/bus/usb/drivers/$drv/bind"
fi
i=0; while [ ! -e "/sys/class/net/$dev" ] && [ $i -lt 20 ] && [ "$all" = no ]; do sleep 1; i=$((i+1)); done
if [ "$all" = si ] || [ ! -e "/sys/class/net/$dev" ]; then
  echo 0 > "$s/$usb/authorized"; sleep 3; echo 1 > "$s/$usb/authorized"
fi
i=0; while [ ! -e "/sys/class/net/$dev" ] && [ $i -lt 45 ]; do sleep 1; i=$((i+1)); done
[ -e "/sys/class/net/$dev" ]
"""


# ---------------------------------------------------------------------------
# Sorveglianza
# ---------------------------------------------------------------------------

class WifiGuard:
    """Tiene in rete la scheda client. check() si chiama a ogni passo del
    watchdog di host_network, che tiene il lock della radio."""

    def __init__(self, config_manager):
        self._cfgm = config_manager
        self.state = "ok"                 # ok | no-link | no-ip | no-gw | missing
        self.seen = ""                    # visible | absent | deaf (ultima scansione)
        self.note = ""
        self._dev = ""
        self._usb = ("", "")
        self._card: Optional[WifiCard] = None
        self._nets: set[str] = set()      # reti viste nell'ultima scansione
        self._bad_since: Optional[float] = None
        self._act_from = 0.0              # da quando contano le attese (la rete si vede)
        self._ok_since: Optional[float] = None
        self._checked_at = 0.0
        self._look_at = 0.0
        self._missing_since = 0.0
        self._round = 0                   # giri gia' fatti in questo guasto
        self._round_at = 0.0
        self._step1_at: Optional[float] = None
        self._next_at = 0.0
        self._reset_at: Optional[float] = None
        self._resets = 0
        self._done: list[str] = []        # che cosa si e' provato in questo guasto
        self._reported = False

    # -- stato --------------------------------------------------------------

    def status(self) -> dict:
        now = time.monotonic()
        return {
            "state": self.state,
            "down_seconds": int(now - self._bad_since) if self._bad_since is not None else 0,
            "attempts": list(self._done),
            "note": self.note,
        }

    def tried(self) -> bool:
        """Vero se il ripristino ha gia' fatto quello che poteva: l'access point
        di emergenza puo' prendersi la scheda. Con la rete che si vede si prova
        prima a rientrarci."""
        return self.seen in ("absent", "deaf") \
            or (self._round > 0 and time.monotonic() - self._round_at >= SETTLE)

    def _measure(self, card: WifiCard) -> str:
        if operstate(card.device) != "up":
            return "no-link"
        if not kernel_ipv4(card.device):
            return "no-ip"
        return "ok" if gateway_ok(card.device) else "no-gw"

    def look(self, card: WifiCard, max_age: int = 60) -> str:
        """La scheda vede la sua rete?"""
        now = time.monotonic()
        if self.seen and now - self._look_at < max_age:
            return self.seen
        nets = visible_ssids(card.device)
        self._look_at, self._nets = now, nets or set()
        wanted = {n["ssid"] for n in card.networks}
        if not nets:
            self.seen = "deaf"
        elif not wanted or wanted & nets or any(n["hidden"] for n in card.networks):
            self.seen = "visible"         # di una rete nascosta non si puo' dire che manca
        else:
            self.seen = "absent"
        return self.seen

    # -- passo del watchdog ---------------------------------------------------

    def check(self, card: Optional[WifiCard], busy: bool = False) -> None:
        """card: la scheda client, None se non ce n'e'. busy: la radio sta facendo
        altro (access point acceso, connessione chiesta dalla Web UI)."""
        now = time.monotonic()
        if card is None or card.role != "client":
            if self._dev and self._card and not _exists(f"/sys/class/net/{self._dev}"):
                self._check_missing(now)
            else:
                self._forget()
            return
        if busy or card.device != self._dev:
            self._forget()
        if busy:
            return
        self._dev, self._card = card.device, card
        self._usb = usb_path(card.device)
        if self._bad_since is None and now - self._checked_at < CHECK_SECONDS \
                and operstate(card.device) == "up":
            return
        self._checked_at = now
        self.state = self._measure(card)
        if self.state == "ok":
            self._back_ok(now)
            return
        self._ok_since = None
        if self._bad_since is None:
            self._bad_since, self._act_from, self.seen = now, now, ""
        self._act(card, now)

    def _forget(self) -> None:
        self._dev, self._card, self._usb = "", None, ("", "")
        self._bad_since = self._step1_at = None
        self.state, self.seen, self.note, self._round, self._next_at = "ok", "", "", 0, 0.0
        self._done, self._reported = [], False

    def _back_ok(self, now: float) -> None:
        if self._ok_since is None:
            self._ok_since = now
        if self._bad_since is not None:
            if self._done:
                heal.record(self._cfgm, "rete",
                            f"Wifi {self._dev} senza rete da {self._minutes(now)}: "
                            f"{', '.join(self._done)}. La rete è tornata")
            self._bad_since = self._step1_at = None
            self._round, self._next_at = 0, 0.0
            self._done, self._reported, self.note, self.seen = [], False, "", ""
        elif self._resets and now - self._ok_since >= CALM_AFTER:
            self._resets = 0

    def _minutes(self, now: float) -> str:
        n = max(1, round((now - (self._bad_since or now)) / 60))
        return "1 minuto" if n == 1 else f"{n} minuti"

    def _why(self) -> str:
        return {"no-link": "non riesce a collegarsi al router", "no-ip": "collegata ma senza indirizzo",
                "no-gw": "il router non risponde", "missing": "la scheda è sparita dal sistema"}[self.state]

    def _act(self, card: WifiCard, now: float) -> None:
        down = int(now - (self._bad_since or now))
        waited = now - self._act_from
        self.note = f"Wifi {card.device}: {self._why()} da {down} s"
        if card.manager not in ("nm", "networkd", "wpa"):
            return                        # non sappiamo chi la gestisce: si segnala e basta
        if waited < (NO_GW_AFTER if self.state == "no-gw" else STEP1_AFTER) or now < self._next_at:
            return
        if self._step1_at is not None and now - self._step1_at < STEP2_AFTER:
            return                        # sta rientrando: una scansione la rallenterebbe
        # Col servizio fermo la scheda e' spenta e non puo' vedere nessuna rete:
        # non e' un guasto suo, si rifa' subito il collegamento
        stopped = card.manager != "nm" and not _is_active(_link_unit(card))
        # Router spento o fuori portata: la scheda e' sana, non si tocca
        seen = "visible" if self.state != "no-link" or stopped else self.look(card)
        if seen == "absent":
            self.note = (f"Wifi {card.device}: la rete {self._names(card)} non si vede "
                         f"(router spento o fuori portata?), senza rete da {down} s")
            # Quando torna a vedersi la scheda rientra da sola: le si lascia il tempo
            self._act_from, self._step1_at = now, None
            return
        if seen == "deaf":
            if waited >= DEAF_AFTER and self._reset(card, "la scheda non vedeva nessuna rete"):
                self._end_round(now)
            return
        if self._step1_at is None:
            self._step1_at = now
            self._reconnect(card)
        else:
            if not self._reset(card, self._why()):
                self._reconnect(card)
            self._end_round(now)

    def _end_round(self, now: float) -> None:
        self._round_at = time.monotonic()
        self._next_at = self._round_at + WAITS[min(self._round, len(WAITS) - 1)]
        self._round += 1
        self._step1_at = None
        if self._round > 1 and not self._reported:
            self._reported = True         # nello storico una volta sola per guasto
            heal.record(self._cfgm, "rete",
                        f"Wifi {self._dev} senza rete da {self._minutes(now)} ({self._why()}): "
                        f"{', '.join(self._done)}, senza esito; si riprova sempre più di rado")

    def _names(self, card: WifiCard) -> str:
        return ", ".join(n["ssid"] for n in card.networks) or "configurata"

    # -- azioni -----------------------------------------------------------------

    def _tell(self, what: str) -> None:
        if what not in self._done:
            self._done.append(what)

    def _reconnect(self, card: WifiCard) -> None:
        dev = card.device
        logger.warning("Wifi %s: %s, rifaccio il collegamento", dev, self._why())
        self._tell("rifatto il collegamento")
        if card.manager == "nm":
            active = _nm_connection(dev)
            names = [n["name"] for n in card.networks]
            names = [active] if active in names else \
                [n["name"] for n in card.networks if n["ssid"] in self._nets] or names
            for name in names[:3]:
                if _host(["nmcli", "--wait", "45", "connection", "up", "id", name, "ifname", dev],
                         timeout=60).returncode == 0:
                    return
            return
        unit = _link_unit(card)
        for _ in range(3):
            _take_from_nm(dev)
            if card.manager == "networkd":
                _fix_netplan_pmf(dev)
            _host(["systemctl", "restart", unit], timeout=40)
            time.sleep(3)                 # se il posto e' occupato esce subito, con la partenza gia' riuscita
            if _is_active(unit):
                break
        else:
            logger.error("Wifi %s: %s non resta acceso (sull'host: journalctl -u %s)", dev, unit, unit)
        # Un indirizzo chiesto da capo; se la scheda non e' di networkd non fa niente
        _host(["networkctl", "reconfigure", dev], timeout=20)

    def reset_due(self) -> bool:
        """Con l'access point acceso il giro normale e' fermo: si puo' far
        ripartire la scheda prima di ricercare la rete, con le stesse attese."""
        return self._reset_at is None or not self._resets \
            or time.monotonic() - self._reset_at >= WAITS[min(self._resets, len(WAITS)) - 1]

    def reset_before_retry(self, dev: str) -> None:
        self._usb = usb_path(dev)
        if self._usb[0] and self.reset_due():
            self._run_reset(dev, "la rete non torna")

    def _reset(self, card: WifiCard, why: str) -> bool:
        if not self._usb[0] or not self.reset_due():
            return False
        ok = self._run_reset(card.device, why)
        if card.manager != "nm":
            self._reconnect(card)         # il servizio della scheda si ferma quando lei sparisce
        return ok

    def _run_reset(self, dev: str, why: str) -> bool:
        usb, intf = self._usb
        whole = self._resets > 0 or self.state == "missing"
        self._reset_at = time.monotonic()
        self._resets += 1
        logger.warning("Wifi %s: %s, faccio ripartire la scheda USB %s%s", dev, why, usb,
                       "" if whole else " (solo la parte wifi)")
        self._tell("fatta ripartire la chiavetta" if whole else "fatta ripartire la scheda wifi")
        _host(["systemctl", "reset-failed", RESET_UNIT], timeout=10)
        res = _host(["systemd-run", f"--unit={RESET_UNIT}", "--collect", "--quiet", "--wait",
                     "/bin/sh", "-c", _RESET_SH, "arfea", "si" if whole else "no", usb, intf, dev],
                    timeout=120)
        if res.returncode != 0:
            logger.error("Wifi %s: la scheda USB %s non è ripartita (%s)", dev, usb,
                         (res.stderr or "").strip() or f"codice {res.returncode}")
        return True

    def _check_missing(self, now: float) -> None:
        """La scheda client e' sparita: driver fermo o chiavetta staccata."""
        if self.state != "missing" or self._bad_since is None:
            self.state, self._bad_since = "missing", self._bad_since or now
            self._missing_since = now
        waited = now - self._missing_since
        usb = self._usb[0]
        self.note = f"Wifi {self._dev}: la scheda è sparita dal sistema da {int(waited)} s"
        if not usb or not _exists(f"/sys/bus/usb/devices/{usb}"):
            self.note += " (chiavetta staccata?)"
            return
        if waited < MISSING_AFTER or now < self._next_at:
            return
        self._run_reset(self._dev, "la scheda è sparita")
        if self._card and _exists(f"/sys/class/net/{self._dev}"):
            self._reconnect(self._card)
        self._end_round(now)
