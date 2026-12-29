from __future__ import annotations

import logging
import os
import re
import subprocess
import threading
from datetime import datetime
from pathlib import Path
from typing import TYPE_CHECKING, Optional

import httpx
import yaml

from . import ota_signature
from .models import (
    ReleaseCheckResult,
    ReleaseUpdateState,
    ReleaseUpdateStatus,
    ServiceUpdateInfo,
)

if TYPE_CHECKING:
    from .backup import BackupManager
    from .config import ConfigManager
    from .docker_manager import DockerManager
    from .habapp_manager import HABAppManager

logger = logging.getLogger(__name__)

# Il codice HABApp (regole+librerie) viaggia in releases.json come blocco
# habapp_code e si comporta, nel diff e nella selezione software-per-software,
# come uno pseudo-servizio con questo nome. NON e' un servizio in arfea.yml: e'
# un artefatto di dati versionato a parte (source_dir() su disco).
HABAPP_CODE = "habapp-code"
# Volumi da togliere dichiarati da una release (migrations/<versione>/), Redmine #773.
REMOVE_VOLUMES = "remove_volumes.yml"
REMOVE_SERVICES = "remove_services.yml"
# file di log, anche ruotati o compressi: non contano per _volume_in_use
_LOG_FILE = re.compile(r"\.log(\.\d+)?(\.gz)?$", re.IGNORECASE)

# Pulizia del disco a fine aggiornamento (Redmine #542): lo script arriva col
# tarball del controller e gira sull'host, in un'unita' systemd transitoria.
CLEANUP_SCRIPT_REL = "arfea-controller/scripts/pulizia-post-migrazione.sh"   # sotto data_path
CLEANUP_UNIT = "arfea-pulizia"
# Attesa di OpenHAB prima di coniare il token di HABApp, dopo che il recreate
# ha gia' aspettato la salute fino a 10 minuti: una versione nuova aggiorna
# l'userdata, e su una C4 ci mette anche di piu' (Redmine #1184)
OPENHAB_READY_TIMEOUT = 900


