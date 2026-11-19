"""Backup cifrati con age (Redmine #771).

Un backup contiene chiavi API, token di OpenHAB, uuid e secret di openHAB Cloud,
chiavi Z-Wave e Zigbee, la password dell'access point. Sul disco della
centralina e sul WebDAV va solo l'archivio cifrato ``.tar.gz.age``: il tar.gz
passa da ``age`` in streaming, e il file in chiaro non esiste mai.

Destinatari (chi puo' aprire l'archivio):
  - le chiavi pubbliche aziendali ``app/keys/backup-*.pub`` (principale e di
    riserva): con la chiave privata, tenuta fuori dalle centraline, l'azienda
    apre qualsiasi backup a mano (vedi SICUREZZA.md);
  - la chiave della centralina, generata dal controller la prima volta e tenuta
    in ``arfea-controller/chiave-backup/centralina.agekey`` (0600, cartella
    0700): serve al controller per ripristinare il suo ultimo backup. Se la
    scheda si rompe va persa con lei, ma l'archivio sul WebDAV resta apribile
    con la chiave aziendale.

Programma: ``age`` di Debian, installato nell'immagine dal Dockerfile.
"""
from __future__ import annotations

import logging
import os
import shutil
import subprocess
from pathlib import Path

logger = logging.getLogger(__name__)

KEYS_DIR = Path(__file__).resolve().parent / "keys"
AGE = "age"
AGE_KEYGEN = "age-keygen"
SUFFIX = ".age"


class BackupCryptoError(RuntimeError):
    """Cifratura o decifratura del backup non possibile."""


def plant_key_path(data_path: Path | str) -> Path:
    return Path(data_path) / "arfea-controller" / "chiave-backup" / "centralina.agekey"


def _require(tool: str) -> str:
    path = shutil.which(tool)
    if path is None:
        raise BackupCryptoError(f"{tool} non c'e' nell'immagine: niente backup in chiaro, quindi niente backup")
    return path


def company_recipients(keys_dir: Path = KEYS_DIR) -> list[tuple[str, str]]:
    """(nome del file, chiave pubblica age) delle chiavi aziendali."""
    out = []
    for path in sorted(keys_dir.glob("backup-*.pub")):
        lines = [l.strip() for l in path.read_text(encoding="utf-8").splitlines()
                 if l.strip() and not l.lstrip().startswith("#")]
        if len(lines) == 1 and lines[0].startswith("age1"):
            out.append((path.name, lines[0]))
        else:
            logger.warning("Chiave di backup %s ignorata: non e' una chiave pubblica age", path.name)
    return out


def ensure_plant_key(data_path: Path | str) -> Path:
    """La chiave age della centralina; la crea se manca. 0600 in una cartella 0700."""
    key = plant_key_path(data_path)
    if key.is_file() and key.stat().st_size > 0:
        os.chmod(key, 0o600)
        return key
    _require(AGE_KEYGEN)
    key.parent.mkdir(parents=True, exist_ok=True)
    os.chmod(key.parent, 0o700)
    tmp = key.with_name(key.name + ".nuova")
    tmp.unlink(missing_ok=True)
    old_umask = os.umask(0o077)
    try:
        res = subprocess.run([AGE_KEYGEN, "-o", str(tmp)], capture_output=True, text=True, timeout=30)
    finally:
        os.umask(old_umask)
    if res.returncode != 0:
        tmp.unlink(missing_ok=True)
        raise BackupCryptoError(f"age-keygen non riesce a creare la chiave della centralina: {res.stderr.strip()}")
    os.chmod(tmp, 0o600)
    os.sync()
    tmp.replace(key)
    logger.info("Backup: creata la chiave age della centralina (%s)", key)
    return key


def plant_recipient(key: Path) -> str:
    res = subprocess.run([_require(AGE_KEYGEN), "-y", str(key)], capture_output=True, text=True, timeout=30)
    if res.returncode != 0 or not res.stdout.strip().startswith("age1"):
        raise BackupCryptoError(f"chiave della centralina illeggibile: {res.stderr.strip()}")
    return res.stdout.strip()


def recipients(data_path: Path | str, keys_dir: Path = KEYS_DIR) -> list[str]:
    """Tutti i destinatari: chiavi aziendali + chiave della centralina.
    Senza una chiave aziendale il backup non si fa: lo aprirebbe solo questa
    centralina, e con la scheda rotta sarebbe perso."""
    company = company_recipients(keys_dir)
    if not company:
        raise BackupCryptoError("nessuna chiave pubblica aziendale per i backup (app/keys/backup-*.pub)")
    if any("PROVA" in name for name, _ in company):
        logger.warning("Backup cifrato con chiavi aziendali di PROVA: %s", ", ".join(n for n, _ in company))
    return [r for _, r in company] + [plant_recipient(ensure_plant_key(data_path))]


def encrypt_to(out_path: Path, recipients_: list[str]) -> subprocess.Popen:
    """Processo age che cifra quello che riceve su stdin in ``out_path``.
    Chi chiama scrive il tar.gz su ``proc.stdin``, poi chiude e controlla ``wait()``."""
    cmd = [_require(AGE)]
    for r in recipients_:
        cmd += ["-r", r]
    cmd += ["-o", str(out_path)]
    return subprocess.Popen(cmd, stdin=subprocess.PIPE, stderr=subprocess.PIPE)


def decrypt_from(in_path: Path, identity: Path) -> subprocess.Popen:
    """Processo age che decifra ``in_path`` su stdout (lo si legge in streaming)."""
    if not identity.is_file():
        raise BackupCryptoError(
            "manca la chiave della centralina: questo backup si apre solo con la chiave aziendale, a mano "
            "(SICUREZZA.md)")
    return subprocess.Popen([_require(AGE), "-d", "-i", str(identity), str(in_path)],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def error_text(proc: subprocess.Popen) -> str:
    """La riga d'errore di age (``age: error: ...``), senza il link per i bug."""
    try:
        err = proc.stderr.read().decode("utf-8", "replace") if proc.stderr else ""
    except (OSError, ValueError):
        return ""
    lines = [l.strip() for l in err.splitlines() if l.strip()]
    for line in lines:
        if "error:" in line:
            return line
    return lines[0] if lines else ""


def finish(proc: subprocess.Popen, what: str) -> None:
    """Aspetta age e solleva se non e' andato a buon fine."""
    try:
        rc = proc.wait(timeout=600)
    except subprocess.TimeoutExpired:
        proc.kill()
        raise BackupCryptoError(f"age non finisce ({what})")
    if rc != 0:
        raise BackupCryptoError(f"age ({what}) e' uscito con {rc}: {error_text(proc)}")
