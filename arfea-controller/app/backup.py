from __future__ import annotations

import fnmatch
import logging
import os
import shutil
import tarfile
import time
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path
from typing import TYPE_CHECKING

import httpx

from . import backup_crypto
from .models import BackupConfig, BackupState, BackupStatus

if TYPE_CHECKING:
    from .docker_manager import DockerManager

logger = logging.getLogger(__name__)

# Timeout per singola operazione di rete dell'upload: una connessione che si pianta
# se ne accorge in fretta, senza aspettare i 10 minuti di prima.
UPLOAD_TIMEOUT = httpx.Timeout(connect=30.0, write=120.0, read=300.0, pool=30.0)

# Tetto complessivo all'upload. Serve perche' i timeout per operazione NON bastano:
# un trasferimento che avanza a singhiozzo non li fa mai scattare e il backup resta
# appeso per sempre, bloccando anche l'apply di release che lo aspetta.
UPLOAD_MAX_SECONDS = 1800

# Roba che nel backup non ci va, per nome (il match e' sul percorso DENTRO
# l'archivio, a qualsiasi profondita': exclude_paths di arfea.yml invece filtra
# solo le cartelle di primo livello del data path).
# Il kar degli addon OpenHAB e' ~600 MB ri-scaricabili in qualsiasi momento, non
# dati dell'impianto: metterlo dentro raddoppierebbe l'archivio e il tempo di
# upload su WebDAV — che su una linea domestica si misura in decine di minuti e ha
# un tetto di mezz'ora, oltre il quale il backup fallisce. Al ripristino ci pensa
# il controller a riportarlo a bordo (vedi app/addons.py).
# Stesso discorso per le sue copie: Karaf lo estrae in userdata/kar e in
# userdata/tmp/kar (~600 MB ciascuna). Con quelle dentro il backup era passato da
# ~460 MB a 2,15 GB e aveva riempito una eMMC da 16 GB (Redmine #202). cache e tmp
# di userdata si rigenerano, e una cache ripristinata da un altro momento non
# combacerebbe coi bundle installati.
# userdata/backup e' la copia tar dell'userdata che l'immagine OpenHAB scrive a ogni
# cambio di versione (300-620 MB): il controller fa gia' un backup suo prima di un
# aggiornamento. deasy/zulu*.tar.gz e' la Java del kit di deasy (170 MB), che serve
# solo a ricostruire l'immagine e resta su disco perche' il kit si copia da li'.
# Con tutti e due dentro, su un impianto il backup pesava 654 MB (Redmine #366).
# Un pattern che combacia con una cartella la esclude con tutto il contenuto;
# "…/*" lascia la cartella (vuota) e toglie cio' che c'e' dentro.
_EXCLUDE_GLOBS = (
    "openhab/addons/*.kar",
    "openhab/addons/.*.kar.part",
    "openhab/userdata/kar/*",
    "openhab/userdata/tmp/*",
    "openhab/userdata/cache/*",
    "openhab/userdata/backup/*",
    "deasy/zulu*.tar.gz",
)

# Dal 1.9.x i backup sono cifrati (.tar.gz.age, Redmine #771); quelli in chiaro
# fatti prima restano riconosciuti: l'ultimo si ripristina anche se e' in chiaro,
# e il primo backup cifrato lo toglie (sulla centralina resta solo l'ultimo).
_BACKUP_GLOBS = ("arfea-backup-*.tar.gz", "arfea-backup-*.tar.gz" + backup_crypto.SUFFIX)
_MB = 1024 * 1024
# Margine oltre la stima dell'archivio: il resto dell'impianto deve poter scrivere.
_SPACE_MARGIN = 200 * _MB


class NoSpaceError(RuntimeError):
    """Spazio insufficiente per il backup anche dopo aver tolto quelli vecchi."""


