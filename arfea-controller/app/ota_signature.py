"""Firma dell'OTA (Redmine #772).

Tutto quello che il controller scarica dal server OTA e poi esegue va firmato:
il tarball del controller (porta anche le migrazioni pre.sh/post.sh, eseguite
da root sull'host), releases.json (dice quali immagini scaricare) e il tarball
del codice HABApp. Accanto a ogni file c'e' la firma ``<file>.minisig``.

Formato: minisign (Ed25519 sul BLAKE2b-512 del file, ``minisign -S`` di
default). La verifica la fa il programma ``minisign`` di Debian, installato
nell'immagine dal Dockerfile: niente crittografia scritta a mano qui dentro, e
niente wheel da compilare sulle Raspberry a 32 bit.

Chiavi fidate: i file ``app/keys/ota-*.pub`` (formato minisign), cioe' quelle che
viaggiano DENTRO il controller firmato. Due ruoli:
  - principale: firma le release di tutti i giorni;
  - emergenza (nome con «emergenza»): tenuta offline, firma quando la principale
    e' persa o rubata, ed e' l'unica che puo' revocare.
Rotazione: un controller nuovo (firmato con una chiave ancora fidata) porta il
nuovo elenco di chiavi in app/keys. Revoca rapida: un releases.json firmato con
la chiave di emergenza puo' elencare in ``revoked_keys`` gli id da non accettare
piu'; il controller se li ricorda (data path) e non li dimentica.

Trusted comment (firmato anche lui): ``<tipo> <versione> timestamp:<epoca>``
  - arfea-controller <VERSION del tarball>
  - arfea-habapp <versione del codice>
  - arfea-releases <latest>; l'epoca non puo' tornare indietro: un releases.json
    vecchio ma firmato non riporta indietro le release (anti-rollback).

Firma mancante, sbagliata, di una chiave non fidata o revocata: SignatureError.
Chi chiama non installa niente e lo dice (log, stato nella Web UI).
"""
from __future__ import annotations

import base64
import json
import logging
import re
import shutil
import subprocess
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path

logger = logging.getLogger(__name__)

KEYS_DIR = Path(__file__).resolve().parent / "keys"
MINISIGN = "minisign"
SIG_SUFFIX = ".minisig"

KIND_CONTROLLER = "arfea-controller"
KIND_HABAPP = "arfea-habapp"
KIND_RELEASES = "arfea-releases"

_TC_RE = re.compile(r"^(?P<kind>arfea-[a-z]+) (?P<what>\S+) timestamp:(?P<ts>\d+)$")
_REVOKED_FILE = ".ota-chiavi-revocate.json"
_RELEASES_TS_FILE = ".ota-releases-timestamp"


class SignatureError(RuntimeError):
    """Firma assente, non valida, o di una chiave non fidata: non si installa."""


@dataclass(frozen=True)
class TrustedKey:
    path: Path
    key_id: str          # come lo scrive minisign: 16 cifre esadecimali
    emergency: bool
    test: bool           # chiave di prova (*-PROVA.pub): mai in una release vera


@dataclass(frozen=True)
class Verified:
    key: TrustedKey
    kind: str
    what: str
    timestamp: int


def _key_id(raw8: bytes) -> str:
    # minisign stampa l'id come intero a 64 bit little-endian, in esadecimale
    return raw8[::-1].hex().upper()


def _payload_lines(text: str) -> list[str]:
    return [line.strip() for line in text.splitlines() if line.strip()]


def read_public_key(path: Path) -> str:
    """Id della chiave pubblica minisign in ``path``; ValueError se il file non e'
    una chiave minisign."""
    lines = _payload_lines(path.read_text(encoding="utf-8"))
    raw = base64.b64decode(lines[-1], validate=True)
    if len(raw) != 42 or raw[:2] != b"Ed":
        raise ValueError(f"{path.name} non e' una chiave pubblica minisign")
    return _key_id(raw[2:10])


def signature_key_id(sig_text: str) -> str:
    """Id della chiave che ha fatto la firma (seconda riga del .minisig)."""
    lines = _payload_lines(sig_text)
    if len(lines) < 4 or not lines[2].startswith("trusted comment: "):
        raise SignatureError("file di firma non valido")
    try:
        raw = base64.b64decode(lines[1], validate=True)
    except ValueError as exc:
        raise SignatureError("file di firma non valido") from exc
    if len(raw) != 74 or raw[:2] not in (b"ED", b"Ed"):
        raise SignatureError("file di firma non valido")
    return _key_id(raw[2:10])


