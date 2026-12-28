"""Provisioning di HABApp: funzioni attive, sorgenti, token, params.

Modello di proprieta' dei file sotto openhab/conf/habapp (= /habapp/config nel
container):

    rules/<funzione>/   CONTROLLER  risincronizzati dai sorgenti ad ogni avvio
    lib/<funzione>/     CONTROLLER  (cosi' un OTA aggiorna davvero le regole)
    lib/system/         CONTROLLER  base comune
    config.yml          MISTO       scritto solo se manca il token (vedi sotto)
    logging.yml         UTENTE      deployato se manca, mai sovrascritto
    params/*.yml        UTENTE      configurazione dell'impianto, mai sovrascritta

Il controller tocca SOLO le cartelle che spedisce lui: le regole specifiche
cliente gia' presenti su un impianto (accessControl/, infraRed/, aasystem/...)
non vengono ne' aggiornate ne' rimosse. Unica eccezione le regole superate da
altro (_OBSOLETE_RULE_FILES), che si tolgono quando chi le sostituisce e' a bordo.
"""

from __future__ import annotations

import contextlib
import copy
import hashlib
import logging
import os
import re
import secrets
import shutil
import stat
import tarfile
import time
from pathlib import Path
from urllib.parse import urlparse
from typing import TYPE_CHECKING

import httpx
import yaml

from .config import ConfigManager
from .models import HABAppFunctionInfo, HABAppStatus

if TYPE_CHECKING:  # evita l'import circolare docker_manager <-> habapp_manager
    from .docker_manager import DockerManager

logger = logging.getLogger(__name__)

# UID/GID con cui gira il container HABApp: l'immagine spacemanspiff2007/habapp
# ha USER_ID=9001/GROUP_ID=9001 di default, gli stessi di OpenHAB — ed e' il
# motivo per cui la sua config puo' stare sotto openhab/conf/ senza litigi.
OH_UID = 9001
OH_GID = 9001

# Un API token OpenHAB ha forma oh.<nome>.<segreto>
_TOKEN_RE = re.compile(r"^oh\.[A-Za-z0-9._-]+$")

_URL_PLACEHOLDER = "__ARFEA_OH_URL__"
_TOKEN_PLACEHOLDER = "__ARFEA_OH_TOKEN__"

# Le funzioni attivabili. La chiave e' quella che finisce in arfea.yml.
# NB: per la termoregolazione la chiave ("thermo", che deve combaciare con
# HABApp.parameters.DictParameter('thermo') -> params/thermo.yml) NON coincide col nome
# della cartella delle regole ("thermostats").
# Deve restare allineato a scripts/habapp-subset.sh, che decide cosa spedire.
_FUNCTIONS: dict[str, dict] = {
    "thermo": {
        "label": "Termoregolazione",
        "description": "Termostati, valvole, fancoil, radiatori, finestre",
        "rules": "thermostats",
        "libs": ["thermostats"],
        "params": "thermo",
    },
    "irrigation": {
        "label": "Irrigazione",
        "description": "Zone, pompe, elettrovalvole, sensori pioggia",
        "rules": "irrigation",
        "libs": ["irrigation"],
        "params": "irrigation",
    },
    "loads": {
        "label": "Controllo carichi",
        "description": "Distacco dei carichi al superamento della potenza disponibile",
        "rules": "loads",
        "libs": ["loads"],
        "params": "loads",
    },
}

# Librerie comuni a tutte le funzioni (system.utils.Utils)
_BASE_LIBS = ["system"]
# Regole della BASE COMUNE: non appartengono a nessuna funzione ma servono a
# tutte. aasystem/tools.py definisce la regola 'Tools' (i timer), che termostati,
# carichi e irrigazione prendono con get_rule('Tools'): senza, get_rule solleva
# KeyError e la funzione muore al primo termostato/carico/zona, lasciando
# l'impianto con i soli item globali. Deve restare allineato a HABAPP_RULE_FILES
# in scripts/habapp-subset.sh, che decide cosa entra nei tarball.
_BASE_RULE_FILES = ["aasystem/tools.py"]
# Regole lasciate sugli impianti dai controller precedenti (e dalle installazioni
# HABApp native) il cui lavoro oggi lo fa altro: file sotto rules/ -> file sotto
# openhab/conf che lo sostituisce. Si tolgono solo se il sostituto e' a bordo.
# aasystem/time.py: le fasce giornaliere (timeSlots, timeSlot, isHoliday,
# holidayName, adesso) le gestisce arfea_system.js dello skeleton dalla 1.6.0, ma
# il file restava e girava insieme al JS; su un impianto andava in errore due
# volte al minuto (Redmine #241).
# aasystem/arfea.py: codice ARFEA 3.0.2, che il controller non porta e trova
# sugli impianti migrati. Item di sistema, utenti, messaggi e gBatteryPowered
# stanno in arfea.items e arfea_system.js dello skeleton, wifi e IP li gestisce
# il controller. A ogni avvio di HABApp ricreava i gruppi aggregatori con tag
# semantici (gLights come Lightbulb, ...): i tag li toglie heal.OpenHABWatch
# (Redmine #519).
_OBSOLETE_RULE_FILES = {
    "aasystem/time.py": "automation/js/arfea_system.js",
    "aasystem/arfea.py": "automation/js/arfea_system.js",
}
_OBSOLETE_SUFFIX = ".obsoleto"

# Prova dall'interno del container HABApp: l'url di OpenHAB risponde? Un errore
# HTTP (401, 404) vuol dire che qualcuno risponde, quindi va bene.
_URL_PROBE = (
    "import sys, urllib.request, urllib.error\n"
    "try:\n"
    "    urllib.request.urlopen(sys.argv[1] + '/rest/', timeout=5)\n"
    "except urllib.error.HTTPError:\n"
    "    pass\n"
    "except Exception:\n"
    "    sys.exit(1)\n"
)
_URL_LINE_RE = re.compile(r"(?m)^(\s+url:\s*['\"]?)(https?://[^\s'\"]+)")
# Sezione mqtt di config.yml e la sua riga host (Redmine #339).
_MQTT_SECTION_RE = re.compile(r"(?ms)^mqtt:[ \t]*\n(.*?)(?=^\S|\Z)")
_MQTT_HOST_RE = re.compile(r"""(?m)^(\s+host:[ \t]*)(['"]?)([^'"\s#]*)\2""")
_LOOPBACK_HOSTS = ("localhost", "127.0.0.1", "::1")


