"""Seriale ttyAML1 delle ODROID-C4 con Armbian: solo avviso (Redmine #539).

La UART A della C4 (pin 8 e 10: modulo Z-Wave, XBee di Undici) con Armbian
esiste come /dev/ttyAML1 solo con l'overlay meson-g12b-odroid-uart-ee-a. Fino
all'ottobre 2026 il setup lo metteva nella cartella del pacchetto del kernel
(/boot/dtb/amlogic/overlay/), e il primo apt upgrade col kernel nuovo lo ha
tolto: al riavvio la seriale non c'era piu' (Redmine #397). La correzione e'
scripts/ripara-ttyaml1.sh, che lo sposta in /boot/overlay-user/.

Qui si guarda soltanto, con gli stessi casi della prova a vuoto dello script:
sugli impianti in esercizio il controller avvisa e non tocca /boot (stessa
regola della rete Zigbee, #387). I file dell'host si leggono da /proc/1/root, e
il link /boot/dtb si segue un salto alla volta, mai con realpath (#249).
"""

from __future__ import annotations

import os
from pathlib import Path

_F = "meson-g12b-odroid-uart-ee-a"      # nome del file .dtbo
_T = "g12b-odroid-uart-ee-a"            # come compare in overlays=

FIX = ("dal PC: ./scripts/ripara-ttyaml1.sh --centralina <alias> (prova a vuoto), "
       "poi con --apply")


def _host_root() -> Path:
    r = Path("/proc/1/root")
    try:
        if (r / "etc").is_dir():
            return r
    except OSError:
        pass
    return Path("/")


def _read(p: Path) -> str:
    try:
        return p.read_text(errors="replace")
    except OSError:
        return ""


def _env(text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for line in text.splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, _, v = line.partition("=")
            out.setdefault(k.strip(), v.strip().strip('"'))
    return out


def _dtb_dir(root: Path) -> tuple[Path | None, str]:
    """(cartella a cui porta /boot/dtb, nome del link). Un salto solo, a mano."""
    link = root / "boot" / "dtb"
    try:
        target = os.readlink(link)
    except OSError:
        return (link if link.is_dir() else None), ""
    base = root / target.lstrip("/") if target.startswith("/") else root / "boot" / target
    return base, target


def _users(cfg, data: Path) -> list[str]:
    """Chi usa ttyAML1: servizi accesi di arfea.yml che la mappano, e Undici
    (compose di deasy, che il controller non gestisce)."""
    used: list[str] = []
    effective = cfg.resolve_effective_enabled()
    for name, svc in cfg.config.services.items():
        if effective.get(name) and any("ttyAML1" in d.split(":")[0] for d in svc.devices):
            used.append(name)
    for f in sorted((data / "deasy").glob("*.y*ml")):
        if "ttyAML1" in _read(f):
            used.append(f"deasy ({f.name})")
            break
    return used


def check(cfg, root: Path | None = None, kernel: str | None = None) -> dict:
    """Stato di ttyAML1. applies falso fuori dalle C4 con Armbian. level:
    "" (a posto o nessuno la usa), "warn" (si perdera' con un kernel futuro),
    "err" (manca, o sparisce al prossimo riavvio, e qualcuno la usa)."""
    root = root or _host_root()
    kernel = kernel or os.uname().release
    model = (_read(root / "sys" / "firmware" / "devicetree" / "base" / "model")
             or _read(Path("/sys/firmware/devicetree/base/model"))).replace("\0", "").strip()
    st: dict = {"applies": False, "model": model, "level": "", "message": ""}
    env_file = root / "boot" / "armbianEnv.txt"
    if "ODROID-C4" not in model or not env_file.is_file():
        return st
    env = _env(_read(env_file))
    classic = _T in env.get("overlays", "").split()
    user = _F in env.get("user_overlays", "").split()
    in_user = (root / "boot" / "overlay-user" / f"{_F}.dtbo").is_file()
    dtb, link = _dtb_dir(root)
    in_dtb = bool(dtb) and (dtb / "amlogic" / "overlay" / f"{_F}.dtbo").is_file()
    pending = bool(link) and link.rstrip("/") != f"dtb-{kernel}"
    device = (root / "dev" / "ttyAML1").exists()
    used = _users(cfg, Path(cfg.config.controller.data_path))
    st.update(applies=True, device=device, used_by=used, kernel=kernel, dtb_link=link,
              pending_kernel=pending, overlay=("overlay-user" if user and in_user else
                                               "dtb" if classic else "nessuno"))
    who = ", ".join(used)

    if user and in_user and not classic:
        if device:
            st["state"] = "overlay in /boot/overlay-user: a posto"
        else:
            st["state"] = "overlay in /boot/overlay-user, ttyAML1 manca: serve un riavvio"
            if used:
                st["level"] = "err"
                st["message"] = (f"ttyAML1 manca e la usa {who}: l'overlay e' gia' al suo "
                                 "posto, serve un riavvio della centralina")
        return st

    if not classic:
        # Overlay ARFEA non nominato: la seriale, se c'e', viene da altro.
        st["state"] = "ttyAML1 c'e', overlay non ARFEA" if device else "overlay ARFEA non nominato"
        if used and not device:
            st["level"] = "err"
            st["message"] = (f"ttyAML1 manca e la usa {who}, ma armbianEnv.txt non nomina "
                             "l'overlay ARFEA: da vedere a mano")
        return st

    if not device:
        st["state"] = "ttyAML1 persa con l'aggiornamento del kernel"
        msg = "ttyAML1 manca: l'aggiornamento del kernel ha tolto l'overlay"
    elif not in_dtb:
        st["state"] = "al prossimo riavvio ttyAML1 sparisce"
        msg = (f"al prossimo riavvio ttyAML1 sparisce: il kernel nuovo ({link}) non ha "
               "l'overlay")
    else:
        st["state"] = "overlay nella cartella del kernel: si perdera' col prossimo kernel"
        msg = "ttyAML1 sparira' al primo aggiornamento del kernel (overlay nella cartella del kernel)"
    if used:
        st["level"] = "warn" if device and in_dtb else "err"
        st["message"] = f"{msg}; la usa {who}. Correzione {FIX}"
    return st

