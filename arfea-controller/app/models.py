from __future__ import annotations

import ipaddress
from datetime import datetime
from enum import Enum
from typing import Literal, Optional

from pydantic import BaseModel, Field, computed_field, field_validator


# --- Config models (parsed from arfea.yml) ---


class HealthcheckConfig(BaseModel):
    test: list[str]
    interval: int = 30
    timeout: int = 10
    retries: int = 3
    start_period: int = 120


class DependsOnCondition(BaseModel):
    condition: str = "service_started"


class ServiceDefinition(BaseModel):
    enabled: bool = False
    core: bool = False
    image: str
    container_name: str
    restart_policy: str = "unless-stopped"
    network_mode: Optional[str] = None
    ports: list[str] = Field(default_factory=list)
    volumes: list[str] = Field(default_factory=list)
    environment: dict[str, str] = Field(default_factory=dict)
    devices: list[str] = Field(default_factory=list)
    cap_add: list[str] = Field(default_factory=list)
    privileged: bool = False
    dns: list[str] = Field(default_factory=list)
    group_add: list[str] = Field(default_factory=list)
    depends_on: dict[str, DependsOnCondition] = Field(default_factory=dict)
    healthcheck: Optional[HealthcheckConfig] = None
    log_max_size: str = "10m"
    env_file: Optional[str] = None
    # Porte del servizio raggiungibili dalla LAN (Redmine #769). true = aperte
    # in LAN, false = solo VPN, host e container. Assente: mosquitto
    # aperti (com'erano), gli altri solo VPN. Vedi lan_guard.py.
    lan_access: Optional[bool] = None

    @field_validator("environment", mode="before")
    @classmethod
    def _env_as_strings(cls, v):
        # Per Docker le variabili d'ambiente sono sempre stringhe, ma in YAML
        # `FRONTEND: true` o `PORT: 8080` arrivano come bool/int: senza questa
        # conversione un arfea.yml ritoccato a mano faceva fallire il load e il
        # controller restava in crash loop. true/false in minuscolo, come li
        # scriverebbe docker compose.
        if not isinstance(v, dict):
            return v
        return {k: (str(val).lower() if isinstance(val, bool) else "" if val is None else str(val))
                for k, val in v.items()}


class DependencyRule(BaseModel):
    when_any_enabled: list[str]
    then_enable: str


class NetworkConfig(BaseModel):
    name: str = "domotica"
    subnet: str = "172.11.0.0/24"
    gateway: str = "172.11.0.1"


class BackupConfig(BaseModel):
    webdav_url: str = ""
    webdav_user: str = ""
    webdav_password: str = ""
    exclude_paths: list[str] = Field(default_factory=list)


# URL dell'OTA del controller. Non resta mai vuoto (Redmine #192): una centralina
# senza non riceve piu' aggiornamenti, e nessuno se ne accorge. Il default sta QUI,
# come quello di addons_kar_url, e all'avvio ConfigManager.ensure_release_schema lo
# rimette in arfea.yml se lo trova vuoto.
DEFAULT_UPDATE_URL = "https://cloud.domoticaundici.it/ota/arfea-controller.tar.xz"


class ControllerSettings(BaseModel):
    port: int = 8888
    data_path: str = "/opt/docker_store"
    log_level: str = "info"
    # Chiave completa (tecnici, Web UI, script sull'host, arfea-manager). Dal
    # 1.9.0 la chiede OGNI connessione, anche localhost, reti docker e VPN
    # (Redmine #765). Vuota o col segnaposto: la genera il controller all'avvio.
    api_key: str = ""
    # Chiave limitata delle regole JS di OpenHAB: vale solo per le azioni del
    # widget (main.py, _OPENHAB_ROUTES). Il controller la genera e la scrive anche
    # nel file che legge OpenHAB (Redmine #766).
    openhab_api_key: str = ""
    update_url: str = DEFAULT_UPDATE_URL
    # URL del manifest delle versioni certificate (releases.json). Separato da
    # update_url, che riguarda solo l'OTA del codice del controller.
    releases_url: str = ""
    # Release certificata a cui questa centralina è allineata (es. "2026.04").
    # Vuoto = mai allineata: l'apply parte dalla più vecchia del manifest.
    release: str = ""
    # Pacchetto con TUTTI gli addon ufficiali OpenHAB (l'equivalente del pacchetto
    # 'openhab-addons' delle installazioni native): il controller lo scarica una
    # volta in openhab/addons, così i binding si installano anche senza internet.
    # {version} = versione presa dal tag dell'immagine openhab. Vuoto = disattivato.
    # Il default sta QUI e non solo in arfea.yml: le centraline aggiornate via OTA
    # hanno un arfea.yml protetto, che questa chiave non ce l'ha e non l'avrà mai.
    addons_kar_url: str = (
        "https://openhab.jfrog.io/artifactory/libs-release/org/openhab/distro/"
        "openhab-addons/{version}/openhab-addons-{version}.kar"
    )
    # Dove finiscono i log dei container: "json-file" (file accanto al
    # container, max log_max_size) o "journald" (il journal dell'host). Sulle
    # centraline su microSD (Raspberry) il journal sta in RAM, e i log dei
    # container non scrivono sulla scheda (Redmine #403). Vale per i container
    # creati o ricreati dopo il cambio.
    log_driver: Literal["json-file", "journald"] = "json-file"