def _mqtt_host(text: str) -> tuple[str, int, int]:
    """(host, inizio, fine) del broker MQTT in un config.yml; ("", -1, -1) se
    la sezione o la riga non ci sono."""
    sec = _MQTT_SECTION_RE.search(text)
    if not sec:
        return ("", -1, -1)
    m = _MQTT_HOST_RE.search(sec.group(1))
    if not m:
        return ("", -1, -1)
    return (m.group(3), sec.start(1) + m.start(3), sec.start(1) + m.end(3))
_ROOT_FILES = ["config.yml", "logging.yml"]

# config.yml scritti dal vecchio HABApp (Redmine #828). Fino alla 25.12 HABApp li
# convertiva da solo, in memoria; la 26.x ha tolto queste conversioni e si ferma
# con un errore di validazione, in riavvio continuo:
#  - mqtt.connection.client_id: si chiama identifier dalla 2024.02;
#  - un topic con la QoS vuota ("- - '#'" e sotto "  - "): dalla 2024.11 la 25.12
#    lo trasformava nel solo topic, con la QoS di default.
# Si cambia il testo (i commenti restano) solo nella sezione mqtt, e si scrive
# solo se il file riletto e' quello atteso.
_CLIENT_ID_RE = re.compile(r"(?m)^([ \t]+)client_id:")
_IDENTIFIER_RE = re.compile(r"(?m)^[ \t]+identifier:")
_CLIENT_ID_LINE_RE = re.compile(r"(?m)^[ \t]+client_id:.*(?:\n|\Z)")
_EMPTY_QOS_TOPIC_RE = re.compile(
    r"""(?m)^([ \t]*)- - ('[^'\n]*'|"[^"\n]*"|[^\s#'"][^\n]*?)[ \t]*(?:[ \t]#[^\n]*)?\n"""
    r"""\1  -[ \t]*(?:null|~)?[ \t]*(?:#[^\n]*)?(?:\n|\Z)""")
# identifier esiste dalla 2024.02: sotto, il client_id resta com'e'.
_IDENTIFIER_SINCE = (24, 2)


def _old_mqtt_format(data: dict, rename_client_id: bool = True) -> dict | None:
    """La config come la vuole HABApp 26, ricavata da quella letta; None se non
    c'e' niente da convertire."""
    mqtt = data.get("mqtt") if isinstance(data, dict) else None
    if not isinstance(mqtt, dict):
        return None
    out = copy.deepcopy(data)
    changed = False
    conn = out["mqtt"].get("connection")
    if rename_client_id and isinstance(conn, dict) and "client_id" in conn:
        cid = conn.pop("client_id")
        conn.setdefault("identifier", cid)
        changed = True
    sub = out["mqtt"].get("subscribe")
    topics = sub.get("topics") if isinstance(sub, dict) else None
    if isinstance(topics, list):
        for i, t in enumerate(topics):
            if isinstance(t, list) and len(t) == 2 and t[1] is None:
                topics[i] = t[0]
                changed = True
    return out if changed else None

# Marker con la versione del codice effettivamente deployata in
# openhab/conf/habapp. I sorgenti (arfea-controller/habapp/<ver>) possono essere
# piu' avanti: l'OTA del controller li porta a bordo senza deployarli.
_VERSION_MARKER = ".arfea-habapp-version"


def function_names() -> list[str]:
    return list(_FUNCTIONS)


# Esito dell'ultimo provisioning. Vive a livello di modulo perche' chi lo esegue
# (docker_manager, alla creazione del container) e chi deve riferirlo all'utente
# (le API in main.py) usano due istanze diverse del manager.
_last_provision: tuple[bool, str] = (True, "")


def last_provision() -> tuple[bool, str]:
    """(ok, messaggio) dell'ultimo provisioning eseguito in questo processo."""
    return _last_provision