class _DeadlineFile:
    """File-like con scadenza, da dare a httpx al posto del file aperto.

    httpx legge l'archivio a blocchi mentre lo trasmette (IteratorByteStream usa
    read() se c'e'), quindi e' qui dentro che si intercetta un upload che non
    finisce piu'. Espone fileno() perche' httpx ne ricava la dimensione e manda
    Content-Length invece di Transfer-Encoding: chunked, e __iter__ perche'
    accetta come content solo oggetti iterabili."""

    CHUNK_SIZE = 65_536

    def __init__(self, fh, max_seconds: int):
        self._fh = fh
        self._max_seconds = max_seconds
        self._deadline = time.monotonic() + max_seconds
        self.sent = 0

    def read(self, size: int = -1) -> bytes:
        if time.monotonic() > self._deadline:
            raise TimeoutError(
                f"upload non completato entro {self._max_seconds}s "
                f"(inviati {self.sent / 1024 / 1024:.0f} MB), interrotto"
            )
        chunk = self._fh.read(size)
        self.sent += len(chunk)
        return chunk

    def fileno(self) -> int:
        return self._fh.fileno()

    def __iter__(self):
        while True:
            chunk = self.read(self.CHUNK_SIZE)
            if not chunk:
                return
            yield chunk


# Cartella del data path che il ripristino non tocca mai (Redmine #767): codice
# del controller, arfea.yml con le chiavi, backup. Restano quelli di adesso.
_KEEP_ON_RESTORE = "arfea-controller"


def _restore_filter(data_path: Path, counts: dict[str, int] | None = None):
    """Filtro per estrarre un backup in ``data_path`` (Redmine #767).

    - Percorsi assoluti, con ``..`` o che escono dalla cartella (anche passando
      da un link creato prima nello stesso archivio): errore, il ripristino si
      ferma. Un archivio fatto dal controller non li ha mai.
    - Link simbolici o fisici che puntano fuori e file speciali (device, fifo):
      si saltano. Un link assoluto verso il sistema (es. un fuso orario) puo'
      esserci in un backup buono; non crearlo non fa danni.
    - Le voci di _KEEP_ON_RESTORE si saltano: restano quelle di adesso.
    - Proprietario e permessi si tengono (i file di OpenHAB restano di
      9001:9001); si tolgono solo setuid e setgid. Il filtro "data" di Python
      invece da' tutto a root.

    ``counts`` raccoglie quante voci si saltano e perche'."""
    dest = os.path.realpath(str(data_path))
    counts = counts if counts is not None else {}

    def inside(path: str) -> bool:
        return os.path.commonpath([dest, path]) == dest

    def skip(reason: str) -> None:
        counts[reason] = counts.get(reason, 0) + 1
        return None

    def _filter(member: tarfile.TarInfo, path: str) -> tarfile.TarInfo | None:
        name = member.name
        parts = [p for p in name.split("/") if p not in ("", ".")]
        if name.startswith("/"):
            raise tarfile.AbsolutePathError(member)
        if ".." in parts:
            raise tarfile.OutsideDestinationError(member, name)
        if not parts:
            return member          # la radice dell'archivio stessa
        if parts[0] == _KEEP_ON_RESTORE:
            return skip("config del controller")
        target = os.path.realpath(os.path.join(dest, *parts))
        if not inside(target):
            raise tarfile.OutsideDestinationError(member, target)
        if not (member.isreg() or member.isdir() or member.issym() or member.islnk()):
            return skip("file speciali")
        if member.issym():
            link = member.linkname
            link_path = link if os.path.isabs(link) else os.path.join(os.path.dirname(target), link)
            if not inside(os.path.realpath(link_path)):
                return skip("link verso fuori")
        if member.islnk():
            lparts = [p for p in member.linkname.split("/") if p not in ("", ".")]
            if (member.linkname.startswith("/") or ".." in lparts or not lparts
                    or lparts[0] == _KEEP_ON_RESTORE
                    or not inside(os.path.realpath(os.path.join(dest, *lparts)))):
                return skip("link verso fuori")
        if member.mode is not None and member.mode & 0o6000:
            member = member.replace(mode=member.mode & ~0o6000, deep=False)
        return member

    return _filter


