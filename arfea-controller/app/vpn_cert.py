"""Scadenza dei certificati della VPN della centralina (Redmine #782).

La VPN e' l'unica strada per arrivare a una centralina. Quando il certificato
client (o la CA) scade, la centralina esce dalla VPN e nessuno se ne accorge
finche' non serve entrarci. Il controller legge la config del client OpenVPN
sull'host e avvisa sotto i 60 giorni: nel log (una volta al giorno), nella Web
UI, in GET /api/system/vpn (che legge anche la regola di OpenHAB, item
arfea_vpn_cert_days) e in GET /api/system/vpn/certificates. Solo lettura.

I file si leggono da /proc/1/root, e i link si seguono a mano, un readlink
alla volta: un link assoluto letto da qui finirebbe nella rootfs del controller
(vedi docker_manager._realpath, Redmine #249).
"""

from __future__ import annotations

import logging
import os
import re
import ssl
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Optional

logger = logging.getLogger(__name__)

WARN_DAYS = 60
# Config dei client OpenVPN: /etc/openvpn/*.conf (openvpn@) e /etc/openvpn/client/*.conf
# (openvpn-client@). /etc/openvpn/server non c'entra: le centraline sono client.
CONF_GLOBS = ("etc/openvpn/*.conf", "etc/openvpn/client/*.conf", "etc/openvpn/*.ovpn")
_PEM_RE = re.compile(r"-----BEGIN CERTIFICATE-----.+?-----END CERTIFICATE-----", re.S)


def _host_root() -> Path:
    r = Path("/proc/1/root")
    try:
        if (r / "etc").is_dir():
            return r
    except OSError:
        pass
    return Path("/")


def host_read(path: str, root: Optional[Path] = None, limit: int = 1 << 20) -> Optional[str]:
    """Legge un file dell'host seguendo i link un salto alla volta dentro root."""
    root = root or _host_root()
    p = os.path.normpath(path)
    for _ in range(16):
        try:
            target = os.readlink(str(root / p.lstrip("/")))
        except OSError:
            break                                   # non e' un link: e' il file
        p = os.path.normpath(target if target.startswith("/") else
                             os.path.join(os.path.dirname(p), target))
    try:
        with open(root / p.lstrip("/"), "r", errors="replace") as f:
            return f.read(limit)
    except OSError:
        return None


def _decode(pem: str) -> Optional[dict]:
    """Soggetto e scadenza di un certificato PEM."""
    tmp = None
    try:
        with tempfile.NamedTemporaryFile("w", suffix=".pem", delete=False) as f:
            f.write(pem + "\n")
            tmp = f.name
        info = ssl._ssl._test_decode_cert(tmp)      # nell'immagine non c'e' cryptography
        not_after = ssl.cert_time_to_seconds(info["notAfter"])
        subject = ", ".join("=".join(x) for rdn in info.get("subject", ()) for x in rdn)
        return {"subject": subject, "not_after": not_after}
    except Exception:
        return _decode_openssl(pem)
    finally:
        if tmp:
            try:
                os.unlink(tmp)
            except OSError:
                pass


def _decode_openssl(pem: str) -> Optional[dict]:
    """Riserva: openssl dell'host."""
    try:
        res = subprocess.run(["nsenter", "-t", "1", "-m", "--", "openssl", "x509", "-noout",
                              "-enddate", "-subject"], input=pem, capture_output=True,
                             text=True, timeout=20)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if res.returncode != 0:
        return None
    m = re.search(r"notAfter=(.+)", res.stdout)
    s = re.search(r"subject=\s*(.+)", res.stdout)
    if not m:
        return None
    try:
        return {"subject": s.group(1).strip() if s else "",
                "not_after": ssl.cert_time_to_seconds(m.group(1).strip())}
    except ValueError:
        return None


def _directive(text: str, name: str) -> Optional[str]:
    for line in text.splitlines():
        line = line.split("#", 1)[0].split(";", 1)[0].strip()
        parts = line.split(None, 1)
        if len(parts) == 2 and parts[0] == name:
            return parts[1].strip().strip('"')
    return None


def _inline(text: str, tag: str) -> Optional[str]:
    m = re.search(rf"<{tag}>(.*?)</{tag}>", text, re.S)
    return m.group(1) if m else None


def certificates(root: Optional[Path] = None, warn_days: int = WARN_DAYS) -> dict:
    """Certificati delle config client OpenVPN dell'host, con i giorni che mancano."""
    root = root or _host_root()
    now = time.time()
    found, notes = [], []
    seen: set[str] = set()
    clients: list[str] = []
    for pattern in CONF_GLOBS:
        for conf_path in sorted(root.glob(pattern)):
            rel = "/" + str(conf_path.relative_to(root))
            if rel in seen:
                continue
            seen.add(rel)
            text = host_read(rel, root) or ""
            if not re.search(r"^\s*client\b|^\s*tls-client\b|^\s*remote\s", text, re.M):
                continue                            # non e' la config di un client
            clients.append(rel)
            base = _directive(text, "cd") or os.path.dirname(rel)
            for kind in ("cert", "ca"):
                pem_text = _inline(text, kind)
                source = f"{rel} (<{kind}> nel file)"
                if pem_text is None:
                    ref = _directive(text, kind)
                    if not ref:
                        continue
                    path = ref if ref.startswith("/") else os.path.join(base, ref)
                    pem_text = host_read(path, root)
                    source = path
                    if pem_text is None:
                        notes.append(f"{rel}: {kind} {path} non leggibile")
                        continue
                for pem in _PEM_RE.findall(pem_text or ""):
                    info = _decode(pem)
                    if not info:
                        notes.append(f"{source}: certificato non leggibile")
                        continue
                    days = int((info["not_after"] - now) // 86400)
                    found.append({
                        "config": rel,
                        "kind": "client" if kind == "cert" else "CA",
                        "source": source,
                        "subject": info["subject"],
                        "not_after": int(info["not_after"]),
                        "days_left": days,
                        "warning": days < warn_days,
                    })
            if _directive(text, "pkcs12"):
                notes.append(f"{rel}: certificato in pkcs12, non controllato")
    min_days = min((c["days_left"] for c in found), default=None)
    return {
        "configs": clients,
        "certificates": found,
        "min_days_left": min_days,
        "warning": any(c["warning"] for c in found),
        "warn_days": warn_days,
        "notes": notes,
    }


class VpnCertWatch:
    """Controllo una volta al giorno, con la riga nel log se qualcosa scade."""

    def __init__(self):
        self.last: dict = {}
        self.checked = 0.0

    def get(self, max_age: int = 3600) -> dict:
        if not self.last or time.time() - self.checked > max_age:
            self.refresh()
        return self.last

    def refresh(self) -> dict:
        try:
            self.last = certificates()
        except Exception as exc:                    # mai far cadere l'API per questo
            logger.warning("Certificati VPN non letti: %s", exc)
            self.last = {"configs": [], "certificates": [], "min_days_left": None,
                         "warning": False, "warn_days": WARN_DAYS, "notes": [str(exc)]}
        self.checked = time.time()
        for c in self.last.get("certificates", []):
            if c["warning"]:
                logger.warning("VPN: il certificato %s (%s) scade fra %d giorni: rinnovarlo "
                               "prima che la centralina esca dalla VPN",
                               c["kind"], c["subject"] or c["source"], c["days_left"])
        return self.last

    def start(self) -> None:
        import threading

        def loop():
            while True:
                self.refresh()
                time.sleep(86400)

        threading.Thread(target=loop, name="vpn-cert", daemon=True).start()