class HABAppManager:
    """Stateless: si costruisce dove serve (main.py per le API, docker_manager
    alla creazione del container)."""

    def __init__(self, config_manager: ConfigManager, docker_manager: "DockerManager | None" = None):
        self.cfg = config_manager
        self.docker = docker_manager

    # ------------------------------------------------------------------
    # Percorsi
    # ------------------------------------------------------------------

    @property
    def _data_path(self) -> Path:
        return Path(self.cfg.config.controller.data_path)

    def source_dir(self) -> Path | None:
        """Sorgenti HABApp portati dall'OTA: arfea-controller/habapp/<versione>."""
        base = self._data_path / "arfea-controller" / "habapp"
        if not base.is_dir():
            return None
        versions = [d for d in base.iterdir() if d.is_dir()]
        if not versions:
            return None

        def sort_key(p: Path) -> tuple:
            try:
                return (1, tuple(int(x) for x in p.name.split(".")))
            except ValueError:
                return (0, ())

        return max(versions, key=sort_key)

    def source_version(self) -> str:
        src = self.source_dir()
        return src.name if src else ""

    def deployed_version(self) -> str:
        """Versione del codice davvero in esecuzione (marker in conf/habapp).

        Diversa da source_version() quando l'OTA del controller ha portato a
        bordo sorgenti nuovi che nessuno ha ancora deployato. Vuota se il marker
        non c'e' (impianto provisionato da un controller precedente): sta a chi
        chiama decidere cosa farne, vedi needs_deploy() e ReleaseManager."""
        cur = _read_regular(self.config_dir() / _VERSION_MARKER, self._conf())
        return cur[0].strip() if cur else ""

    def needs_deploy(self) -> bool:
        """True se a bordo c'e' codice diverso da quello deployato.

        Marker assente = provisioning fatto da un controller che non lo
        scriveva: si rideploya una volta, ed e' proprio cio' che serve, perche'
        quei provisioning non copiavano la base comune (rules/aasystem/tools.py)."""
        src = self.source_version()
        return bool(src) and src != self.deployed_version()

    def config_dir(self) -> Path:
        """openhab/conf/habapp — montata su /habapp/config nel container."""
        return self._conf() / "habapp"

    def _conf(self) -> Path:
        """openhab/conf: la base fidata per i file di HABApp. Nel container di
        OpenHAB e' un mount, quindi da li' non si sostituisce; tutto cio' che sta
        sotto (habapp/ compresa) lo possono cambiare i container."""
        return self._data_path / "openhab" / "conf"

    def params_dir(self) -> Path:
        return self.config_dir() / "params"

    def params_file(self, function: str) -> Path:
        return self.params_dir() / f"{_FUNCTIONS[function]['params']}.yml"

    # ------------------------------------------------------------------
    # Funzioni attive
    # ------------------------------------------------------------------

    def selected_functions(self) -> list[str]:
        """Funzioni attive. Se non sono mai state configurate le deduce
        dall'impianto (senza persistere: lo fa provision)."""
        configured = self.cfg.config.habapp.functions
        if configured is None:
            return self._infer_functions()
        out = []
        for f in configured:
            if f in _FUNCTIONS:
                out.append(f)
            else:
                logger.warning("Funzione HABApp sconosciuta in arfea.yml, ignorata: '%s'", f)
        return out

    def _infer_functions(self) -> list[str]:
        """Deduce le funzioni da cio' che e' gia' installato.

        Serve agli impianti che esistevano prima di questa feature: centraline
        aggiornate via OTA (arfea.yml e' protetto, quindi non ha la sezione
        habapp) e migrazioni da HABApp nativo, dove le regole del cliente sono
        gia' in openhab/conf/habapp. Senza deduzione partirebbero da "nessuna
        funzione" e il primo provisioning spegnerebbe un impianto che lavora.

        Indizi: la cartella delle regole (cio' che girava davvero) oppure un
        params non vuoto. In caso di dubbio si include: una funzione di troppo
        con params vuoti non fa nulla (tutte le regole fanno `if 'x' in cfg`),
        una in meno ferma l'impianto.
        """
        conf = self.config_dir()
        found = []
        for name, spec in _FUNCTIONS.items():
            if (conf / "rules" / spec["rules"]).is_dir() or self._params_has_content(name):
                found.append(name)
        return found

    def _params_has_content(self, function: str) -> bool:
        cur = _read_regular(self.params_file(function), self._conf())
        if not cur:
            return False
        try:
            return bool(yaml.safe_load(cur[0]))
        except yaml.YAMLError:
            # Un params illeggibile e' comunque il segno che qualcuno l'ha usato
            return True

    def set_functions(self, functions: list[str]) -> list[str]:
        """Persiste la scelta in arfea.yml. Rifiuta i nomi sconosciuti invece di
        scartarli in silenzio: una funzione scritta male sparirebbe senza che
        nessuno se ne accorga."""
        unknown = [f for f in functions if f not in _FUNCTIONS]
        if unknown:
            raise ValueError(
                f"Funzioni sconosciute: {', '.join(unknown)}. "
                f"Ammesse: {', '.join(_FUNCTIONS)}"
            )
        # dedup preservando l'ordine canonico
        cleaned = [f for f in _FUNCTIONS if f in functions]
        self.cfg.set_habapp_functions(cleaned)
        return cleaned

    # ------------------------------------------------------------------
    # Provisioning
    # ------------------------------------------------------------------

    def provision(self) -> tuple[bool, str]:
        """Prepara openhab/conf/habapp per le funzioni scelte.

        Idempotente: la si chiama ad ogni creazione del container. Ritorna
        (ok, messaggio): un fallimento NON deve impedire l'avvio del container
        (HABApp partira' senza regole, e la UI mostra il perche').
        """
        global _last_provision

        src = self.source_dir()
        if src is None:
            msg = ("Sorgenti HABApp non trovati in arfea-controller/habapp/: "
                   "aggiorna il controller (OTA) per riceverli")
            logger.warning(msg)
            _last_provision = (False, msg)
            return _last_provision

        dest = self.config_dir()
        try:
            return self._provision(src, dest)
        except OSError as exc:
            # Di solito un link al posto di una cartella (habapp/, rules/,
            # params/): non si segue, e il provisioning si ferma qui (#1148)
            msg = f"HABApp: provisioning fermato su openhab/conf/habapp: {exc}"
            logger.warning(msg)
            _last_provision = (False, msg)
            return _last_provision

    def _provision(self, src: Path, dest: Path) -> tuple[bool, str]:
        global _last_provision
        self._conf().mkdir(parents=True, exist_ok=True)
        os.close(_open_dir(self._conf(), "habapp", create=True))

        # Auto-migrazione: impianto mai configurato -> deduci e fissa la scelta,
        # cosi' la deduzione avviene una volta sola e da qui in poi comanda
        # arfea.yml (altrimenti disattivare TUTTE le funzioni sarebbe impossibile:
        # al riavvio successivo le regole ancora a terra le farebbero "tornare").
        if self.cfg.config.habapp.functions is None:
            inferred = self._infer_functions()
            self.cfg.set_habapp_functions(inferred)
            logger.warning(
                "HABApp: funzioni non configurate, dedotte dall'impianto esistente: %s "
                "(scritte in arfea.yml; modificabili dalla Web UI)",
                inferred or "(nessuna)",
            )

        selected = self.selected_functions()
        self._sync_code(src, dest, selected)
        self._ensure_params(selected)
        self._ensure_logging(src, dest)
        ok, msg = self._ensure_config(src, dest)
        # Un config.yml del vecchio HABApp con un token valido resta, ma HABApp 26
        # non lo accetta piu' (Redmine #828): passa dall'aggiornamento di versione.
        try:
            self.upgrade_config_format()
        except OSError as exc:
            logger.warning("HABApp: formato di config.yml non aggiornato: %s", exc)

        # Marker: da qui in poi si sa quale versione GIRA, non solo quale e'
        # a bordo. Senza, un OTA che porta sorgenti nuovi senza deployarli
        # faceva risultare la release "installata" con le regole vecchie attive.
        _replace_private(dest / _VERSION_MARKER, self._conf(), f"{src.name}\n", OH_UID, OH_GID, 0o644)

        _chown_tree(dest, self._conf())
        self.secure_config_files()

        if not selected:
            logger.info("HABApp: nessuna funzione attiva, deployata la sola base")
        else:
            logger.info("HABApp %s: funzioni deployate %s", src.name, selected)
        _last_provision = (ok, msg)
        return _last_provision

    def _sync_code(self, src: Path, dest: Path, selected: list[str]) -> None:
        """Risincronizza rules/ e lib/ delle funzioni gestite dal controller."""
        wanted_rules = {_FUNCTIONS[f]["rules"] for f in selected}
        wanted_libs = set(_BASE_LIBS)
        for f in selected:
            wanted_libs.update(_FUNCTIONS[f]["libs"])

        # Rimuovi SOLO le cartelle che spediamo noi e che non servono piu': una
        # funzione disattivata deve smettere di girare, ma le regole custom
        # dell'impianto (accessControl/, infraRed/, ...) non si toccano.
        managed_rules = {spec["rules"] for spec in _FUNCTIONS.values()}
        managed_libs = {lib for spec in _FUNCTIONS.values() for lib in spec["libs"]}

        for name in managed_rules - wanted_rules:
            _rm_dir(dest / "rules" / name, self._conf(), f"regole '{name}' (funzione disattivata)")
        for name in managed_libs - wanted_libs:
            _rm_dir(dest / "lib" / name, self._conf(), f"libreria '{name}' (funzione disattivata)")

        for name in sorted(wanted_rules):
            _replace_tree(src / "rules" / name, dest / "rules" / name, self._conf())
        for name in sorted(wanted_libs):
            _replace_tree(src / "lib" / name, dest / "lib" / name, self._conf())

        # Base comune: va deployata sempre, anche senza funzioni attive, perche'
        # e' quello che le funzioni si aspettano di trovare gia' caricato.
        for rel in _BASE_RULE_FILES:
            source = src / "rules" / rel
            if not source.is_file():
                logger.warning("HABApp: regola di base assente nei sorgenti: rules/%s", rel)
                continue
            _replace_private(dest / "rules" / rel, self._conf(), source.read_bytes(),
                             OH_UID, OH_GID, 0o644, create_dirs=True)

        self.remove_obsolete_rules()

    def remove_obsolete_rules(self) -> list[str]:
        """Toglie le regole superate (_OBSOLETE_RULE_FILES) se chi le sostituisce
        e' a bordo. Non le cancella: le rinomina in <file>.obsoleto, che HABApp
        non carica (legge solo i *.py) e chi guarda trova. HABApp si accorge da
        solo del file sparito e ne scarica le regole, senza ricreare il container.

        Gira anche a ogni avvio del controller e non solo nel provisioning: sugli
        impianti con il codice gia' allineato il provisioning non riparte, e il
        file restava li'. Ritorna i file tolti."""
        removed: list[str] = []
        conf = self._data_path / "openhab" / "conf"
        for rel, replacement in _OBSOLETE_RULE_FILES.items():
            path = self.config_dir() / "rules" / rel
            try:
                dfd, name = _at(path, conf)
            except (OSError, ValueError):
                continue
            try:
                if not _is_regular_at(dfd, name):
                    continue
                if not (conf / replacement).is_file():
                    logger.info("HABApp: rules/%s e' superato da %s, che pero' non e' a bordo: resta",
                                rel, replacement)
                    continue
                os.replace(name, name + _OBSOLETE_SUFFIX, src_dir_fd=dfd, dst_dir_fd=dfd)
            finally:
                os.close(dfd)
            logger.warning("HABApp: tolto rules/%s, il suo lavoro lo fa %s (copia in %s)",
                           rel, replacement, name + _OBSOLETE_SUFFIX)
            removed.append(rel)
        return removed

    def _ensure_params(self, selected: list[str]) -> None:
        """Crea i params mancanti vuoti. Mai sovrascritti: sono la
        configurazione dell'impianto. Le regole reggono il dict vuoto (tutte
        fanno `if '<chiave>' in cfg`), e infatti irrigation.yml/loads.yml
        nascono cosi'."""
        for f in selected:
            pf = self.params_file(f)
            dfd, name = _at(pf, self._conf(), create=True)
            try:
                # O_EXCL: un file che c'e' gia' (o un link) non si tocca
                _new_file_at(dfd, name, "{}\n", OH_UID, OH_GID, 0o644, exact=True)
                logger.info("HABApp: creato params/%s vuoto", pf.name)
            except FileExistsError:
                pass
            finally:
                os.close(dfd)

    def _ensure_logging(self, src: Path, dest: Path) -> None:
        """logging.yml (livello WARN di default) deployato solo se manca: se un
        tecnico alza il livello a DEBUG per diagnosticare un impianto, un
        restart del container non deve riportarlo a WARN sotto il naso."""
        template = src / "logging.yml"
        dfd, name = _at(dest / "logging.yml", self._conf())
        try:
            if _exists_at(dfd, name):
                return
            if not template.is_file():
                logger.warning("HABApp: logging.yml assente nei sorgenti, non creato")
                return
            _new_file_at(dfd, name, template.read_bytes(), OH_UID, OH_GID, 0o644, exact=True)
        except FileExistsError:
            return
        finally:
            os.close(dfd)
        logger.info("HABApp: creato logging.yml (livello di default WARN)")

    def _ensure_config(self, src: Path, dest: Path) -> tuple[bool, str]:
        """Garantisce un config.yml con un token admin valido.

        Se il token c'e' gia', il file NON si tocca: e' anche il modo in cui un
        impianto migrato si tiene il suo config.yml scritto a mano (location,
        mqtt, ...). Senza token il file va rigenerato dal template: prima se ne
        salva una copia .bak, cosi' niente va perso davvero.

        Il file va rigenerato anche quando c'e' ma senza token, ed e' il caso
        normale dopo un provisioning fallito: HABApp, se non trova config.yml,
        se ne scrive uno suo di default che punta a localhost:8080 — dentro il
        suo container, dove non c'e' nessun OpenHAB.
        """
        dst = dest / "config.yml"
        if self._read_token(dst):
            return (True, "")
        if not self.cfg.resolve_effective_enabled().get("habapp", False):
            # HABApp spento: il token serve solo a un HABApp che gira, e coniarlo
            # vuole la console di OpenHAB. Nell'aggiornamento di versione OpenHAB
            # puo' essere appena ripartito, e l'aggiornamento si fermava per un
            # token che nessuno avrebbe usato (Redmine #1184). config.yml e token
            # li prepara il provisioning all'accensione (create_and_start).
            logger.info("HABApp spento: config.yml e token si preparano quando lo si accende")
            return (True, "")

        template = src / "config.yml"
        if not template.is_file():
            msg = "HABApp: config.yml assente nei sorgenti"
            logger.warning(msg)
            return (False, msg)

        token, err = self._mint_token()
        if not token:
            msg = (f"Impossibile generare il token admin OpenHAB per HABApp: {err}. "
                   f"Senza token HABApp non puo' creare item.")
            logger.warning(msg)
            return (False, msg)

        text = (template.read_text()
                .replace(_URL_PLACEHOLDER, self._openhab_url())
                .replace(_TOKEN_PLACEHOLDER, token))

        # Il broker MQTT della config precedente non va perso: il template lo ha
        # vuoto (MQTT spento) e i fancoil broadlink_ir di un impianto migrato,
        # che pubblicano su MQTT, restavano muti (Redmine #339). localhost era il
        # broker nativo: nel container e' mosquitto.
        old = _read_regular(dst, self._conf())
        if old:
            old_host, _, _ = _mqtt_host(old[0])
            if old_host:
                new_host = "mosquitto" if old_host in _LOOPBACK_HOSTS else old_host
                _, a, b = _mqtt_host(text)
                if a >= 0:
                    text = text[:a] + new_host + text[b:]
                    logger.info("HABApp: broker MQTT della config precedente tenuto (%s)", new_host)

        if old:
            backup = _backup_private(dst, self._conf(), old[0], old[1].st_uid, old[1].st_gid)
            logger.warning(
                "HABApp: config.yml senza token valido, rigenerato dal template "
                "(copia del precedente in %s)", backup,
            )

        _replace_private(dst, self._conf(), text, OH_UID, OH_GID)   # 0600: il token admin in chiaro (#774)
        logger.info("HABApp: config.yml scritto con un nuovo token admin")
        return (True, "")

    def _openhab_url(self) -> str:
        """OpenHAB visto dal container HABApp.

        HABApp sta sulla rete docker 'domotica', openhab e' network_mode: host:
        il gateway della rete E' l'host, dove la 8080 e' in ascolto. Preso da
        arfea.yml invece che hardcodato (172.17.0.1 era il bridge docker0, che
        funziona solo per il caso fortuito che l'host abbia anche quell'IP).
        """
        return f"http://{self.cfg.config.network.gateway}:8080"

    def fix_openhab_url(self, openhab_up: bool) -> str:
        """Riporta al gateway un url di OpenHAB che dal container non risponde.

        HABApp sta sulla rete del controller e OpenHAB in rete host: localhost,
        127.0.0.1 e il nome "openhab" (il vecchio HABApp in rete host, o il
        container di un vecchio stack) li' dentro non sono OpenHAB, e nemmeno
        l'IP fisso del vecchio container. HABApp non si collega e, coi log a
        WARNING, non lo scrive: su tre impianti la termoregolazione e' rimasta
        ferma cosi' (Redmine #330). Un altro indirizzo (LAN, nome dell'host) puo'
        andare benissimo: si cambia solo se dal container non risponde e il
        gateway si'. Ritorna "vecchio -> nuovo", vuoto se non c'era niente da fare."""
        svc = self.cfg.config.services.get("habapp")
        if svc is None or svc.network_mode == "host":
            return ""
        cfg_file = self.config_dir() / "config.yml"
        cur = _read_regular(cfg_file, self._conf())
        if not cur:
            return ""
        text, st = cur
        m = _URL_LINE_RE.search(text)
        if not m:
            return ""
        current = m.group(2).rstrip("/")
        wanted = self._openhab_url()
        if current == wanted:
            return ""
        host = (urlparse(current).hostname or "").lower()
        wrong = host in ("localhost", "openhab", "::1") or host.startswith("127.")
        if not wrong:
            if not openhab_up or self.docker is None:
                return ""
            if self._probe(current) is not False or not self._probe(wanted):
                return ""
        _backup_private(cfg_file, self._conf(), text, st.st_uid, st.st_gid)
        _replace_private(cfg_file, self._conf(), text[:m.start(2)] + wanted + text[m.end(2):], st.st_uid, st.st_gid)
        return f"{current} -> {wanted}"

    def fix_mqtt_host(self) -> str:
        """Broker MQTT su localhost: era quello nativo, nel container localhost e'
        HABApp stesso e il broker e' mosquitto (Redmine #339). Ritorna
        "vecchio -> nuovo", vuoto se non c'era niente da fare."""
        svc = self.cfg.config.services.get("habapp")
        if svc is None or svc.network_mode == "host":
            return ""
        cfg_file = self.config_dir() / "config.yml"
        cur = _read_regular(cfg_file, self._conf())
        if not cur:
            return ""
        text, st = cur
        host, a, b = _mqtt_host(text)
        if host not in _LOOPBACK_HOSTS:
            return ""
        _backup_private(cfg_file, self._conf(), text, st.st_uid, st.st_gid)
        _replace_private(cfg_file, self._conf(), text[:a] + "mosquitto" + text[b:], st.st_uid, st.st_gid)
        return f"{host} -> mosquitto"

    def _engine_version(self) -> tuple[int, ...] | None:
        """Versione del motore dal tag dell'immagine in arfea.yml (26.10.1 ->
        (26, 10, 1)); None se il tag non e' un numero di versione."""
        svc = self.cfg.config.services.get("habapp")
        tag = (svc.image if svc else "").rsplit("/", 1)[-1].partition(":")[2]
        try:
            return tuple(int(x) for x in tag.split("."))
        except ValueError:
            return None

    def upgrade_config_format(self) -> str:
        """Porta un config.yml del vecchio HABApp al formato che HABApp 26 accetta
        (Redmine #828): client_id -> identifier, topic con la QoS vuota -> il
        solo topic. E' quello che la 25.12 faceva da sola in memoria: il
        significato non cambia, e il file nuovo va bene anche alla 25.12.
        Copia del file prima in config.yml.bak-<epoca>-<a caso>. Ritorna cosa e' stato
        fatto, vuoto se niente."""
        cfg_file = self.config_dir() / "config.yml"
        cur = _read_regular(cfg_file, self._conf())
        if not cur:
            return ""
        text, st = cur
        try:
            data = yaml.safe_load(text)
        except yaml.YAMLError:
            return ""
        engine = self._engine_version()
        rename = engine is None or engine >= _IDENTIFIER_SINCE
        wanted = _old_mqtt_format(data, rename)
        if wanted is None:
            return ""

        sec = _MQTT_SECTION_RE.search(text)
        if not sec:
            return ""
        body = sec.group(1)
        done = []
        if rename and _CLIENT_ID_RE.search(body):
            if _IDENTIFIER_RE.search(body):
                body = _CLIENT_ID_LINE_RE.sub("", body)
            else:
                body = _CLIENT_ID_RE.sub(r"\1identifier:", body)
            done.append("client_id -> identifier")
        body, n = _EMPTY_QOS_TOPIC_RE.subn(r"\1- \2\n", body)
        if n:
            done.append(f"{n} topic con la QoS vuota -> QoS di default")
        new = text[:sec.start(1)] + body + text[sec.end(1):]

        try:
            ok = yaml.safe_load(new) == wanted
        except yaml.YAMLError:
            ok = False
        if not ok:
            logger.warning(
                "HABApp: config.yml nel formato del vecchio HABApp (client_id o topic con la "
                "QoS vuota nella sezione mqtt), che HABApp 26 rifiuta e non parte: non so "
                "convertirlo da solo, va corretto a mano (Redmine #828)")
            return ""

        backup = _backup_private(cfg_file, self._conf(), text, st.st_uid, st.st_gid)
        _replace_private(cfg_file, self._conf(), new, st.st_uid, st.st_gid)   # 0600: token in chiaro (#774)
        msg = "config.yml nel formato di HABApp 26: " + ", ".join(done)
        logger.warning("HABApp: %s (copia del precedente in %s)", msg, backup)
        return msg

    def _probe(self, url: str) -> bool | None:
        """True/False: l'url risponde dal container HABApp. None: non si sa
        (container fermo, exec fallito)."""
        rc, _ = self.docker.service_exec("habapp", ["python3", "-c", _URL_PROBE, url])
        if rc == -1:
            return None
        return rc == 0

    def legacy_arfea_rule_active(self) -> bool:
        """True se aasystem/arfea.py puo' ancora girare: file a bordo e HABApp
        acceso. A ogni avvio rimetterebbe i tag sui gruppi aggregatori."""
        if not (self.config_dir() / "rules" / "aasystem" / "arfea.py").is_file():
            return False
        svc = self.cfg.config.services.get("habapp")
        return svc is not None and svc.enabled

    def _read_token(self, cfg_file: Path) -> str:
        cur = _read_regular(cfg_file, self._conf())
        if not cur:
            return ""
        try:
            data = yaml.safe_load(cur[0]) or {}
            user = ((data.get("openhab") or {}).get("connection") or {}).get("user")
        except (yaml.YAMLError, OSError, AttributeError) as exc:
            logger.warning("HABApp: config.yml illeggibile (%s), sara' rigenerato", exc)
            return ""
        user = str(user or "")
        return user if _TOKEN_RE.match(user) else ""

    def current_token(self) -> str:
        """Il token di OpenHAB che HABApp usa adesso (da config.yml), "" se manca."""
        return self._read_token(self.config_dir() / "config.yml")

    def replace_token(self) -> tuple[bool, str]:
        """Mette in config.yml un token nuovo al posto di quello che OpenHAB non
        conosce (Redmine #285: coniato col disco pieno, OpenHAB non l'aveva
        salvato e rispondeva «Unknown API token» a ogni richiesta di HABApp).

        Cambia solo il token: il resto del file (location, mqtt, ...) resta.
        Niente copia del file vecchio: il token che aveva non vale piu' niente.
        HABApp legge config.yml solo all'avvio: chi chiama poi lo ricrea."""
        cfg_file = self.config_dir() / "config.yml"
        old = self._read_token(cfg_file)
        cur = _read_regular(cfg_file, self._conf())
        if not old or not cur:
            return (False, "config.yml senza token")
        text, st = cur
        if text.count(old) != 1:
            return (False, "il token non compare una volta sola in config.yml")
        token, err = self._mint_token()
        if not token:
            return (False, f"token nuovo non coniato: {err}")
        _replace_private(cfg_file, self._conf(), text.replace(old, token), st.st_uid, st.st_gid)  # 0600 (#774)
        logger.warning("HABApp: token sconosciuto a OpenHAB sostituito in config.yml")
        return (True, "")

    def current_token_name(self) -> str:
        """Nome del token admin che HABApp usa adesso (da config.yml), "" se non
        c'e' o non si legge: in quel caso i token di HABApp non si revocano."""
        tok = self._read_token(self.config_dir() / "config.yml")
        parts = tok.split(".")
        return parts[1] if len(parts) >= 3 else ""

    def secure_config_files(self) -> list[str]:
        """config.yml e le sue copie hanno il token admin di OpenHAB in chiaro:
        0600, leggibili solo da 9001 (HABApp e OpenHAB, Redmine #774)."""
        fixed = []
        try:
            dfd = _open_dir(self._conf(), "habapp")
        except OSError as exc:
            logger.warning("HABApp: permessi di config.yml non sistemati: %s", exc)
            return fixed
        try:
            for name in sorted(n for n in os.listdir(dfd) if n.startswith("config.yml")):
                try:
                    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
                except OSError:
                    continue            # un link, o sparito
                try:
                    st = os.fstat(fd)
                    if stat.S_ISREG(st.st_mode) and st.st_mode & 0o077:
                        os.fchmod(fd, 0o600)
                        fixed.append(name)
                except OSError as exc:
                    logger.warning("HABApp: permessi di %s non sistemati: %s", name, exc)
                finally:
                    os.close(fd)
        finally:
            os.close(dfd)
        if fixed:
            logger.info("HABApp: permessi 0600 su %s", ", ".join(fixed))
        return fixed

    def _mint_token(self) -> tuple[str, str]:
        if self.docker is None:
            return ("", "controller senza accesso a Docker")
        return self.docker.mint_oh_token("HABApp")

    def needs_config(self) -> bool:
        """True se HABApp sta girando (o partira') con una config che non
        abbiamo scritto noi, cioe' senza token: non creera' nessun item."""
        return not self._read_token(self.config_dir() / "config.yml")

    # ------------------------------------------------------------------
    # Aggiornamento codice (via release: releases.json -> tarball remoto)
    # ------------------------------------------------------------------

    def _code_base(self) -> Path:
        """arfea-controller/habapp: dove vivono le versioni dei sorgenti."""
        return self._data_path / "arfea-controller" / "habapp"

    def install_code(self, version: str, url: str, sha256: str) -> tuple[bool, str]:
        """Scarica, verifica e installa una versione dei sorgenti HABApp.

        Il tarball (referenziato in releases.json) ha come entry radice
        <version>/ con {config.yml, logging.yml, lib/, rules/}: viene estratto
        sotto arfea-controller/habapp/, cosi' source_dir() (che prende la versione
        piu' alta) inizia a servire il codice nuovo. Poi ri-provisiona per portare
        rules/lib delle funzioni scelte in openhab/conf/habapp.

        NON ricrea il container: se ne occupa il chiamante (release_manager), che
        cosi' puo' fondere in un solo recreate anche l'eventuale nuovo tag immagine.
        Ritorna (ok, messaggio). Idempotente: se la dir <version> esiste gia' non
        riscarica, si limita a ri-provisionare.
        """
        if not version:
            return (False, "versione codice HABApp non specificata")
        if not sha256:
            # Senza sha256 non possiamo garantire l'integrita': meglio fermarsi che
            # spacchettare codice arbitrario sotto conf/ ed eseguirlo.
            return (False, f"sha256 mancante per il codice HABApp {version}: rifiuto")

        base = self._code_base()
        dest = base / version
        if dest.is_dir():
            logger.info("HABApp: codice %s gia' presente, ri-provisiono soltanto", version)
            ok, msg = self.provision()
            return (ok, msg or f"Codice HABApp {version} gia' installato")

        base.mkdir(parents=True, exist_ok=True)
        tmp_tar = base / f".{version}.download"
        staging = base / f".{version}.staging"
        try:
            try:
                with httpx.stream("GET", url, timeout=120, follow_redirects=True) as resp:
                    resp.raise_for_status()
                    with open(tmp_tar, "wb") as fh:
                        for chunk in resp.iter_bytes():
                            fh.write(chunk)
            except Exception as exc:
                return (False, f"Download codice HABApp {version} fallito: {exc}")

            digest = _sha256_file(tmp_tar)
            if digest.lower() != sha256.lower():
                return (False,
                        f"sha256 non combacia per il codice HABApp {version} "
                        f"(atteso {sha256}, calcolato {digest})")

            # Firma del tarball (Redmine #772), oltre allo sha256 di releases.json:
            # e' codice che gira dentro HABApp con il token admin di OpenHAB.
            from . import ota_signature
            try:
                ota_signature.OtaTrust(self._data_path / "arfea-controller").verify_download(
                    url, tmp_tar, ota_signature.KIND_HABAPP, version)
            except ota_signature.SignatureError as exc:
                return (False, f"Codice HABApp {version} rifiutato: {exc}")

            if staging.exists():
                shutil.rmtree(staging)
            staging.mkdir()
            try:
                with tarfile.open(tmp_tar, "r:*") as tf:
                    _safe_extract(tf, staging)
            except Exception as exc:
                return (False, f"Estrazione codice HABApp {version} fallita: {exc}")

            extracted = staging / version
            if not extracted.is_dir():
                return (False,
                        f"Tarball codice HABApp malformato: manca la cartella '{version}/'")

            # rename atomico (stesso filesystem di base) + owner del container
            extracted.rename(dest)
            _chown_tree(dest, base)
        finally:
            if tmp_tar.exists():
                tmp_tar.unlink()
            if staging.exists():
                shutil.rmtree(staging, ignore_errors=True)

        logger.info("HABApp: codice %s installato in %s", version, dest)
        ok, msg = self.provision()
        if not ok:
            return (False, f"Codice {version} installato ma provisioning fallito: {msg}")
        return (True, f"Codice HABApp {version} installato")

    def remove_code_version(self, version: str) -> None:
        """Rimuove una versione dei sorgenti (rollback di install_code): source_dir()
        torna alla versione precedente piu' alta rimasta su disco."""
        if not version:
            return
        d = self._code_base() / version
        if d.is_dir():
            shutil.rmtree(d, ignore_errors=True)
            logger.info("HABApp: rimosso codice %s (rollback)", version)

    # ------------------------------------------------------------------
    # Params (editor Web UI)
    # ------------------------------------------------------------------

    def read_params(self, function: str) -> str:
        if function not in _FUNCTIONS:
            raise KeyError(function)
        cur = _read_regular(self.params_file(function), self._conf())
        return cur[0] if cur else "{}\n"

    def write_params(self, function: str, content: str) -> None:
        """Valida e salva un file params. Solleva ValueError con l'errore YAML
        da mostrare in UI: meglio rifiutare qui che far ripartire HABApp con un
        file rotto (le regole non caricherebbero e l'impianto resta fermo)."""
        if function not in _FUNCTIONS:
            raise KeyError(function)
        try:
            data = yaml.safe_load(content)
        except yaml.YAMLError as exc:
            raise ValueError(f"YAML non valido: {exc}") from exc
        if data is not None and not isinstance(data, dict):
            raise ValueError(
                f"Il file params deve contenere una mappa YAML (chiave: valore), "
                f"trovato {type(data).__name__}"
            )

        pf = self.params_file(function)
        cur = _read_regular(pf, self._conf())
        if cur:
            _replace_private(pf.with_name(f"{pf.name}.bak"), self._conf(), cur[0],
                             OH_UID, OH_GID, 0o644, create_dirs=True)

        # Scrittura atomica: HABApp sta guardando questo file, non deve mai
        # vederlo a meta'.
        _replace_private(pf, self._conf(), content if content.endswith("\n") else content + "\n",
                         OH_UID, OH_GID, 0o644, create_dirs=True)
        logger.info("HABApp: params/%s salvato", pf.name)

    # ------------------------------------------------------------------
    # Stato per la Web UI
    # ------------------------------------------------------------------

    def status(self) -> HABAppStatus:
        src = self.source_dir()
        selected = self.selected_functions()
        svc = self.cfg.config.services.get("habapp")
        return HABAppStatus(
            version=src.name if src else "",
            installed=src is not None,
            service_enabled=bool(svc and svc.enabled),
            token_ok=bool(self._read_token(self.config_dir() / "config.yml")),
            functions=[
                HABAppFunctionInfo(
                    name=name,
                    label=spec["label"],
                    description=spec["description"],
                    enabled=name in selected,
                    params_file=f"{spec['params']}.yml",
                )
                for name, spec in _FUNCTIONS.items()
            ],
        )