@contextmanager
def _open_backup(archive_path: Path, data_path: Path):
    """Il tar di un backup, in lettura sequenziale (Redmine #771).

    Un ``.tar.gz.age`` passa da ``age -d`` con la chiave della centralina, in
    streaming: il tar in chiaro non tocca il disco. age controlla ogni blocco e,
    alla fine, che l'archivio non sia stato tagliato: per questo si legge fino in
    fondo e si guarda il suo codice d'uscita. Un archivio cambiato si ferma gia'
    al controllo, prima di fermare l'impianto. I backup in chiaro fatti prima
    (``.tar.gz``) si aprono come sempre."""
    if not archive_path.name.endswith(backup_crypto.SUFFIX):
        with tarfile.open(str(archive_path), "r:gz") as tar:
            yield tar
        return
    proc = backup_crypto.decrypt_from(archive_path, backup_crypto.plant_key_path(data_path))
    try:
        with tarfile.open(fileobj=proc.stdout, mode="r|gz") as tar:
            yield tar
        while proc.stdout.read(65536):      # i blocchi finali del tar e la fine di age
            pass
        backup_crypto.finish(proc, "decifratura")
    except (tarfile.TarError, OSError, EOFError) as exc:
        # Un archivio cambiato o tagliato lo scopre age: il suo messaggio dice
        # il motivo vero, quello di tarfile solo «not a gzip file».
        if proc.poll() is None:
            proc.kill()
        proc.wait()
        err = backup_crypto.error_text(proc)
        if proc.returncode and proc.returncode > 0 and err:
            raise backup_crypto.BackupCryptoError(
                f"archivio rifiutato da age (cambiato o rovinato?): {err}") from exc
        raise
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()


def _excluded(rel: str, extra: tuple[str, ...] = ()) -> bool:
    return any(fnmatch.fnmatch(rel, pattern) for pattern in (*_EXCLUDE_GLOBS, *extra))


def _tar_filter(extra: tuple[str, ...]):
    """Filtro di tar.add: scarta le voci che combaciano con _EXCLUDE_GLOBS o con
    ``extra`` (cartella dei backup ed exclude_paths di arfea.yml).

    ``info.name`` e' il percorso relativo alla radice dell'archivio, es.
    ``openhab/addons/openhab-addons-5.2.0.kar``."""
    def _filter(info: tarfile.TarInfo) -> tarfile.TarInfo | None:
        if _excluded(info.name, extra):
            logger.info("Backup: escluso %s", info.name)
            return None
        return info
    return _filter