class AccessPointConfig(BaseModel):
    """Access point di emergenza della centralina (vedi host_network.py).

    Si accende da solo quando la rete wifi configurata non si trova (o quando
    non c'e' ne' wifi configurato ne' LAN), cosi' ci si collega direttamente
    alla centralina per configurare una rete nuova; si spegne da solo quando la
    rete torna. Mai col cavo LAN collegato, ne' dove la scheda fa gia' da access
    point per altri dispositivi. La rete dell'AP deve stare in 192.168.0.0/16.
    """
    enabled: bool = True
    ssid: str = ""                      # vuoto = ARFEA-<ultime 4 cifre del MAC wifi>
    password: str = ""                  # vuoto = generata al primo avvio e salvata qui
    address: str = "192.168.200.1/24"   # indirizzo della centralina sulla rete dell'AP
    grace_seconds: int = 120            # wifi giu' da quanto prima di accendere l'AP
    retry_seconds: int = 300            # con l'AP acceso e nessuno collegato, ogni quanto riprova la rete

    @field_validator("ssid")
    @classmethod
    def _ssid(cls, v: str) -> str:
        if len(v.encode()) > 32:
            raise ValueError("SSID troppo lungo (max 32 byte)")
        return v

    @field_validator("password")
    @classmethod
    def _password(cls, v: str) -> str:
        if v and not 8 <= len(v) <= 63:
            raise ValueError("la password dell'access point deve avere da 8 a 63 caratteri")
        return v

    @field_validator("address")
    @classmethod
    def _address(cls, v: str) -> str:
        iface = ipaddress.ip_interface(v)
        if iface.version != 4 or iface.ip not in ipaddress.ip_network("192.168.0.0/16"):
            raise ValueError("l'access point deve stare in 192.168.0.0/16 (es. 192.168.200.1/24)")
        if iface.network.prefixlen > 29:
            raise ValueError("rete dell'access point troppo piccola")
        return str(iface)

    @field_validator("grace_seconds", "retry_seconds")
    @classmethod
    def _seconds(cls, v: int) -> int:
        if v < 30:
            raise ValueError("almeno 30 secondi")
        return v


class HABAppConfig(BaseModel):
    """Funzioni HABApp attive su questo impianto.

    Ogni funzione = una cartella rules/ + la sua lib/ (vedi _FUNCTIONS in
    habapp_manager). Sull'impianto si deploya solo quello che serve: una
    centralina senza irrigazione non ha motivo di caricare quelle regole (che
    creerebbero comunque decine di item e gruppi in OpenHAB).
    """
    # None e [] NON sono la stessa cosa, ed e' un distinguo che protegge gli
    # impianti esistenti:
    #   None = mai configurato -> il controller DEDUCE le funzioni da quelle gia'
    #          installate (centralina aggiornata via OTA, dove arfea.yml e'
    #          protetto e non ha questa sezione; oppure migrata da HABApp nativo);
    #   []   = scelta esplicita "nessuna funzione" -> le regole si rimuovono.
    # Senza questa distinzione il primo avvio dopo un aggiornamento cancellerebbe
    # le regole di un impianto funzionante, fermando riscaldamento e irrigazione.
    functions: Optional[list[str]] = None
    # Token API admin OpenHAB usato da HABApp: NON si tiene qui ma nel config.yml
    # deployato, che e' l'unico posto da cui HABApp lo legge (niente due copie
    # che divergono). Qui resta solo la scelta delle funzioni.