# ----------------------------------------------------------------------
# Helper filesystem
# ----------------------------------------------------------------------

# La cartella di HABApp la scrive anche il suo container (9001), e openhab/conf
# anche OpenHAB (9001); il controller gira da root. Un link messo li' gli farebbe
# leggere, scrivere o cambiare di proprietario un file dell'host, anche al posto
# di una cartella (habapp/, params/, rules/) e anche fra un controllo e l'uso.
# Quindi qui dentro si lavora a partire da una cartella aperta (fd): da
# openhab/conf, che non si sostituisce, si scende un pezzo alla volta con
# O_NOFOLLOW (un link da' errore), e ogni operazione e' relativa a quel fd
# (dir_fd). I file si scrivono nuovi (O_EXCL, nome a caso) e si mettono al posto
# giusto con un rename, che sostituisce un link senza seguirlo; proprietario e
# permessi si cambiano sul file aperto (Redmine #1148).

def _open_dir(base: Path, rel: str | Path = "", create: bool = False) -> int:
    """fd della cartella base/rel. base e' fidata; sotto, un pezzo alla volta
    senza seguire link. create: le cartelle mancanti si creano, di 9001."""
    fd = os.open(base, os.O_RDONLY | os.O_DIRECTORY)
    try:
        for part in Path(rel).parts:
            if create:
                try:
                    os.mkdir(part, 0o755, dir_fd=fd)
                    os.chown(part, OH_UID, OH_GID, dir_fd=fd, follow_symlinks=False)
                except FileExistsError:
                    pass
            nfd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = nfd
    except BaseException:
        os.close(fd)
        raise
    return fd