class OtaTrust:
    """Chiavi fidate e stato della firma (revoche, anti-rollback) di una centralina.

    ``state_dir`` e' la cartella del controller nel data path, che sopravvive a
    ricreazioni del container e aggiornamenti."""

    def __init__(self, state_dir: Path | str, keys_dir: Path = KEYS_DIR):
        self.state_dir = Path(state_dir)
        self.keys_dir = Path(keys_dir)

    # ------------------------------------------------------------------ chiavi

    def revoked(self) -> set[str]:
        try:
            data = json.loads((self.state_dir / _REVOKED_FILE).read_text(encoding="utf-8"))
            return {str(k).upper() for k in data}
        except (OSError, ValueError):
            return set()

    def _add_revoked(self, ids: set[str]) -> None:
        all_ids = sorted(self.revoked() | ids)
        path = self.state_dir / _REVOKED_FILE
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_name(path.name + ".tmp")
        tmp.write_text(json.dumps(all_ids), encoding="utf-8")
        tmp.replace(path)

    def keys(self) -> list[TrustedKey]:
        """Chiavi fidate: app/keys/ota-*.pub, meno quelle revocate."""
        revoked = self.revoked()
        out = []
        for path in sorted(self.keys_dir.glob("ota-*.pub")):
            try:
                kid = read_public_key(path)
            except (OSError, ValueError, IndexError) as exc:
                logger.warning("Chiave OTA %s ignorata: %s", path.name, exc)
                continue
            if kid in revoked:
                logger.warning("Chiave OTA %s (%s) revocata: non la accetto", path.name, kid)
                continue
            out.append(TrustedKey(path, kid, "emergenza" in path.name, "PROVA" in path.name))
        return out

    # ------------------------------------------------------------------ verifica

    def verify_file(self, path: Path, sig_text: str, kind: str, what: str | None = None) -> Verified:
        """Verifica ``path`` con la firma ``sig_text``. ``what`` (versione o
        latest) deve coincidere col trusted comment se dato."""
        if shutil.which(MINISIGN) is None:
            raise SignatureError("minisign non c'e' nell'immagine: senza verifica della firma non installo niente")
        kid = signature_key_id(sig_text)
        keys = self.keys()
        if not keys:
            raise SignatureError("nessuna chiave OTA fidata nel controller (app/keys/ota-*.pub)")
        key = next((k for k in keys if k.key_id == kid), None)
        if key is None:
            why = "revocata" if kid in self.revoked() else "non fidata"
            raise SignatureError(f"firmato con la chiave {kid}, {why}")
        with tempfile.NamedTemporaryFile("w", suffix=SIG_SUFFIX, delete=False) as fh:
            fh.write(sig_text)
            sig_path = fh.name
        try:
            res = subprocess.run(
                [MINISIGN, "-V", "-p", str(key.path), "-m", str(path), "-x", sig_path, "-Q"],
                capture_output=True, text=True, timeout=120,
            )
        finally:
            Path(sig_path).unlink(missing_ok=True)
        if res.returncode != 0:
            msg = (res.stderr or res.stdout).strip().splitlines()
            raise SignatureError(f"firma non valida ({msg[-1] if msg else 'minisign rc=%d' % res.returncode})")
        comment = res.stdout.strip().splitlines()[-1] if res.stdout.strip() else ""
        m = _TC_RE.match(comment)
        if not m:
            raise SignatureError(f"trusted comment inatteso: {comment!r}")
        if m["kind"] != kind:
            raise SignatureError(f"la firma e' per «{m['kind']}», non per «{kind}»")
        if what is not None and m["what"] != what:
            raise SignatureError(f"la firma e' per la {m['what']}, il file e' la {what}")
        if key.test:
            logger.warning("OTA: %s %s verificato con una chiave di PROVA (%s)", m["kind"], m["what"], key.path.name)
        return Verified(key, m["kind"], m["what"], int(m["ts"]))

    def fetch_signature(self, url: str, timeout: int = 30, tentativi: int = 3) -> str:
        """Scarica ``<url>.minisig`` (testo). SignatureError se non arriva.

        Fino a ``tentativi`` volte, a qualche secondo di distanza: un errore di
        rete di un momento faceva fallire il controllo delle release con
        «firma assente sul server», anche col file al suo posto (Redmine #801).
        «Assente» solo per un 404; negli altri casi il messaggio dice l'errore
        vero di curl (timeout, DNS, connessione, 5xx)."""
        nome = url.rsplit("/", 1)[-1] + SIG_SUFFIX
        errore = ""
        for n in range(1, tentativi + 1):
            try:
                res = subprocess.run(
                    ["curl", "-fsSL", "--max-time", str(timeout), url + SIG_SUFFIX],
                    capture_output=True, text=True, timeout=timeout + 10,
                )
            except subprocess.TimeoutExpired:
                errore = f"nessuna risposta in {timeout + 10} s"
            else:
                if res.returncode == 0 and res.stdout.strip():
                    if n > 1:
                        logger.info("OTA: firma %s scaricata al tentativo %d", nome, n)
                    return res.stdout
                err = (res.stderr or "").strip().splitlines()
                errore = err[-1] if err else f"curl rc={res.returncode}"
                if res.returncode == 0:
                    errore = "file vuoto"
            if n < tentativi:
                logger.warning("OTA: firma %s non scaricata (%s), riprovo", nome, errore)
                time.sleep(3 * n)
        if "error: 404" in errore:
            raise SignatureError(f"firma {nome} assente sul server")
        raise SignatureError(f"firma {nome} non scaricata dopo {tentativi} tentativi: {errore}")

    def verify_download(self, url: str, path: Path, kind: str, what: str | None = None) -> Verified:
        """Il file e' gia' stato scaricato in ``path`` da ``url``: scarica la sua
        firma e la verifica."""
        return self.verify_file(path, self.fetch_signature(url), kind, what)

    def verify_releases(self, url: str, body: bytes) -> dict:
        """releases.json scaricato da ``url``: firma, latest, anti-rollback e
        revoche. Ritorna il manifest. Salva il nuovo stato solo se tutto va."""
        sig = self.fetch_signature(url)
        try:
            manifest = json.loads(body)
        except ValueError as exc:
            raise SignatureError(f"releases.json non valido: {exc}") from exc
        latest = str(manifest.get("latest", ""))
        with tempfile.NamedTemporaryFile("wb", suffix=".json", delete=False) as fh:
            fh.write(body)
            tmp = Path(fh.name)
        try:
            v = self.verify_file(tmp, sig, KIND_RELEASES, latest)
        finally:
            tmp.unlink(missing_ok=True)
        last = self.releases_timestamp()
        if v.timestamp < last:
            raise SignatureError(
                f"releases.json firmato il {v.timestamp}, piu' vecchio di quello gia' visto ({last}): "
                "potrebbe essere un manifest vecchio rimesso sul server, lo ignoro")
        revoke = {str(k).upper() for k in manifest.get("revoked_keys", []) or []}
        if revoke:
            if v.key.emergency:
                revoke.discard(v.key.key_id)
                new = revoke - self.revoked()
                if new:
                    self._add_revoked(new)
                    logger.warning("OTA: chiavi revocate dalla chiave di emergenza: %s", ", ".join(sorted(new)))
            else:
                logger.warning("OTA: revoked_keys ignorato: solo la chiave di emergenza puo' revocare")
        if v.timestamp > last:
            path = self.state_dir / _RELEASES_TS_FILE
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp_ts = path.with_name(path.name + ".tmp")
            tmp_ts.write_text(str(v.timestamp), encoding="utf-8")
            tmp_ts.replace(path)
        return manifest

    def releases_timestamp(self) -> int:
        try:
            return int((self.state_dir / _RELEASES_TS_FILE).read_text(encoding="utf-8").strip())
        except (OSError, ValueError):
            return 0


# ---------------------------------------------------------------------- immagini

def pull_pinned(client, image: str, digest: str) -> None:
    """Scarica ``image`` (repo:tag) per digest e le rimette il tag locale.

    Il digest viene da releases.json, quindi e' firmato: anche se qualcuno
    ripubblica lo stesso tag con un'immagine diversa, sulla centralina arriva
    quella provata. Solleva RuntimeError se il registro non la da' o non
    combacia."""
    from .docker_manager import _split_image_ref

    if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest or ""):
        raise RuntimeError(f"digest non valido per {image}: {digest!r}")
    repo, tag = _split_image_ref(image)
    pinned = client.images.pull(f"{repo}@{digest}")
    if isinstance(pinned, list):          # docker SDK: lista se all_tags
        pinned = pinned[0]
    pinned.tag(repo, tag)
    got = client.images.get(image).attrs.get("RepoDigests") or []
    if not any(d.endswith("@" + digest) for d in got):
        raise RuntimeError(f"{image}: il digest scaricato non e' {digest} ({', '.join(got) or 'nessuno'})")
    logger.info("Immagine %s scaricata per digest %s", image, digest[:19])