class LinphoneConfig(BaseModel):
    """Configurazione chiamate di emergenza via linphone (dentro container OpenHAB)."""
    enabled: bool = False
    sip_host: str = ""
    sip_username: str = ""
    sip_password: str = ""
    emergency_number: str = ""
    message: str = "Allarme dal sistema domotico ARFEA."
    call_timeout: int = 30   # secondi di attesa risposta
    repeat: int = 2          # quante volte ripetere il messaggio durante la chiamata


class ServiceDevicesUpdate(BaseModel):
    """Body per aggiornare i device (porte seriali) di un servizio dalla UI.

    Ogni voce è un mapping Docker ``host[:container[:perms]]``, es.
    ``/dev/serial/by-id/usb-XYZ:/dev/ttyUSB0``.
    """
    devices: list[str] = Field(default_factory=list)


class ServiceLanAccessUpdate(BaseModel):
    """Eccezione per servizio (Redmine #769): true = aperto in LAN, false = solo
    VPN, null = il default (mosquitto aperto, gli altri solo VPN)."""
    lan_access: Optional[bool] = None


class ServiceLanOpen(BaseModel):
    """Apertura temporanea in LAN, in minuti (massimo 8 ore)."""
    minutes: int = Field(default=120, ge=1, le=480)


class SerialDevice(BaseModel):
    """Porta seriale rilevata sull'host, proposta come sorgente per un mapping."""
    path: str                       # es. /dev/serial/by-id/usb-... oppure /dev/ttyUSB0
    resolved: str = ""              # target del symlink, se il path è un by-id
    used_by: str = ""               # servizio che già mappa questa porta, se presente


class LinphoneConfigUpdate(BaseModel):
    """Body parziale per aggiornare la configurazione linphone (campi opzionali)."""
    enabled: Optional[bool] = None
    sip_host: Optional[str] = None
    sip_username: Optional[str] = None
    sip_password: Optional[str] = None
    emergency_number: Optional[str] = None
    message: Optional[str] = None
    call_timeout: Optional[int] = None
    repeat: Optional[int] = None


class BackupConfigUpdate(BaseModel):
    """Body parziale per la destinazione WebDAV del backup (campi opzionali).
    webdav_password vuota = invariata; webdav_url vuoto = backup solo locale."""
    webdav_url: Optional[str] = None
    webdav_user: Optional[str] = None
    webdav_password: Optional[str] = None


class AccessPointUpdate(BaseModel):
    """Body parziale per la configurazione dell'access point (campi opzionali)."""
    enabled: Optional[bool] = None
    ssid: Optional[str] = None
    password: Optional[str] = None
    address: Optional[str] = None
    grace_seconds: Optional[int] = None
    retry_seconds: Optional[int] = None


class LanConfigUpdate(BaseModel):
    """Configurazione della scheda cablata. Per ``static`` servono indirizzo con
    subnet (es. 192.168.1.50/24) e gateway; senza DNS si usa il gateway."""
    method: str                         # dhcp | static
    address: str = ""
    gateway: str = ""
    dns: list[str] = Field(default_factory=list)


class WifiConnectRequest(BaseModel):
    ssid: str
    password: str = ""                  # vuota = rete aperta
    hidden: bool = False


class ReleaseDecisionRequest(BaseModel):
    """Risposta alla domanda «continuare senza backup?» di un aggiornamento."""
    choice: Literal["continue", "abort"]


class NmInstallRequest(BaseModel):
    """Passaggio a NetworkManager dalla Web UI: subito (con rollback automatico
    se il gateway non risponde) o al prossimo riavvio."""
    mode: Literal["now", "boot"] = "now"


class HABAppFunctionInfo(BaseModel):
    """Una funzione HABApp attivabile, come la mostra la Web UI."""
    name: str                    # chiave tecnica (thermo/irrigation/loads)
    label: str                   # etichetta in italiano
    description: str = ""
    enabled: bool = False
    params_file: str = ""        # nome del file params editabile (es. "thermo")


class HABAppStatus(BaseModel):
    version: str = ""            # versione dei sorgenti disponibili (es. "25.12.0")
    installed: bool = False      # sorgenti presenti nell'install dir del controller
    service_enabled: bool = False
    token_ok: bool = False       # config.yml deployato con un token valido
    functions: list[HABAppFunctionInfo] = Field(default_factory=list)


class HABAppFunctionsUpdate(BaseModel):
    """Body per scegliere le funzioni attive."""
    functions: list[str] = Field(default_factory=list)


class HABAppParamsUpdate(BaseModel):
    """Body per salvare un file params: YAML grezzo, validato lato controller."""
    content: str