def _at(path: Path, base: Path, create: bool = False) -> tuple[int, str]:
    """(fd della cartella che contiene path, nome di path): chi chiama chiude il fd."""
    rel = path.relative_to(base)
    if not rel.parts:
        raise ValueError(f"{path} e' la base stessa")
    return _open_dir(base, rel.parent, create), rel.name


def _exists_at(dfd: int, name: str) -> bool:
    try:
        os.stat(name, dir_fd=dfd, follow_symlinks=False)
        return True
    except FileNotFoundError:
        return False


def _is_regular_at(dfd: int, name: str) -> bool:
    try:
        return stat.S_ISREG(os.stat(name, dir_fd=dfd, follow_symlinks=False).st_mode)
    except FileNotFoundError:
        return False


def _read_regular(path: Path, base: Path) -> tuple[str, os.stat_result] | None:
    """Testo e stat di un file regolare; None se manca, e' un link (lui o una
    cartella sopra, fino a base) o non e' un file."""
    try:
        dfd, name = _at(path, base)
    except (OSError, ValueError):
        return None
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dfd)
    except OSError:
        return None
    finally:
        os.close(dfd)
    with os.fdopen(fd, "r") as fh:
        st = os.fstat(fh.fileno())
        if not stat.S_ISREG(st.st_mode):
            return None
        return fh.read(), st