class ReleaseManager:
    """Gestisce l'aggiornamento delle versioni immagine ("release certificate").

    Separato dall'OTA del codice del controller. Scarica un manifest
    ``releases.json``, calcola quali servizi hanno un'immagine più recente
    (target = release ``latest``) e, su richiesta esplicita (conferma utente,
    eventualmente software-per-software), applica l'aggiornamento con:
    backup -> migrazione pre -> pull -> scrittura tag -> recreate -> health-gate
    -> migrazione post -> pulizia del disco sull'host. In caso di fallimento
    esegue rollback dei tag immagine.

    La selezione per-servizio: l'utente può scegliere QUALI software aggiornare.
    Le migrazioni (fix di versione) girano solo per un upgrade COMPLETO (nessun
    servizio deselezionato), perché sono pensate per l'intero set della release.
    Il marker ``controller.release`` avanza a ``latest`` solo quando TUTTE le
    immagini della release combaciano con arfea.yml (upgrade completato).
    """

    def __init__(
        self,
        config_manager: ConfigManager,
        docker_manager: DockerManager,
        backup_manager: BackupManager,
        habapp_manager: "HABAppManager",
    ):
        self.cfg = config_manager
        self.docker = docker_manager
        self.backup = backup_manager
        self.habapp = habapp_manager
        self.status = ReleaseUpdateStatus()
        # Risposta alla domanda «continuare senza backup?» (Redmine #201)
        self._decision: Optional[str] = None
        self._decision_event = threading.Event()

    # ------------------------------------------------------------------
    # Decisione dell'utente quando manca lo spazio per il backup
    # ------------------------------------------------------------------

    DECISION_TIMEOUT = 1800     # senza risposta entro mezz'ora ci si ferma

    def _ask_continue_without_backup(self, reason: str) -> bool:
        """Mette l'aggiornamento in attesa di una scelta (widget o Web UI).
        True = continuare senza backup, a rischio dell'utente."""
        self._decision = None
        self._decision_event.clear()
        self.status.state = ReleaseUpdateState.AWAITING_DECISION
        self.status.message = (f"{reason}. Continuare l'aggiornamento senza backup, "
                               f"a tuo rischio, o fermarlo?")
        logger.warning("Aggiornamento in attesa di una scelta: %s", reason)
        if not self._decision_event.wait(self.DECISION_TIMEOUT):
            logger.warning("Nessuna scelta entro %ss: aggiornamento fermato", self.DECISION_TIMEOUT)
            return False
        return self._decision == "continue"

    def decide(self, choice: str) -> tuple[bool, str]:
        """Risposta dell'utente: 'continue' (senza backup) o 'abort'."""
        if self.status.state != ReleaseUpdateState.AWAITING_DECISION:
            return False, "Nessuna scelta in attesa"
        self._decision = choice
        self._decision_event.set()
        if choice == "continue":
            return True, "L'aggiornamento continua senza backup"
        return True, "Aggiornamento fermato"

    # ------------------------------------------------------------------
    # Manifest
    # ------------------------------------------------------------------

    def _ota_trust(self) -> ota_signature.OtaTrust:
        return ota_signature.OtaTrust(Path(self.cfg.config.controller.data_path) / "arfea-controller")

    def _fetch_manifest(self) -> dict:
        url = self.cfg.config.controller.releases_url
        if not url:
            raise RuntimeError("releases_url non configurato in arfea.yml")
        resp = httpx.get(url, timeout=30, follow_redirects=True)
        resp.raise_for_status()
        # Firma, latest, anti-rollback e revoche (Redmine #772): un manifest non
        # firmato non porta immagini sull'impianto.
        try:
            data = self._ota_trust().verify_releases(url, resp.content)
        except ota_signature.SignatureError as exc:
            logger.error("releases.json rifiutato: %s", exc)
            raise RuntimeError(f"releases.json rifiutato: {exc}") from exc
        if "releases" not in data or not isinstance(data["releases"], list):
            raise RuntimeError("Manifest non valido: manca la lista 'releases'")
        return data

    def _target_digests(self, manifest: dict, latest: str) -> dict[str, str]:
        """Digest delle immagini della release latest (campo facoltativo
        ``digests``): con il digest l'immagine si scarica esattamente quella."""
        rel = self._release_by_version(manifest, latest) or {}
        digests = rel.get("digests") or {}
        return {svc: d for svc, d in digests.items() if isinstance(d, str)}

    def _infer_current(self, releases: list[dict]) -> str:
        """Identifica la release corrente: la piu' recente i cui componenti
        (immagini + codice HABApp) combaciano con lo stato dell'impianto.
        Ritorna "" se nessuna combacia esattamente."""
        for rel in reversed(releases):
            if self._release_matches(rel):
                return rel.get("version", "")
        return ""

    def _release_matches(self, rel: dict) -> bool:
        """True se questa release e' interamente installata: tutti i suoi tag
        immagine combaciano con arfea.yml E (se dichiara habapp_code) la versione
        del codice HABApp installata su disco combacia. Il vincolo sul codice e'
        cio' che rende visibile un bump di SOLO codice (immagini identiche): senza,
        _infer_current scambierebbe la release nuova per gia' installata.
        I servizi che l'arfea.yml dell'impianto non ha (un template vecchio, senza
        otbr) non contano, come in _target_images."""
        services = self.cfg.config.services
        images = {svc: img for svc, img in rel.get("images", {}).items() if svc in services}
        if not images:
            return False
        if not all(services[svc].image == img for svc, img in images.items()):
            return False
        code_ver = self._release_code_version(rel)
        if code_ver and code_ver != self._installed_code_version():
            return False
        return True

    # ------------------------------------------------------------------
    # Codice HABApp (blocco habapp_code nel manifest)
    # ------------------------------------------------------------------

    def _installed_code_version(self) -> str:
        """Versione DEPLOYATA, non quella a bordo: l'OTA del controller porta i
        sorgenti come pavimento, e prima bastava quello a far risultare la
        release installata mentre l'impianto girava ancora con le regole
        vecchie. Se il marker non c'e' (provisioning fatto da un controller
        precedente) si ricade sui sorgenti, cioe' sul comportamento di prima:
        meglio che dichiarare l'impianto senza codice."""
        return self.habapp.deployed_version() or self.habapp.source_version()

    @staticmethod
    def _release_habapp_code(rel: dict) -> Optional[dict]:
        """Blocco habapp_code {version,url,sha256} di una release, o None."""
        hc = rel.get("habapp_code")
        if isinstance(hc, dict) and hc.get("version"):
            return hc
        return None

    def _release_code_version(self, rel: dict) -> str:
        hc = self._release_habapp_code(rel)
        return hc["version"] if hc else ""

    def _target_habapp_code(self, manifest: dict, latest: str) -> Optional[dict]:
        rel = self._release_by_version(manifest, latest) or {}
        return self._release_habapp_code(rel)

    def _habapp_enabled(self) -> bool:
        svc = self.cfg.config.services.get("habapp")
        return bool(svc and svc.enabled)

    def _build_path(self, manifest: dict, current: str) -> tuple[list[str], str]:
        """Ritorna (lista versioni da attraversare in ordine per le migrazioni, latest)."""
        releases = manifest["releases"]
        versions = [r.get("version", "") for r in releases]
        latest = manifest.get("latest") or (versions[-1] if versions else "")
        if latest not in versions:
            return [], latest
        target_idx = versions.index(latest)
        if current in versions:
            cur_idx = versions.index(current)
            if cur_idx >= target_idx:
                return [], latest
            return versions[cur_idx + 1: target_idx + 1], latest
        # Stato non riconosciuto: nessuna migrazione intermedia certa.
        return [], latest

    def _release_by_version(self, manifest: dict, version: str) -> Optional[dict]:
        for rel in manifest["releases"]:
            if rel.get("version") == version:
                return rel
        return None

    def _target_images(self, manifest: dict, latest: str) -> dict[str, str]:
        """Immagini della release latest, filtrate ai servizi presenti in arfea.yml."""
        rel = self._release_by_version(manifest, latest) or {}
        services = self.cfg.config.services
        return {
            svc: img for svc, img in rel.get("images", {}).items()
            if svc in services
        }

    def _pending(self, target_images: dict[str, str]) -> dict[str, str]:
        """Sottoinsieme di target_images con tag diverso da quello installato."""
        services = self.cfg.config.services
        return {
            svc: img for svc, img in target_images.items()
            if services[svc].image != img
        }

    def _split_by_enabled(self, pending: dict[str, str]) -> tuple[dict[str, str], dict[str, str]]:
        """Divide i tag da aggiornare fra servizi accesi e spenti (Redmine #247).
        Acceso = come all'avvio, dipendenze comprese (mosquitto con zwave-js-ui).
        Di uno spento si scrive solo il tag in arfea.yml: niente pull, niente
        riavvio. L'immagine arriva quando il servizio viene acceso, gia' al tag
        certificato."""
        effective = self.cfg.resolve_effective_enabled()
        active = {svc: img for svc, img in pending.items() if effective.get(svc)}
        idle = {svc: img for svc, img in pending.items() if not effective.get(svc)}
        return active, idle

    def _requires(self, manifest: dict, path: list[str], latest: str) -> dict[str, list[str]]:
        """Servizi legati dichiarati dalle release del percorso e da latest:
        ``"requires": {"openhab": ["habapp"]}`` = chi aggiorna openhab aggiorna
        anche habapp. HABApp fino alla 26.12.0 non si collega a OpenHAB 5.3 se un
        thing e' in AUTHORIZATION_PENDING, e la termoregolazione si ferma: le due
        immagini non si possono separare (Redmine #1328)."""
        out: dict[str, list[str]] = {}
        for v in [*path, latest]:
            req = (self._release_by_version(manifest, v) or {}).get("requires")
            if not isinstance(req, dict):
                continue
            for svc, others in req.items():
                if isinstance(others, list):
                    out[svc] = list(dict.fromkeys(
                        [*out.get(svc, []), *(o for o in others if isinstance(o, str))]))
        return out

    @staticmethod
    def _add_required(chosen: dict[str, str], all_pending: dict[str, str],
                      requires: dict[str, list[str]]) -> list[str]:
        """Aggiunge a ``chosen`` i servizi legati a quelli scelti, se accesi e da
        aggiornare. Ritorna quelli aggiunti."""
        added: list[str] = []
        todo = list(chosen)
        while todo:
            for other in requires.get(todo.pop(), []):
                if other in all_pending and other not in chosen:
                    chosen[other] = all_pending[other]
                    added.append(other)
                    todo.append(other)
        return added

    def _foreign_images(self, images: dict[str, str]) -> list[str]:
        """Immagini che il registro non ha per l'architettura di questa
        centralina (OpenHAB 5 su un sistema a 32 bit, Redmine #403). Una
        risposta che manca (registro irraggiungibile) non blocca: il pull, se
        l'immagine non c'e', fallisce comunque prima di toccare i container."""
        return [f"{svc} ({img})" for svc, img in images.items()
                if self.docker.image_runs_here(img) is False]

    def _foreign_message(self, latest: str, foreign: list[str]) -> str:
        return (
            f"La release {latest} non si installa su questa centralina: "
            f"{', '.join(foreign)} non esiste per la sua architettura "
            f"({self.docker.daemon_arch() or '?'}). I servizi restano "
            f"alle versioni di adesso."
        )

    def _migration_versions(self, path: list[str]) -> list[str]:
        """Release del percorso che hanno uno script di migrazione o un
        remove_volumes.yml, in ordine."""
        base = self._migrations_dir()
        return [
            v for v in path
            if any((base / v / name).is_file() for name in ("pre.sh", "post.sh", REMOVE_VOLUMES, REMOVE_SERVICES))
        ]

    def _has_migrations(self, path: list[str]) -> bool:
        """True se almeno una release del percorso ha uno script di migrazione
        (o un remove_volumes.yml)."""
        base = self._migrations_dir()
        return any(
            (base / v / name).is_file()
            for v in path for name in ("pre.sh", "post.sh", REMOVE_VOLUMES, REMOVE_SERVICES)
        )

    def _volume_removals(self, path: list[str]) -> dict[str, list[str]]:
        """Volumi da togliere dichiarati dalle release del percorso
        (migrations/<versione>/remove_volumes.yml: {servizio: [volume, ...]}).

        Gli script di migrazione non toccano arfea.yml (il controller lo tiene in
        memoria e al primo salvataggio li sovrascriverebbe): un volume da togliere
        lo dichiarano qui e lo toglie il controller (Redmine #773)."""
        out: dict[str, list[str]] = {}
        for v in path:
            f = self._migrations_dir() / v / REMOVE_VOLUMES
            if not f.is_file():
                continue
            try:
                data = yaml.safe_load(f.read_text()) or {}
            except (OSError, yaml.YAMLError) as exc:
                logger.warning("Migrazione %s: %s illeggibile: %s", v, REMOVE_VOLUMES, exc)
                continue
            for svc, vols in (data.items() if isinstance(data, dict) else []):
                for vol in vols or []:
                    out.setdefault(str(svc), [])
                    if str(vol) not in out[str(svc)]:
                        out[str(svc)].append(str(vol))
        return out

    def _volume_in_use(self, svc: str, volume: str) -> str:
        """Un file di openhab/conf che nomina il percorso del volume nel container:
        se c'e', il volume serve ancora a qualcosa scritto sull'impianto (regole
        del cliente) e non si toglie. "" se nessuno lo nomina."""
        parts = volume.split(":")
        inside = parts[1] if len(parts) >= 2 else parts[0]
        if svc != "openhab" or not inside.startswith("/"):
            return ""
        conf = Path(self.cfg.config.controller.data_path) / "openhab" / "conf"
        for f in conf.rglob("*"):
            # I log raccontano, non usano: le note di una release finiscono in un
            # item, HABApp le scrive in conf/habapp/log/events.log, e il volume
            # non si toglieva piu' su nessun impianto con HABApp (Redmine #773)
            # Cartelle e file nascosti (.deleted, .git, ...) non sono config in uso:
            # su un impianto lo bloccava conf/.deleted/scripts/...sh.1 (#763)
            rel = f.relative_to(conf)
            if (any(p.lower() in ("log", "logs") for p in rel.parts[:-1]) or _LOG_FILE.search(f.name)
                    or any(p.startswith(".") for p in rel.parts)):
                continue
            try:
                if f.is_file() and f.stat().st_size < 2 * 1024 * 1024 and inside in f.read_text(errors="ignore"):
                    return str(rel)
            except OSError:
                continue
        return ""

    def _service_removals(self, path: list[str]) -> list[str]:
        """Servizi da togliere dichiarati dalle release del percorso
        (migrations/<versione>/remove_services.yml: una lista di nomi)."""
        out: list[str] = []
        for v in path:
            f = self._migrations_dir() / v / REMOVE_SERVICES
            if not f.is_file():
                continue
            try:
                data = yaml.safe_load(f.read_text()) or []
            except (OSError, yaml.YAMLError) as exc:
                logger.warning("Migrazione %s: %s illeggibile: %s", v, REMOVE_SERVICES, exc)
                continue
            for name in (data if isinstance(data, list) else []):
                if str(name) not in out:
                    out.append(str(name))
        return out

    def _apply_service_removals(self, path: list[str]) -> list[str]:
        """Ferma e cancella il container dei servizi dichiarati, li toglie da
        arfea.yml e prova a togliere l'immagine. Un servizio core non si tocca;
        se il container non si ferma, il servizio resta in arfea.yml (meglio un
        servizio ancora gestito che un container orfano). Ritorna i tolti."""
        removed: list[str] = []
        for name in self._service_removals(path):
            svc = self.cfg.config.services.get(name)
            if svc is None:
                continue
            if svc.core:
                logger.warning("Servizio '%s' non tolto: e' core", name)
                continue
            image = svc.image
            res = self.docker.stop_service(name)
            if not res.success:
                logger.warning("Servizio '%s' non tolto: il container non si ferma (%s)", name, res.message)
                continue
            self.cfg.remove_service(name)
            try:
                self.docker.client.images.remove(image)
            except Exception:
                pass   # usata da altro o gia' assente: resta, non e' un errore
            removed.append(name)
        return removed

    def _apply_volume_removals(self, path: list[str]) -> list[str]:
        """Toglie da arfea.yml i volumi dichiarati. Ritorna i servizi cambiati,
        da ricreare. Un volume ancora nominato in openhab/conf resta, con l'avviso."""
        changed: list[str] = []
        for svc, vols in self._volume_removals(path).items():
            for vol in vols:
                used = self._volume_in_use(svc, vol)
                if used:
                    logger.warning("Volume %s di '%s' non tolto: lo nomina openhab/conf/%s "
                                   "(togliere a mano dopo aver sistemato quel file)", vol, svc, used)
                    continue
                if self.cfg.remove_service_volume(svc, vol) and svc not in changed:
                    changed.append(svc)
        return changed

    # ------------------------------------------------------------------
    # Check (non distruttivo)
    # ------------------------------------------------------------------

    def check(self) -> ReleaseCheckResult:
        try:
            manifest = self._fetch_manifest()
        except Exception as exc:
            logger.warning("Check release fallito: %s", exc)
            return ReleaseCheckResult(error=str(exc))

        current = self.cfg.config.controller.release or self._infer_current(manifest["releases"])
        path, latest = self._build_path(manifest, current)
        target_images = self._target_images(manifest, latest)
        pending = self._pending(target_images)
        effective = self.cfg.resolve_effective_enabled()

        services_diff = [
            ServiceUpdateInfo(
                name=svc,
                current_image=self.cfg.config.services[svc].image,
                target_image=img,
                enabled=bool(effective.get(svc)),
            )
            for svc, img in pending.items()
        ]

        # Codice HABApp come componente aggiuntivo (pseudo-servizio "habapp-code").
        # Riusa ServiceUpdateInfo: i campi *_image portano qui le versioni codice.
        target_code = self._target_habapp_code(manifest, latest)
        installed_code = self._installed_code_version()
        if target_code and target_code["version"] != installed_code:
            services_diff.append(
                ServiceUpdateInfo(
                    name=HABAPP_CODE,
                    current_image=installed_code or "(nessuno)",
                    target_image=target_code["version"],
                )
            )

        # Release con immagini che su questa architettura non esistono: non si
        # propone, e il motivo va dove la Web UI mostra gli errori
        foreign = self._foreign_images(
            {svc: img for svc, img in pending.items() if effective.get(svc)})
        if foreign:
            return ReleaseCheckResult(
                current_release=current, latest_release=latest, path=path,
                error=self._foreign_message(latest, foreign),
            )

        notes_parts = []
        for v in path or [latest]:
            rel = self._release_by_version(manifest, v)
            if rel and rel.get("notes"):
                notes_parts.append(f"{v}: {rel['notes']}")

        # Una release puo' portare solo migrazioni (la 2026.11.01 toglie un volume
        # e basta): senza software nuovo prima non si proponeva, e il segno di
        # release restava indietro per sempre (Redmine #773). Anche un segno
        # indietro senza niente da fare si propone: l'apply lo fa solo avanzare.
        migrations = self._migration_versions(path)
        return ReleaseCheckResult(
            update_available=bool(services_diff) or bool(path),
            current_release=current,
            latest_release=latest,
            path=path,
            services=services_diff,
            migrations=migrations,
            requires=self._requires(manifest, path, latest),
            notes="\n".join(notes_parts),
        )

    # ------------------------------------------------------------------
    # Apply (background task)
    # ------------------------------------------------------------------

    def _migrations_dir(self) -> Path:
        return Path(self.cfg.config.controller.data_path) / "arfea-controller" / "migrations"

    def _run_migration(self, version: str, phase: str, from_version: str) -> None:
        """Esegue migrations/<version>/<phase>.sh se presente. phase = pre|post.
        Lo script è responsabile di impostare owner 9001:9001 sui file OpenHAB.
        Eccezione se lo script esce con codice != 0 (→ rollback)."""
        script = self._migrations_dir() / version / f"{phase}.sh"
        if not script.is_file():
            return
        logger.info("Migrazione %s/%s.sh in esecuzione...", version, phase)
        env = {
            **os.environ,
            "DATA_PATH": self.cfg.config.controller.data_path,
            "OH_CONF": str(Path(self.cfg.config.controller.data_path) / "openhab" / "conf"),
            "FROM_VERSION": from_version,
            "TO_VERSION": version,
        }
        result = subprocess.run(
            ["bash", str(script)],
            env=env, capture_output=True, text=True, timeout=600,
        )
        if result.stdout:
            logger.info("Migrazione %s/%s stdout: %s", version, phase, result.stdout.strip())
        if result.returncode != 0:
            raise RuntimeError(
                f"Migrazione {version}/{phase}.sh fallita (rc={result.returncode}): "
                f"{result.stderr.strip()}"
            )

    def _recreate_in_order(self, service_names: list[str],
                           done: Optional[list[str]] = None,
                           tried: Optional[list[str]] = None) -> None:
        """Ricrea i servizi indicati rispettando l'ordine delle dipendenze.
        I servizi non in startup order (disabilitati) sono ignorati: l'immagine
        aggiornata si applicherà al prossimo avvio. In ``done`` finiscono quelli
        ripartiti (se un altro si ferma, loro non tornano indietro), in ``tried``
        tutti quelli toccati (gli altri girano ancora con l'immagine di prima)."""
        order = [s for s in self.cfg.get_startup_order() if s in service_names]
        for name in order:
            if tried is not None:
                tried.append(name)
            res = self.docker.recreate_service(name)
            if not res.success:
                raise RuntimeError(f"Recreate '{name}' fallito: {res.message}")
            if done is not None:
                done.append(name)

    def _install_habapp_code(self, target_code: dict) -> tuple[bool, str]:
        """Installa il codice HABApp con i servizi aggiornati gia' ripartiti.
        Ritorna (installato, perche' no).

        Il token di HABApp lo conia la console di OpenHAB, e serve solo a un
        HABApp acceso il cui config.yml non ne ha uno. Fino al 1.9.12 il codice
        si installava prima di ricreare i servizi, con OpenHAB appena riavviato
        dal backup: la console non rispondeva in 2 minuti e l'aggiornamento si
        fermava tutto, anche dove HABApp era spento (Redmine #1184). Ora si
        aspetta OpenHAB, e se non arriva il codice resta per il prossimo giro
        senza toccare niente."""
        version = target_code["version"]
        self.status.step = HABAPP_CODE
        if self._habapp_enabled() and self.habapp.needs_config():
            self.status.state = ReleaseUpdateState.WAITING_HEALTHY
            self.status.message = "Attesa di OpenHAB per il token di HABApp..."
            if not self.docker.wait_openhab_ready(timeout=OPENHAB_READY_TIMEOUT):
                msg = (f"OpenHAB non pronto entro {OPENHAB_READY_TIMEOUT // 60} minuti: "
                       f"senza la sua console non si conia il token di HABApp")
                logger.warning("Codice HABApp %s non installato: %s", version, msg)
                return (False, msg)
        self.status.state = ReleaseUpdateState.RECREATING
        self.status.message = f"Installazione codice HABApp {version}..."
        ok, msg = self.habapp.install_code(
            version, target_code.get("url", ""), target_code.get("sha256", ""))
        if not ok:
            logger.warning("Codice HABApp %s non installato: %s", version, msg)
            return (False, msg)
        return (True, "")

    def mark_starting(self) -> bool:
        """Prenota l'aggiornamento prima di rispondere alla richiesta. False se ce
        n'e' gia' uno in corso (anche solo prenotato o in attesa di una scelta)."""
        if self.status.state not in (
            ReleaseUpdateState.IDLE,
            ReleaseUpdateState.COMPLETED,
            ReleaseUpdateState.FAILED,
            ReleaseUpdateState.ROLLED_BACK,
        ):
            return False
        self.status = ReleaseUpdateStatus(
            state=ReleaseUpdateState.STARTING,
            message="Richiesta ricevuta, avvio dell'aggiornamento...",
            started_at=datetime.now(),
        )
        return True

    def run_apply(
        self,
        selected: Optional[list[str]] = None,
        excluded: Optional[list[str]] = None,
    ) -> ReleaseUpdateStatus:
        """Applica l'aggiornamento verso ``latest``. Se ``selected`` è dato, aggiorna
        solo quei servizi (conferma software-per-software); ``excluded`` toglie
        quelli che l'utente ha spento e aggiorna tutto il resto (il widget, che
        non ha un interruttore per ogni componente, Redmine #248). Un servizio
        legato a uno scelto (``requires``) si aggiorna comunque (#1328). I servizi
        spenti ricevono sempre e solo il tag. Bloccante: usare come background
        task."""
        if self.status.state not in (
            ReleaseUpdateState.IDLE,
            ReleaseUpdateState.STARTING,     # impostato da mark_starting()
            ReleaseUpdateState.COMPLETED,
            ReleaseUpdateState.FAILED,
            ReleaseUpdateState.ROLLED_BACK,
        ):
            return self.status

        try:
            manifest = self._fetch_manifest()
        except Exception as exc:
            self.status = ReleaseUpdateStatus(
                state=ReleaseUpdateState.FAILED,
                message=f"Manifest non raggiungibile: {exc}",
                completed_at=datetime.now(),
            )
            return self.status

        current = self.cfg.config.controller.release or self._infer_current(manifest["releases"])
        path, latest = self._build_path(manifest, current)
        target_images = self._target_images(manifest, latest)
        # Solo i servizi accesi sono da scegliere, scaricare e riavviare; gli
        # spenti (idle) prendono il tag in ogni caso.
        all_pending, idle = self._split_by_enabled(self._pending(target_images))

        # Codice HABApp: pseudo-componente selezionabile accanto ai servizi.
        target_code = self._target_habapp_code(manifest, latest)
        installed_code = self._installed_code_version()
        code_pending = bool(target_code and target_code["version"] != installed_code)

        pending = dict(all_pending)
        apply_code = code_pending
        if selected is not None:
            pending = {svc: img for svc, img in all_pending.items() if svc in selected}
            apply_code = code_pending and HABAPP_CODE in selected
        if excluded:
            pending = {svc: img for svc, img in pending.items() if svc not in excluded}
            apply_code = apply_code and HABAPP_CODE not in excluded
        linked = self._add_required(pending, all_pending, self._requires(manifest, path, latest))
        linked_note = ""
        if linked:
            linked_note = (f" (aggiornato anche {', '.join(linked)}: in questa release "
                           f"va insieme agli altri software scelti)")
            logger.warning("Servizi aggiunti all'aggiornamento perche' legati a quelli scelti: %s",
                           ", ".join(linked))

        self.status = ReleaseUpdateStatus(
            state=ReleaseUpdateState.STARTING,
            message=f"Preparazione dell'aggiornamento alla versione {latest}...",
            current_release=current,
            target_release=latest,
            started_at=self.status.started_at or datetime.now(),
        )

        # Niente da fare solo se anche il percorso e' vuoto: una release di sole
        # migrazioni, o un segno di release indietro, vanno avanti (Redmine #773)
        if not pending and not apply_code and not idle and not path:
            self.status.state = ReleaseUpdateState.COMPLETED
            self.status.message = "Nessun aggiornamento da applicare"
            self.status.completed_at = datetime.now()
            return self.status

        # Upgrade completo = si stanno aggiornando TUTTI i componenti accesi con
        # diff pendente (immagini + codice). Solo allora girano le migrazioni
        # (pensate per l'intero set release).
        all_keys = set(all_pending) | ({HABAPP_CODE} if code_pending else set())
        sel_keys = set(pending) | ({HABAPP_CODE} if apply_code else set())
        full_upgrade = sel_keys == all_keys

        # Guard controller_min sulla release finale
        from .main import VERSION  # import locale: evita ciclo all'import
        target_rel = self._release_by_version(manifest, latest) or {}
        min_ctrl = target_rel.get("controller_min")
        if min_ctrl and _version_lt(VERSION, min_ctrl):
            self._fail(
                f"La release {latest} richiede controller >= {min_ctrl} "
                f"(attuale {VERSION}). Aggiorna prima il controller."
            )
            return self.status

        # Prima del backup: un'immagine che su questa architettura non esiste
        # fermerebbe l'aggiornamento al pull, dopo il fermo dell'impianto
        foreign = self._foreign_images(pending)
        if foreign:
            self._fail(self._foreign_message(latest, foreign))
            return self.status

        migrate = full_upgrade and bool(path)
        if not pending and not apply_code and not (migrate and self._has_migrations(path)):
            # Cambiano solo i tag dei servizi spenti, o non cambia niente e il
            # segno di release e' solo indietro: si scrive e basta. Il backup
            # fermerebbe l'impianto per niente, e non c'e' nulla da scaricare
            # ne' da riavviare.
            self.cfg.set_service_images(idle)
            logger.info("Tag dei servizi spenti aggiornati: %s", idle)
            return self._complete(latest, target_images, target_code, list(idle))

        # Backup come punto di ripristino
        self.status.state = ReleaseUpdateState.BACKUP
        self.status.message = "Backup pre-aggiornamento in corso..."
        backup_status = self.backup.run_backup()
        backup_note = linked_note
        if backup_status.state.value == "failed":
            if backup_status.no_space:
                # Niente spazio nemmeno togliendo i backup vecchi: decide l'utente
                # (Redmine #201).
                if not self._ask_continue_without_backup(backup_status.message):
                    self._fail(
                        "Aggiornamento fermato: non c'era spazio per il backup. Libera "
                        "spazio sulla centralina e riprova."
                    )
                    return self.status
                backup_note += " (senza backup: scelto per mancanza di spazio)"
                logger.warning("Aggiornamento senza backup, su scelta dell'utente")
            elif backup_status.archive:
                # Archivio locale integro, fallito solo il caricamento su WebDAV: il
                # punto di ripristino c'e', l'aggiornamento non si ferma (#204).
                backup_note += " (backup salvato sulla centralina, non caricato su WebDAV)"
                logger.warning("Backup solo locale: %s", backup_status.message)
            else:
                self._fail(f"Backup pre-aggiornamento fallito: {backup_status.message}")
                return self.status
        self.status.state = ReleaseUpdateState.BACKUP

        prev_images = {svc: self.cfg.config.services[svc].image for svc in {**pending, **idle}}
        prev_code = installed_code       # versione codice pre-apply (per rollback)
        code_installed = False
        code_error = ""                  # codice HABApp non installato: perche'
        recreated: list[str] = []        # ripartiti sani sulla versione nuova
        touched: list[str] = []          # ricreati, o almeno provati

        try:
            # 1) migrazioni pre (una per release attraversata), solo upgrade completo
            if migrate:
                self.status.state = ReleaseUpdateState.MIGRATING_PRE
                self.status.message = "Preparazione (migrazioni pre)..."
                prev = current
                for v in path:
                    self._run_migration(v, "pre", prev)
                    prev = v

            # 2) pull (fail-fast prima di toccare i container), solo dei servizi
            # accesi: gli spenti scaricheranno la loro quando vengono accesi
            self.status.state = ReleaseUpdateState.PULLING
            digests = self._target_digests(manifest, latest)
            for svc, img in pending.items():
                self.status.step = svc
                self.status.message = f"Scaricamento della nuova versione di {svc}..."
                if digests.get(svc):
                    # Per digest (firmato in releases.json): l'immagine provata,
                    # anche se qualcuno ha ripubblicato lo stesso tag (#772).
                    ota_signature.pull_pinned(self.docker.client, img, digests[svc])
                    continue
                res = self.docker.pull_image(img)
                if not res.success:
                    raise RuntimeError(res.message)

            # 3) scrittura chirurgica dei soli tag in arfea.yml (spenti compresi)
            if pending or idle:
                self.cfg.set_service_images({**pending, **idle})
            # 3a) servizi tolti dalle release (remove_services.yml: samba, 2026.11.02)
            if migrate:
                gone = self._apply_service_removals(path)
                if gone:
                    logger.warning("Servizi tolti dalla release: %s", ", ".join(gone))
            # 3b) volumi tolti dalle release (remove_volumes.yml, Redmine #773):
            # il servizio cambiato va ricreato, anche senza tag nuovo
            volume_changed = self._apply_volume_removals(path) if migrate else []

            # 4) recreate + health-gate dei servizi aggiornati, HABApp escluso:
            # OpenHAB riparte prima del codice HABApp, che puo' volere un token
            # dalla sua console (Redmine #1184).
            recreate_targets = list(pending.keys())
            for svc in volume_changed:
                if svc not in recreate_targets:
                    recreate_targets.append(svc)
            first = [s for s in recreate_targets if s != "habapp"]
            self.status.state = ReleaseUpdateState.RECREATING
            self.status.step = ""
            if "openhab" in first:
                # Chi guarda il widget di OpenHAB sta per perdere la pagina: che lo
                # sappia prima, invece di vederla sparire (Redmine #197).
                self.status.message = (
                    "Riavvio di OpenHAB: la pagina torna disponibile fra "
                    "qualche minuto e riprende da qui"
                )
            else:
                self.status.message = "Riavvio dei servizi aggiornati..."
            self._recreate_in_order(first, recreated, touched)

            # 5) codice HABApp: scarica, verifica, spacchetta, provisiona. Non
            # ricrea il container: lo fa il passo 6, cosi' un solo recreate
            # applica anche l'eventuale tag nuovo di habapp. Se non va, i servizi
            # gia' ripartiti restano alla versione nuova: l'aggiornamento finisce
            # parziale e il codice si riprova al prossimo.
            if apply_code:
                code_installed, code_error = self._install_habapp_code(target_code)

            # 6) HABApp: per il tag nuovo, per il codice nuovo o per tutti e due
            if "habapp" in recreate_targets or (code_installed and self._habapp_enabled()):
                self.status.state = ReleaseUpdateState.RECREATING
                self.status.step = "habapp"
                self.status.message = "Riavvio di HABApp..."
                self._recreate_in_order(["habapp"], recreated, touched)

            # 7) migrazioni post, solo upgrade completo (codice HABApp compreso)
            if migrate and not code_error:
                self.status.state = ReleaseUpdateState.MIGRATING_POST
                self.status.message = "Finalizzazione (migrazioni post)..."
                prev = current
                for v in path:
                    self._run_migration(v, "post", prev)
                    prev = v

        except Exception as exc:
            logger.error("Aggiornamento fallito: %s", exc)
            kept = self._rollback(prev_images, keep=recreated, touched=touched)
            if code_installed:
                self._rollback_code(target_code["version"], prev_code)
            parts = [f"Aggiornamento fallito: {exc}."]
            if any(s not in kept for s in prev_images):
                parts.append("Tornati alla versione di prima i servizi non ancora ripartiti.")
            if kept:
                # Un OpenHAB che ha gia' aggiornato l'userdata non torna indietro:
                # sarebbe un downgrade (Redmine #1184).
                parts.append(f"Restano alla versione nuova, gia' ripartiti: {', '.join(kept)}.")
            if code_installed:
                parts.append("Codice HABApp ripristinato.")
            parts.append("Backup disponibile per ripristino manuale.")
            self._fail(" ".join(parts))
            return self.status

        applied = list(pending) + list(idle) + ([HABAPP_CODE] if code_installed else [])
        status = self._complete(latest, target_images, target_code, applied, backup_note,
                                code_error)
        if pending:
            self.launch_cleanup()
        return status

    def launch_cleanup(self, keep_build_cache: bool = False) -> None:
        """Dopo un aggiornamento restano le immagini vecchie dei servizi aggiornati
        e, se cambia OpenHAB, la copia tar dell'userdata che la sua immagine scrive
        in userdata/backup (300-620 MB): le toglie pulizia-post-migrazione.sh
        --dopo-aggiornamento (Redmine #542), con cache, kernel vecchi e journal.
        Gira sull'host fuori dal container: aspetta lui che OpenHAB sia sano, e un
        riavvio del controller non la interrompe. Il log: journalctl -u arfea-pulizia.

        La lancia anche il controller appena aggiornato (Redmine #1363), con
        ``keep_build_cache``: la cache ancora valida fa durare pochi secondi la
        build dell'aggiornamento dopo, e se manca spazio la toglie gia' chi la fa."""
        script = os.path.join(self.cfg.config.controller.data_path, CLEANUP_SCRIPT_REL)
        if not os.path.isfile(script):
            logger.warning("Pulizia dopo l'aggiornamento saltata: manca %s", script)
            return
        try:
            res = subprocess.run(
                ["nsenter", "-t", "1", "-m", "--", "systemd-run", f"--unit={CLEANUP_UNIT}",
                 "--collect", "--quiet", "/bin/bash", script, "--apply", "--dopo-aggiornamento",
                 *(["--tieni-cache"] if keep_build_cache else [])],
                capture_output=True, text=True, timeout=30,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            logger.warning("Pulizia dopo l'aggiornamento non avviata: %s", exc)
            return
        if res.returncode != 0 and "already" in res.stderr:
            # Quella di un aggiornamento appena finito aspetta ancora il suo turno:
            # parte dopo di questo, e toglie anche i suoi avanzi.
            logger.info("Pulizia del disco gia' in attesa sull'host (journalctl -u %s)", CLEANUP_UNIT)
        elif res.returncode != 0:
            logger.warning("Pulizia dopo l'aggiornamento non avviata: %s", res.stderr.strip())
        else:
            logger.info("Pulizia del disco avviata sull'host (journalctl -u %s)", CLEANUP_UNIT)

    def _complete(
        self,
        latest: str,
        target_images: dict[str, str],
        target_code: Optional[dict],
        applied: list[str],
        backup_note: str = "",
        code_error: str = "",
    ) -> ReleaseUpdateStatus:
        """Chiude un apply riuscito. Il marker avanza solo se TUTTE le immagini
        della release ora combaciano E la versione del codice HABApp bersaglio
        (se dichiarata) e' quella installata."""
        images_ok = all(
            self.cfg.config.services[svc].image == img
            for svc, img in target_images.items()
        )
        # Il provisioning scrive la versione deployata anche quando si ferma
        # sul token: per il codice conta l'esito dell'installazione.
        code_ok = not code_error and (
            target_code is None or self._installed_code_version() == target_code["version"])
        if images_ok and code_ok:
            self.cfg.set_release(latest)
            self.status.current_release = latest
            done_msg = f"Aggiornamento completato: sistema alla versione {latest}{backup_note}"
        elif code_error:
            done_msg = (
                f"Aggiornamento parziale: i servizi sono aggiornati, il codice HABApp "
                f"{target_code['version'] if target_code else ''} no ({code_error}). "
                f"Riprova l'aggiornamento: i servizi sono gia' a posto, manca il codice.{backup_note}"
            )
        else:
            done_msg = (
                "Aggiornamento parziale completato. Alcuni software non sono stati "
                "aggiornati: le migrazioni di versione verranno applicate al "
                f"completamento dell'upgrade.{backup_note}"
            )

        self.status.state = ReleaseUpdateState.COMPLETED
        self.status.message = done_msg
        self.status.step = ""
        self.status.completed_at = datetime.now()
        logger.info("Apply completato (componenti: %s)", applied)
        return self.status

    # ------------------------------------------------------------------
    # Rollback / fail helpers
    # ------------------------------------------------------------------

    def _rollback(self, prev_images: dict[str, str], keep: list[str],
                  touched: list[str]) -> list[str]:
        """Riporta i tag immagine ai valori pre-apply, tranne quelli dei servizi
        in ``keep``: gia' ripartiti sani sulla versione nuova. OpenHAB a quel
        punto ha gia' aggiornato l'userdata, e rimetterlo alla versione di prima
        sarebbe un downgrade (Redmine #1184). Si ricrea solo chi e' stato toccato
        (``touched``): gli altri girano ancora con l'immagine di prima, e
        ricrearli sarebbe un fermo in piu' per niente. Ritorna quelli rimasti."""
        back = {svc: img for svc, img in prev_images.items() if svc not in keep}
        try:
            changed = self.cfg.set_service_images(back)
            for name in [s for s in self.cfg.get_startup_order()
                         if s in changed and s in touched]:
                self.docker.recreate_service(name)
        except Exception as exc:
            logger.error("Rollback parzialmente fallito: %s", exc)
        return [svc for svc in prev_images if svc in keep]

    def _rollback_code(self, new_version: str, prev_version: str) -> None:
        """Annulla l'installazione del codice HABApp appena spacchettato: rimuove
        la dir <new_version> (source_dir() torna a prev_version, o a nulla se non
        c'era codice prima), ri-provisiona col codice precedente e ricrea habapp."""
        try:
            self.habapp.remove_code_version(new_version)
            self.habapp.provision()
            if self._habapp_enabled():
                self.docker.recreate_service("habapp")
            logger.info("Codice HABApp ripristinato a '%s'", prev_version or "(nessuno)")
        except Exception as exc:
            logger.error("Rollback codice HABApp parzialmente fallito: %s", exc)

    def _fail(self, message: str) -> None:
        self.status.state = ReleaseUpdateState.FAILED
        self.status.message = message
        self.status.completed_at = datetime.now()


def _version_lt(a: str, b: str) -> bool:
    """True se la versione a < b (confronto numerico per componenti, es. 1.2.1)."""
    def parts(v: str) -> list[int]:
        out = []
        for p in v.split("."):
            num = "".join(ch for ch in p if ch.isdigit())
            out.append(int(num) if num else 0)
        return out
    return parts(a) < parts(b)