class ArfeaConfig(BaseModel):
    controller: ControllerSettings = Field(default_factory=ControllerSettings)
    network: NetworkConfig = Field(default_factory=NetworkConfig)
    backup: BackupConfig = Field(default_factory=BackupConfig)
    linphone: LinphoneConfig = Field(default_factory=LinphoneConfig)
    habapp: HABAppConfig = Field(default_factory=HABAppConfig)
    access_point: AccessPointConfig = Field(default_factory=AccessPointConfig)
    dependencies: list[DependencyRule] = Field(default_factory=list)
    services: dict[str, ServiceDefinition] = Field(default_factory=dict)


# --- API response models ---


class ContainerState(str, Enum):
    RUNNING = "running"
    STOPPED = "stopped"
    NOT_CREATED = "not_created"
    RESTARTING = "restarting"
    PAUSED = "paused"
    DEAD = "dead"


class HealthState(str, Enum):
    HEALTHY = "healthy"
    UNHEALTHY = "unhealthy"
    STARTING = "starting"
    NONE = "none"


class ServiceStatus(BaseModel):
    name: str
    container_name: str
    enabled: bool
    effectively_enabled: bool
    core: bool
    state: ContainerState
    health: HealthState = HealthState.NONE
    image: str
    ports: list[str] = Field(default_factory=list)
    # Riavvii fatti da Docker per la restart policy (Redmine #1132): se cresce
    # subito dopo un avvio, il servizio si ferma da solo e riparte in ciclo.
    restart_count: int = 0
    started_at: Optional[str] = None
    exit_code: Optional[int] = None
    # Porte (lato host) di arfea.yml che oggi non ci sono: il container parte
    # senza (Redmine #1131).
    missing_devices: list[str] = Field(default_factory=list)
    # Porte che ora ci sono ma il container non ha: e' nato mentre mancavano, e
    # serve un recreate (Redmine #388).
    devices_to_recreate: list[str] = Field(default_factory=list)


class OperationResponse(BaseModel):
    success: bool
    message: str
    details: Optional[dict] = None


class BackupState(str, Enum):
    IDLE = "idle"
    STOPPING_CONTAINERS = "stopping_containers"
    CREATING_ARCHIVE = "creating_archive"
    UPLOADING = "uploading"
    RESTARTING_CONTAINERS = "restarting_containers"
    COMPLETED = "completed"
    FAILED = "failed"


class BackupStatus(BaseModel):
    state: BackupState = BackupState.IDLE
    message: str = ""
    started_at: Optional[datetime] = None
    completed_at: Optional[datetime] = None
    # Archivio locale creato, anche se poi il caricamento su WebDAV non e' riuscito:
    # e' il punto di ripristino che serve a un aggiornamento di versione (Redmine #204).
    archive: str = ""
    # Non e' partito per mancanza di spazio, anche dopo aver tolto i backup locali
    # vecchi: l'aggiornamento di versione chiede all'utente che fare (Redmine #201).
    no_space: bool = False


class NetworkInfo(BaseModel):
    lan_ip: str = "N/A"
    vpn_ip: str = "N/A"
    external_ip: str = "N/A"


# --- Aggiornamento versioni immagini (OTA "release certificate") ---


class ReleaseUpdateState(str, Enum):
    IDLE = "idle"
    # Richiesta accettata, apply non ancora nel vivo (lettura del manifest). Lo
    # imposta l'endpoint PRIMA di rispondere: un secondo clic trova l'aggiornamento
    # gia' in corso invece di avviarne un altro in parallelo.
    STARTING = "starting"
    BACKUP = "backup"
    # Niente spazio per il backup: si aspetta che l'utente scelga se continuare
    # senza backup o fermarsi (Redmine #201).
    AWAITING_DECISION = "awaiting_decision"
    MIGRATING_PRE = "migrating_pre"
    PULLING = "pulling"
    RECREATING = "recreating"
    WAITING_HEALTHY = "waiting_healthy"
    MIGRATING_POST = "migrating_post"
    COMPLETED = "completed"
    FAILED = "failed"
    ROLLED_BACK = "rolled_back"


# Avanzamento percentuale per fase. Una tabella sola: la usano la Web UI del
# controller e il widget di OpenHAB (Redmine #197).
_RELEASE_PROGRESS = {
    "idle": 0, "starting": 3, "backup": 10, "awaiting_decision": 10, "migrating_pre": 25, "pulling": 45,
    "recreating": 70, "waiting_healthy": 80, "migrating_post": 90,
    "completed": 100, "failed": 100, "rolled_back": 100,
}