def _new_file_at(dfd: int, name: str, data: str | bytes, uid: int, gid: int,
                 mode: int = 0o600, exact: bool = False) -> str:
    """Un file nuovo nella cartella dfd: col nome esatto (FileExistsError se
    c'e' gia' qualcosa, link compreso) o, con exact=False, name come prefisso e
    otto caratteri a caso. Ritorna il nome."""
    for _ in range(100):
        fname = name if exact else name + secrets.token_hex(4)
        try:
            fd = os.open(fname, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                         0o600, dir_fd=dfd)
            break
        except FileExistsError:
            if exact:
                raise
    else:
        raise FileExistsError(name)
    try:
        with os.fdopen(fd, "wb" if isinstance(data, bytes) else "w") as fh:
            os.fchown(fh.fileno(), uid, gid)
            os.fchmod(fh.fileno(), mode)
            fh.write(data)
    except BaseException:
        with contextlib.suppress(OSError):
            os.unlink(fname, dir_fd=dfd)
        raise
    return fname


def _replace_private(path: Path, base: Path, data: str | bytes, uid: int, gid: int,
                     mode: int = 0o600, create_dirs: bool = False) -> None:
    """Scrive path con un file nuovo e un rename: chi lo guarda (HABApp) non lo
    vede mai a meta', e un link al suo posto si sostituisce senza seguirlo."""
    dfd, name = _at(path, base, create_dirs)
    try:
        tmp = _new_file_at(dfd, f".{name}.", data, uid, gid, mode)
        try:
            os.replace(tmp, name, src_dir_fd=dfd, dst_dir_fd=dfd)
        except BaseException:
            with contextlib.suppress(OSError):
                os.unlink(tmp, dir_fd=dfd)
            raise
    finally:
        os.close(dfd)