class BackupManager:
    def __init__(self, config: BackupConfig, docker_manager: DockerManager):
        self.config = config
        self.docker = docker_manager
        self.status = BackupStatus()

    # ------------------------------------------------------------------
    # Spazio su disco (Redmine #201)
    # ------------------------------------------------------------------

    def _run_excludes(self, data_path: Path, backup_dir: Path) -> tuple[str, ...]:
        """La cartella dei backup e gli exclude_paths di arfea.yml come pattern
        relativi all'archivio, validi a QUALSIASI profondita'.

        Prima si confrontavano solo le cartelle di primo livello del data path:
        backups/ sta in arfea-controller/, che passava il filtro, e cosi' ogni
        backup conteneva i backup locali del momento (Redmine #220). Il pattern
        della cartella la toglie con tutto il contenuto."""
        base = data_path.resolve()
        pats: list[str] = []
        for p in (backup_dir, *(Path(x) for x in self.config.exclude_paths)):
            try:
                rel = p.resolve().relative_to(base).as_posix()
            except ValueError:
                continue            # fuori dal data path: non finirebbe comunque nell'archivio
            if rel != ".":
                pats += [rel, rel + "/*"]
        return tuple(pats)

    def _estimate_size(self, data_path: Path, exclude_set: set[str],
                       extra: tuple[str, ...] = ()) -> int:
        """Byte che finiscono nell'archivio, NON compressi: per eccesso. Meglio
        chiedere un po' di spazio in piu' che riempire il disco a meta' archivio."""
        total = 0
        for item in data_path.iterdir():
            if any(str(item).startswith(ex) for ex in exclude_set):
                continue
            if item.is_file():
                total += item.lstat().st_size
                continue
            for root, dirs, files in os.walk(item):
                rel_root = os.path.relpath(root, data_path)
                dirs[:] = [d for d in dirs if not _excluded(os.path.join(rel_root, d), extra)]
                for name in files:
                    if _excluded(os.path.join(rel_root, name), extra):
                        continue
                    try:
                        total += os.lstat(os.path.join(root, name)).st_size
                    except OSError:
                        pass
        return total

    @staticmethod
    def _local_backups(backup_dir: Path) -> list[Path]:
        """Backup locali, dal piu' vecchio al piu' nuovo."""
        if not backup_dir.is_dir():
            return []
        found = {f for g in _BACKUP_GLOBS for f in backup_dir.glob(g) if f.is_file()}
        return sorted(found, key=lambda f: f.stat().st_mtime)

    @classmethod
    def latest_local(cls, backup_dir: Path) -> Path | None:
        """L'ultimo backup sulla centralina: l'unico che si ripristina (#767)."""
        found = cls._local_backups(backup_dir)
        return found[-1] if found else None

    def _make_room(self, backup_dir: Path, needed: int) -> int:
        """Toglie i backup locali vecchi finche' c'e' spazio per quello nuovo.
        Ritorna lo spazio libero; solleva NoSpaceError se non basta comunque."""
        free = shutil.disk_usage(backup_dir).free
        for old in self._local_backups(backup_dir):
            if free >= needed:
                break
            size = old.stat().st_size
            old.unlink()
            free += size
            logger.warning("Backup: tolto %s (%.0f MB) per fare spazio al nuovo", old.name, size / _MB)
        if free < needed:
            raise NoSpaceError(
                f"Spazio insufficiente per il backup: servono circa {needed / _MB:.0f} MB, "
                f"liberi {free / _MB:.0f} MB anche dopo aver tolto i backup vecchi"
            )
        return free

    def _keep_only(self, backup_dir: Path, keep: Path) -> None:
        """Sulla centralina resta solo l'ultimo backup completo: lo storico sta su
        WebDAV, e su una eMMC da 16 GB ogni archivio in piu' toglie spazio a
        immagini e aggiornamenti."""
        for old in self._local_backups(backup_dir):
            if old != keep:
                try:
                    old.unlink()
                    logger.info("Backup: tolto il backup locale precedente %s", old.name)
                except OSError as exc:
                    logger.warning("Backup: non riesco a togliere %s: %s", old.name, exc)

    # ------------------------------------------------------------------
    # Backup
    # ------------------------------------------------------------------

    def run_backup(self) -> BackupStatus:
        if self.status.state not in (BackupState.IDLE, BackupState.COMPLETED, BackupState.FAILED):
            return self.status

        self.status = BackupStatus(
            state=BackupState.STOPPING_CONTAINERS,
            message="Controllo dello spazio su disco...",
            started_at=datetime.now(),
        )

        data_path = Path(self.docker.cfg.config.controller.data_path)
        backup_dir = data_path / "arfea-controller" / "backups"
        backup_dir.mkdir(parents=True, exist_ok=True)

        exclude_set = set(self.config.exclude_paths)
        exclude_set.add(str(backup_dir))
        extra = self._run_excludes(data_path, backup_dir)

        # Destinatari della cifratura PRIMA di fermare qualcosa (Redmine #771): senza
        # age o senza chiave aziendale il backup non si fa, e l'impianto resta su.
        try:
            age_recipients = backup_crypto.recipients(data_path)
        except backup_crypto.BackupCryptoError as exc:
            logger.error("Backup: %s", exc)
            self.status = BackupStatus(
                state=BackupState.FAILED,
                message=f"Backup non fatto: {exc}",
                started_at=self.status.started_at,
                completed_at=datetime.now(),
            )
            return self.status

        # Spazio PRIMA di fermare qualunque cosa: senza, l'impianto si spegneva per
        # riempire il disco a meta' archivio (Redmine #201). L'archivio cifrato
        # pesa quanto il tar.gz (pochi byte in piu' per blocco): stessa stima.
        try:
            needed = self._estimate_size(data_path, exclude_set, extra) + _SPACE_MARGIN
            self._make_room(backup_dir, needed)
        except NoSpaceError as exc:
            logger.error("%s", exc)
            self.status = BackupStatus(
                state=BackupState.FAILED,
                message=str(exc),
                no_space=True,
                started_at=self.status.started_at,
                completed_at=datetime.now(),
            )
            return self.status
        self.status.message = "Pausa dei servizi..."

        # Read UUID for filename
        uuid_file = data_path / "openhab" / "userdata" / "uuid"
        uuid_str = uuid_file.read_text().strip() if uuid_file.exists() else "unknown"
        timestamp = datetime.now().strftime("%Y-%m-%d_%H%M")
        filename = f"arfea-backup-{timestamp}-{uuid_str}.tar.gz{backup_crypto.SUFFIX}"
        archive_path = backup_dir / filename
        encryptor = None

        # Servizi in pausa, non fermati (Redmine #1185): il fermo dura quanto
        # l'archivio, e alla ripresa niente riparte da capo. Chi non si mette in
        # pausa si ferma e si riavvia come prima.
        paused: list[str] = []
        stopped: list[str] = []
        restarted = False

        try:
            paused, stopped = self.docker.pause_for_backup()

            # Archivio cifrato: il tar.gz va dritto in age, che scrive il file
            # .age. Il tar in chiaro non tocca mai il disco (Redmine #771).
            self.status.state = BackupState.CREATING_ARCHIVE
            self.status.message = "Creazione archivio backup (cifrato)..."
            logger.info("Creating backup archive: %s", archive_path)

            encryptor = backup_crypto.encrypt_to(archive_path, age_recipients)
            with tarfile.open(fileobj=encryptor.stdin, mode="w|gz") as tar:
                for item in data_path.iterdir():
                    item_path = str(item)
                    if any(item_path.startswith(ex) for ex in exclude_set):
                        logger.debug("Excluding %s", item_path)
                        continue
                    tar.add(item_path, arcname=item.name, filter=_tar_filter(extra))
            encryptor.stdin.close()
            backup_crypto.finish(encryptor, "cifratura")
            encryptor = None
            os.chmod(archive_path, 0o600)

            size_mb = archive_path.stat().st_size / 1024 / 1024
            logger.info("Archive created: %s (%.1f MB)", archive_path, size_mb)

            # I servizi tornano su PRIMA dell'upload: l'archivio e' gia' su disco ed
            # e' coerente, tenere l'impianto fermo anche per la trasmissione e' downtime
            # inutile. Su una linea domestica mezzo giga di backup sono decine di minuti
            # (e con l'apply di release davanti, decine di minuti di impianto spento).
            self.status.state = BackupState.RESTARTING_CONTAINERS
            self.status.message = "Ripresa dei servizi..."
            self._resume_services(paused, stopped)
            restarted = True

            # L'archivio c'e' ed e' completo: da qui e' un punto di ripristino, e sulla
            # centralina resta solo lui.
            self._keep_only(backup_dir, archive_path)

            # Upload to WebDAV. Un caricamento fallito non annulla l'archivio locale
            # (Redmine #204): il backup lo dice, ma resta utilizzabile.
            upload_error = ""
            if self.config.webdav_url:
                self.status.state = BackupState.UPLOADING
                self.status.message = f"Upload in corso ({size_mb:.0f} MB)..."
                try:
                    self._upload_webdav(archive_path, filename)
                except Exception as exc:
                    upload_error = str(exc).splitlines()[0]
                    logger.error("Upload WebDAV fallito: %s", exc)

            if upload_error:
                self.status = BackupStatus(
                    state=BackupState.FAILED,
                    message=(f"Backup salvato sulla centralina ({filename}, {size_mb:.0f} MB), "
                             f"ma il caricamento su WebDAV non è riuscito: {upload_error}"),
                    archive=str(archive_path),
                    started_at=self.status.started_at,
                    completed_at=datetime.now(),
                )
            else:
                self.status = BackupStatus(
                    state=BackupState.COMPLETED,
                    message=f"Backup completato: {filename}",
                    archive=str(archive_path),
                    started_at=self.status.started_at,
                    completed_at=datetime.now(),
                )
                logger.info("Backup completed successfully")

        except Exception as exc:
            if encryptor is not None:
                if encryptor.poll() is None:
                    encryptor.kill()
                encryptor.wait()
                why = backup_crypto.error_text(encryptor)
                if why and isinstance(exc, (BrokenPipeError, OSError)):
                    exc = backup_crypto.BackupCryptoError(why)   # es. disco pieno: lo dice age
            logger.error("Backup failed: %s", exc)
            # Un archivio a meta' (disco pieno, errore di lettura) e' solo spazio perso.
            if archive_path.exists() and self.status.state == BackupState.CREATING_ARCHIVE:
                try:
                    archive_path.unlink()
                    logger.info("Backup: tolto l'archivio incompleto %s", filename)
                except OSError:
                    pass
            self.status = BackupStatus(
                state=BackupState.FAILED,
                message=f"Backup fallito: {exc}",
                started_at=self.status.started_at,
                completed_at=datetime.now(),
            )
            # I servizi tornano su anche se il backup fallisce. Tutti quelli in
            # pausa: se la pausa si e' interrotta a meta', l'elenco qui e' vuoto
            if not restarted:
                try:
                    self._resume_services(None, stopped)
                except Exception:
                    logger.error("Servizi non ripresi dopo il backup fallito")

        return self.status

    # ------------------------------------------------------------------
    # Restore
    # ------------------------------------------------------------------

    def run_restore(self) -> BackupStatus:
        """Ripristina l'ULTIMO backup della centralina (Redmine #767).

        Niente nome scelto da fuori e niente download dal WebDAV (la
        condivisione e' in solo caricamento). L'archivio si controlla tutto
        prima di fermare qualcosa, e la cartella ``arfea-controller/`` (codice,
        arfea.yml con le chiavi, backup) resta quella di adesso: un arfea.yml
        vecchio riporterebbe chiavi, servizi e immagini di allora."""
        if self.status.state not in (BackupState.IDLE, BackupState.COMPLETED, BackupState.FAILED):
            return self.status

        self.status = BackupStatus(
            state=BackupState.STOPPING_CONTAINERS,
            message="Controllo dell'archivio...",
            started_at=datetime.now(),
        )

        data_path = Path(self.docker.cfg.config.controller.data_path)
        backup_dir = data_path / "arfea-controller" / "backups"
        archive_path = self.latest_local(backup_dir)
        stopped = False

        try:
            if archive_path is None:
                raise FileNotFoundError("nessun backup sulla centralina")
            backup_name = archive_path.name

            # Tutto l'archivio controllato PRIMA di fermare l'impianto: una voce
            # pericolosa a meta' estrazione lascerebbe un ripristino a meta'.
            skipped = self._check_archive(archive_path, data_path)

            self.status.message = "Arresto container per ripristino..."
            stopped = True
            self.docker.stop_all()

            self.status.state = BackupState.CREATING_ARCHIVE
            self.status.message = "Ripristino da archivio..."
            logger.info("Ripristino da %s", archive_path)

            with _open_backup(archive_path, data_path) as tar:
                tar.extractall(path=str(data_path), filter=_restore_filter(data_path))
            if skipped.get("config del controller"):
                logger.warning(
                    "Ripristino: %s/ non ripristinata, restano config, chiavi, codice e "
                    "backup di adesso (%d voci saltate)", _KEEP_ON_RESTORE,
                    skipped["config del controller"])
            for reason in ("link verso fuori", "file speciali"):
                if skipped.get(reason):
                    logger.warning("Ripristino: saltate %d voci (%s)", skipped[reason], reason)

            self.status.state = BackupState.RESTARTING_CONTAINERS
            self.status.message = "Riavvio container..."
            stopped = False
            self.docker.start_all_enabled()

            self.status = BackupStatus(
                state=BackupState.COMPLETED,
                message=f"Ripristino completato da {backup_name}",
                started_at=self.status.started_at,
                completed_at=datetime.now(),
            )
            logger.info("Ripristino completato da %s", backup_name)

        except Exception as exc:
            logger.error("Ripristino fallito: %s", exc)
            self.status = BackupStatus(
                state=BackupState.FAILED,
                message=f"Ripristino fallito: {exc}",
                started_at=self.status.started_at,
                completed_at=datetime.now(),
            )
            # L'impianto non resta spento per un ripristino andato male.
            if stopped:
                try:
                    self.docker.start_all_enabled()
                except Exception:
                    logger.error("Ripristino: non riesco a far ripartire i servizi")

        return self.status

    # ------------------------------------------------------------------
    # WebDAV (synchronous)
    # ------------------------------------------------------------------

    def _upload_webdav(self, local_path: Path, remote_name: str) -> None:
        url = f"{self.config.webdav_url}/{remote_name}"
        auth = (self.config.webdav_user, self.config.webdav_password)

        logger.info("Uploading to %s", url)
        started = time.monotonic()
        with httpx.Client(timeout=UPLOAD_TIMEOUT) as client:
            with open(local_path, "rb") as f:
                response = client.put(
                    url,
                    content=_DeadlineFile(f, UPLOAD_MAX_SECONDS),
                    auth=auth,
                    headers={"X-Requested-With": "XMLHttpRequest"},
                )
                response.raise_for_status()
        elapsed = max(time.monotonic() - started, 0.001)
        size_mb = os.path.getsize(local_path) / 1024 / 1024
        logger.info(
            "Upload completed (HTTP %s) - %.0f MB in %.0fs (%.2f MB/s)",
            response.status_code, size_mb, elapsed, size_mb / elapsed,
        )

    # Il download dal WebDAV per il ripristino e' stato tolto nel 1.9.0 (Redmine
    # #767): la condivisione di default e' in solo caricamento, e un ripristino
    # deve partire solo dall'ultimo backup fatto da questa centralina.

    # ------------------------------------------------------------------
    # Helpers
    # ------------------------------------------------------------------

    @staticmethod
    def _check_archive(archive_path: Path, data_path: Path) -> dict[str, int]:
        """Passa tutte le voci dal filtro del ripristino senza estrarre niente.
        Solleva se una voce e' pericolosa; ritorna quante se ne saltano e perche'."""
        counts: dict[str, int] = {}
        flt = _restore_filter(data_path, counts)
        with _open_backup(archive_path, data_path) as tar:
            for member in tar:
                flt(member, str(data_path))
        return counts

    def _resume_services(self, paused: list[str] | None, stopped: list[str]) -> None:
        """Toglie la pausa (``None``: a tutti quelli in pausa), poi riavvia chi
        non si era messo in pausa ed era stato fermato. Prima la pausa: il
        riavvio degli altri puo' durare, e non deve tenere fermi i primi."""
        resumed = self.docker.unpause(paused)
        left = [n for n in (paused or []) if n not in resumed]
        if left:
            logger.error("Backup: restano in pausa %s", ", ".join(left))
        logger.info("Backup: ripresi %s", ", ".join(resumed) or "nessuno")
        if stopped:
            self._restart_services(stopped)

    def _restart_services(self, service_names: list[str]) -> None:
        """Restart all previously-running services in dependency order.

        Uses a simple ordering: core services first, then services with
        depends_on satisfied, then the rest. Does NOT filter by enabled
        flag — if it was running before, restart it.
        """
        services = self.docker.cfg.config.services
        remaining = set(service_names)
        started: set[str] = set()

        # Multiple passes to resolve dependency order
        for _ in range(len(remaining) + 1):
            if not remaining:
                break
            for name in list(remaining):
                svc = services.get(name)
                if svc is None:
                    remaining.discard(name)
                    continue
                # Check if dependencies are satisfied
                deps_met = all(d in started for d in svc.depends_on)
                if deps_met or svc.core:
                    self.docker.create_and_start(name)
                    started.add(name)
                    remaining.discard(name)

        # Start anything still remaining (deps may not be satisfiable)
        for name in remaining:
            self.docker.create_and_start(name)