class ReleaseUpdateStatus(BaseModel):
    state: ReleaseUpdateState = ReleaseUpdateState.IDLE
    message: str = ""
    current_release: str = ""
    target_release: str = ""
    step: str = ""               # es. "2/3"
    started_at: Optional[datetime] = None
    completed_at: Optional[datetime] = None

    @computed_field
    @property
    def progress(self) -> int:
        """Percentuale 0-100 della fase in corso (100 anche su errore: e' finito)."""
        return _RELEASE_PROGRESS.get(self.state.value, 0)


class SelfUpdateState(str, Enum):
    IDLE = "idle"
    DOWNLOADING = "downloading"
    INSTALLING = "installing"
    REBUILDING = "rebuilding"
    COMPLETED = "completed"
    FAILED = "failed"


class SelfUpdateStatus(BaseModel):
    """Avanzamento dell'aggiornamento del controller stesso.

    Persistito su file perche' il processo che lo produce viene sostituito dal
    rebuild: il controller nuovo ci ritrova lo stato lasciato dal vecchio e puo'
    dire com'e' finita, invece di ripartire smemorato."""
    state: SelfUpdateState = SelfUpdateState.IDLE
    message: str = ""
    from_version: str = ""
    to_version: str = ""
    started_at: Optional[datetime] = None
    completed_at: Optional[datetime] = None


class ServiceUpdateInfo(BaseModel):
    """Aggiornamento immagine disponibile per un singolo servizio."""
    name: str                    # nome servizio in arfea.yml (es. "openhab")
    current_image: str
    target_image: str
    enabled: bool = True         # False = servizio spento: solo il tag, niente pull ne' riavvio


class ReleaseCheckResult(BaseModel):
    update_available: bool = False
    current_release: str = ""
    latest_release: str = ""
    path: list[str] = Field(default_factory=list)   # release da attraversare in ordine
    services: list[ServiceUpdateInfo] = Field(default_factory=list)  # diff per-servizio verso latest
    # release del percorso con migrazioni (pre/post o remove_volumes): una
    # release puo' avere solo quelle, senza software nuovo (Redmine #773)
    migrations: list[str] = Field(default_factory=list)
    # servizi legati: chi aggiorna la chiave aggiorna anche i servizi elencati
    # (campo ``requires`` delle release, Redmine #1328)
    requires: dict[str, list[str]] = Field(default_factory=dict)
    notes: str = ""
    error: str = ""


# --- Pacchetto addon OpenHAB per l'uso offline ---


class AddonsKarState(str, Enum):
    PRESENT = "present"          # kar della versione giusta in openhab/addons
    MISSING = "missing"          # da scaricare
    DOWNLOADING = "downloading"
    FAILED = "failed"
    DISABLED = "disabled"        # url vuoto, oppure tag immagine senza versione


class AddonsKarStatus(BaseModel):
    state: AddonsKarState = AddonsKarState.MISSING
    version: str = ""            # versione attesa, dedotta dal tag di openhab
    file: str = ""               # nome del kar presente in openhab/addons
    size_mb: float = 0           # MB già a bordo (scaricati, se in corso)
    total_mb: float = 0          # MB totali del download in corso
    progress: int = 0            # percentuale del download in corso
    message: str = ""


class SystemInfo(BaseModel):
    hostname: str = ""
    # La versione la passa sempre l'endpoint da main.VERSION: qui un default
    # "1.5.x" non farebbe che invecchiare e, se mai usato, mentire.
    version: str = ""
    uptime: str = ""


class ServiceVersion(BaseModel):
    """Versione di un servizio (Redmine #1186)."""
    name: str
    enabled: bool = False
    state: str = ""               # running, exited, ... "" senza container
    image: str = ""               # l'immagine scritta in arfea.yml
    running_image: str = ""       # quella con cui e' nato il container
    version: str = ""             # dall'etichetta dell'immagine in uso, o dal tag
    to_recreate: bool = False     # il container gira con un'immagine diversa da arfea.yml


class VersionsInfo(BaseModel):
    """Software installato sulla centralina (Redmine #1186)."""
    controller: str = ""
    python: str = ""
    release: str = ""             # ultima release applicata per intero
    habapp_code: str = ""         # codice HABApp in uso
    habapp_code_on_board: str = ""  # codice HABApp arrivato col controller
    host_os: str = ""
    host_model: str = ""
    kernel: str = ""
    docker: str = ""
    architecture: str = ""
    services: list[ServiceVersion] = Field(default_factory=list)