def _backup_private(path: Path, base: Path, text: str, uid: int, gid: int) -> str:
    """Copia di config.yml (col token in chiaro, 0600) accanto all'originale,
    config.yml.bak-<epoca>-<a caso>. Ritorna il nome."""
    dfd, name = _at(path, base)
    try:
        return _new_file_at(dfd, f"{name}.bak-{int(time.time())}-", text, uid, gid)
    finally:
        os.close(dfd)


def _remove_at(dfd: int, name: str) -> None:
    """Toglie name dalla cartella dfd senza seguire link: una cartella con rmtree
    (che lavora sui fd), un file o un link con unlink."""
    try:
        st = os.stat(name, dir_fd=dfd, follow_symlinks=False)
    except FileNotFoundError:
        return
    if stat.S_ISDIR(st.st_mode):
        shutil.rmtree(name, dir_fd=dfd)
    else:
        os.unlink(name, dir_fd=dfd)


def _copy_tree_at(src: Path, pfd: int, name: str) -> None:
    """Copia src (sorgenti del controller, fidati) in una cartella nuova name
    dentro pfd, tutto di 9001. __pycache__ e .pyc no: sarebbero di un'altra
    versione di Python rispetto a quella del container."""
    os.mkdir(name, 0o755, dir_fd=pfd)
    fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=pfd)
    try:
        os.fchown(fd, OH_UID, OH_GID)
        for entry in sorted(src.iterdir()):
            if entry.name == "__pycache__" or entry.suffix == ".pyc" or entry.is_symlink():
                continue
            if entry.is_dir():
                _copy_tree_at(entry, fd, entry.name)
            elif entry.is_file():
                _new_file_at(fd, entry.name, entry.read_bytes(), OH_UID, OH_GID,
                             stat.S_IMODE(entry.stat().st_mode), exact=True)
    finally:
        os.close(fd)


def _replace_tree(src: Path, dst: Path, base: Path) -> None:
    if not src.is_dir():
        logger.warning("HABApp: sorgente '%s' assente, salto", src)
        return
    dfd, name = _at(dst, base, create=True)
    try:
        _remove_at(dfd, name)
        _copy_tree_at(src, dfd, name)
    finally:
        os.close(dfd)


def _rm_dir(path: Path, base: Path, why: str) -> None:
    try:
        dfd, name = _at(path, base)
    except FileNotFoundError:
        return
    try:
        if _exists_at(dfd, name):
            _remove_at(dfd, name)
            logger.info("HABApp: rimosse %s", why)
    finally:
        os.close(dfd)


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _safe_extract(tf: tarfile.TarFile, dest: Path) -> None:
    """extractall con guardia anti path-traversal: nessuna voce puo' finire fuori
    da dest (tarball ostile con nomi tipo ../../etc)."""
    dest = dest.resolve()
    prefix = str(dest) + os.sep
    for member in tf.getmembers():
        target = (dest / member.name).resolve()
        if target != dest and not str(target).startswith(prefix):
            raise RuntimeError(f"voce non sicura nel tarball: {member.name}")
    tf.extractall(dest)


def _chown_at(dfd: int, name: str) -> None:
    try:
        # mai attraverso un link: lo puo' mettere li' il container
        os.chown(name, OH_UID, OH_GID, dir_fd=dfd, follow_symlinks=False)
    except OSError as exc:
        logger.warning("HABApp: chown di %s fallito: %s", name, exc)


def _chown_tree(root: Path, base: Path) -> None:
    """root e tutto cio' che sta sotto a 9001. fwalk lavora sui fd e non entra
    nei link; root si apre da base senza seguire link."""
    try:
        dfd, name = _at(root, base)
    except (OSError, ValueError) as exc:
        logger.warning("HABApp: chown di %s non fatto: %s", root, exc)
        return
    try:
        _chown_at(dfd, name)
        for _dirpath, dirnames, filenames, fd in os.fwalk(name, dir_fd=dfd, follow_symlinks=False):
            for n in dirnames + filenames:
                _chown_at(fd, n)
    finally:
        os.close(dfd)
