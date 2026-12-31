from __future__ import annotations

import asyncio
import hashlib
import hmac
import json
import logging
import os
import re
import shutil
import subprocess
import tarfile
import tempfile
import threading
import time
from contextlib import asynccontextmanager
from datetime import datetime
from pathlib import Path

import httpx
import yaml
from fastapi import BackgroundTasks, Depends, FastAPI, HTTPException, Request
from fastapi.responses import FileResponse
from fastapi.security import APIKeyHeader
from fastapi.staticfiles import StaticFiles

from .addons import manager as addons_kar_manager
from .backup import BackupManager
from .config import ConfigManager
from .docker_manager import DockerManager, _host_root, _OH_ADMIN_USER as _OH_ADMIN
from .habapp_manager import HABAppManager, last_provision as habapp_last_provision
from .host_network import HostNetworkManager, ap_lan_conflict
from .lan_guard import LanGuard
from .release_manager import ReleaseManager
from . import heal, ota_install, ota_signature, semantic_cards, ttyaml1, versions
from .vpn_cert import VpnCertWatch
from .models import (
    AccessPointUpdate,
    ContainerState,
    AddonsKarStatus,
    BackupConfigUpdate,
    BackupState,
    BackupStatus,
    HABAppFunctionsUpdate,
    HABAppParamsUpdate,
    HABAppStatus,
    LanConfigUpdate,
    LinphoneConfigUpdate,
    NetworkInfo,
    OperationResponse,
    ReleaseCheckResult,
    ReleaseUpdateStatus,
    ReleaseUpdateState,
    SelfUpdateState,
    SelfUpdateStatus,
    SerialDevice,
    ServiceDevicesUpdate,
    ServiceLanAccessUpdate,
    ServiceLanOpen,
    ServiceStatus,
    SystemInfo,
    VersionsInfo,
    WifiConnectRequest,
    NmInstallRequest,
    ReleaseDecisionRequest,
)

logger = logging.getLogger(__name__)

# Versione del controller: bump ad ogni release di feature (traccia versione -> features)
#   1.0.0  baseline (servizi, backup/restore, VPN, self-update)
#   1.1.0  chiamata di emergenza via linphone + TTS offline (pico2wave)
#   1.1.1  fix linphone: attesa demone pronto + registrazione effettiva prima del dial
#   1.2.0  TTS chiamate via gTTS (voce naturale, WAV 8kHz) + fallback espeak-ng
#   1.2.1  fix self-update: rebuild in unità systemd transitoria (non muore con la recreate)
#   1.3.0  aggiornamento versioni immagini ("release certificate"): manifest releases.json,
#          check + apply con migrazioni, conferma utente, health-gate e rollback
#   1.4.0  conferma aggiornamento software-per-software; reimport widget UI via OTA;
#          auto-migrazione arfea.yml (releases_url); FIX anti-downgrade: un container
#          che gira ma non ancora healthy non innesca più il rollback (niente downgrade)
#   1.4.1  FIX avvio: i device host assenti (es. /dev/ttyUSB0 su centralina senza
#          modbus) vengono saltati con warning invece di lasciare il container in
#          stato "created" senza log; openhab parte anche senza seriale collegata
#   1.5.0  gestione porte seriali (device) dalla Web UI: endpoint devices +
#          rilevamento porte host (/proc/1/root/dev); UI per aggiungere/togliere
#          device e ricreare il servizio. Aggiornamento immagini (release) dalla
#          UI con selezione per-servizio (es. solo openhab) e progress bar.
#          FIX OTA anti-downgrade: startup e "Aggiorna controller" confrontano la
#          VERSION del tarball con quella in esecuzione (niente più downgrade a un
#          tarball più vecchio/diverso su una install appena fatta).
#   1.5.1  install.sh: rimuove la sottocartella sorgente ridondante se la repo è
#          clonata dentro il target; label ai campi numerici linphone (UI);
#          import-ui-components.sh usa un token Karaf (Bearer) invece della Basic
#          Auth (che OpenHAB rifiuta → falso "password errata"); nuova pagina UI
#          page_arfeaController; import widget/sitemap anche nella migrazione.
#   1.5.2  rimosse le regole DSL di default obsolete (skeleton conf/rules/core.rules:
#          Send Push Message/Broadcast via cloud non connesso; Change log level su
#          item inesistenti, funzione ora in arfea_system.js): andavano in errore.
#   1.5.3  FIX import UI/OTA/reboot (3 bug in cascata scoperti sul campo):
#          a) host con AppArmor bloccava nsenter → docker-compose security_opt
#             apparmor:unconfined (senza, saltavano reboot, self-update e import UI);
#          b) console Karaf: il comando come argomento su OpenHAB 5.x non esegue
#             (stampa "Closed") → passato via stdin (karaf_console) + estrazione
#             token oh.<nome>.<segreto>;
#          c) i componenti UI nuovi vanno CREATI con POST sul namespace: il PUT
#             sul singolo uid dà 404 se non esiste → ora PUT, e su 404 POST.
#   1.5.4  FIX pagine UI vuote: il contenuto va sotto "slots" (default/masonry/
#          grid/canvas). Le chiavi top-level blocks:/masonry:/... NON sono nel
#          modello componente e la REST le SCARTA in silenzio: le pagine si
#          importavano senza contenuto. Rimossa page_sitemap (oh-sitemap-page non
#          esiste più in OpenHAB 5.2: la sitemap si gestisce in Settings →
#          Sitemaps e si vede in BasicUI). Nuovo item arfea_controller_version
#          (da /system/info) mostrato in widget e sitemap sotto la versione OpenHAB.
#   1.5.5  FIX migrazione da OpenHAB nativo: il container non partiva (exit 1 dopo
#          "Image and userdata versions differ! Starting an upgrade."). La copia
#          della userdata nativa esclude logs/ (giustamente: è legata alla vecchia
#          versione), ma l'entrypoint openhab popola userdata da dist/ SOLO se la
#          trova vuota — dopo la migrazione non lo è mai, quindi logs/ non veniva
#          più ricreata. Con la versione della userdata diversa dall'immagine parte
#          l'upgrade, che come prima cosa fa "... | tee $OPENHAB_LOGDIR/update.log":
#          tee falliva e "set -eu -o pipefail" uccideva l'entrypoint prima di
#          avviare openhab. Ora migrate-to-controller.sh ricrea userdata/logs vuota
#          (e ripulisce gli hs_err_pid*.log della JVM nativa).
#   1.5.6  FIX seriali sparite da TUTTI i container (openhab senza modbus/zwave,
#          zwave-js-ui "cannot open /dev/zwave ZW0100"): _split_present_devices
#          verificava la presenza del device con os.path.exists() nel mount
#          namespace del CONTROLLER, che non monta /dev e quindi non ha nessuna
#          seriale → ogni device risultava assente e veniva scartato in silenzio
#          (la guardia "salta i device host assenti" li saltava tutti, sempre).
#          Ora il check passa da /proc/1/root come già faceva list_host_serial_devices
#          — erano due copie divergenti della stessa logica, ora accorpate in
#          _host_root(): è per questo che la pagina Dispositivi mostrava la seriale
#          che il controller poi buttava via.
#   1.5.7  FIX autodiscovery zwave assente anche su installazione da zero:
#          templates/zwave-js-ui/settings.json aveva "serverEnabled": false pur
#          esponendo la 3000 in arfea.yml, quindi il server WebSocket di Z-Wave JS
#          restava spento e il binding zwavejs di OpenHAB non poteva connettersi.
#          Ora true. NB: l'integrazione OpenHAB <-> zwave-js-ui e' via WebSocket
#          (porta 3000), NON via MQTT/hassDiscovery: il toggle "WS Server" vive
#          nella sezione Home Assistant della UI di zwave-js-ui, ma quello che
#          serve e' lui, non "Hass Discovery" (che pubblica topic MQTT inutili a
#          OpenHAB).
#   1.5.8  FIX servizio acceso dalla Web UI = container senza config. Le config di
#          default erano deployate solo dagli script di setup: install.sh al primo
#          impianto e (da poco) migrate-to-controller.sh. Ma un servizio si accende
#          dalla UI in qualsiasi momento — o si auto-abilita come dipendenza
#          (mosquitto quando parte zwave-js-ui/zigbee2mqtt) — e quel percorso non
#          era coperto da nessuno: broker senza listener, zwave-js-ui senza seriale
#          ne' server WS. Le due copie shell erano anche gia' divergenti (install.sh
#          creava mosquitto.conf, la migrazione no). Ora la regola vive in UN posto
#          solo, _ensure_default_config in docker_manager, agganciata a
#          create_and_start = unico punto da cui nasce un container (ci passano
#          recreate/restart/start_all_enabled). Rimossa la logica dai due script;
#          il contenuto di mosquitto.conf, prima inline in due printf, e' ora
#          templates/mosquitto/mosquitto.conf. No-clobber: le config esistenti
#          dell'utente non si toccano mai.
#   1.6.0  HABApp gestito dal controller invece che a mano via Samba.
#          a) Web UI: si scelgono le funzioni (termoregolazione/irrigazione/
#             controllo carichi) e il controller deploya in openhab/conf/habapp
#             SOLO le regole+librerie di quelle scelte; disattivarne una le
#             rimuove. Le regole specifiche cliente gia' sull'impianto
#             (accessControl/, infraRed/, ...) non si toccano.
#          b) I sorgenti viaggiano nell'OTA (arfea-controller/habapp/<ver>/) come
#             skeleton-openhab e templates: abilitare HABApp non richiede rete e
#             la versione delle regole e' sempre quella del controller. Sono
#             anche pubblicati sulla repo pubblica (script/habapp-subset.sh
#             definisce il confine: fuori i params, che sono impianti reali).
#          c) Autenticazione: il token admin lo conia il controller (Karaf) e lo
#             scrive in config.yml. HABApp NON puo' girare anonimo: openHAB da'
#             alle richieste non autenticate il solo ruolo USER
#             (implicitUserRole, default on), ma queste regole creano item e
#             scrivono metadata ad ogni avvio -> @RolesAllowed({Role.ADMIN}) ->
#             403. Il token si conia una volta sola: se config.yml ne ha gia'
#             uno valido il file non viene piu' toccato.
#          d) L'url di openhab e' ora il gateway della rete 'domotica' preso da
#             arfea.yml, non piu' 172.17.0.1 hardcodato (era il bridge docker0:
#             funzionava solo perche' l'host aveva anche quell'IP).
#          e) params/*.yml (definizione degli impianti) editabili dalla Web UI
#             con validazione YAML e riavvio di HABApp: prima serviva mettere le
#             mani nei file. Mai sovrascritti dal controller.
#          f) Impianti esistenti: habapp.functions assente (arfea.yml e' protetto
#             dall'OTA, e la migrazione parte dal template) NON significa "nessuna
#             funzione" — verrebbero rimosse le regole di un impianto che lavora,
#             fermando riscaldamento e irrigazione al primo riavvio. Quel caso e'
#             distinto da una lista vuota esplicita: il controller deduce le
#             funzioni da quelle gia' installate e fissa la scelta in arfea.yml.
#          g) Deduplicate le fasce giornaliere: rules/aasystem/time.py rimosso
#             (ricreava via REST item gia' definiti da conf/items/arfea.items e
#             duplicava arfea_system.js). Restano nel JS dello skeleton, quindi
#             in OGNI impianto anche senza HABApp. L'item 'adesso' ora viene
#             davvero aggiornato: time.py lo creava senza scriverci mai un valore.
#   1.6.1  FIX Web UI: gli errori HTTP non vengono piu' inghiottiti. apiPost/apiPut
#          facevano r.json() senza guardare resp.ok, ma un errore FastAPI e'
#          {"detail": ...} e non {"success", "message"}: ogni HTTPException
#          arrivava al chiamante come success/message undefined, che mostrava il
#          proprio fallback generico. "Aggiorna Controller" diceva "Nessun
#          aggiornamento applicato" — sintomo identico a "sei gia' aggiornato" —
#          sia che mancasse update_url in arfea.yml (400), sia che nsenter non
#          funzionasse (503), sia con chiave API errata (401). Ora la risposta e'
#          normalizzata al contratto OperationResponse e la UI mostra la causa
#          vera. Riguarda tutti i pulsanti, non solo l'aggiornamento.
#   1.6.2  FIX HABApp senza token: un guasto transitorio diventava permanente.
#          Il provisioning (config.yml + conio del token) gira SOLO alla
#          creazione del container. Se li' fallisce — OpenHAB ancora in avvio,
#          utente admin non ancora creato al primo accesso, sorgenti non ancora
#          arrivati con l'OTA — il config.yml non viene scritto; HABApp allora se
#          ne genera uno suo di default che punta a localhost:8080 (dentro il suo
#          container: nessun OpenHAB) e non parla piu' con nessuno. E nessuno
#          riprova: le partenze successive saltano il provisioning perche' il
#          container esiste gia'. Risultato osservato: token_ok=false per sempre,
#          HABApp vivo e inutile, e in HABApp.log "'ConnectionHandler' object has
#          no attribute 'request'". Tre correzioni:
#          a) Il client Karaf esce con rc=0 ANCHE su "Command not found" e "User
#             not found": l'esito va letto nell'output, non nell'exit code. Il
#             check su rc non intercettava nulla e mint_oh_token tornava ""
#             senza dire perche'. Ora ritorna (token, errore) e il motivo vero
#             arriva fino alla UI (vale anche per l'import UI dell'OTA).
#          b) Prima di coniare si aspetta che la console esegua davvero i comandi
#             openhab:* — 'healthy' guarda la REST sulla 8080, ma i comandi della
#             console li registra un bundle che parte dopo: in mezzo si prendeva
#             "Command not found" e si concludeva che OpenHAB avesse rifiutato.
#          c) Auto-guarigione all'avvio del controller + POST /api/habapp/provision
#             (pulsante in UI quando manca il token). Il guasto resta possibile
#             — il token si conia solo con OpenHAB su — ma non e' piu' definitivo,
#             e l'ordine di accensione dei servizi smette di contare.
#   1.7.0  Versioning e aggiornamento del CODICE HABApp (regole+librerie) via
#          releases.json, indipendente dall'OTA del controller.
#          a) Il codice HABApp diventa un componente della release certificata:
#             ogni release puo' portare un blocco habapp_code {version,url,sha256}
#             (versione = engine+revisione, es. 25.12.0 -> 25.12.1). Prima il
#             codice avanzava SOLO con un OTA completo del controller; ora un fix
#             alle regole si spinge con una release, senza toccare il controller.
#          b) ReleaseManager lo tratta come pseudo-servizio "habapp-code" nel diff
#             e nella selezione software-per-software: la stessa card "Aggiornamento
#             software" (check + conferma) lo mostra e lo applica. L'apply scarica
#             e VERIFICA lo sha256 del tarball, spacchetta in arfea-controller/
#             habapp/<ver>/, ri-provisiona e ricrea habapp; rollback rimuove la dir
#             e riprovisiona il codice precedente.
#          c) L'inferenza della release corrente ora vincola anche la versione del
#             codice (_release_matches): senza, un bump di solo codice (immagini
#             identiche) verrebbe visto come "gia' installato". Nessun campo nuovo
#             in arfea.yml: la versione codice si deduce da source_dir() su disco,
#             il marker controller.release avanza solo se immagini E codice
#             combaciano con la release latest.
#          d) Nuovo script/build-habapp-tarball.sh: impacchetta il subset HABApp
#             (habapp-subset.sh) in ota/habapp-<ver>.tar.xz e stampa lo sha256.
#             build-update-tarball continua a bundlare i sorgenti come pavimento
#             (abilitare HABApp resta offline; nessun downgrade: vince la piu' alta).
#   1.7.1  Backup: l'impianto non resta piu' fermo per tutto l'upload e l'upload
#          non puo' piu' restare appeso.
#          a) I container vengono riavviati SUBITO DOPO il tar, prima dell'upload:
#             l'archivio su disco e' gia' completo e coerente, tenere fermo
#             l'impianto anche per la trasmissione era downtime inutile. Su una
#             centralina reale (439 MB verso Nextcloud) significava mezz'ora di
#             impianto spento, e con l'apply di release davanti anche di piu'.
#          b) L'upload ha ora un tetto complessivo (UPLOAD_MAX_SECONDS, 30 min)
#             applicato dentro la lettura dell'archivio, piu' timeout httpx per
#             singola operazione (connect/write/read) al posto del timeout=600
#             indifferenziato. Il timeout per operazione da solo NON basta: un
#             trasferimento che avanza a singhiozzo non lo fa mai scattare e il
#             backup resta appeso per sempre, bloccando l'apply che lo aspetta.
#             Il wrapper espone fileno() cosi' httpx continua a mandare
#             Content-Length invece di passare a Transfer-Encoding: chunked.
#   1.7.2  La termoregolazione (e carichi, e irrigazione) non partiva su nessun
#          impianto provisionato dal controller. Due difetti in fila.
#          a) Il provisioning copiava rules/<funzione> e lib/, ma NON la base
#             comune rules/aasystem/tools.py, che definisce la regola 'Tools'
#             (i timer). Termostati, carichi e zone la prendono all'avvio con
#             get_rule('Tools'): senza, KeyError e la funzione muore al primo
#             elemento della configurazione. Sull'impianto restavano i soli item
#             globali (gThermostats, season, ...) e nessun termostato, con
#             l'errore visibile solo in HABApp.log. Ora _BASE_RULE_FILES la
#             deploya sempre, allineata a HABAPP_RULE_FILES di habapp-subset.sh
#             (i tarball non la spedivano affatto).
#          b) L'OTA del controller porta i sorgenti HABApp come pavimento ma non
#             li deploya: l'impianto restava con le regole vecchie mentre la
#             release risultava installata, perche' la versione si leggeva dai
#             SORGENTI. Ora provision scrive un marker con la versione deployata
#             in conf/habapp: ReleaseManager guarda quella, e all'avvio il
#             controller rideploya+ricrea HABApp se il codice a bordo e' diverso
#             (marker assente = provisioning vecchio, quindi senza tools.py: si
#             rideploya, ed e' esattamente cio' che serve).
#   1.7.3  Il self-update sembrava non passare. La UI, dopo aver lanciato
#          l'aggiornamento, aspettava 15s e poi ricaricava la pagina appena
#          /api/health rispondeva — ma durante il rebuild risponde ancora il
#          controller VECCHIO (su ARM sono minuti), quindi si ricaricava sulla
#          versione di prima e sembrava che non fosse successo nulla.
#          Ora l'aggiornamento ha uno stato (SelfUpdateStatus) esposto da
#          /api/system/update/status e la UI segue quello. Lo stato e' anche
#          persistito nel data path, perche' il processo che lo produce viene
#          sostituito dal rebuild: il controller nuovo lo rilegge all'avvio e,
#          confrontando la versione bersaglio con la propria, dice se e'
#          completato o interrotto. Senza il file l'esito non lo saprebbe
#          nessuno: chi ha avviato il rebuild non sopravvive per vederlo finire.
#   1.7.4  Addon OpenHAB installabili senza internet. OpenHAB scarica il binding
#          dalla rete nel momento in cui lo si installa: su una centralina senza
#          linea (o riavviata con la linea giu') l'installazione non riesce e
#          l'impianto resta senza quel pezzo. Ora il controller tiene in
#          openhab/addons il kar ufficiale con TUTTI gli addon della versione in
#          uso — l'equivalente del pacchetto 'openhab-addons' delle installazioni
#          native — scaricandolo in background alla creazione del container e ad
#          ogni avvio, e ri-scaricandolo quando un aggiornamento cambia la
#          versione di OpenHAB (il kar deve combaciare col runtime). Stato e
#          comando manuale in /api/openhab/addons e nella Web UI. Il kar resta
#          fuori dal backup: sono ~600 MB ri-scaricabili, non dati dell'impianto.
#   1.8.0  Rete della centralina gestita dalla Web UI (host_network.py), via
#          NetworkManager sull'host (script/arfea-network-nm.sh fa il passaggio
#          da netplan/systemd-networkd). LAN in DHCP o IP statico, con rollback
#          automatico se la modifica non viene confermata entro 2 minuti
#          (checkpoint di NetworkManager: un gateway sbagliato non rende piu'
#          irraggiungibile la centralina). Wifi: scansione, connessione,
#          "dimentica". Access point di emergenza: si accende da solo quando la
#          rete wifi configurata non si trova (o senza wifi configurato e senza
#          LAN) e si spegne da solo quando la rete torna; con qualcuno collegato
#          all'AP non si tocca nulla. Con LAN e wifi attivi insieme vince la
#          LAN (metrica 100 contro 600). Config AP in arfea.yml (access_point).
#          FIX: una variabile d'ambiente non stringa in arfea.yml (es.
#          `ZIGBEE2MQTT_SETTINGS_FRONTEND: true`) mandava il controller in crash
#          loop al load della config: ora bool/numeri vengono convertiti.
#   1.8.1  OpenHAB 5.2.1 sulle nuove installazioni (template arfea.yml). Gli
#          impianti gia' installati ci arrivano dal canale delle release
#          certificate (releases.json 2026.09.01), non da questo tarball: il
#          loro arfea.yml e' protetto dal self-update.
#   1.8.2  update_url non resta mai vuoto (Redmine #192): se in arfea.yml e'
#          vuoto il controller lo rimette al default all'avvio e lo salva, come
#          gia' faceva con releases_url. Una centralina senza update_url non
#          riceveva piu' l'OTA, e nessuno se ne accorgeva. Nel tarball:
#          migrate-to-controller.sh non lo svuota piu', conserva la versione di
#          OpenHAB che girava (#190) e controlla lo spazio su disco prima di
#          fermare qualunque cosa (#191).
#   1.8.3  Aggiornamento di versione dal widget di OpenHAB: si vede a che punto
#          e' (Redmine #197). Riga di stato con fase, percentuale, barra e
#          dettaglio (versione, componente, ora), aggiornata ogni 10 s; il
#          pulsante «Applica» sparisce mentre gira. Il controller da' la
#          percentuale per fase (campo progress, una tabella sola per Web UI e
#          widget), avvisa prima che OpenHAB si riavvii, e prenota
#          l'aggiornamento prima di rispondere (stato "starting"): due clic
#          ravvicinati ne avviavano due in parallelo.
#          FIX (#198): su OpenHAB 5.2.0 nessun pulsante del widget funzionava. La
#          regola leggeva il contesto con event.raw.get(), ma openhab-js 5.20.0
#          lo passa come oggetto JS: azione sempre vuota. Ora lo legge in tutte e
#          due le forme (provato su 5.2.0 e 5.2.1). La regola del pulsante non
#          resta piu' ferma fino a 40 minuti in un ciclo di sleep (bloccava le
#          altre regole del file), e gli interruttori dei software spenti
#          dall'utente non tornano ON da soli dopo un minuto.
#   1.8.4  Backup e spazio su disco (Redmine #201-#204), dopo i blocchi della .12 e
#          della .19 (eMMC da 16 GB piena al 100%):
#          - il backup controlla lo spazio PRIMA di fermare l'impianto: se non
#            basta toglie i backup locali vecchi; sulla centralina ne resta solo
#            l'ultimo (lo storico sta su WebDAV);
#          - fuori dal backup anche le copie del pacchetto addon che Karaf estrae
#            (userdata/kar, userdata/tmp/kar) e la cache di OpenHAB: 2,15 GB -> meno
#            di un terzo;
#          - un caricamento WebDAV fallito non annulla l'archivio locale e non
#            blocca l'aggiornamento di versione; un archivio a meta' si cancella;
#          - senza spazio per il backup l'aggiornamento chiede (widget e Web UI):
#            continuare senza backup o fermarsi (stato awaiting_decision);
#          - webdav_url: un link di condivisione Nextcloud (/s/<token>, il default
#            degli installer, su cui il caricamento dava 401 ovunque) diventa da
#            solo l'indirizzo WebDAV public.php/dav/files/<token>;
#          - dopo ogni rebuild del self-update si tolgono immagini e cache orfane.
#          NetworkManager si installa dalla Web UI (#199): la scheda Rete lancia
#          arfea-network-nm.sh sull'host (subito o al prossimo riavvio) e ne
#          mostra i passi. Addon offline (#205): oltre a seguire la versione di
#          OpenHAB, ogni ora si riscarica il pacchetto se il download era fallito.
#   1.8.5  FIX (Redmine #220): ogni backup conteneva il backup precedente. La
#          cartella backups e gli exclude_paths di arfea.yml si escludevano solo
#          se di primo livello nel data path, e backups sta in arfea-controller/:
#          sulla .19 un backup da 2,3 GB ne conteneva uno da 2 GB. Con la 1.8.4,
#          che ne lascia uno a bordo, sarebbe raddoppiato a ogni giro. Ora sono
#          pattern validi a qualsiasi profondita', nel tar e nella stima.
#   1.8.6  Web UI riorganizzata e pensata per il telefono (Redmine #219): cinque
#          sezioni (Stato, Impianto, Rete, Aggiornamenti, Backup) con barra in
#          basso sul telefono e laterale sul desktop, card su due colonne, campi da
#          44 px e font da 16 px (niente zoom su iOS), etichette sui campi che
#          restano compilati. In Stato la card «Da guardare» raccoglie gli avvisi e
#          porta alla sezione; un pallino sulle sezioni dice dove c'e' qualcosa.
#          Stesse funzioni e stessi ID di prima. FIX: scegliere un backup da
#          ripristinare deselezionava anche le opzioni di LAN e wifi; le barre di
#          avanzamento di HABApp restavano senza colore.
#   1.8.7  Sfondo per tag sulle card della Home della Main UI (Redmine #230): lo
#          skeleton porta un'immagine per ogni tag semantico (conf/html/semantic,
#          servite come /static/semantic/<tag>.svg) e il controller, all'avvio e
#          ogni 10 minuti, la assegna nella pagina ui:page/home a ogni card di
#          Location, Equipment e Property (semantic_cards.py). Un tag senza
#          immagine prende quella del padre; le card con un'immagine o un colore
#          scelti dall'utente non si toccano.
#   1.8.8  Correzioni emerse portando alla 1.8.7 tre centraline con controller
#          vecchi (Redmine #239):
#          - update_url e releases_url col segnaposto YOUR-SERVER.example.com,
#            che l'export pubblico scriveva fino al 17/07, valgono come vuoti e
#            tornano al default all'avvio: con quell'host OTA e controllo delle
#            release fallivano per sempre, in silenzio (#240);
#          - HABApp: rules/aasystem/time.py, superato da arfea_system.js dalla
#            1.6.0 ma mai tolto dagli impianti, diventa time.py.obsoleto (all'avvio
#            e nel provisioning) se il JS e' a bordo. Girava insieme al JS, e su
#            un impianto andava in errore due volte al minuto (#241);
#          - le cartelle nuove dello skeleton nascono 9001:9001 (con la 1.8.7
#            conf/html/semantic era di root) e all'avvio si riporta a 9001 cio'
#            che in openhab/conf e' di root (#242);
#          - avviso nella Web UI (card «Da guardare» e Dispositivi) per le porte
#            mappate col nome del kernel (/dev/ttyUSB0) quando c'e' il by-id: dice
#            quale dispositivo c'e' oggi dietro quel nome e propone il nome
#            stabile. Su un impianto un riavvio aveva scambiato le porte di Modbus
#            e Z-Wave, fermi per un mese senza un avviso (#243, #244);
#          - pagina Dispositivi: i by-id non si risolvevano (realpath attraverso
#            /proc/1/root esce dalla rootfs dell'host), quindi non si vedeva quale
#            tty fosse ogni dispositivo ne' chi la usava (#249).
#          Release certificate con tag esatti per tutte le immagini (#247,
#          releases.json 2026.09.02): zwave-js-ui a :11 e i servizi a :latest
#          restavano per sempre all'immagine del giorno dell'installazione, perche'
#          l'apply scarica solo quando il tag cambia. Ai servizi spenti l'apply
#          scrive solo il tag, senza pull ne' riavvio (l'immagine arriva quando li
#          si accende); se cambiano solo loro, niente backup. Nel diff del check
#          ogni servizio ha il campo enabled. Template: mosquitto 2.1.2-alpine,
#          zigbee2mqtt 2.14.1, node-red 5.0.7-24-minimal, otbr sha-9802eb8,
#          zwave-js-ui 11.24.1; samba resta a :latest, spento e non core.
#          FIX (#248): dal widget il codice HABApp non si aggiornava mai (nessun
#          interruttore: «Nessun software selezionato», o upgrade parziale), e con
#          i tag esatti lo stesso sarebbe capitato a mosquitto e otbr. Ora il
#          widget manda gli esclusi (apply?exclude=) e si aggiorna tutto il resto.
#   1.8.9  Web UI, sezione Backup: card «Destinazione WebDAV» con URL, utente e
#          password (Redmine #261). Prima si scrivevano solo a mano in arfea.yml,
#          e sugli impianti migrati restavano i segnaposto (#194). La password
#          non torna mai alla pagina (vuoto = invariata), un link di condivisione
#          Nextcloud diventa l'indirizzo WebDAV (#203), URL vuoto = backup solo
#          locale. Vale dal backup successivo, senza riavvio.
#   1.8.10 Web UI coi colori ARFEA (Redmine #264): il marchio ufficiale (SVG,
#          dentro la pagina) al posto della «A» su quadrato blu, nella barra in
#          alto, nell'accesso e come favicon. Il menu delle sezioni e' blu scuro
#          del logo: sul desktop la voce attiva e' arancione con testo quasi nero
#          (5,3:1), sul telefono ha icona e lineetta arancioni e nome bianco.
#   1.8.11 mosquitto con la persistenza (Redmine #275): i messaggi retained
#          stavano solo in memoria e sparivano a ogni riavvio del container
#          (reboot, aggiornamento di versione), e gli item MQTT di OpenHAB
#          restavano NULL finche' ogni nodo zwave non ritrasmetteva: ore, per le
#          testine a batteria. Template con persistence true in /mosquitto/data;
#          alle config gia' presenti che non ne dicono nulla (e senza include_dir)
#          il controller aggiunge le due righe all'avvio e alla creazione del
#          container, senza riavviare il broker: vale dal suo avvio successivo.
#          La migrazione da nativo porta il mosquitto.db del pacchetto Debian.
#   1.8.12 OpenHAB non svuota piu' userdata/tmp e userdata/cache a ogni avvio
#          (skeleton cont-init.d/20-arfea-custom, Redmine #277): Karaf ripartiva
#          da zero, reinstallava e ricollegava tutti i bundle circa due minuti
#          dopo l'avvio, e le regole DSL restavano sul class loader vecchio
#          («Invalid class loader from a refreshed bundle», sendNotification non
#          risolto); il kar degli addon veniva riestratto ogni volta e, senza
#          internet, gli addon si ritrovavano solo grazie a lui. Lo script non fa
#          piu' apt-get update a ogni partenza: installa solo cio' che manca e
#          senza rete va avanti (l'entrypoint lo esegue sotto set -e).
#   1.8.13 FIX Web UI, pulsante Scarica del backup (Redmine #302): la pagina
#          prendeva il file con fetch() e lo teneva tutto nel browser prima di
#          passarlo al download. Fino ad allora nessun segno in pagina (40 s per
#          40 MB a 1 MB/s, decine di minuti per un backup da GB via VPN), e un
#          errore a meta' non veniva detto. Ora il download lo fa il browser, con
#          il suo avanzamento e scrivendo su disco man mano: la pagina chiede un
#          link a tempo (POST /api/backup/download-link/<nome>, 5 minuti, solo
#          per quel file), perche' un link non puo' portare X-API-Key e la chiave
#          in un URL finirebbe nei log. Esito ed errori scritti sotto l'elenco.
#   1.8.14 FIX servizio rimasto senza container (Redmine #331): all'avvio il
#          controller ricreava HABApp (_heal_habapp) mentre un'altra chiamata lo
#          creava; una andava in «Conflitto nome», l'altra trovava il container
#          gia' tolto (cleanup 404) e rinunciava, e su un impianto HABApp e' rimasto
#          spento senza che nulla lo ricreasse, nemmeno l'aggiornamento di
#          versione. Ora le operazioni sullo stesso servizio (crea, ferma,
#          riavvia, ricrea) si mettono in fila, e nel conflitto un container gia'
#          sparito non e' un errore: si riprova la creazione, e se nel frattempo
#          un'altra operazione l'ha avviato va bene cosi'.
#          NEW riparazioni automatiche (app/heal.py, Redmine #335): a ogni avvio,
#          quindi gia' alla prima applicazione di questo OTA, il controller cerca
#          e corregge i guasti visti nelle migrazioni: url di OpenHAB in HABApp
#          (#330), regola legacy aasystem/arfea.py, listener di mosquitto su un IP
#          fisso (#324), broker di zwave-js-ui/zigbee2mqtt su un IP di container,
#          zwave-js-ui senza retain, indirizzo primario di OpenHAB su un bridge
#          docker (#317), ffmpeg per ipcamera (#322), OpenHAB bloccato dopo il
#          pacchetto addon (REST 404, binding non caricati, regole JS assenti:
#          un riavvio, al massimo ogni 6 ore e mai due volte per gli stessi
#          sintomi). Storico in GET /api/system/repairs. Pacchetto addon: margine
#          di disco 1 GB e download 10 minuti dopo l'avvio (#323).
#   1.8.15 FIX HABApp di un impianto nativo migrato senza broker MQTT (Redmine
#          #339): rigenerando un config.yml del formato vecchio (senza token) il
#          controller prendeva il broker vuoto del template, e i fancoil
#          broadlink_ir, che pubblicano su MQTT, restavano muti. Ora tiene il broker
#          della config precedente (localhost diventa mosquitto), e all'avvio
#          porta a mosquitto un broker rimasto su localhost.
#   1.8.16 FIX self-update che non reggeva un'interruzione di corrente (Redmine
#          #355): su un impianto (#354) la corrente e' mancata pochi secondi
#          dopo l'installazione, e i file nuovi (app/, habapp/, templates/...),
#          l'immagine appena costruita e il container sono andati persi: ext4 li
#          teneva ancora in memoria. Docker ha scartato il container in silenzio
#          e nessuno lo ha ricreato. Ora (app/ota_install.py) il tarball si
#          estrae in una cartella di appoggio, si fa sync, si controlla ogni file
#          col MANIFEST.sha256 del tarball e solo dopo le cartelle si scambiano
#          con un rename (le vecchie in .update-prev/); lo skeleton va in OpenHAB
#          file per file con un rename, e solo se cambia. .update_hash si scrive
#          quando il controller nuovo e' partito, non prima: un aggiornamento
#          interrotto si riprova, al massimo due volte per tarball.
#          NEW guardiano sull'host (script/arfea-controller-guard.sh, installato
#          dal controller in /usr/local/sbin con un timer ogni 5 minuti): fa il
#          rebuild tenendo l'immagine di prima come arfea-controller:prev, sync,
#          controlla il codice nell'immagine nuova e aspetta /api/health; torna a
#          :prev se il nuovo non parte. Fuori dagli aggiornamenti ricrea il
#          container se manca o resta 'created', e torna a :prev da un crash loop.
#          Quello che fa finisce in GET /api/system/repairs. All'avvio il
#          controller controlla i suoi file col MANIFEST e, se qualcuno e' rotto,
#          li reinstalla dal tarball della stessa versione.
#   1.8.17 FIX self-update a disco pieno (Redmine #365): sulla centralina di test
#          la build e' ripartita da zero (nuova python:3.11-slim) ed e' morta
#          all'esportazione con «no space left on device»; restavano i file nuovi
#          col container vecchio e l'hash gia' scritto, quindi nessun nuovo
#          tentativo. Ora prima di installare (controller) e prima della build
#          (guardiano) servono 1500 MB liberi: se mancano si tolgono immagini
#          orfane e cache di build, se no l'aggiornamento non parte e lo stato
#          dice perche'; la pulizia va a gradini (la cache valida si toglie per
#          ultima). :prev e' l'immagine del controller che gira sano, non
#          :latest, che puo' essere una build fallita a meta', e si etichetta
#          prima della pulizia: senza nome, image prune la toglieva anche col
#          container acceso. ripara-controller.sh segnala un controller che gira
#          con una versione diversa da quella dei suoi file.
#          FIX backup (Redmine #366): fuori dall'archivio anche le copie tar che
#          l'immagine OpenHAB scrive in userdata/backup a ogni cambio di versione
#          e la Zulu del kit di deasy (deasy/zulu*.tar.gz). Su un impianto erano
#          gran parte dei 654 MB del backup.
#          Guardiano: dopo il ritorno a :prev toglie l'immagine rotta, rimasta
#          orfana (sulla centralina di test 1,1 GB di disco).
#   1.8.18 FIX pagina «Arfea controller» mai creata su una centralina nuova
#          (Redmine #384): l'import dei widget si tentava solo all'avvio, quando
#          OpenHAB non e' ancora pronto o l'admin non c'e'. Ora, finche' non
#          riesce, si ritenta a ogni giro delle card semantiche (10 minuti), col
#          token admin coniato una volta sola e poi riusato (prima uno nuovo a
#          ogni import). POST /api/system/import-ui non ferma piu' le altre API
#          mentre aspetta OpenHAB: install.sh lo chiama al posto del suo import,
#          che senza PyYAML sull'host saltava ogni componente in silenzio.
#   1.8.19 FIX rete Zigbee predefinita su ogni impianto (Redmine #387): il
#          template di zigbee2mqtt non dava chiave e PAN, e zigbee2mqtt usava i
#          suoi valori fissi (chiave pubblica, PAN 0x1A62): due centraline vicine
#          si sono prese i dispositivi. Template con GENERATE: le reti nuove
#          sono casuali. Una rete predefinita gia' in esercizio non si tocca da
#          soli: log all'avvio e avviso nella Web UI, che la rifa' solo su
#          richiesta (GET /api/system/zigbee-network, POST .../new).
#   1.8.20 Raspberry Pi (Redmine #403): controller.log_driver "journald" manda i
#          log dei container nel journal dell'host, che sulle centraline su
#          microSD sta in RAM (default "json-file", come prima). Il controller si
#          costruisce anche su armv7 (uvloop e httptools, senza wheel a 32 bit,
#          restano fuori). Una release con un'immagine che il registro non ha per
#          l'architettura della centralina (OpenHAB 5 su un sistema a 32 bit) non
#          si propone e non si applica: prima si fermava al pull, dopo il backup.
#   1.8.21 Skeleton: il widget del controllo carichi (widget_loadsManager: potenza
#          disponibile e ordine di distacco in loads_setup) passa da develop/
#          allo skeleton, e il controller lo importa su ogni impianto; prima
#          nessun impianto lo riceveva (Redmine #513). Tolti lanIp e vpnIp da conf/scripts,
#          uscita del vecchio get_ip che tornava a ogni aggiornamento (Redmine
#          #512).
#   1.8.22 OpenHAB 5.2.3 e HABApp 26.10.1 sulle nuove installazioni (template
#          arfea.yml). Gli impianti gia' installati prendono le immagini dalla
#          release certificata 2026.10.02 di releases.json, non da questo
#          tarball: il loro arfea.yml e' protetto dal self-update. Il codice
#          HABApp passa a 26.10.0 e gira sia sul motore 25.12.0 sia sul 26.10.1:
#          questo tarball lo porta a bordo e il controller lo rideploya
#          all'avvio anche dove l'immagine e' ancora la 25.12.0 (Redmine #516).
#   1.8.23 La regola legacy aasystem/arfea.py (codice ARFEA 3.0.2) si toglie da
#          sola come time.py: diventa arfea.py.obsoleto se arfea_system.js e' a
#          bordo, e non si corregge piu' (patch_legacy_rules, #335, tolta). Il
#          suo lavoro lo fanno skeleton e controller. OpenHABWatch toglie i tag
#          semantici che metteva sui gruppi aggregatori (gLights come Lightbulb,
#          ...), per cui ogni luce stava anche in un equipment finto: solo sui
#          gruppi gestiti via REST e solo quando la regola non puo' piu'
#          rimetterli. Tutto annotato fra le riparazioni (Redmine #519).
#   1.8.24 Z-Wave JS UI 11.25.2 sulle nuove installazioni (template arfea.yml).
#          Gli impianti gia' installati la prendono dalla release certificata
#          2026.10.03 di releases.json (Redmine #526): driver zwave-js 15.31.2,
#          server websocket 3.11.0 (il binding zwavejs chiede lo schema 40, che
#          resta accettato), immagine su Node 24. Nessuna migrazione.
#   1.8.25 FIX (#527): GET /api/services non va piu' in 500 se un container
#          sparisce mentre lo legge (recreate durante l'apply): lo stato di un
#          servizio si legge con un solo inspect, senza il reload() che seguiva.
#   1.8.26 Rete: col cavo collegato e la LAN in DHCP ma senza indirizzo da 5
#          minuti, il watchdog riattiva il profilo (poi al massimo ogni mezz'ora)
#          e lo annota fra le riparazioni, anche senza wifi. NetworkManager 1.22
#          (Ubuntu 20.04) col client interno, dopo un rinnovo fallito, non
#          prendeva piu' un lease: un impianto e' rimasto 15 giorni fuori rete
#          (Redmine #537). Sulle C4 con Ubuntu 20.04 il client e' gia' dhclient
#          (script/ripara-dhcp-nm.sh): questa e' la rete di sicurezza.
#   1.8.27 A fine aggiornamento di versione il controller lancia sull'host
#          pulizia-post-migrazione.sh --dopo-aggiornamento (unita' transitoria
#          arfea-pulizia, ora nel tarball): aspetta OpenHAB sano e toglie le
#          immagini vecchie, la copia tar dell'userdata che OpenHAB scrive a ogni
#          cambio di versione (300-620 MB), cache, kernel vecchi e journal. Il
#          backup pre-migrazione e la execpipe restano alla pulizia a mano
#          (Redmine #542).
#   1.9.0  SICUREZZA. La API key serve a OGNI connessione: niente piu' sorgenti
#          fidate (localhost, reti docker, VPN). Via IPv6 docker-proxy faceva
#          arrivare la LAN da una rete docker, cioe' senza chiave (#765), e un
#          sito aperto da un tecnico in VPN poteva chiamare la flotta (#768).
#          Seconda chiave openhab_api_key per le regole JS di OpenHAB, valida
#          solo per le azioni del widget (_OPENHAB_ROUTES) e scritta in
#          userdata/arfea/controller-api-key (#766). Chiavi vuote o col
#          segnaposto generate all'avvio; health risponde solo "ok". Backup:
#          si ripristina solo l'ultimo della centralina, niente nome libero,
#          niente WebDAV, archivio controllato prima di fermare l'impianto e
#          arfea-controller/ lasciata com'e'; il download (link a tempo, #302)
#          e' tolto. Device ammessi solo seriali e /dev/net/tun; cambiando
#          l'host del WebDAV la password va rimandata (#767). Gli script
#          sull'host passano la chiave con curl -K.
#   1.9.1  SICUREZZA. Le interfacce dei servizi accessori (zwave-js-ui e il suo
#          websocket, zigbee2mqtt, node-red, otbr) si raggiungono solo da VPN,
#          host e container: catene ARFEA-LAN (da DOCKER-USER) e ARFEA-LAN-IN
#          (da INPUT), IPv4 e IPv6, controllate ogni minuto; porte pubblicate solo
#          in IPv4; eccezione lan_access per servizio e apertura temporanea dalla
#          Web UI; mosquitto aperto in LAN resta com'era, con l'avviso se e'
#          senza password e i client LAN visti (#769). Compose col NET_ADMIN.
#          Avviso sotto i 60 giorni dalla scadenza del certificato VPN (#782).
#          Con la chiave di OpenHAB linphone chiama solo il numero configurato.
#          cont-init.d di root e linphone.env letto senza eseguirlo; una release
#          puo' togliere volumi (remove_volumes.yml): la 2026.11.01 toglie
#          /etc/openvpn da OpenHAB (#773). Token admin di OpenHAB riusato da un
#          file 0600, passato a curl da file, i vecchi revocati; config.yml di
#          HABApp a 0600 (#774). esc() su tutti i dati della Web UI (#775).
#   1.9.2  Firma dell'OTA e backup cifrati (Redmine #771, #772). Tarball del
#          controller, releases.json e codice HABApp si installano solo con una
#          firma minisign valida (app/keys/ota-*.pub, trusted comment con la
#          versione, releases.json che non torna indietro, revoca solo dalla
#          chiave di emergenza); immagini per digest se la release li ha. I
#          backup sono solo .tar.gz.age (age: chiavi aziendali + chiave della
#          centralina per il ripristino), mai in chiaro su disco. minisign e age
#          nell'immagine. La verifica vale dal giro dopo: questa versione la
#          installa ancora il codice che non verifica.
#   1.9.3  Una release di sole migrazioni (pre/post o remove_volumes, senza
#          software nuovo: la 2026.11.01) si propone e si applica: prima check
#          diceva "niente da aggiornare", apply usciva subito, la migrazione non
#          girava e il segno di release restava indietro. Anche un segno di
#          release indietro senza niente da fare si propone e l'apply lo fa solo
#          avanzare. check dice quali release hanno migrazioni; la Web UI le
#          mostra con un messaggio di conferma giusto. Il controllo "volume
#          ancora nominato in openhab/conf" salta i log: le note della release
#          finivano in conf/habapp/log/events.log e il volume restava (#773).
#   1.9.4  Firewall: in ARFEA-LAN-IN (saltata da INPUT) niente conntrack ma
#          --syn: col kernel 4.9 delle ODROID-C4 e ip6tables su nf_tables il
#          salto IPv6 da INPUT era rifiutato (Invalid argument) e le porte del
#          docker-proxy restavano aperte in IPv6 (#769). Samba tolto: fuori dal
#          template e da lan_guard; le release possono togliere servizi
#          (remove_services.yml: container fermato e cancellato, servizio tolto
#          da arfea.yml, immagine tolta), la 2026.11.02 toglie samba (#763).
#   1.9.5  Il controllo "volume ancora nominato in openhab/conf" salta anche
#          cartelle e file nascosti: un vecchio conf/.deleted/scripts/... teneva
#          /etc/openvpn montato in OpenHAB (#763).
#   1.9.6  Firme dell'OTA: tre tentativi di download, e «assente sul server» solo
#          per un 404; prima un errore di rete di un momento fermava il controllo
#          delle release con quel messaggio (#801).
#   1.9.7  Interfacce solo VPN: se il kernel non carica REJECT (kernel aggiornato
#          e non riavviato, moduli di quello in uso spariti dal disco) le porte
#          si chiudono con DROP; prima le regole non entravano e restava tutto
#          aperto. L'errore mostra la causa, non la riga «Try ... --help». Col
#          kernel 4.9 e nf_tables il salto da INPUT si mette verso la catena
#          vuota, prima delle regole (con i match xt dentro il kernel lo
#          rifiuta), e si rimette il salto FORWARD -> DOCKER-USER se Docker non
#          ha potuto rimetterlo (#805). Self-update: l'esito di systemd-run si
#          controlla; una versione nuova trovata all'avvio mentre gira ancora
#          l'aggiornamento di prima si fa quando quello finisce, con l'avvio
#          normale nel frattempo. Prima il controller restava fermo a meta'
#          avvio, senza firewall ne' watchdog (#811).
#   1.9.8  config.yml di HABApp scritto dal vecchio HABApp (client_id, topic
#          MQTT con la QoS vuota): HABApp 26 lo rifiuta e resta in riavvio
#          continuo, la 25.12 lo convertiva da sola in memoria. Lo converte il
#          controller, nel provisioning e all'avvio, con una copia .bak (#828).
#   1.9.9  Codice del controller invariato. A bordo il codice HABApp 26.10.1
#          (#977, #978), che il controller installa all'avvio dove gira il
#          26.10.0, anche senza la release 2026.12.01: con le valvole di zona
#          on/off la caldaia non resta piu' accesa con le valvole chiuse, e una
#          zona in antigelo ne esce. Template arfea.yml con Z-Wave JS UI 11.27.1
#          e Zigbee2MQTT 2.14.4 per le installazioni nuove (#981, #982).
#          pulizia-post-migrazione.sh: --nativo porta l'utente openhab
#          dell'host a 9001:9001 (#869; non tocca --dopo-aggiornamento).
#   1.9.10 start, restart e recreate rifiutano un servizio spento in arfea.yml
#          (409: si accende con /enable). Prima creavano un container che la
#          Web UI non mostrava, e zigbee2mqtt partito senza chiavetta restava
#          in riavvio continuo senza un errore in vista (#1131). start e
#          recreate dicono quali porte mancano sull'host; lo stato del servizio
#          dice riavvii, porte assenti e porte collegate dopo la creazione del
#          container, che servono un recreate (#388); un PUT dei device ricrea
#          anche un container fermo o in riavvio. Web UI, card Servizi: avvia,
#          riavvia, ricrea, accendi, spegni e ultime righe del log, con 20
#          secondi di controllo dopo un avvio; si vedono anche i container dei
#          servizi spenti (#1132). GET /api/services/{n}/logs, solo con la
#          chiave completa. Template di zigbee2mqtt con baudrate 115200 e
#          rtscts false scritti (#1133).
#   1.9.11 Giro di recupero ogni 5 minuti: un servizio acceso il cui avvio e'
#          fallito (HABApp che aspettava un OpenHAB lento) si riprova, uno
#          fermato a mano no (#267); ogni 30 minuti il token di HABApp si prova
#          su OpenHAB, e se lo rifiuta due volte se ne conia uno nuovo, che va in
#          config.yml al posto del vecchio, e HABApp si ricrea (#285).
#          Controllo di OpenHAB bloccato: un giro che non vede tutto (REST lenta,
#          token rifiutato) non azzera piu' i 9 minuti, e il numero di thing non
#          conta: su un impianto il riavvio era arrivato dopo due ore (#376).
#          OpenHAB partito senza le sue feature (bootDone senza openhab-distro
#          nello state.json di Karaf): niente riavvio inutile, avviso nella Web
#          UI e pulsante che svuota cache e tmp (#607). Kar degli addon: la
#          versione si rilegge a fine attesa, e una recreate di openhab fa
#          ripartire l'attesa (#402). ttyAML1 delle C4 con Armbian: avviso
#          quando manca o sparira' col prossimo kernel, GET /api/system/ttyaml1
#          (#539). A bordo il codice HABApp 26.10.3 (#303, #515, #518, #829);
#          sulle nuove installazioni (template) HABApp 26.11.0 (#1149).
#          pulizia-post-migrazione.sh: --nativo toglie anche le righe del cron
#          che usano il nativo e gli avanzi di frontail, riquadro della UI
#          compreso, e segnala la posta in coda di exim4 (#846, #608). Il
#          rilievo di sicurezza-host.sh guarda inode, exim4, dpkg a meta', cron
#          e frontail (#845). Nelle cartelle che scrivono i container (config.yml
#          e params di HABApp, cache e tmp di OpenHAB) il controller non segue
#          piu' i link: un link messo dal container gli faceva scrivere o
#          cambiare di proprietario un file dell'host (#1148).
#   1.9.12 Una wifi accesa, con un IPv4, che NetworkManager non gestisce
#          (systemd-networkd di netplan, create_ap) il controller non la tocca
#          piu': niente access point di emergenza, niente collegamento dalla Web
#          UI. Su un impianto con la wifi di netplan e senza cavo il watchdog la
#          credeva giu' e provava l'access point ogni 10 secondi: NetworkManager
#          e' arrivato a 968 MB in un mese. Un access point che non parte si
#          riprova dopo retry_seconds (#1177). A bordo il codice HABApp 26.10.4:
#          l'evento del valore di default scritto all'avvio non arriva piu' a
#          chi l'ha scritto (#1155). Sulle nuove installazioni (template)
#          OpenHAB 5.2.5 e HABApp 26.12.0 (#1160, #1182).
#   1.9.13 Aggiornamento di versione: prima ripartono OpenHAB e gli altri
#          servizi, poi si installa il codice HABApp e per ultimo riparte
#          HABApp. Il token di HABApp si conia solo se HABApp e' acceso, e
#          aspettando OpenHAB fino a 15 minuti. Prima il codice si installava
#          con OpenHAB appena riavviato dal backup: la console non rispondeva e
#          l'aggiornamento si fermava tutto, anche dove HABApp era spento. Se il
#          codice non va, l'aggiornamento finisce parziale; se un servizio non
#          riparte, quelli gia' ripartiti non tornano alla versione di prima
#          (OpenHAB ha gia' aggiornato l'userdata), e si ricrea solo chi e'
#          stato toccato (#1184). Card «Software installato» nella sezione
#          Aggiornamenti e GET /api/system/versions: versione di ogni servizio
#          dall'etichetta dell'immagine in uso, codice HABApp, controller,
#          sistema operativo, modello, kernel e Docker (#1186). Il backup mette
#          in pausa i servizi invece di fermarli e ricrearli: il fermo dura
#          quanto l'archivio e OpenHAB non riparte da capo, nemmeno nel backup
#          di un aggiornamento che non lo cambia. Una pausa rimasta da un backup
#          interrotto si toglie all'avvio del controller (#1185).
#   1.9.14 Aggiornamento di versione: una release puo' dichiarare servizi legati
#          (requires). Con OpenHAB 5.3 si aggiorna sempre anche HABApp, se e'
#          acceso, pure quando nel widget o nella Web UI lo si lascia fuori: fino
#          alla 26.12.0 HABApp non conosce lo stato AUTHORIZATION_PENDING dei
#          thing, non si collega piu' a OpenHAB e la termoregolazione si ferma.
#          Nella Web UI la casella resta accesa e ferma, e il messaggio finale lo
#          dice (#1328). Sulle nuove installazioni (template) OpenHAB 5.3.0 e
#          HABApp 26.12.1 (#1327). Il backup con la pausa dei servizi (#1185, scritto
#          sopra nella 1.9.13) arriva agli impianti solo ora: il pacchetto 1.9.13
#          pubblicato era stato costruito prima di quella modifica.
#   1.9.15 Sulla centralina gli script stanno in scripts/, come in ogni altro
#          progetto (guardiano, rete a NetworkManager, pulizia del disco), e il
#          manuale in docs/. In script/ resta una copia per chi usa ancora il
#          nome vecchio. NEW scripts/update.sh: chiede al controller di
#          aggiornarsi e aspetta la fine (#1330).
#   1.9.16 NEW app/wifi_guard.py: la scheda wifi che collega la centralina al
#          router si ripristina da sola, chiunque la gestisca. Una chiavetta si
#          era ricollegata al router senza piu' ricevere un indirizzo, e la
#          centralina e' rimasta fuori rete finche' non le hanno tolto la
#          corrente (#1347). Ora: si rifa' il collegamento, poi si fa ripartire la
#          scheda USB, poi si riprova sempre piu' di rado (storico in
#          /api/system/repairs). Il mestiere della scheda (client, access point per
#          altri dispositivi, libera) si legge dalla configurazione: prima un wifi
#          di netplan che perdeva l'indirizzo sembrava libero. L'access point di
#          emergenza non parte mai col cavo LAN collegato, ne' dove la scheda fa
#          gia' da access point per altri dispositivi. Il passaggio a NetworkManager
#          (arfea-network-nm.sh) porta anche il wifi di netplan, e su Ubuntu 24.04
#          non cancella piu' i profili appena creati (#1352).
#   1.9.17 Pulizia del disco anche a fine aggiornamento del controller: la lancia
#          il controller nuovo al suo primo avvio, come fa gia' dopo un
#          aggiornamento di versione (1.8.27), ma tenendo la cache di build
#          ancora valida (--tieni-cache). La pulizia guarda di nuovo che non sia
#          partito un aggiornamento prima di togliere le immagini (#1363).
#   1.9.18 Ripristino del wifi di netplan, provato su una chiavetta vera (#1364):
#          prima di rifare il collegamento la scheda si toglie a NetworkManager
#          (il profilo dell'access point di emergenza gliela dava, e il servizio
#          di netplan trovava il posto occupato), si spegne 802.11w se la scheda
#          non lo sa fare, si controlla che il servizio resti acceso; un servizio
#          fermo si riavvia dopo 3 minuti invece di 15. arfea-network-nm.sh:
#          passaggio e ritorno indietro con la stessa cura.
#   1.9.19 A bordo il codice HABApp 26.10.5: prima di scrivere un valore di fabbrica
#          chiede a OpenHAB quello salvato, e le regole aspettano che mapdb sia
#          partito. Al primo avvio della 5.3.0 HABApp arrivava prima e cancellava
#          programmi e limiti dei termostati (#1366). Il manuale a tempo non ferma
#          piu' il termostato con HABApp dalla 26.11 (#1368). L'ultima fascia data
#          dal widget non si riesegue piu' da sola (#1371). Nelle installazioni
#          nuove il widget del termostato apre «Aggiungi schedule» (#1367).
#   1.9.20 Template delle installazioni nuove: mosquitto 2.1.4-alpine, node-red
#          5.0.12-24-minimal e zwave-js-ui 11.29.0, come la release 2026.12.09.
#          Mosquitto e Node-RED correggono falle di sicurezza (#1376).
VERSION = "1.9.20"

# -- Globals initialised at startup -----------------------------------------

config_manager: ConfigManager
docker_manager: DockerManager
backup_manager: BackupManager
release_manager: ReleaseManager
habapp_manager: HABAppManager
host_network: HostNetworkManager
lan_guard: LanGuard
# Scadenza dei certificati della VPN (Redmine #782): si legge una volta al giorno.
vpn_cert_watch = VpnCertWatch()

HOST_PROC = "/host/proc"

# Network interfaces to check (same as system_operations.sh)
LAN_INTERFACES = ["eth0", "end0", "enp2s0", "enp3s0", "wlan0"]
VPN_INTERFACES = ["tun0", "wg0"]


# ---------------------------------------------------------------------------
# Lifespan
# ---------------------------------------------------------------------------

# Backup di arfea.yml tenuto FUORI dalla cartella config/, così sopravvive
# anche a uno svuotamento di config/ (update interrotto, codice vecchio, ecc.).
_CONFIG_BACKUP = Path("/opt/docker_store/arfea-controller/.arfea.yml.bak")


def _backup_config(config_path: str) -> None:
    """Salva una copia di arfea.yml fuori da config/ dopo un load riuscito."""
    try:
        src = Path(config_path)
        if src.exists():
            _CONFIG_BACKUP.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, _CONFIG_BACKUP)
    except Exception as exc:  # best-effort, non deve mai bloccare lo startup
        logger.warning("Backup arfea.yml fallito: %s", exc)


def _restore_config_if_missing(config_path: str) -> None:
    """Se arfea.yml manca ma esiste il backup off-config, lo ripristina."""
    try:
        dst = Path(config_path)
        if not dst.exists() and _CONFIG_BACKUP.exists():
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(_CONFIG_BACKUP, dst)
            logger.warning("arfea.yml mancante: ripristinato dal backup automatico %s", _CONFIG_BACKUP)
    except Exception as exc:
        logger.error("Ripristino arfea.yml fallito: %s", exc)


@asynccontextmanager
async def lifespan(app: FastAPI):
    global config_manager, docker_manager, backup_manager, release_manager, habapp_manager, host_network, lan_guard

    config_path = os.environ.get("CONFIG_PATH", "/data/arfea.yml")

    # Auto-guarigione config: se arfea.yml è sparito (es. update interrotto),
    # lo ripristiniamo dal backup tenuto FUORI da config/ (sopravvive a uno
    # svuotamento della cartella config). Vedi _backup_config() dopo il load.
    _restore_config_if_missing(config_path)

    config_manager = ConfigManager(config_path)
    config_manager.load()

    # Auto-migrazione schema: centraline aggiornate da versioni precedenti non
    # hanno releases_url (arfea.yml è protetto dall'OTA), e update_url non deve
    # mai restare vuoto (Redmine #192). Vedi ConfigManager.ensure_release_schema.
    config_manager.ensure_release_schema()

    # Chiavi API (Redmine #765, #766): dal 1.9.0 servono a ogni connessione, e
    # una chiave vuota o col segnaposto non deve lasciare fuori tutti.
    config_manager.ensure_api_keys()

    # Aggiorna il backup off-config dopo un load riuscito
    _backup_config(config_path)

    docker_manager = DockerManager(config_manager)
    backup_manager = BackupManager(config_manager.config.backup, docker_manager)
    habapp_manager = HABAppManager(config_manager, docker_manager)
    release_manager = ReleaseManager(config_manager, docker_manager, backup_manager, habapp_manager)
    host_network = HostNetworkManager(config_manager)
    lan_guard = LanGuard(config_manager, docker_manager)

    # Servizi rimasti in pausa da un backup interrotto (controller riavviato a
    # meta'): li congela solo il backup, e senza questo restavano fermi, o la
    # start_all_enabled li cancellava e ricreava (Redmine #1185). Prima di tutto
    # il resto, anche dell'aggiornamento all'avvio, che salta l'avvio dei servizi.
    try:
        for name in docker_manager.unpause():
            heal.record(config_manager, name, "ripreso dalla pausa di un backup interrotto")
    except Exception as exc:
        logger.warning("Servizi in pausa non ripresi all'avvio: %s", exc)

    # Esito dell'eventuale aggiornamento avviato dal controller precedente
    _load_update_status()
    just_updated = _startup_ota_housekeeping()

    # Check for updates at startup (before starting services)
    if _check_startup_update():
        logger.info("Aggiornamento in corso, il controller si riavvierà...")
        yield
        return

    # File del controller rotti (interruzione di corrente durante un
    # aggiornamento, Redmine #355): si reinstallano dal tarball della stessa
    # versione, prima che servano (templates/, codice HABApp).
    _repair_install()

    # Broker con i retained su disco anche sugli impianti nati prima (Redmine
    # #275): la start qui sotto non ricrea un mosquitto gia' esistente.
    docker_manager.ensure_mosquitto_persistence()

    # Script di avvio di OpenHAB di root prima che OpenHAB riparta (Redmine #773).
    try:
        if _secure_cont_init():
            heal.record(config_manager, "openhab", "cont-init.d riportata a root: "
                        "l'utente openhab non puo' piu' riscrivere gli script di avvio")
    except Exception as exc:
        logger.warning("cont-init.d non sistemata: %s", exc)

    # Config dei servizi rotte dalle migrazioni (Redmine #335): prima dell'avvio,
    # cosi' un container che manca nasce gia' con la config giusta.
    try:
        heal.repair_configs(config_manager, docker_manager)
    except Exception as exc:
        logger.warning("Riparazioni delle config fallite: %s", exc)

    # Interfacce dei servizi accessori solo dalla VPN (Redmine #769): le regole
    # si scrivono prima di avviare i servizi, cosi' le porte non restano aperte
    # alla LAN nemmeno per un attimo.
    try:
        lan_guard.apply("avvio del controller")
    except Exception as exc:
        logger.warning("Interfacce solo VPN: regole non applicate all'avvio: %s", exc)

    logger.info("Starting all enabled services...")
    results = docker_manager.start_all_enabled()
    for r in results:
        if not r.success:
            logger.warning("Startup issue: %s", r.message)

    # Addon OpenHAB per l'uso offline. Serve anche qui e non solo alla creazione
    # del container: su un impianto gia' in piedi il container c'e' gia' (la
    # start_all_enabled qui sopra non lo ricrea), quindi questo e' l'unico momento
    # in cui un controller appena aggiornato — o una centralina installata senza
    # linea — puo' accorgersi che il pacchetto manca e riprovare.
    ok, msg = addons_kar_manager(config_manager).ensure()
    logger.info("Addon OpenHAB: %s", msg)
    # ...e poi ogni ora, se il kar della versione in uso manca (download fallito).
    addons_kar_manager(config_manager).start_watch()

    # Lavori di avvio che parlano con OpenHAB: in un thread per non ritardare lo
    # startup, ma in sequenza fra loro — aprono entrambi la console Karaf, che
    # non va usata da due parti insieme.
    threading.Thread(target=_startup_background, daemon=True).start()

    # Controlli su OpenHAB ogni 5 minuti: indirizzo primario, ffmpeg per
    # ipcamera, OpenHAB bloccato dopo il pacchetto addon (Redmine #335), tag
    # della vecchia aasystem/arfea.py sui gruppi aggregatori (#519).
    global _openhab_watch
    _openhab_watch = heal.OpenHABWatch(config_manager, docker_manager, _oh_rest_auth, _oh_rest_ready,
                                       _maintenance_busy, habapp_manager.legacy_arfea_rule_active)
    _openhab_watch.start()

    # Servizi accesi il cui avvio e' fallito, e token di HABApp che OpenHAB non
    # conosce: si riprovano in background (Redmine #267, #285).
    threading.Thread(target=_recovery_loop, name="recupero", daemon=True).start()

    # Rete: password dell'AP al primo avvio e watchdog wifi/access point. Il
    # watchdog parte anche se NetworkManager non c'e' (lo segnala nello stato):
    # cosi' basta lanciare arfea-network-nm.sh, senza riavviare il controller.
    try:
        host_network.ensure_ap_password()
    except Exception as exc:
        logger.warning("Password access point non generata: %s", exc)
    host_network.start()

    # Regole delle interfacce controllate ogni minuto (Docker, ufw o un reload
    # del firewall le possono togliere) e scadenza dei certificati VPN (#782).
    lan_guard.start()
    vpn_cert_watch.start()

    # Primo avvio dopo un aggiornamento del controller: pulizia del disco
    # sull'host (Redmine #1363). Lo script aspetta che il guardiano abbia finito.
    # Se un'altra versione aspetta di essere installata, la pulizia la fa lei.
    if just_updated and not _update_in_progress:
        release_manager.launch_cleanup(keep_build_cache=True)

    logger.info("ARFEA Controller ready")
    yield


def _startup_background() -> None:
    try:
        _fix_openhab_conf_owner()
    except Exception as exc:
        logger.warning("Controllo owner di openhab/conf fallito: %s", exc)
    # ttyAML1 delle C4 con Armbian (Redmine #539): si avvisa, /boot non si tocca.
    try:
        st = ttyaml1.check(config_manager)
        if st.get("level"):
            logger.warning("ttyAML1: %s", st["message"])
    except Exception as exc:
        logger.warning("Controllo di ttyAML1 fallito: %s", exc)
    _ensure_openhab_key_file()
    _maybe_import_ui()
    _heal_habapp()
    # config.yml di HABApp e le sue copie col token in chiaro: 0600 (Redmine #774).
    try:
        habapp_manager.secure_config_files()
    except Exception as exc:
        logger.warning("HABApp: permessi di config.yml non sistemati: %s", exc)
    # Token admin coniati in passato e non piu' usati (Redmine #774).
    try:
        _revoke_old_oh_tokens()
    except Exception as exc:
        logger.warning("Revoca dei token vecchi di OpenHAB fallita: %s", exc)
    _semantic_cards_loop()


def _heal_habapp() -> None:
    """Ripara un HABApp rimasto senza token.

    Il provisioning gira solo alla creazione del container. Se in quel momento
    non riesce — OpenHAB ancora in avvio, utente admin non ancora creato,
    sorgenti non ancora arrivati con l'OTA — il config.yml non viene scritto,
    HABApp se ne genera uno suo che punta a localhost:8080 e da li' in poi non
    parla con nessuno. E nessuno riprova mai, perche' il container ormai esiste
    e le partenze successive saltano il provisioning: il guasto, transitorio,
    diventa permanente. L'avvio del controller e' il momento buono per
    accorgersene, ed e' anche cio' che rende l'ordine di accensione irrilevante.
    """
    svc = config_manager.config.services.get("habapp")
    if svc is None or not svc.enabled:
        return

    # config.yml del vecchio HABApp, che HABApp 26 rifiuta: resta in riavvio
    # continuo (Redmine #828). Non serve OpenHAB, quindi prima dell'attesa.
    format_fixed = ""
    try:
        format_fixed = habapp_manager.upgrade_config_format()
        if format_fixed:
            heal.record(config_manager, "habapp", format_fixed)
    except OSError as exc:
        logger.warning("HABApp: formato di config.yml non aggiornato: %s", exc)

    # url di OpenHAB che dal container non risponde (Redmine #330): la prova
    # dall'interno del container vuole OpenHAB su.
    url_fixed = ""
    try:
        deadline = time.monotonic() + 600
        while time.monotonic() < deadline and not _oh_rest_ready():
            time.sleep(15)
        url_fixed = habapp_manager.fix_openhab_url(_oh_rest_ready())
        if url_fixed:
            heal.record(config_manager, "habapp", f"url di OpenHAB {url_fixed}")
        if config_manager.resolve_effective_enabled().get("mosquitto"):
            mqtt_fixed = habapp_manager.fix_mqtt_host()
            if mqtt_fixed:
                heal.record(config_manager, "habapp", f"broker MQTT {mqtt_fixed}")
                url_fixed = url_fixed or mqtt_fixed
    except Exception as exc:
        logger.warning("HABApp: controllo dell'url di OpenHAB fallito: %s", exc)

    # Regole superate rimaste a bordo (aasystem/time.py, Redmine #241;
    # aasystem/arfea.py, #519): vanno tolte anche quando il codice e' gia'
    # allineato e il provisioning non riparte.
    try:
        for rel in habapp_manager.remove_obsolete_rules():
            heal.record(config_manager, "habapp", f"regola superata rules/{rel} messa da parte "
                        f"(diventa {Path(rel).name}.obsoleto)")
    except OSError as exc:
        logger.warning("HABApp: regole superate non rimosse: %s", exc)

    # Due guasti diversi, stessa cura (provision + recreate):
    #  - manca il token: HABApp e' vivo ma non parla con OpenHAB;
    #  - a bordo c'e' codice piu' nuovo di quello deployato: succede ad ogni OTA
    #    del controller, che porta i sorgenti HABApp come pavimento ma non li
    #    installa. Senza questo, l'impianto continuava a girare con le regole
    #    vecchie mentre la release risultava gia' installata.
    if habapp_manager.needs_config():
        motivo = "e' senza token di accesso a OpenHAB"
    elif habapp_manager.needs_deploy():
        motivo = (f"gira con il codice {habapp_manager.deployed_version()} "
                  f"mentre a bordo c'e' il {habapp_manager.source_version()}")
    elif url_fixed:
        res = docker_manager.recreate_service("habapp")
        logger.info("HABApp: url di OpenHAB corretto, %s", res.message)
        return
    elif format_fixed:
        # Il file e' montato: basta ripartire, anche dal riavvio continuo.
        res = docker_manager.restart_service("habapp")
        logger.info("HABApp: config.yml aggiornato, %s", res.message)
        return
    else:
        return

    logger.warning("HABApp %s: riprovo il provisioning", motivo)
    ok, msg = habapp_manager.provision()
    if not ok:
        logger.warning("HABApp: riparazione non riuscita: %s", msg)
        return

    # config.yml e regole li legge solo all'avvio: senza ricreare resterebbe
    # con quelli gia' in memoria.
    logger.info("HABApp: config riparata, ricreo il container")
    res = docker_manager.recreate_service("habapp")
    logger.info("HABApp: %s", res.message)


# Giro di recupero: ogni 5 minuti i servizi il cui avvio e' fallito, ogni 30 il
# token di HABApp. Il primo giro aspetta: all'avvio ci pensano gia'
# start_all_enabled e _heal_habapp.
_RECOVERY_INTERVAL = 300
_HABAPP_TOKEN_INTERVAL = 1800
# Al massimo un token nuovo per HABApp ogni 6 ore: se OpenHAB perde anche
# quello (disco ancora pieno), non si conia un token a ogni giro.
_HABAPP_TOKEN_GAP = 6 * 3600
_habapp_token_fixed_at = 0.0


def _recovery_loop() -> None:
    time.sleep(_RECOVERY_INTERVAL)
    last_token_check = 0.0
    while True:
        try:
            _retry_failed_starts()
        except Exception as exc:
            logger.warning("Recupero dei servizi fallito: %s", exc)
        if time.monotonic() - last_token_check >= _HABAPP_TOKEN_INTERVAL:
            last_token_check = time.monotonic()
            try:
                _check_habapp_token()
            except Exception as exc:
                logger.warning("HABApp: controllo del token fallito: %s", exc)
        time.sleep(_RECOVERY_INTERVAL)


def _retry_failed_starts() -> None:
    """Riprova i servizi accesi il cui avvio e' fallito (Redmine #267).

    Al primo avvio dopo una migrazione OpenHAB ci ha messo piu' dei 180 s che
    HABApp aspetta, e HABApp e' rimasto fermo finche' qualcuno non ha toccato
    la Web UI. Si riprovano solo i servizi che il controller ha provato ad
    avviare senza riuscirci: uno fermato a mano, o spento, non riparte.
    """
    failed = dict(docker_manager.failed_starts)
    if not failed or _maintenance_busy():
        return
    enabled = config_manager.resolve_effective_enabled()
    for name in failed:
        if not enabled.get(name):
            docker_manager.failed_starts.pop(name, None)
    for name in config_manager.get_startup_order():
        if name not in docker_manager.failed_starts:
            continue
        status = docker_manager.get_service_status(name)
        if status.state == ContainerState.RUNNING:
            docker_manager.failed_starts.pop(name, None)
            continue
        res = docker_manager.create_and_start(name)
        if res.success:
            heal.record(config_manager, name, f"avviato al nuovo tentativo (prima: {failed[name]})")
        else:
            logger.info("Recupero: '%s' ancora non avviato: %s", name, res.message)


def _check_habapp_token() -> None:
    """HABApp con un token che OpenHAB non conosce (Redmine #285).

    Su un impianto il token e' stato coniato col disco pieno: OpenHAB non l'ha
    salvato, e da li' ha risposto «Unknown API token» a ogni richiesta di
    HABApp (termoregolazione ferma). _heal_habapp ripara solo il config.yml
    senza token. Qui si prova il token: due 401 a un minuto di distanza, con la
    REST su, e si conia un token nuovo, che va in config.yml al posto del
    vecchio; poi HABApp si ricrea, perche' legge config.yml solo all'avvio.
    """
    global _habapp_token_fixed_at
    if _maintenance_busy() or not config_manager.resolve_effective_enabled().get("habapp"):
        return
    token = habapp_manager.current_token()
    if not token:
        return
    for attempt in range(2):
        if attempt:
            time.sleep(60)
        if not _oh_rest_ready():
            return
        code, _ = _oh_rest("GET", "/rest/auth/apitokens", token)
        if code != "401":
            return
    if time.time() - _habapp_token_fixed_at < _HABAPP_TOKEN_GAP:
        logger.warning("HABApp: OpenHAB rifiuta anche il token coniato da poco: "
                       "non ne conio un altro, va guardato a mano (spazio su disco?)")
        return
    _habapp_token_fixed_at = time.time()
    ok, msg = habapp_manager.replace_token()
    if not ok:
        logger.warning("HABApp: OpenHAB rifiuta il token, non sostituito: %s", msg)
        return
    heal.record(config_manager, "habapp", "token che OpenHAB non conosce: sostituito con uno nuovo")
    res = docker_manager.recreate_service("habapp")
    logger.info("HABApp: token sostituito, %s", res.message)


api_key_header = APIKeyHeader(name="X-API-Key", auto_error=False)

STATIC_DIR = Path(__file__).parent / "static"

# Private IP ranges (RFC1918 + loopback + Docker bridge)
import ipaddress

_PRIVATE_NETWORKS = [
    ipaddress.ip_network("127.0.0.0/8"),
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("11.0.0.0/8"),       # VPN ARFEA
    ipaddress.ip_network("172.16.0.0/12"),
    ipaddress.ip_network("192.168.0.0/16"),
    ipaddress.ip_network("::1/128"),
]


def _is_private_ip(ip_str: str) -> bool:
    try:
        addr = ipaddress.ip_address(ip_str)
        return any(addr in net for net in _PRIVATE_NETWORKS)
    except ValueError:
        return False


app = FastAPI(title="ARFEA Controller", version=VERSION, lifespan=lifespan)


@app.get("/", include_in_schema=False)
def serve_ui(request: Request):
    client_ip = request.client.host if request.client else ""
    if not _is_private_ip(client_ip):
        raise HTTPException(403, "Access denied: LAN only")
    return FileResponse(STATIC_DIR / "index.html")


# ---------------------------------------------------------------------------
# Security: API Key + LAN restriction
# ---------------------------------------------------------------------------

# Le sole rotte che la chiave di OpenHAB apre: quelle che chiamano le regole di
# skeleton-openhab/conf/automation/js/arfea_controller.js (Redmine #766). Si
# confronta la rotta che FastAPI ha riconosciuto, non l'URL: un nome di servizio
# come "openhab/recreate?" porta alla rotta di recreate, che qui non c'e'.
# Chi prende OpenHAB puo' fare quello che fa il widget (riavvio, VPN, ultimo
# backup, aggiornamenti certificati, servizi), non cambiare arfea.yml, device,
# rete o WebDAV.
_OPENHAB_ROUTES = frozenset({
    ("GET", "/api/services"),
    ("GET", "/api/services/{name}"),
    ("POST", "/api/services/{name}/start"),
    ("POST", "/api/services/{name}/restart"),
    ("PUT", "/api/services/{name}/enable"),
    ("PUT", "/api/services/{name}/disable"),
    ("GET", "/api/system/info"),
    ("GET", "/api/system/network"),
    ("GET", "/api/system/vpn"),
    ("POST", "/api/system/vpn/start"),
    ("POST", "/api/system/vpn/stop"),
    ("POST", "/api/system/reboot"),
    ("POST", "/api/system/update"),
    ("GET", "/api/system/releases/check"),
    ("GET", "/api/system/releases/status"),
    ("POST", "/api/system/releases/apply"),
    ("POST", "/api/system/releases/decision"),
    ("GET", "/api/backup/status"),
    ("GET", "/api/backup/list"),
    ("POST", "/api/backup/run"),
    ("POST", "/api/backup/restore"),
    ("GET", "/api/linphone/status"),
    ("POST", "/api/linphone/call"),
})


def _key_matches(given: str, expected: str) -> bool:
    """Confronto a tempo costante; una chiave vuota non combacia mai."""
    if not given or not expected:
        return False
    return hmac.compare_digest(given.encode(), expected.encode())


async def verify_api_key(request: Request, api_key: str = Depends(api_key_header)):
    """Controllo d'accesso (Redmine #765, #766):
    - la chiave serve a OGNI connessione: niente sorgenti fidate, ne' localhost,
      ne' reti docker, ne' VPN. Prima chi arrivava da 172.16/12 entrava senza
      chiave, e via IPv6 docker-proxy faceva arrivare da li' tutta la LAN;
    - ``api_key`` apre tutta l'API, ``openhab_api_key`` solo _OPENHAB_ROUTES;
    - gli IP pubblici restano bloccati anche con la chiave giusta.
    """
    client_ip = request.client.host if request.client else ""
    if not _is_private_ip(client_ip):
        raise HTTPException(403, "Access denied: LAN only")

    ctrl = config_manager.config.controller
    if _key_matches(api_key or "", ctrl.api_key):
        request.state.key_scope = "full"
        return
    if _key_matches(api_key or "", ctrl.openhab_api_key):
        route = request.scope.get("route")
        if (request.method, getattr(route, "path", "")) in _OPENHAB_ROUTES:
            # Le rotte che con la chiave di OpenHAB fanno meno (linphone: solo i
            # numeri configurati) lo leggono da qui.
            request.state.key_scope = "openhab"
            return
        raise HTTPException(403, "La chiave di OpenHAB vale solo per le azioni del widget")
    # Un attimo di attesa rende lenti i tentativi a ripetizione.
    await asyncio.sleep(0.5)
    raise HTTPException(401, "Invalid or missing API key")


# ---------------------------------------------------------------------------
# Health (senza chiave: la usano l'healthcheck di Docker e il guardiano)
# ---------------------------------------------------------------------------

@app.get("/api/health")
def health():
    """Solo «sono vivo»: e' l'unica rotta senza chiave, e non dice altro."""
    return {"status": "ok"}


# ---------------------------------------------------------------------------
# Services
# ---------------------------------------------------------------------------

@app.get("/api/services", response_model=list[ServiceStatus], dependencies=[Depends(verify_api_key)])
def list_services():
    return docker_manager.get_all_statuses()


@app.get("/api/services/{name}", response_model=ServiceStatus, dependencies=[Depends(verify_api_key)])
def get_service(name: str):
    try:
        return docker_manager.get_service_status(name)
    except KeyError:
        raise HTTPException(404, f"Service '{name}' not found")


def _require_switched_on(name: str) -> None:
    """start, restart e recreate valgono solo per un servizio acceso (#1131).

    Non accendono niente: su un servizio con enabled: false creavano un
    container che il controller non considera suo. La Web UI non lo mostrava
    (elenca i servizi accesi o in esecuzione) e zigbee2mqtt, partito senza
    chiavetta, e' rimasto in riavvio continuo senza che si vedesse nulla. Si
    accende con PUT /enable, che scrive arfea.yml e avvia anche le dipendenze."""
    svc = config_manager.config.services.get(name)
    if svc is None:
        raise HTTPException(404, f"Service '{name}' not found")
    if not (svc.core or config_manager.resolve_effective_enabled().get(name)):
        raise HTTPException(
            409,
            f"'{name}' è spento in arfea.yml: accendilo prima (PUT /api/services/{name}/enable, "
            "o «Accendi» nella Web UI). start, restart e recreate non accendono un servizio.",
        )


@app.post("/api/services/{name}/start", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def start_service(name: str):
    _require_switched_on(name)
    return docker_manager.create_and_start(name)


@app.post("/api/services/{name}/restart", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def restart_service(name: str):
    _require_switched_on(name)
    return docker_manager.restart_service(name)


@app.post("/api/services/{name}/recreate", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def recreate_service(name: str):
    """Stop+remove+create-and-start: applica eventuali modifiche di arfea.yml
    e le porte collegate dopo la creazione del container."""
    _require_switched_on(name)
    return docker_manager.recreate(name)


@app.get("/api/services/{name}/logs", dependencies=[Depends(verify_api_key)])
def get_service_logs(name: str, lines: int = 80):
    """Ultime righe del log del container (Redmine #1132), per capire dalla
    Web UI perche' un servizio non parte, senza ssh. Solo con la chiave
    completa: la chiave di OpenHAB non lo apre."""
    if name not in config_manager.config.services:
        raise HTTPException(404, f"Service '{name}' not found")
    out = docker_manager.service_logs(name, max(1, min(lines, 500)))
    if out is None:
        raise HTTPException(404, f"'{name}' non ha un container")
    return {"name": name, "lines": out}


@app.get("/api/services/{name}/devices", dependencies=[Depends(verify_api_key)])
def get_service_devices(name: str):
    """Ritorna i mapping device (porte seriali) configurati per il servizio."""
    svc = config_manager.config.services.get(name)
    if svc is None:
        raise HTTPException(404, f"Service '{name}' not found")
    return {"name": name, "devices": svc.devices}


@app.put("/api/services/{name}/devices", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def set_service_devices(name: str, body: ServiceDevicesUpdate):
    """Aggiorna i device del servizio in arfea.yml e lo ricrea per applicarli.

    Sostituisce la pre-configurazione nel template: le porte seriali si
    gestiscono da qui. Il servizio va RICREATO (non solo riavviato) perché i
    device sono fissati alla creazione del container."""
    if name not in config_manager.config.services:
        raise HTTPException(404, f"Service '{name}' not found")
    try:
        saved = config_manager.set_service_devices(name, body.devices)
    except KeyError:
        raise HTTPException(404, f"Service '{name}' not found")
    except ValueError as exc:
        raise HTTPException(400, str(exc))

    # Si ricrea anche un container fermo o in riavvio continuo: e' il caso
    # tipico di una porta sbagliata, e prima i device nuovi restavano fuori
    # finche' non si chiamava /recreate a mano (#1131). Un servizio spento no.
    status = docker_manager.get_service_status(name)
    if status.state.value != "not_created" and status.effectively_enabled:
        res = docker_manager.recreate(name)
        return OperationResponse(
            success=res.success,
            message=f"Device salvati ({len(saved)}); '{name}': {res.message}",
            details={"devices": saved, **(res.details or {})},
        )
    return OperationResponse(
        success=True,
        message=f"Device salvati ({len(saved)}); si applicheranno all'avvio di '{name}'",
        details={"devices": saved},
    )


# ---------------------------------------------------------------------------
# Interfacce dei servizi accessori solo dalla VPN (Redmine #769, lan_guard.py)
# Tutte con la chiave completa: la chiave di OpenHAB non le apre.
# ---------------------------------------------------------------------------

@app.get("/api/system/lan-guard", dependencies=[Depends(verify_api_key)])
def get_lan_guard():
    """Stato delle regole, servizio per servizio (aperto in LAN o solo VPN), e
    mosquitto: aperto in LAN, senza password, client LAN visti nelle 24 ore."""
    return {**lan_guard.snapshot(), "mqtt": lan_guard.mqtt_exposure()}


@app.put("/api/services/{name}/lan-access", response_model=OperationResponse,
         dependencies=[Depends(verify_api_key)])
def set_service_lan_access(name: str, body: ServiceLanAccessUpdate):
    """Eccezione per servizio in arfea.yml: true aperto in LAN, false solo VPN,
    null il default. Vale subito, senza ricreare il container."""
    try:
        value = config_manager.set_service_lan_access(name, body.lan_access)
    except KeyError:
        raise HTTPException(404, f"Service '{name}' not found")
    ok = lan_guard.apply(f"lan_access di {name}")
    what = {True: "aperto in LAN", False: "solo VPN", None: "come da default"}[value]
    return OperationResponse(success=ok, message=f"'{name}': {what}"
                             + ("" if ok else f" (regole non applicate: {lan_guard.status.get('error')})"))


@app.post("/api/services/{name}/lan-open", response_model=OperationResponse,
          dependencies=[Depends(verify_api_key)])
def open_service_lan(name: str, body: ServiceLanOpen):
    """Apre in LAN l'interfaccia di un servizio per un tempo limitato (es. un
    tecnico sul posto senza VPN). Scade da sola."""
    try:
        until = lan_guard.open_temporarily(name, body.minutes)
    except KeyError:
        raise HTTPException(404, f"Service '{name}' not found")
    when = time.strftime("%H:%M", time.localtime(until))
    ok = not lan_guard.status.get("error")
    return OperationResponse(success=ok, message=f"'{name}' aperto in LAN fino alle {when}",
                             details={"open_until": until})


@app.post("/api/services/{name}/lan-close", response_model=OperationResponse,
          dependencies=[Depends(verify_api_key)])
def close_service_lan(name: str):
    """Chiude subito un'apertura temporanea in LAN."""
    if name not in config_manager.config.services:
        raise HTTPException(404, f"Service '{name}' not found")
    lan_guard.close(name)
    return OperationResponse(success=not lan_guard.status.get("error"),
                             message=f"'{name}': apertura temporanea chiusa")


@app.get("/api/system/serial-devices", response_model=list[SerialDevice], dependencies=[Depends(verify_api_key)])
def list_serial_devices():
    """Elenca le porte seriali rilevate sull'host (sorgenti per un mapping device)."""
    return docker_manager.list_host_serial_devices()


@app.get("/api/system/repairs", dependencies=[Depends(verify_api_key)])
def system_repairs():
    """Riparazioni automatiche fatte dal controller (Redmine #335), la piu'
    recente per prima: at, area, message."""
    return heal.repairs(config_manager)


@app.get("/api/system/zigbee-network", dependencies=[Depends(verify_api_key)])
def zigbee_network_status():
    """Rete Zigbee di zigbee2mqtt (Redmine #387). default: chiave predefinita,
    cioe' pubblica e uguale a ogni impianto che non l'ha cambiata; devices:
    dispositivi associati; enabled: zigbee2mqtt acceso. La chiave non esce mai."""
    st = heal.zigbee_network(Path(config_manager.config.controller.data_path))
    st["enabled"] = bool(config_manager.resolve_effective_enabled().get("zigbee2mqtt"))
    return st


@app.post("/api/system/zigbee-network/new", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def zigbee_network_new():
    """Rete Zigbee nuova (chiave e PAN casuali): tutti i dispositivi si
    staccano e vanno riassociati, i nomi restano. Rete vecchia in una cartella
    rete-precedente-* accanto alla config."""
    ok, msg = heal.new_zigbee_network(config_manager, docker_manager,
                                      Path(config_manager.config.controller.data_path))
    if not ok:
        raise HTTPException(409, msg)
    return OperationResponse(success=True, message=msg)


_openhab_watch: "heal.OpenHABWatch | None" = None


@app.get("/api/system/openhab-boot", dependencies=[Depends(verify_api_key)])
def openhab_boot_status():
    """OpenHAB partito senza le sue feature (Redmine #607): stuck vero quando
    la REST non risponde e nello state.json di Karaf c'e' bootDone senza il
    repository di OpenHAB. Un riavvio non basta: serve svuotare la cache."""
    stuck = (heal.openhab_boot_without_features(Path(config_manager.config.controller.data_path))
             and not _oh_rest_ready())
    return {"stuck": stuck}


@app.post("/api/system/openhab-boot/clear-cache", response_model=OperationResponse,
          dependencies=[Depends(verify_api_key)])
def openhab_boot_clear_cache():
    """Ferma OpenHAB, svuota userdata/cache e userdata/tmp e lo riavvia. Solo
    nel caso di GET /api/system/openhab-boot, altrimenti 409: di norma la cache
    non si svuota mai (Redmine #277)."""
    reason = _maintenance_busy()
    if reason:
        raise HTTPException(409, f"Non adesso: {reason}")
    if _oh_rest_ready():
        raise HTTPException(409, "OpenHAB risponde: la cache non si svuota")
    ok, msg = heal.clear_openhab_cache(config_manager, docker_manager)
    if not ok:
        raise HTTPException(409, msg)
    if _openhab_watch is not None:
        # HABApp perde la sincronizzazione dei thing: lo si riavvia quando la
        # REST torna, come dopo un riavvio fatto dal controllo di OpenHAB.
        threading.Thread(target=_openhab_watch._after_openhab_restart, daemon=True).start()
    return OperationResponse(success=True, message=msg)


@app.get("/api/system/ttyaml1", dependencies=[Depends(verify_api_key)])
def ttyaml1_status():
    """Seriale ttyAML1 delle ODROID-C4 con Armbian (Redmine #539, seguito di
    #397): applies, state, level ("", "warn", "err"), message, device,
    used_by, overlay, pending_kernel. Solo lettura: la correzione e'
    scripts/ripara-ttyaml1.sh, lanciato dal PC."""
    return ttyaml1.check(config_manager)


@app.get("/api/system/versions", response_model=VersionsInfo, dependencies=[Depends(verify_api_key)])
def system_versions():
    """Software installato (Redmine #1186): per ogni servizio l'immagine di
    arfea.yml, quella del container e la versione vera (etichetta OCI
    dell'immagine, se no il tag); codice HABApp, controller, sistema operativo,
    modello, kernel e Docker dell'host. Solo lettura."""
    return versions.collect(config_manager, docker_manager, habapp_manager, VERSION, _host_root())


@app.get("/api/system/serial-devices/warnings", dependencies=[Depends(verify_api_key)])
def serial_device_warnings():
    """Mapping dei servizi accesi con un nome di porta che puo' cambiare al
    riavvio (/dev/ttyUSB0) quando c'e' il nome stabile in /dev/serial/by-id
    (Redmine #244). Per ognuno: service, mapping, host_path, stable_path (il
    dispositivo che c'e' oggi dietro quel nome) e suggested (il mapping stabile)."""
    return docker_manager.unstable_device_mappings()


@app.put("/api/services/{name}/enable", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def enable_service(name: str):
    try:
        config_manager.set_service_enabled(name, True)
    except KeyError:
        raise HTTPException(404, f"Service '{name}' not found")
    except ValueError as exc:
        raise HTTPException(400, str(exc))

    # Resolve dependencies: auto-enable required services
    effective = config_manager.resolve_effective_enabled()
    results = []
    order = config_manager.get_startup_order()
    for svc_name in order:
        if effective.get(svc_name) and svc_name != name:
            svc = config_manager.config.services[svc_name]
            if not svc.enabled:
                # This is an auto-dependency, don't persist the change
                pass
        status = docker_manager.get_service_status(svc_name)
        if effective.get(svc_name) and status.state.value != "running":
            res = docker_manager.create_and_start(svc_name)
            results.append(f"{svc_name}: {res.message}")

    details: dict = {}
    if results:
        details["started"] = results
    if name == "habapp":
        # Il container puo' partire benissimo e HABApp restare inutile (senza
        # token non crea item, senza funzioni non ha regole): dirlo subito, non
        # lasciarlo scoprire dai log.
        prov_ok, prov_msg = habapp_last_provision()
        if not prov_ok and prov_msg:
            details["warning"] = prov_msg
        elif not habapp_manager.selected_functions():
            details["warning"] = (
                "HABApp è avviato ma non ha nessuna funzione attiva: "
                "scegli quali attivare (termoregolazione, irrigazione, carichi)."
            )

    return OperationResponse(
        success=True,
        message=f"'{name}' enabled",
        details=details or None,
    )


@app.put("/api/services/{name}/disable", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def disable_service(name: str):
    try:
        config_manager.set_service_enabled(name, False)
    except KeyError:
        raise HTTPException(404, f"Service '{name}' not found")
    except ValueError as exc:
        raise HTTPException(400, str(exc))

    # Stop the service
    stop_result = docker_manager.stop_service(name)

    # Re-evaluate dependencies: if no one needs mosquitto anymore, stop it
    effective = config_manager.resolve_effective_enabled()
    stopped = [name]
    for svc_name, svc in config_manager.config.services.items():
        if svc_name == name:
            continue
        if not svc.enabled and not effective.get(svc_name, False):
            # This service is no longer needed
            status = docker_manager.get_service_status(svc_name)
            if status.state.value == "running":
                docker_manager.stop_service(svc_name)
                stopped.append(svc_name)

    return OperationResponse(
        success=stop_result.success,
        message=f"'{name}' disabled",
        details={"stopped": stopped} if len(stopped) > 1 else None,
    )


# ---------------------------------------------------------------------------
# System
# ---------------------------------------------------------------------------

@app.get("/api/system/network", response_model=NetworkInfo, dependencies=[Depends(verify_api_key)])
def get_network_info():
    lan_ip = _detect_ip(LAN_INTERFACES)
    vpn_ip = _detect_ip(VPN_INTERFACES)
    external_ip = _get_external_ip()
    return NetworkInfo(lan_ip=lan_ip, vpn_ip=vpn_ip, external_ip=external_ip)


@app.get("/api/system/info", response_model=SystemInfo, dependencies=[Depends(verify_api_key)])
def get_system_info():
    hostname = _read_proc1_file("/etc/hostname").strip()
    uptime_raw = _read_host_file("proc/uptime")
    uptime_secs = float(uptime_raw.split()[0]) if uptime_raw else 0
    days = int(uptime_secs // 86400)
    hours = int((uptime_secs % 86400) // 3600)
    return SystemInfo(
        hostname=hostname,
        version=VERSION,
        uptime=f"{days}d {hours}h",
    )


@app.post("/api/system/reboot", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def reboot_system():
    try:
        subprocess.run(
            [
                "dbus-send",
                "--system",
                "--print-reply",
                "--dest=org.freedesktop.login1",
                "/org/freedesktop/login1",
                "org.freedesktop.login1.Manager.Reboot",
                "boolean:true",
            ],
            check=True,
            capture_output=True,
            timeout=10,
        )
        return OperationResponse(success=True, message="Reboot command sent")
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
        logger.error("Reboot failed: %s", exc)
        return OperationResponse(success=False, message=f"Reboot failed: {exc}")


# ---------------------------------------------------------------------------
# VPN (OpenVPN on host)
# ---------------------------------------------------------------------------

_VPN_UNIT = "openvpn@arfea.service"


def _systemd_unit_action(action: str, unit: str) -> None:
    """Start/Stop/Restart a systemd unit via D-Bus (same as reboot uses)."""
    subprocess.run(
        [
            "dbus-send", "--system", "--print-reply",
            "--dest=org.freedesktop.systemd1",
            "/org/freedesktop/systemd1",
            f"org.freedesktop.systemd1.Manager.{action}Unit",
            f"string:{unit}",
            "string:replace",
        ],
        check=True, capture_output=True, timeout=15,
    )


def _is_vpn_active() -> bool:
    """Check if a VPN interface (tun0, wg0) is present in the host's routing table."""
    try:
        route_lines = Path("/proc/1/net/route").read_text().splitlines()[1:]
        for line in route_lines:
            parts = line.split()
            if parts and parts[0] in VPN_INTERFACES:
                return True
        return False
    except OSError:
        return False


@app.get("/api/system/vpn", dependencies=[Depends(verify_api_key)])
def get_vpn_status():
    """Check if VPN is active by looking for tun0/wg0 in the host's routing table.

    cert_days: giorni alla scadenza del primo certificato della VPN (client o
    CA), None se non si legge; cert_warning sotto i 60 giorni (Redmine #782).
    La regola di OpenHAB lo mette nell'item arfea_vpn_cert_days."""
    active = _is_vpn_active()
    certs = vpn_cert_watch.get()
    return {"active": active, "state": "active" if active else "inactive",
            "cert_days": certs.get("min_days_left"), "cert_warning": bool(certs.get("warning"))}


@app.get("/api/system/vpn/certificates", dependencies=[Depends(verify_api_key)])
def get_vpn_certificates(refresh: bool = False):
    """Certificati della VPN con la scadenza (Redmine #782). Solo lettura."""
    return vpn_cert_watch.refresh() if refresh else vpn_cert_watch.get()


@app.post("/api/system/vpn/start", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def start_vpn():
    try:
        _systemd_unit_action("Start", _VPN_UNIT)
        return OperationResponse(success=True, message="VPN avviata")
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
        logger.error("VPN start failed: %s", exc)
        return OperationResponse(success=False, message=f"Avvio VPN fallito: {exc}")


@app.post("/api/system/vpn/stop", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def stop_vpn():
    try:
        _systemd_unit_action("Stop", _VPN_UNIT)
        return OperationResponse(success=True, message="VPN fermata")
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
        logger.error("VPN stop failed: %s", exc)
        return OperationResponse(success=False, message=f"Arresto VPN fallito: {exc}")


# ---------------------------------------------------------------------------
# Rete della centralina: LAN, wifi, access point (via NetworkManager sull'host)
# ---------------------------------------------------------------------------

@app.get("/api/network/status", dependencies=[Depends(verify_api_key)])
def network_status():
    """Stato completo: LAN, wifi, access point, watchdog, modifica LAN in attesa."""
    return host_network.status()


@app.post("/api/network/nm/install", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def network_nm_install(body: NmInstallRequest):
    """Installa NetworkManager e ci passa LAN e wifi, come arfea-network-nm.sh da SSH
    (Redmine #199). Gira sull'host in un'unità transitoria; l'avanzamento sta in
    /api/network/status → install."""
    ok, msg = host_network.nm_install(boot=body.mode == "boot")
    return OperationResponse(success=ok, message=msg)


@app.get("/api/network/wifi/scan", dependencies=[Depends(verify_api_key)])
def network_wifi_scan(force: bool = False):
    """Reti wifi visibili. Con l'AP acceso restituisce l'ultima scansione; con
    ``force=true`` spegne l'AP per qualche secondo e scansiona davvero."""
    return host_network.scan(force=force)


@app.post("/api/network/wifi/connect", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def network_wifi_connect(body: WifiConnectRequest):
    """Collega la centralina a una rete wifi (in background: fino a ~45 s).
    Se si riesce, la rete sostituisce quella configurata prima; se no si torna
    com'era (AP compreso). Esito in /api/network/status → operation."""
    ok, msg = host_network.connect_wifi(body.ssid.strip(), body.password, body.hidden)
    return OperationResponse(success=ok, message=msg)


@app.delete("/api/network/wifi", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def network_wifi_forget():
    ok, msg = host_network.forget_wifi()
    return OperationResponse(success=ok, message=msg)


@app.put("/api/network/lan", dependencies=[Depends(verify_api_key)])
def network_lan_apply(body: LanConfigUpdate):
    """Applica DHCP o IP statico alla LAN. Va confermata entro ``confirm_within``
    secondi con /api/network/lan/confirm, altrimenti torna quella di prima."""
    try:
        res = host_network.apply_lan(body.method, body.address.strip(), body.gateway.strip(),
                                     [d for d in body.dns if d.strip()])
    except ValueError as exc:
        raise HTTPException(400, str(exc))
    return {"success": True, "message": "Configurazione in applicazione: confermala entro "
            f"{res['confirm_within']} secondi", **res}


@app.post("/api/network/lan/confirm", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def network_lan_confirm():
    ok, msg = host_network.confirm_lan()
    return OperationResponse(success=ok, message=msg)


@app.post("/api/network/lan/rollback", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def network_lan_rollback():
    ok, msg = host_network.rollback_lan()
    return OperationResponse(success=ok, message=msg)


@app.put("/api/network/ap", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def network_ap_config(body: AccessPointUpdate):
    """Configura l'access point di emergenza (SSID, password, rete, tempi)."""
    data = body.model_dump(exclude_none=True)
    if data.get("password", None) == "":
        data.pop("password")          # vuota = mantieni quella attuale
    if data.get("address"):
        try:
            conflict = ap_lan_conflict(data["address"])
        except ValueError:
            conflict = None           # indirizzo malformato: lo dice il validatore
        if conflict:
            raise HTTPException(400, f"address: {conflict}")
    try:
        config_manager.set_access_point(data)
    except ValueError as exc:         # ValidationError di pydantic e' un ValueError
        errors = getattr(exc, "errors", None)
        if callable(errors):
            msg = "; ".join(f"{e['loc'][0]}: {e['msg'].removeprefix('Value error, ')}" for e in errors())
        else:
            msg = str(exc)
        raise HTTPException(400, msg)
    ok, msg = host_network.reapply_ap()
    return OperationResponse(success=ok, message=msg)


@app.post("/api/network/ap/start", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def network_ap_start():
    """Accende subito l'access point (resta su almeno 10 minuti)."""
    ok, msg = host_network.start_ap()
    return OperationResponse(success=ok, message=msg)


@app.post("/api/network/ap/stop", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def network_ap_stop():
    ok, msg = host_network.stop_ap()
    return OperationResponse(success=ok, message=msg)


# ---------------------------------------------------------------------------
# Self-update
# ---------------------------------------------------------------------------

_update_in_progress = False
_UPDATE_TARBALL = Path("/tmp/arfea-controller-update.tar.xz")

# Stato dell'aggiornamento del controller. Vive in memoria E su file: il rebuild
# sostituisce questo processo, e senza il file il controller nuovo non saprebbe
# dire com'e' andata. Il file sta nel data path, che sopravvive alla ricreazione.
_update_status = SelfUpdateStatus()


def _update_status_file() -> Path:
    return Path(config_manager.config.controller.data_path) / "arfea-controller" / ".update-status.json"


def _set_update_status(state: SelfUpdateState, message: str, **fields) -> None:
    global _update_status
    _update_status = _update_status.model_copy(update={
        "state": state, "message": message, **fields,
    })
    try:
        path = _update_status_file()
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(_update_status.model_dump_json())
    except OSError as exc:
        logger.warning("Stato aggiornamento non persistito: %s", exc)


def _load_update_status() -> None:
    """All'avvio recupera lo stato lasciato dal controller precedente.

    Se era in rebuild e adesso gira la versione che stava installando, l'esito e'
    "completato": e' l'unico momento in cui lo si puo' affermare, perche' chi ha
    avviato il rebuild non e' sopravvissuto per vederlo finire."""
    global _update_status
    try:
        _update_status = SelfUpdateStatus.model_validate_json(_update_status_file().read_text())
    except Exception:
        return

    if _update_status.state in (SelfUpdateState.DOWNLOADING, SelfUpdateState.INSTALLING,
                                SelfUpdateState.REBUILDING):
        if _update_status.to_version and _update_status.to_version == VERSION:
            _set_update_status(
                SelfUpdateState.COMPLETED,
                f"Aggiornamento completato alla {VERSION}",
                completed_at=datetime.now(),
            )
        else:
            _set_update_status(
                SelfUpdateState.FAILED,
                f"Aggiornamento interrotto: in esecuzione la {VERSION}",
                completed_at=datetime.now(),
            )


def _compute_file_hash(path: Path) -> str:
    """Compute SHA256 hash of a file."""
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def _tarball_version(tarball: Path) -> str:
    """Estrae la VERSION del controller da un tarball OTA (arfea-controller.tar.xz).

    Legge la riga ``VERSION = "x.y.z"`` da arfea-controller/app/main.py DENTRO il
    tarball, senza estrarlo. Ritorna "" se non determinabile."""
    import re
    try:
        with tarfile.open(tarball, "r:xz") as tar:
            member = next(
                (m for m in tar.getmembers() if m.name.endswith("app/main.py")),
                None,
            )
            if member is None:
                return ""
            fobj = tar.extractfile(member)
            if fobj is None:
                return ""
            for raw in fobj.read().decode("utf-8", "replace").splitlines():
                m = re.match(r'\s*VERSION\s*=\s*"([^"]+)"', raw)
                if m:
                    return m.group(1)
    except Exception as exc:
        logger.warning("Lettura VERSION dal tarball fallita: %s", exc)
    return ""


def _version_tuple(v: str) -> tuple[int, ...]:
    """Converte 'x.y.z' in tuple di interi per confronto (componenti non numerici -> 0)."""
    out = []
    for p in v.split("."):
        num = "".join(ch for ch in p if ch.isdigit())
        out.append(int(num) if num else 0)
    return tuple(out)


def _get_hash_file() -> Path:
    """Path del file che memorizza l'hash dell'ultimo update applicato."""
    return Path(config_manager.config.controller.data_path) / "arfea-controller" / ".update_hash"


def _extract_and_install(tarball: Path, dest: Path) -> None:
    """Installa il tarball in dest saltando config/, in modo che un'interruzione
    di corrente lasci la versione vecchia o la nuova, mai file vuoti
    (ota_install.install, Redmine #355). Lo skeleton-openhab/ va anche nelle
    directory di OpenHAB (items, regole JS, script, cont-init.d).
    """
    # Rete di sicurezza: arfea.yml NON deve MAI essere toccato da un update.
    # Lo teniamo in memoria e lo ripristiniamo a fine procedura se sparisse,
    # qualunque sia la causa (skip filter bypassato, copia anomala, ecc.).
    config_file = dest / "config" / "arfea.yml"
    config_backup = config_file.read_bytes() if config_file.exists() else None

    try:
        ota_install.install(tarball, dest, _deploy_openhab_files)
    finally:
        tarball.unlink(missing_ok=True)

    # Ripristina arfea.yml se per qualunque motivo fosse stato rimosso
    if config_backup is not None and not config_file.exists():
        config_file.parent.mkdir(parents=True, exist_ok=True)
        config_file.write_bytes(config_backup)
        logger.warning("arfea.yml ripristinato dopo update (era stato rimosso)")


def _deploy_openhab_files(skeleton_dir: Path) -> None:
    """Copia i file skeleton-openhab nelle directory di OpenHAB (owner 9001:9001).

    Ogni file passa da una copia nascosta accanto e un rename (ota_install.
    atomic_copy): un'interruzione di corrente non lascia una regola JS vuota. I
    file gia' uguali non si riscrivono, cosi' OpenHAB non ricarica per niente."""
    data_path = Path(config_manager.config.controller.data_path)
    openhab_base = data_path / "openhab"
    OH_UID = 9001
    OH_GID = 9001

    # conf/ → /opt/docker_store/openhab/conf/ (items, automation/js, scripts, services)
    skeleton_conf = skeleton_dir / "conf"
    if skeleton_conf.is_dir():
        openhab_conf = openhab_base / "conf"
        for src_file in skeleton_conf.rglob("*"):
            if not src_file.is_file():
                continue
            relative = src_file.relative_to(skeleton_conf)
            dst_file = openhab_conf / relative
            _mkdirs_owned(dst_file.parent, OH_UID, OH_GID)
            if ota_install.atomic_copy(src_file, dst_file, OH_UID, OH_GID):
                logger.info("OpenHAB updated: conf/%s", relative)

    # cont-init.d/ → /opt/docker_store/openhab/cont-init.d/, di root (Redmine #773):
    # l'entrypoint di OpenHAB esegue questi script da root, quindi l'utente
    # openhab non deve poterli scrivere.
    skeleton_init = skeleton_dir / "cont-init.d"
    if skeleton_init.is_dir():
        openhab_init = openhab_base / "cont-init.d"
        _mkdirs_owned(openhab_init, 0, 0)
        for src_file in skeleton_init.iterdir():
            if src_file.is_file():
                dst_file = openhab_init / src_file.name
                if ota_install.atomic_copy(src_file, dst_file, 0, 0, 0o755):
                    logger.info("OpenHAB updated: cont-init.d/%s", src_file.name)


def _mkdirs_owned(path: Path, uid: int, gid: int) -> None:
    """mkdir -p che assegna uid:gid anche alle cartelle che crea.

    mkdir(parents=True) le lasciava al processo, cioe' a root: con la 1.8.7
    conf/html/semantic e' nata root:root su ogni impianto (Redmine #242)."""
    missing = []
    p = path
    while not p.exists():
        missing.append(p)
        p = p.parent
    for d in reversed(missing):
        d.mkdir(exist_ok=True)
        os.chown(d, uid, gid)


# File con la chiave limitata che leggono le regole JS (Redmine #766). Sta in
# userdata e non in conf: conf e' condivisa da Samba dove e' acceso e la
# modificano i tecnici, userdata no. Nel container: /openhab/userdata/arfea/.
OPENHAB_KEY_FILE = Path("openhab/userdata/arfea/controller-api-key")


def _ensure_openhab_key_file() -> None:
    """Scrive la chiave di OpenHAB nel file che leggono le regole JS: 9001:9001,
    0600, passando da un file nascosto e un rename, solo se cambia.

    Mai prima che OpenHAB abbia popolato la userdata: l'immagine la riempie solo
    se e' vuota, e una cartella creata qui prima del primo avvio lascerebbe
    OpenHAB senza userdata. Per questo si riprova a ogni giro del ciclo in
    background, finche' userdata/etc non c'e'."""
    key = config_manager.config.controller.openhab_api_key
    if not key:
        return
    data_path = Path(config_manager.config.controller.data_path)
    userdata = data_path / "openhab" / "userdata"
    if not (userdata / "etc").is_dir():
        return
    path = data_path / OPENHAB_KEY_FILE
    try:
        if path.is_file() and path.read_text() == key:
            st = path.stat()
            if (st.st_uid, st.st_gid, st.st_mode & 0o777) == (9001, 9001, 0o600):
                return
        _mkdirs_owned(path.parent, 9001, 9001)
        path.parent.chmod(0o700)
        tmp = path.with_name(f".{path.name}.arfea-new")
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(key)
            f.flush()
            os.fsync(f.fileno())
        os.chown(tmp, 9001, 9001)
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
        logger.info("Chiave del controller per OpenHAB scritta in %s", OPENHAB_KEY_FILE)
    except OSError as exc:
        logger.warning("Chiave per OpenHAB non scritta in %s: %s", OPENHAB_KEY_FILE, exc)


def _secure_cont_init() -> list[str]:
    """openhab/cont-init.d e i suoi file di root, non scrivibili da altri
    (Redmine #773). L'entrypoint del container di OpenHAB li esegue da root a ogni
    avvio: finche' erano dell'utente openhab (9001), chi eseguiva codice come
    openhab (una regola, Samba acceso) li riscriveva e al riavvio era root nel
    container. Si cambiano solo proprietario e permessi, mai il contenuto, e
    anche gli script messi a mano (ffmpeg, Redmine #322). Torna cio' che ha
    sistemato."""
    d = Path(config_manager.config.controller.data_path) / "openhab" / "cont-init.d"
    fixed: list[str] = []
    if not d.is_dir() or d.is_symlink():
        return fixed
    entries = [d] + sorted(d.iterdir())
    for p in entries:
        try:
            st = os.lstat(p)
            if os.path.islink(p):
                logger.warning("cont-init.d: %s e' un link, lasciato com'e' (guardare a mano)", p.name)
                continue
            mode = st.st_mode & 0o7777
            want = 0o755 if (os.path.isdir(p) or mode & 0o111) else 0o644
            if (st.st_uid, st.st_gid) != (0, 0) or mode != want:
                os.lchown(p, 0, 0)
                os.chmod(p, want)
                fixed.append(p.name if p != d else "cont-init.d/")
        except OSError as exc:
            logger.warning("cont-init.d: %s non sistemato: %s", p, exc)
    if fixed:
        logger.warning("cont-init.d: proprietario root e permessi %s sistemati per %s",
                       "0755/0644", ", ".join(fixed))
    return fixed


def _fix_openhab_conf_owner() -> None:
    """All'avvio: riporta a 9001:9001 cio' che in openhab/conf e' di root.

    Serve agli impianti gia' passati da un OTA che creava le cartelle nuove come
    root (1.8.7, conf/html/semantic, Redmine #242). L'OTA verso questa versione
    lo esegue ancora il codice di quella precedente, quindi la correzione in
    _deploy_openhab_files conta solo dal giro dopo: senza questo passaggio la
    cartella restava di root. Si toccano solo le voci di root, l'unico
    proprietario sbagliato che puo' lasciare il controller: il resto no."""
    conf = Path(config_manager.config.controller.data_path) / "openhab" / "conf"
    if not conf.is_dir():
        return
    fixed = 0
    for root, dirs, files in os.walk(conf):
        for name in dirs + files:
            path = os.path.join(root, name)
            try:
                st = os.lstat(path)
                if st.st_uid == 0 or st.st_gid == 0:
                    os.lchown(path, 9001, 9001)
                    fixed += 1
            except OSError as exc:
                logger.warning("openhab/conf: owner di %s non corretto: %s", path, exc)
    if fixed:
        logger.warning("openhab/conf: %d file e cartelle di root riportati a 9001:9001", fixed)


# ---------------------------------------------------------------------------
# Import componenti UI (widget/pagine) in OpenHAB via REST
#
# I widget UI vivono nel JSONDB di OpenHAB, non su file: vanno importati via REST.
# L'OTA del controller li porta nel tarball ma NON può caricarli da solo se non
# reimportandoli. Qui il controller conia un token admin (come lo script di setup)
# ed esegue le PUT REST verso localhost:8080 entrando nel network namespace
# dell'host con nsenter (OpenHAB è network_mode: host).
# ---------------------------------------------------------------------------

def _ui_dir() -> Path:
    return Path(config_manager.config.controller.data_path) / "arfea-controller" / "skeleton-openhab" / "ui"


def _ui_hash_file() -> Path:
    return Path(config_manager.config.controller.data_path) / "arfea-controller" / ".ui_hash"


def _compute_ui_hash() -> str:
    ui_dir = _ui_dir()
    if not ui_dir.is_dir():
        return ""
    h = hashlib.sha256()
    for f in sorted(ui_dir.glob("*.yaml")):
        h.update(f.read_bytes())
    return h.hexdigest()


def _nsenter_net(cmd: list[str], timeout: int = 30) -> subprocess.CompletedProcess:
    """Esegue cmd nel network namespace dell'host (dove localhost:8080 = OpenHAB)."""
    return subprocess.run(
        ["nsenter", "-t", "1", "-n", "--", *cmd],
        capture_output=True, text=True, timeout=timeout,
    )


def _oh_rest_ready() -> bool:
    """True se la REST di OpenHAB risponde (200/401/403)."""
    try:
        res = _nsenter_net([
            "curl", "-s", "-o", "/dev/null", "-w", "%{http_code}",
            "http://localhost:8080/rest/",
        ], timeout=10)
        return res.stdout.strip() in ("200", "401", "403")
    except Exception:
        return False


def _import_ui_components(wait_ready: bool = True) -> tuple[bool, str]:
    """Reimporta tutti i widget/pagine da skeleton-openhab/ui in OpenHAB via REST."""
    ui_dir = _ui_dir()
    if not ui_dir.is_dir():
        return (False, "Nessuna cartella ui/ da importare")

    if wait_ready:
        deadline = time.monotonic() + 180
        while time.monotonic() < deadline and not _oh_rest_ready():
            time.sleep(5)
    if not _oh_rest_ready():
        return (False, "OpenHAB REST non raggiungibile")

    files = []
    for yml in sorted(ui_dir.glob("*.yaml")):
        if yml.name.startswith("widget_"):
            files.append((yml, "ui:widget"))
        elif yml.name.startswith("page_"):
            files.append((yml, "ui:page"))

    # Il token admin lo conia _oh_rest_auth alla prima risposta 401/403 e poi lo
    # riusa: chi ritenta l'import ogni 10 minuti non lascia un token nuovo in
    # OpenHAB a ogni giro.
    ok, ko, why = 0, 0, ""
    for yml, ctype in files:
        try:
            data = yaml.safe_load(yml.read_text())
            uid = data["uid"]
            # PUT aggiorna un componente esistente ma ritorna 404 se non c'è:
            # in quel caso lo si CREA con POST sul namespace. (Il PUT-solo non
            # creava mai i componenti nuovi al primo import.)
            code, text = _oh_rest_auth("PUT", f"/rest/ui/components/{ctype}/{uid}", data)
            if code == "404":
                code, text = _oh_rest_auth("POST", f"/rest/ui/components/{ctype}", data)
            if code in ("200", "201"):
                ok += 1
                logger.info("UI import: %s (%s) OK", yml.name, ctype)
                continue
            # I fallimenti finiscono nel dettaglio che torna al chiamante:
            # _maybe_import_ui lo scrive nei log solo quando cambia.
            if code in ("401", "403"):
                # Token non coniato (admin che non c'e', console non pronta): gli
                # altri file andrebbero uguale, e ognuno riproverebbe la console.
                ko = len(files) - ok
                why = f"nessun token admin: {text.strip()[:200]}"
                break
            ko += 1
            why = f"{yml.name}: HTTP {code}"
        except Exception as exc:
            ko += 1
            why = f"{yml.name}: {exc}"
    if why:
        logger.debug("UI import: %s", why)

    if ok and not ko:
        _ui_hash_file().write_text(_compute_ui_hash())
    detail = f"UI importati: {ok} ok, {ko} falliti"
    return (ko == 0, f"{detail} ({why})" if ko and why else detail)


# Esito dell'ultimo import fallito: nei log si scrive solo quando cambia, non a
# ogni giro.
_ui_import_failed = ""


def _maybe_import_ui(wait_ready: bool = True) -> None:
    """Reimporta i widget solo se sono cambiati dall'ultimo import riuscito
    (hash): all'avvio, tipicamente dopo un OTA che porta interfacce nuove, e poi
    a ogni giro delle card semantiche finche' non riesce. Su una centralina
    appena installata, al primo avvio del controller OpenHAB non e' pronto o
    l'admin non c'e' ancora: con un solo tentativo la pagina «Arfea controller»
    non nasceva piu' (Redmine #384)."""
    global _ui_import_failed
    try:
        current = _compute_ui_hash()
        if not current:
            return
        stored = _ui_hash_file().read_text().strip() if _ui_hash_file().exists() else ""
        if current == stored:
            return
        if not _ui_import_failed:
            logger.info("Widget UI cambiati: reimport in OpenHAB...")
        ok, detail = _import_ui_components(wait_ready=wait_ready)
        if ok:
            logger.info("Reimport UI: %s", detail)
            _ui_import_failed = ""
        elif detail != _ui_import_failed:
            logger.warning("Reimport UI: %s. Si ritenta ogni %d minuti", detail, _SEMANTIC_INTERVAL // 60)
            _ui_import_failed = detail
    except Exception as exc:
        logger.warning("Reimport UI fallito: %s", exc)


# ---------------------------------------------------------------------------
# Sfondo delle card del modello semantico nella Home della Main UI (Redmine #230)
#
# Le immagini per tag arrivano con lo skeleton in openhab/conf/html/semantic;
# qui si scrive nella pagina ui:page/home lo sfondo di ogni card (Location,
# Equipment, Property) che non ne ha uno scelto dall'utente. La logica sta in
# semantic_cards.py; qui il giro REST, che si ripete perche' le Location e i
# tag nuovi compaiono quando l'installatore modifica gli item.
# ---------------------------------------------------------------------------

_SEMANTIC_INTERVAL = 600
_semantic_token = ""
# Il token si conia dalla console Karaf, che non va usata da due parti insieme:
# _oh_rest_auth la chiamano le card semantiche e le riparazioni, da due thread.
_semantic_token_lock = threading.Lock()


def _oh_rest(method: str, path: str, token: str = "", body: dict | None = None) -> tuple[str, str]:
    """Chiamata REST a OpenHAB dal network namespace dell'host. Ritorna
    (codice HTTP, corpo).

    Il token passa a curl da un file 0600 (``-H @file``), non sulla riga di
    comando: col pid dell'host la riga di comando si legge con ``ps`` da
    chiunque sia sull'host (Redmine #774)."""
    cmd = ["curl", "-s", "-X", method, f"http://localhost:8080{path}",
           "-w", "\n%{http_code}", "-H", "Accept: application/json"]
    tmp_files: list[str] = []
    try:
        if token:
            with tempfile.NamedTemporaryFile("w", suffix=".hdr", delete=False) as hf:
                hf.write(f"Authorization: Bearer {token}\n")     # NamedTemporaryFile: 0600
                tmp_files.append(hf.name)
            cmd += ["-H", f"@{hf.name}"]
        if body is not None:
            with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as tf:
                json.dump(body, tf)
                tmp_files.append(tf.name)
            cmd += ["-H", "Content-Type: application/json", "-d", f"@{tf.name}"]
        res = _nsenter_net(cmd, timeout=60)
    finally:
        for f in tmp_files:
            try:
                os.unlink(f)
            except OSError:
                pass
    text, _, code = res.stdout.rpartition("\n")
    return code.strip(), text


# Il token admin delle card semantiche e delle riparazioni si conia una volta e
# si riusa anche dopo un riavvio del controller (Redmine #774): prima se ne
# coniava uno a ogni avvio e nessuno li revocava (31 sulla centralina di test).
_OH_TOKEN_FILE = ".openhab-admin-token"
# Token che il controller ha coniato e che, se non sono quelli in uso, si
# revocano: SEMANTIC (card e riparazioni), HABApp (config.yml), OTA (versioni
# vecchie). Quelli degli script (arfeaImport, arfeamigrazione) e degli utenti no.
_OH_OWN_TOKEN_RE = re.compile(r"^arfea(SEMANTIC|HABApp|OTA)\d+$")


def _oh_token_file() -> Path:
    return Path(config_manager.config.controller.data_path) / "arfea-controller" / _OH_TOKEN_FILE


def _load_oh_token() -> str:
    try:
        tok = _oh_token_file().read_text().strip()
        return tok if tok.startswith("oh.") else ""
    except OSError:
        return ""


def _save_oh_token(token: str) -> None:
    """File 0600 di root, nella cartella del controller (OpenHAB non la vede)."""
    path = _oh_token_file()
    tmp = path.with_name(path.name + ".tmp")
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(token + "\n")
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except OSError as exc:
        logger.warning("Token admin di OpenHAB non salvato: %s", exc)


def _oh_token_name(token: str) -> str:
    """oh.<nome>.<segreto> -> <nome>."""
    parts = (token or "").split(".")
    return parts[1] if len(parts) >= 3 and parts[0] == "oh" else ""


def _revoke_oh_token(name: str) -> bool:
    if not _OH_OWN_TOKEN_RE.match(name or ""):
        return False
    code, out = docker_manager.karaf_console(f"openhab:users rmApiToken {_OH_ADMIN} {name}")
    ok = code == 0 and "not found" not in out.lower() and "error" not in out.lower()
    if not ok:
        logger.warning("Token %s non revocato: %s", name, out.strip()[-200:])
    return ok


def _revoke_old_oh_tokens() -> list[str]:
    """Revoca i token admin coniati dal controller che non usa piu' nessuno."""
    if not docker_manager.wait_karaf_ready(timeout=300):
        return []
    keep = {_oh_token_name(_semantic_token or _load_oh_token())}
    habapp_name = habapp_manager.current_token_name()
    code, out = docker_manager.karaf_console("openhab:users listApiTokens")
    if code != 0:
        return []
    revoked = []
    for name in re.findall(r"user=" + re.escape(_OH_ADMIN) + r"\b[^,]*, name=(\S+?),", out):
        if name in keep or not _OH_OWN_TOKEN_RE.match(name):
            continue
        if name.startswith("arfeaHABApp") and (not habapp_name or name == habapp_name):
            continue          # quello di HABApp, o non si sa quale sia: resta
        if _revoke_oh_token(name):
            revoked.append(name)
    if revoked:
        logger.warning("Token admin di OpenHAB vecchi revocati: %d (%s)", len(revoked),
                       ", ".join(sorted({re.sub(r"\d+$", "", n) for n in revoked})))
    return revoked


def _oh_rest_auth(method: str, path: str, body: dict | None = None) -> tuple[str, str]:
    """Come _oh_rest, col token admin salvato e riusato; se OpenHAB lo rifiuta
    se ne conia uno nuovo, si salva e il vecchio si revoca."""
    global _semantic_token
    if not _semantic_token:
        _semantic_token = _load_oh_token()
    used = _semantic_token
    code, text = _oh_rest(method, path, used, body)
    if code in ("401", "403"):
        with _semantic_token_lock:
            if _semantic_token == used:
                token, err = docker_manager.mint_oh_token("SEMANTIC")
                if not token:
                    return code, err
                _semantic_token = token
                _save_oh_token(token)
                if used:
                    _revoke_oh_token(_oh_token_name(used))
        code, text = _oh_rest(method, path, _semantic_token, body)
    return code, text


def _maintenance_busy() -> str:
    """Perche' non toccare i container adesso ("" se si puo'): backup,
    aggiornamento di versione o del controller in corso."""
    if backup_manager.status.state not in (BackupState.IDLE, BackupState.COMPLETED, BackupState.FAILED):
        return "backup in corso"
    if release_manager.status.state not in (ReleaseUpdateState.IDLE, ReleaseUpdateState.COMPLETED,
                                            ReleaseUpdateState.FAILED, ReleaseUpdateState.ROLLED_BACK):
        return "aggiornamento di versione in corso"
    if _update_status.state in (SelfUpdateState.DOWNLOADING, SelfUpdateState.INSTALLING,
                                SelfUpdateState.REBUILDING):
        return "aggiornamento del controller in corso"
    return ""


def _sync_semantic_cards() -> str:
    """Un giro: legge item e pagina Home, scrive la pagina solo se cambia."""
    images = Path(config_manager.config.controller.data_path) / "openhab" / "conf" / "html" / "semantic"
    available = semantic_cards.available_tags(images)
    if not available:
        return "immagini dei tag non ancora a bordo (arrivano con lo skeleton)"

    code, text = _oh_rest_auth("GET", "/rest/items?metadata=semantics&fields=name,metadata")
    if code != "200":
        return f"item non leggibili (HTTP {code})"
    wanted = semantic_cards.wanted_backgrounds(json.loads(text), available)

    code, text = _oh_rest_auth("GET", "/rest/ui/components/ui:page/home")
    if code == "404":
        page, exists = semantic_cards.new_home_page(), False
    elif code == "200":
        page, exists = json.loads(text), True
    else:
        return f"pagina Home non leggibile (HTTP {code})"
    if page.get("component") != "oh-home-page":
        return f"pagina Home con componente {page.get('component')!r}: non la tocco"

    new_page, changes = semantic_cards.apply_backgrounds(page, wanted)
    if not changes:
        return ""
    if exists:
        code, text = _oh_rest_auth("PUT", "/rest/ui/components/ui:page/home", new_page)
    else:
        code, text = _oh_rest_auth("POST", "/rest/ui/components/ui:page", new_page)
    if code not in ("200", "201"):
        return f"pagina Home non scritta (HTTP {code}): {text[:200]}"
    return f"sfondo aggiornato su {changes} card"


def _semantic_cards_loop() -> None:
    """Gira per sempre nel thread di avvio: un errore non ferma i giri dopo.
    Ritenta anche l'import dei widget, se l'ultimo non e' riuscito (#384)."""
    while True:
        try:
            # Chiave delle regole JS: alla prima installazione la userdata
            # nasce solo al primo avvio di OpenHAB (Redmine #766).
            _ensure_openhab_key_file()
            if _oh_rest_ready():
                _maybe_import_ui(wait_ready=False)
                msg = _sync_semantic_cards()
                if msg:
                    logger.info("Card semantiche: %s", msg)
        except Exception as exc:
            logger.warning("Card semantiche: giro fallito: %s", exc)
        time.sleep(_SEMANTIC_INTERVAL)


_SELFUPDATE_UNITS = ("arfea-selfupdate", "arfea-ripristino")


def _selfupdate_running() -> bool:
    """True se sull'host gira ancora un aggiornamento o un ripristino del
    controller (l'unita' del guardiano aspetta /api/health del controller nuovo
    e poi pulisce le immagini: e' attiva anche mentre questo processo parte)."""
    for unit in _SELFUPDATE_UNITS:
        try:
            r = subprocess.run(["nsenter", "-t", "1", "-m", "-u", "-i", "-n", "-p", "--",
                                "systemctl", "is-active", "--quiet", unit],
                               capture_output=True, timeout=15)
        except (OSError, subprocess.TimeoutExpired):
            continue
        if r.returncode == 0:
            return True
    return False


_DEFERRED_UPDATE_WAIT = 30 * 60


def _start_deferred_update(tarball_ver: str) -> None:
    """Versione nuova trovata all'avvio mentre gira ancora l'aggiornamento di
    prima (Redmine #811): si aspetta che quell'unita' finisca (al massimo 30
    minuti) e si rifa' il controllo d'avvio da capo, con download, firma,
    versione e tentativi come sempre. Il tarball scaricato non si tiene: lo
    stesso file lo usa _repair_install. Intanto l'aggiornamento a mano risponde
    «gia' in corso»."""
    global _update_in_progress
    if _update_in_progress:
        return
    _update_in_progress = True
    _UPDATE_TARBALL.unlink(missing_ok=True)

    def wait_and_update() -> None:
        global _update_in_progress
        try:
            deadline = time.time() + _DEFERRED_UPDATE_WAIT
            while _selfupdate_running():
                if time.time() > deadline:
                    logger.warning("Aggiornamento alla %s: quello di prima e' ancora in corso dopo "
                                   "30 minuti, riprovo al prossimo avvio", tarball_ver or "?")
                    _update_in_progress = False
                    return
                time.sleep(20)
            logger.info("Aggiornamento di prima finito: controllo di nuovo la %s", tarball_ver or "?")
            # Il controllo qui sotto puo' anche rimandare di nuovo (e rimettere
            # il segno lui); se avvia il rebuild il controller verra' sostituito.
            _update_in_progress = False
            if _check_startup_update():
                _update_in_progress = True
        except Exception as exc:
            logger.warning("Aggiornamento rimandato non riuscito: %s", exc)
            _update_in_progress = False

    threading.Thread(target=wait_and_update, name="aggiornamento-rimandato", daemon=True).start()


def _trigger_rebuild() -> tuple[bool, str]:
    """Avvia rebuild e restart del container in un'unità systemd TRANSITORIA.
    Rende (True, "") se l'unita' e' partita, (False, motivo) se no.

    Cruciale: il rebuild NON deve essere figlio del container. Con `docker compose
    up --force-recreate`, Docker ferma il vecchio container e uccide tutti i
    processi del suo cgroup — incluso un eventuale `bash`/`nsenter` lanciato da
    qui. Risultato osservato: build completata, vecchio container fermato, ma il
    nuovo resta in stato "Created" e non parte mai (controller giù, versione
    invariata). `systemd-run` registra il comando come servizio gestito da PID 1,
    fuori dal cgroup del container: sopravvive alla recreate e completa l'avvio.

    Il lavoro lo fa il guardiano sull'host (arfea-controller-guard rebuild,
    Redmine #355): tiene l'immagine in uso come arfea-controller:prev, fa sync
    dopo la build, controlla il codice nell'immagine e aspetta /api/health; se
    il controller nuovo non parte torna a :prev. Toglie immagini e cache orfane
    solo a controller nuovo sano (sulla .19 erano ~2,4 GB su una eMMC da 16 GB).
    Se il guardiano non si installa, resta il comando di prima, con il sync.
    """
    dest = _install_dir()
    ok, msg = ota_install.install_host_guard(dest)
    if ok:
        cmd = ["/bin/bash", ota_install.GUARD_BIN, "rebuild", "--delay"]
    else:
        logger.warning("Rebuild senza guardiano: %s", msg)
        cmd = ["bash", "-c",
               f"sleep 2 && cd {dest} && sync "
               "&& docker compose up -d --build --force-recreate 2>&1 | logger -t arfea-update; "
               "sync; docker image prune -f 2>&1 | logger -t arfea-update; "
               "docker builder prune -f 2>&1 | logger -t arfea-update"]
    # systemd-run senza --wait torna appena l'unita' e' partita: l'esito si
    # guarda. Prima era un Popen senza controllo, e con l'unita' dell'
    # aggiornamento di prima ancora attiva («Unit arfea-selfupdate.service
    # already exists») il controller restava fermo a meta' avvio, convinto di
    # stare per ripartire (Redmine #811).
    try:
        r = subprocess.run([
            "nsenter", "-t", "1", "-m", "-u", "-i", "-n", "-p", "--",
            "systemd-run",
            "--unit=arfea-selfupdate",
            "--collect",            # rimuove l'unità a fine esecuzione (nome riusabile)
            f"--setenv=ARFEA_DIR={dest}",
            *cmd,
        ], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return False, f"systemd-run non eseguito: {exc}"
    if r.returncode != 0:
        # systemd-run colora gli errori anche senza terminale
        msg = re.sub(r"\x1b\[[0-9;]*m", "", r.stderr or r.stdout or "").strip().splitlines()
        return False, (msg[-1] if msg else f"systemd-run codice {r.returncode}")
    return True, ""


def _install_dir() -> Path:
    return Path(config_manager.config.controller.data_path) / "arfea-controller"


def _verify_controller_tarball(update_url: str, tarball_ver: str) -> None:
    """Firma minisign del tarball appena scaricato (Redmine #772), con la
    VERSION del tarball nel trusted comment. SignatureError se non va."""
    ota_signature.OtaTrust(_install_dir()).verify_download(
        update_url, _UPDATE_TARBALL, ota_signature.KIND_CONTROLLER, tarball_ver)


def _build_space_problem() -> str:
    """'' se c'e' spazio per ricostruire l'immagine (Redmine #365), altrimenti il
    motivo: data_path, e la radice di Docker e di containerd sull'host."""
    host = _host_root()
    paths = [Path(config_manager.config.controller.data_path),
             host / "var/lib/docker", host / "var/lib/containerd"]
    try:
        paths.append(host / docker_manager.client.info()["DockerRootDir"].lstrip("/"))
    except Exception:
        pass
    return ota_install.ensure_build_space(paths)


def _startup_ota_housekeeping() -> bool:
    """All'avvio, prima del controllo aggiornamenti (Redmine #355): conferma
    l'aggiornamento in sospeso verso questa versione, porta nelle riparazioni
    quello che il guardiano ha fatto mentre il controller non c'era, e
    installa o aggiorna il guardiano sull'host. True se questo e' il primo avvio
    dopo un aggiornamento del controller."""
    dest = _install_dir()
    updated = False
    try:
        updated = bool(ota_install.confirm(dest, VERSION))
        if updated:
            logger.info("Aggiornamento alla %s confermato: hash registrato", VERSION)
    except OSError as exc:
        logger.warning("Conferma dell'aggiornamento non riuscita: %s", exc)
    for at, msg in ota_install.take_guard_events(dest):
        heal.record(config_manager, "guardiano", f"{msg} (alle {at})")
    ok, msg = ota_install.install_host_guard(dest)
    (logger.info if ok else logger.warning)("Guardiano sull'host: %s", msg)
    return updated


def _repair_install() -> None:
    """File della cartella del controller diversi dal MANIFEST: si riscarica il
    tarball e, se e' della versione in esecuzione, si reinstalla (niente
    rebuild: l'immagine che gira e' buona, altrimenti non saremmo qui)."""
    dest = _install_dir()
    bad = ota_install.verify_installed(dest)
    if not bad:
        return
    logger.error("File del controller rotti (%d): %s", len(bad), ", ".join(bad[:10]))
    what = f"{len(bad)} file del controller rotti ({', '.join(bad[:3])}{', ...' if len(bad) > 3 else ''})"
    update_url = config_manager.config.controller.update_url
    try:
        subprocess.run(["curl", "-fsSL", "-o", str(_UPDATE_TARBALL), update_url],
                       check=True, capture_output=True, timeout=60)
        ver = _tarball_version(_UPDATE_TARBALL)
        if ver != VERSION:
            _UPDATE_TARBALL.unlink(missing_ok=True)
            heal.record(config_manager, "controller", f"{what}: il tarball pubblicato e' la {ver or '?'}, "
                        f"non la {VERSION}, quindi non li reinstallo: serve scripts/ripara-controller.sh")
            return
        try:
            _verify_controller_tarball(update_url, ver)
        except ota_signature.SignatureError as exc:
            _UPDATE_TARBALL.unlink(missing_ok=True)
            heal.record(config_manager, "controller", f"{what}: tarball della {VERSION} rifiutato ({exc}), "
                        "non li reinstallo: serve scripts/ripara-controller.sh")
            return
        new_hash = _compute_file_hash(_UPDATE_TARBALL)
        _extract_and_install(_UPDATE_TARBALL, dest)
        ota_install.write_text_atomic(_get_hash_file(), new_hash)
        heal.record(config_manager, "controller", f"{what}: reinstallati dal tarball della {VERSION}")
    except Exception as exc:
        _UPDATE_TARBALL.unlink(missing_ok=True)
        heal.record(config_manager, "controller", f"{what}, reinstallazione non riuscita: {exc}")


def _nsenter_available() -> bool:
    """Verifica che nsenter possa entrare nei namespaces dell'host (richiede CAP_SYS_ADMIN)."""
    try:
        result = subprocess.run(
            ["nsenter", "-t", "1", "-m", "--", "true"],
            capture_output=True, timeout=5,
        )
        return result.returncode == 0
    except Exception:
        return False


def _check_startup_update() -> bool:
    """Controlla aggiornamenti all'avvio. Ritorna True se un update è stato avviato."""
    update_url = config_manager.config.controller.update_url
    if not update_url:
        # Senza log qui l'OTA disattivato era indistinguibile da "nessun
        # aggiornamento disponibile": il controller restava indietro in silenzio.
        logger.warning("update_url non configurato in arfea.yml: OTA disattivato")
        return False

    logger.info("Controllo aggiornamenti da %s", update_url)

    hash_file = _get_hash_file()

    try:
        result = subprocess.run(
            ["curl", "-fsSL", "-o", str(_UPDATE_TARBALL), update_url],
            capture_output=True, timeout=30,
        )
        if result.returncode != 0:
            logger.warning("Controllo aggiornamenti: download fallito")
            _UPDATE_TARBALL.unlink(missing_ok=True)
            return False

        new_hash = _compute_file_hash(_UPDATE_TARBALL)
        old_hash = hash_file.read_text().strip() if hash_file.exists() else ""

        if new_hash == old_hash:
            logger.info("Nessun aggiornamento disponibile")
            _UPDATE_TARBALL.unlink(missing_ok=True)
            return False

        # Anti-downgrade: applichiamo solo se il tarball è una versione PIÙ RECENTE
        # di quella in esecuzione. Senza questo, una install appena fatta (build dal
        # sorgente) verrebbe sovrascritta al primo avvio dal tarball del server
        # anche se più vecchio/diverso — è esattamente il "torna a 1.4.0" osservato.
        # Registriamo comunque l'hash: così questo stesso tarball non viene più
        # rivalutato ad ogni boot (un tarball NUOVO avrà hash diverso e ripasserà).
        tarball_ver = _tarball_version(_UPDATE_TARBALL)
        if tarball_ver and _version_tuple(tarball_ver) <= _version_tuple(VERSION):
            logger.info(
                "Tarball OTA versione %s <= versione in esecuzione %s: nessun "
                "aggiornamento (niente downgrade).", tarball_ver, VERSION,
            )
            ota_install.write_text_atomic(hash_file, new_hash)
            _UPDATE_TARBALL.unlink(missing_ok=True)
            return False

        # Firma (Redmine #772): senza una firma valida di una chiave fidata il
        # tarball non si installa. Si riprova al prossimo avvio: il server
        # potrebbe avere solo la firma in ritardo.
        try:
            _verify_controller_tarball(update_url, tarball_ver)
        except ota_signature.SignatureError as exc:
            logger.error("Aggiornamento alla %s RIFIUTATO: %s", tarball_ver or "?", exc)
            _set_update_status(SelfUpdateState.FAILED, f"Aggiornamento alla {tarball_ver or '?'} rifiutato: {exc}",
                               from_version=VERSION, to_version=tarball_ver,
                               started_at=datetime.now(), completed_at=datetime.now())
            _UPDATE_TARBALL.unlink(missing_ok=True)
            return False

        # Un tarball che per due volte non e' arrivato a far partire il
        # controller nuovo (build fallita, crash, ritorno a :prev del guardiano)
        # non si riprova a ogni avvio: si aspetta il prossimo (Redmine #355).
        dest = _install_dir()
        tried = ota_install.attempts(dest, new_hash)
        if tried >= ota_install.MAX_ATTEMPTS:
            logger.warning(
                "Tarball OTA %s gia' tentato %d volte senza arrivare alla %s: non lo "
                "riprovo, aspetto il prossimo (o l'aggiornamento a mano).",
                new_hash[:12], tried, tarball_ver or "?",
            )
            _UPDATE_TARBALL.unlink(missing_ok=True)
            return False

        # Pre-flight: senza CAP_SYS_ADMIN, _trigger_rebuild fallirebbe.
        # Meglio non applicare l'update e proseguire con lo startup normale.
        if not _nsenter_available():
            logger.warning(
                "Aggiornamento disponibile ma nsenter non funziona (manca CAP_SYS_ADMIN?). "
                "Skip update, proseguo con startup normale."
            )
            _UPDATE_TARBALL.unlink(missing_ok=True)
            return False

        # Prima di toccare i file: a disco pieno la build muore a meta' e resta
        # tutto mescolato (Redmine #365). Cosi' i file restano quelli di prima.
        why = _build_space_problem()
        if why:
            logger.warning("Aggiornamento alla %s non avviato: %s", tarball_ver or "?", why)
            _set_update_status(SelfUpdateState.FAILED, f"Aggiornamento alla {tarball_ver} non avviato: {why}",
                               from_version=VERSION, to_version=tarball_ver,
                               started_at=datetime.now(), completed_at=datetime.now())
            _UPDATE_TARBALL.unlink(missing_ok=True)
            return False

        # L'aggiornamento che ha installato QUESTO controller e' ancora in corso
        # (il guardiano aspetta la nostra /api/health): uscita una versione
        # nuova nel frattempo, la si fa appena quello finisce. Intanto l'avvio
        # normale: servizi, firewall, watchdog (Redmine #811).
        if _selfupdate_running():
            logger.warning("Aggiornamento alla %s trovato, ma quello di prima e' ancora in corso: "
                           "lo faccio appena finisce", tarball_ver or "?")
            _start_deferred_update(tarball_ver)
            return False

        logger.info("Nuovo aggiornamento trovato, applicazione in corso...")
        # L'hash va in .update_hash solo quando la versione nuova e' partita
        # (ota_install.confirm): un'installazione interrotta si riprende.
        ota_install.write_pending(dest, {"hash": new_hash, "version": tarball_ver,
                                         "attempts": tried + 1,
                                         "at": datetime.now().isoformat(timespec="seconds")})
        _set_update_status(SelfUpdateState.INSTALLING, f"Aggiornamento alla {tarball_ver} all'avvio...",
                           from_version=VERSION, to_version=tarball_ver,
                           started_at=datetime.now(), completed_at=None)
        _extract_and_install(_UPDATE_TARBALL, dest)

        logger.info("Aggiornamento applicato, rebuild e restart...")
        _set_update_status(SelfUpdateState.REBUILDING,
                           "Ricostruzione dell'immagine in corso, puo' richiedere alcuni minuti...")
        ok, why = _trigger_rebuild()
        if not ok:
            # I file nuovi restano su disco e il segno del tentativo pure: al
            # prossimo avvio si riprova. Ora si parte con l'immagine che c'e'.
            logger.error("Aggiornamento alla %s: rebuild non avviato (%s), avvio normale",
                         tarball_ver or "?", why)
            _set_update_status(SelfUpdateState.FAILED,
                               f"Aggiornamento alla {tarball_ver or '?'}: rebuild non avviato ({why})",
                               completed_at=datetime.now())
            _UPDATE_TARBALL.unlink(missing_ok=True)
            return False
        return True

    except Exception as exc:
        logger.warning("Controllo aggiornamenti fallito: %s", exc)
        _UPDATE_TARBALL.unlink(missing_ok=True)
        if _update_status.state in (SelfUpdateState.INSTALLING, SelfUpdateState.REBUILDING):
            _set_update_status(SelfUpdateState.FAILED, f"Aggiornamento fallito: {exc}",
                               completed_at=datetime.now())
        return False


def _do_self_update() -> None:
    """Background task: estrae il tarball GIÀ scaricato/verificato, rebuild e restart."""
    global _update_in_progress
    try:
        dest = _install_dir()
        why = _build_space_problem()
        if why:
            _UPDATE_TARBALL.unlink(missing_ok=True)
            raise RuntimeError(why)
        logger.info("Update: estrazione e installazione...")
        _set_update_status(SelfUpdateState.INSTALLING, "Installazione dei file...")
        _extract_and_install(_UPDATE_TARBALL, dest)
        logger.info("Update: rebuild e restart...")
        # Da qui il controller ricostruisce la propria immagine e si ricrea: sono
        # minuti, su ARM anche parecchi, e nel frattempo risponde ancora QUESTO
        # processo. Senza dirlo, chi guarda la UI vede la versione vecchia e crede
        # che l'aggiornamento non sia passato.
        _set_update_status(SelfUpdateState.REBUILDING,
                           "Ricostruzione dell'immagine in corso, puo' richiedere alcuni minuti...")
        ok, why = _trigger_rebuild()
        if not ok:
            raise RuntimeError(f"rebuild non avviato: {why}")
        logger.info("Update: rebuild avviato, il controller si riavvierà a breve")
    except Exception as exc:
        logger.error("Update fallito: %s", exc)
        _set_update_status(SelfUpdateState.FAILED, f"Aggiornamento fallito: {exc}",
                           completed_at=datetime.now())
    finally:
        _update_in_progress = False


@app.post("/api/system/update", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
async def self_update(background_tasks: BackgroundTasks):
    global _update_in_progress
    if _update_in_progress:
        return OperationResponse(success=False, message="Aggiornamento già in corso")

    update_url = config_manager.config.controller.update_url
    if not update_url:
        raise HTTPException(400, "update_url non configurato in arfea.yml")

    if not _nsenter_available():
        raise HTTPException(
            503, "Aggiornamento non possibile: nsenter non disponibile (manca CAP_SYS_ADMIN)."
        )

    # Scarichiamo subito (tarball di poche decine di KB) per poter confrontare la
    # versione e dare un esito immediato invece di un rebuild "cieco".
    _set_update_status(SelfUpdateState.DOWNLOADING, "Scaricamento aggiornamento...",
                       from_version=VERSION, to_version="",
                       started_at=datetime.now(), completed_at=None)
    try:
        subprocess.run(
            ["curl", "-fsSL", "-o", str(_UPDATE_TARBALL), update_url],
            check=True, capture_output=True, timeout=60,
        )
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
        _UPDATE_TARBALL.unlink(missing_ok=True)
        _set_update_status(SelfUpdateState.FAILED, f"Download aggiornamento fallito: {exc}",
                           completed_at=datetime.now())
        return OperationResponse(success=False, message=f"Download aggiornamento fallito: {exc}")

    # Anti-downgrade anche sull'update manuale: mai tornare a una versione più
    # vecchia; se è identica non c'è nulla da fare.
    tarball_ver = _tarball_version(_UPDATE_TARBALL)
    if tarball_ver and _version_tuple(tarball_ver) < _version_tuple(VERSION):
        _UPDATE_TARBALL.unlink(missing_ok=True)
        msg = (f"Il server offre una versione più vecchia ({tarball_ver}) di quella in "
               f"esecuzione ({VERSION}): aggiornamento annullato per evitare un downgrade.")
        _set_update_status(SelfUpdateState.IDLE, msg, completed_at=datetime.now())
        return OperationResponse(success=False, message=msg)
    if tarball_ver and _version_tuple(tarball_ver) == _version_tuple(VERSION):
        ota_install.write_text_atomic(_get_hash_file(), _compute_file_hash(_UPDATE_TARBALL))
        _UPDATE_TARBALL.unlink(missing_ok=True)
        _set_update_status(SelfUpdateState.IDLE, f"Già aggiornato alla versione {VERSION}.",
                           completed_at=datetime.now())
        return OperationResponse(success=False, message=f"Già aggiornato alla versione {VERSION}.")

    try:
        _verify_controller_tarball(update_url, tarball_ver)
    except ota_signature.SignatureError as exc:
        _UPDATE_TARBALL.unlink(missing_ok=True)
        msg = f"Aggiornamento alla {tarball_ver or '?'} rifiutato: {exc}"
        logger.error("%s", msg)
        _set_update_status(SelfUpdateState.FAILED, msg, completed_at=datetime.now())
        return OperationResponse(success=False, message=msg)

    # Una richiesta a mano riparte da capo coi tentativi; l'hash va in
    # .update_hash solo quando la versione nuova e' partita (Redmine #355).
    ota_install.write_pending(_install_dir(), {
        "hash": _compute_file_hash(_UPDATE_TARBALL), "version": tarball_ver, "attempts": 1,
        "at": datetime.now().isoformat(timespec="seconds")})
    _set_update_status(SelfUpdateState.INSTALLING, f"Aggiornamento alla {tarball_ver} avviato...",
                       to_version=tarball_ver)
    _update_in_progress = True
    background_tasks.add_task(_do_self_update)
    target = f" alla {tarball_ver}" if tarball_ver else ""
    return OperationResponse(success=True, message=f"Aggiornamento{target} avviato, il controller si riavvierà")


@app.get("/api/system/update/status", response_model=SelfUpdateStatus, dependencies=[Depends(verify_api_key)])
def self_update_status():
    """Avanzamento dell'aggiornamento del controller.

    Da interrogare mentre il rebuild e' in corso: fino alla ricreazione del
    container risponde ancora il controller VECCHIO, quindi guardare la versione
    (o /api/health) non dice nulla sull'esito. Dopo il riavvio lo stato viene
    riletto dal file e diventa 'completed' o 'failed'."""
    return _update_status


# ---------------------------------------------------------------------------
# Aggiornamento versioni immagini ("release certificate")
# ---------------------------------------------------------------------------

@app.get("/api/system/releases/check", response_model=ReleaseCheckResult, dependencies=[Depends(verify_api_key)])
def releases_check():
    """Verifica (non distruttiva) se esiste una release certificata più recente."""
    return release_manager.check()


@app.get("/api/system/releases/status", response_model=ReleaseUpdateStatus, dependencies=[Depends(verify_api_key)])
def releases_status():
    """Stato/avanzamento dell'ultimo (o corrente) aggiornamento di versione."""
    return release_manager.status


@app.post("/api/system/releases/apply", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
async def releases_apply(background_tasks: BackgroundTasks, services: str = "", exclude: str = ""):
    """Avvia l'aggiornamento verso l'ultima release certificata.

    ``services`` (opzionale, CSV): limita l'upgrade ai soli software indicati
    (conferma software-per-software). Se assente, aggiorna tutti quelli con una
    versione più recente disponibile. ``exclude`` (opzionale, CSV): li aggiorna
    tutti tranne questi (il widget, Redmine #248). Un servizio legato a uno scelto
    (``requires`` della release) si aggiorna comunque (#1328). I servizi spenti ricevono solo
    il tag, senza download (#247). Operazione su conferma utente: backup,
    migrazioni (solo upgrade completo), recreate con health-gate, rollback se fallisce."""
    if not config_manager.config.controller.releases_url:
        raise HTTPException(400, "releases_url non configurato in arfea.yml")
    # La prenotazione avviene PRIMA di rispondere: due clic ravvicinati non
    # avviano due aggiornamenti in parallelo (lo stato restava "idle" finché il
    # task in background non leggeva il manifest).
    if not release_manager.mark_starting():
        return OperationResponse(success=False, message="Aggiornamento già in corso")

    selected = [s.strip() for s in services.split(",") if s.strip()] or None
    excluded = [s.strip() for s in exclude.split(",") if s.strip()] or None
    background_tasks.add_task(release_manager.run_apply, selected, excluded)
    msg = "Aggiornamento di versione avviato"
    if selected:
        msg += f" (servizi: {', '.join(selected)})"
    if excluded:
        msg += f" (esclusi: {', '.join(excluded)})"
    return OperationResponse(success=True, message=msg)


@app.post("/api/system/releases/decision", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def releases_decision(body: ReleaseDecisionRequest):
    """Risposta a un aggiornamento in attesa (stato awaiting_decision): non c'è
    spazio per il backup, «continue» prosegue senza, «abort» si ferma (Redmine #201)."""
    ok, msg = release_manager.decide(body.choice)
    return OperationResponse(success=ok, message=msg)


@app.post("/api/system/import-ui", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def import_ui():
    """Reimporta i widget/pagine UI in OpenHAB (dal set skeleton bundlato).
    Serve dopo un OTA che porta widget nuovi: l'OTA lo chiama da solo, questo è
    l'aggancio manuale, e install.sh lo usa a fine installazione. Sincrona
    (FastAPI la esegue in un thread): l'attesa di OpenHAB, fino a qualche
    minuto, non deve fermare le altre API."""
    ok, detail = _import_ui_components()
    return OperationResponse(success=ok, message=detail)


# ---------------------------------------------------------------------------
# Addon OpenHAB offline (kar della distribuzione ufficiale)
# ---------------------------------------------------------------------------


@app.get("/api/openhab/addons", response_model=AddonsKarStatus, dependencies=[Depends(verify_api_key)])
def openhab_addons_status():
    """Dice se il pacchetto con tutti gli addon è a bordo, e a che punto è il download."""
    return addons_kar_manager(config_manager).status()


@app.post("/api/openhab/addons/download", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def openhab_addons_download(force: bool = False):
    """Scarica il pacchetto addon (in background: sono ~600 MB).

    Il controller lo fa già da solo all'avvio e alla creazione del container: qui
    è l'aggancio manuale per chi installa la centralina offline e collega la linea
    dopo, o per riscaricarlo (``force=true``) se il file è stato cancellato."""
    ok, msg = addons_kar_manager(config_manager).ensure(force=force)
    return OperationResponse(success=ok, message=msg)


# ---------------------------------------------------------------------------
# Linphone (chiamata di emergenza)
# ---------------------------------------------------------------------------

_OH_UID = 9001
_OH_GID = 9001


def _sh_quote(value) -> str:
    """Quoting sicuro per un valore in un file .env sourced da bash."""
    return "'" + str(value).replace("'", "'\\''") + "'"


def _write_linphone_env(cfg) -> None:
    """Scrive linphone.env nel volume conf di OpenHAB (owner 9001:9001).

    Il file è letto sia dal cont-init.d (registrazione iniziale) sia dallo
    script di chiamata (conf/scripts/linphone_call.sh).
    """
    data_path = Path(config_manager.config.controller.data_path)
    scripts_dir = data_path / "openhab" / "conf" / "scripts"
    scripts_dir.mkdir(parents=True, exist_ok=True)
    env_path = scripts_dir / "linphone.env"

    lines = [
        "# Generato da arfea-controller — NON modificare a mano",
        f"ENABLED={'1' if cfg.enabled else '0'}",
        f"SIP_HOST={_sh_quote(cfg.sip_host)}",
        f"SIP_USER={_sh_quote(cfg.sip_username)}",
        f"SIP_PASS={_sh_quote(cfg.sip_password)}",
        f"EMERGENCY_NUMBER={_sh_quote(cfg.emergency_number)}",
        f"CALL_TIMEOUT={int(cfg.call_timeout)}",
        f"REPEAT={int(cfg.repeat)}",
        f"MESSAGE={_sh_quote(cfg.message)}",
    ]
    env_path.write_text("\n".join(lines) + "\n")
    env_path.chmod(0o640)
    try:
        os.chown(env_path, _OH_UID, _OH_GID)
    except (PermissionError, OSError) as exc:
        logger.warning("chown linphone.env fallito: %s", exc)


@app.get("/api/linphone/config", dependencies=[Depends(verify_api_key)])
def get_linphone_config():
    """Configurazione linphone. La password non viene esposta (solo has_password)."""
    cfg = config_manager.config.linphone
    data = cfg.model_dump()
    data["sip_password"] = ""
    data["has_password"] = bool(cfg.sip_password)
    return data


@app.put("/api/linphone/config", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def update_linphone_config(body: LinphoneConfigUpdate):
    data = body.model_dump(exclude_none=True)
    # password vuota = mantieni quella esistente
    if data.get("sip_password", None) == "":
        data.pop("sip_password")
    cfg = config_manager.set_linphone_config(data)
    _write_linphone_env(cfg)
    return OperationResponse(success=True, message="Configurazione linphone salvata")


@app.get("/api/linphone/status", dependencies=[Depends(verify_api_key)])
def get_linphone_status():
    cfg = config_manager.config.linphone
    registration = docker_manager.linphone_status() if cfg.enabled else "disabled"
    return {
        "enabled": cfg.enabled,
        "configured": bool(cfg.sip_host and cfg.sip_username and cfg.emergency_number),
        "registration": registration,
    }


# ---------------------------------------------------------------------------
# HABApp: funzioni attive e configurazione degli impianti (params)
#
# Le regole/librerie arrivano con l'OTA del controller (arfea-controller/habapp/
# <ver>/) e vengono deployate in openhab/conf/habapp per le sole funzioni scelte
# qui. La configurazione dei singoli impianti (quali termostati, quali zone di
# irrigazione, quali carichi) sta nei params, editabili da questi endpoint senza
# mettere le mani sui file via Samba.
# ---------------------------------------------------------------------------

@app.get("/api/habapp/status", response_model=HABAppStatus, dependencies=[Depends(verify_api_key)])
def get_habapp_status():
    return habapp_manager.status()


@app.put("/api/habapp/functions", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def set_habapp_functions(body: HABAppFunctionsUpdate):
    """Sceglie le funzioni attive e le applica subito.

    Il deploy dei sorgenti avviene alla creazione del container, quindi qui si
    ricrea habapp: un restart non basterebbe a fargli caricare regole nuove.
    """
    try:
        functions = habapp_manager.set_functions(body.functions)
    except ValueError as exc:
        raise HTTPException(400, str(exc))

    svc = config_manager.config.services.get("habapp")
    if svc is None or not svc.enabled:
        return OperationResponse(
            success=True,
            message="Funzioni salvate. Verranno applicate quando abiliterai HABApp.",
            details={"functions": functions},
        )

    # La recreate fa passare da _ensure_default_config -> provisioning HABApp.
    result = docker_manager.recreate_service("habapp")
    prov_ok, prov_msg = habapp_last_provision()

    details: dict = {"functions": functions}
    if not prov_ok and prov_msg:
        details["warning"] = prov_msg
    return OperationResponse(
        success=result.success,
        message=("Funzioni applicate, HABApp ricreato" if result.success
                 else f"Funzioni salvate ma HABApp non riparte: {result.message}"),
        details=details,
    )


@app.post("/api/habapp/provision", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def provision_habapp():
    """Rigenera la config di HABApp (token compreso) e lo ricrea.

    E' il percorso di recupero esplicito per l'unico guasto che il controller
    non puo' evitare: il token si conia solo se OpenHAB e' su, con l'utente
    admin gia' creato. Se al momento dell'attivazione non lo era, senza questo
    l'unico modo per riprovare era ri-applicare le funzioni (poco ovvio) o
    riavviare il controller.
    """
    ok, msg = habapp_manager.provision()
    if not ok:
        return OperationResponse(success=False, message=msg)

    svc = config_manager.config.services.get("habapp")
    if svc is None or not svc.enabled:
        return OperationResponse(
            success=True,
            message="Config HABApp rigenerata. Verrà usata quando abiliterai HABApp.",
        )

    result = docker_manager.recreate_service("habapp")
    return OperationResponse(
        success=result.success,
        message=("Token rigenerato, HABApp ricreato" if result.success
                 else f"Token rigenerato ma HABApp non riparte: {result.message}"),
    )


@app.get("/api/habapp/params/{function}", dependencies=[Depends(verify_api_key)])
def get_habapp_params(function: str):
    """YAML grezzo del file params di una funzione."""
    try:
        content = habapp_manager.read_params(function)
    except KeyError:
        raise HTTPException(404, f"Funzione HABApp sconosciuta: '{function}'")
    return {"function": function, "content": content}


@app.put("/api/habapp/params/{function}", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def put_habapp_params(function: str, body: HABAppParamsUpdate):
    """Salva un file params (validato) e riavvia HABApp per applicarlo.

    Il riavvio e' esplicito: solo irrigation.py dichiara `reloads on:
    params/irrigation.yml`, quindi per le altre funzioni un salvataggio da solo
    non avrebbe alcun effetto visibile — peggio che inutile, ingannevole.
    """
    try:
        habapp_manager.write_params(function, body.content)
    except KeyError:
        raise HTTPException(404, f"Funzione HABApp sconosciuta: '{function}'")
    except ValueError as exc:
        raise HTTPException(400, str(exc))

    status = docker_manager.get_service_status("habapp")
    if status.state.value != "running":
        return OperationResponse(success=True, message="Configurazione salvata (HABApp non è in esecuzione)")

    result = docker_manager.restart_service("habapp")
    return OperationResponse(
        success=result.success,
        message=("Configurazione salvata, HABApp riavviato" if result.success
                 else f"Configurazione salvata ma riavvio fallito: {result.message}"),
    )


def _same_number(a: str, b: str) -> bool:
    """Stesso numero di telefono, a meno di spazi, trattini, punti e parentesi."""
    norm = lambda s: re.sub(r"[\s\-./()]", "", s or "")  # noqa: E731
    return bool(norm(a)) and norm(a) == norm(b)


@app.post("/api/linphone/call", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
async def linphone_call(
    request: Request,
    background_tasks: BackgroundTasks,
    number: str | None = None,
    message: str | None = None,
):
    """Avvia una chiamata di emergenza. number/message opzionali sovrascrivono i default.

    Con la chiave di OpenHAB si chiama solo il numero configurato nel controller
    (Redmine #766): chi prende OpenHAB non deve poter far chiamare un numero a
    pagamento. Con la chiave completa il numero resta libero."""
    cfg = config_manager.config.linphone
    # prima il permesso, poi lo stato di linphone
    if (getattr(request.state, "key_scope", "") == "openhab" and number
            and not _same_number(number, cfg.emergency_number)):
        raise HTTPException(403, "Con la chiave di OpenHAB si chiama solo il numero di "
                                 "emergenza configurato nel controller")
    if not cfg.enabled:
        raise HTTPException(400, "linphone non abilitato")
    num = number or cfg.emergency_number
    msg = message or cfg.message
    if not num:
        raise HTTPException(400, "nessun numero di emergenza configurato")
    background_tasks.add_task(docker_manager.linphone_call, num, msg)
    return OperationResponse(success=True, message=f"Chiamata avviata verso {num}")


# ---------------------------------------------------------------------------
# Backup
# ---------------------------------------------------------------------------

@app.post("/api/backup/run", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
async def run_backup(background_tasks: BackgroundTasks):
    background_tasks.add_task(backup_manager.run_backup)
    return OperationResponse(success=True, message="Backup started")


def _webdav_is_set(v: str) -> bool:
    """Un campo WebDAV col segnaposto del template (CAMBIARE-CON-...) vale come vuoto."""
    return bool(v) and not v.startswith("CAMBIARE")


@app.get("/api/backup/config", dependencies=[Depends(verify_api_key)])
def get_backup_config():
    """Destinazione del backup, per il modulo della Web UI. La password WebDAV
    non esce MAI (solo has_password); i segnaposto del template tornano vuoti."""
    b = config_manager.config.backup
    host = ""
    if _webdav_is_set(b.webdav_url):
        try:
            from urllib.parse import urlparse
            host = urlparse(b.webdav_url).hostname or ""
        except Exception:
            host = ""
    return {
        "configured": (_webdav_is_set(b.webdav_url) and _webdav_is_set(b.webdav_user)
                       and _webdav_is_set(b.webdav_password)),
        "host": host,
        "webdav_url": b.webdav_url if _webdav_is_set(b.webdav_url) else "",
        "webdav_user": b.webdav_user if _webdav_is_set(b.webdav_user) else "",
        "has_password": _webdav_is_set(b.webdav_password),
    }


@app.put("/api/backup/config", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
def update_backup_config(body: BackupConfigUpdate):
    """Imposta la destinazione WebDAV del backup (Redmine #261). Vale dal backup
    successivo, senza riavvio."""
    if backup_manager.status.state not in (BackupState.IDLE, BackupState.COMPLETED,
                                           BackupState.FAILED):
        raise HTTPException(409, "Backup o ripristino in corso: riprova quando ha finito")
    data = body.model_dump(exclude_none=True)
    if data.get("webdav_password", None) == "":
        data.pop("webdav_password")   # vuota = mantieni quella attuale
    try:
        cfg = config_manager.set_backup_config(data)
    except ValueError as exc:
        raise HTTPException(400, str(exc))
    msg = ("Destinazione WebDAV salvata" if cfg.webdav_url
           else "WebDAV tolto: il backup resta solo sulla centralina")
    return OperationResponse(success=True, message=msg)


@app.get("/api/backup/status", response_model=BackupStatus, dependencies=[Depends(verify_api_key)])
def get_backup_status():
    return backup_manager.status


def _latest_backup() -> Path | None:
    data_path = Path(config_manager.config.controller.data_path)
    return BackupManager.latest_local(data_path / "arfea-controller" / "backups")


@app.get("/api/backup/list", dependencies=[Depends(verify_api_key)])
def list_backups():
    """L'ultimo backup sulla centralina: e' l'unico che resta, e l'unico che si
    puo' ripristinare (Redmine #767). Lo storico sta sul WebDAV, in solo
    caricamento: da qui non si legge."""
    latest = _latest_backup()
    if latest is None:
        return []
    m = re.search(r"arfea-backup-(\d{4}-\d{2}-\d{2})_(\d{2})(\d{2})", latest.name)
    return [{
        "name": latest.name,
        "size_mb": round(latest.stat().st_size / 1024 / 1024, 1),
        "date": f"{m.group(1)} {m.group(2)}:{m.group(3)}" if m else "",
    }]


# I backup NON si scaricano (Redmine #767): contengono chiavi, token e
# credenziali, e un utente qualsiasi della Web UI non deve poterli leggere. Il
# download col link a tempo (#302) e' stato tolto nel 1.9.0.


@app.post("/api/backup/restore", response_model=OperationResponse, dependencies=[Depends(verify_api_key)])
async def run_restore(background_tasks: BackgroundTasks, backup_name: str = ""):
    """Ripristina l'ultimo backup della centralina (Redmine #767). Niente nome
    libero, niente archivi da fuori, niente WebDAV: se arriva un nome, deve
    essere quello dell'ultimo backup."""
    latest = _latest_backup()
    if latest is None:
        raise HTTPException(404, "Nessun backup sulla centralina")
    if backup_name and backup_name != latest.name:
        raise HTTPException(400, f"Si ripristina solo l'ultimo backup: {latest.name}")
    if backup_manager.status.state not in (BackupState.IDLE, BackupState.COMPLETED,
                                           BackupState.FAILED):
        raise HTTPException(409, "Backup o ripristino in corso: riprova quando ha finito")
    background_tasks.add_task(backup_manager.run_restore)
    return OperationResponse(success=True, message=f"Ripristino da '{latest.name}' avviato")


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _read_host_file(relative_path: str) -> str:
    """Read a file from the host filesystem via bind-mounted /host/proc or /host/sys."""
    for base in ["/host"]:
        full = Path(base) / relative_path
        if full.exists():
            return full.read_text()
    return ""


def _read_proc1_file(path: str) -> str:
    """Read a file from the host's root filesystem via /proc/1/root (requires pid:host)."""
    full = Path(f"/proc/1/root{path}")
    try:
        return full.read_text()
    except OSError:
        return ""


def _detect_ip(interfaces: list[str]) -> str:
    """Detect the first available IPv4 address among the given interfaces.

    Reads from /proc/1/net/ (host's PID 1 network namespace, thanks to pid:host)
    and correlates route entries with interface addresses.
    """
    # Step 1: find which of our target interfaces appear in the host's route table
    # /proc/1/net/route has the host's routing table (PID 1 = host init)
    try:
        route_lines = Path("/proc/1/net/route").read_text().splitlines()[1:]
    except OSError:
        logger.warning("Cannot read /proc/1/net/route")
        return "N/A"

    active_ifaces = set()
    for line in route_lines:
        parts = line.split()
        if parts and parts[0] in interfaces:
            active_ifaces.add(parts[0])

    if not active_ifaces:
        return "N/A"

    # Step 2: parse /proc/1/net/fib_trie to find LOCAL addresses
    # and match them against the subnets from the route table
    try:
        fib_content = Path("/proc/1/net/fib_trie").read_text()
    except OSError:
        logger.warning("Cannot read /proc/1/net/fib_trie")
        return "N/A"

    # Collect all LOCAL /32 IPs from fib_trie
    local_ips: list[str] = []
    lines = fib_content.splitlines()
    for i, line in enumerate(lines):
        stripped = line.strip()
        if stripped.startswith("|-- "):
            ip_candidate = stripped[4:].strip()
            # Check next lines for "/32 host LOCAL"
            for j in range(i + 1, min(i + 3, len(lines))):
                next_line = lines[j].strip()
                if "/32 host LOCAL" in next_line:
                    local_ips.append(ip_candidate)
                    break
                if next_line.startswith("|--") or next_line.startswith("+--"):
                    break

    # Step 3: match route entries to find the IP for our target interfaces
    # Parse route table: each entry has iface, destination (hex), gateway (hex)
    for iface in interfaces:
        if iface not in active_ifaces:
            continue
        for route_line in route_lines:
            parts = route_line.split()
            if len(parts) < 8 or parts[0] != iface:
                continue
            # Decode the subnet from the route entry
            try:
                dest_hex = parts[1]
                mask_hex = parts[7]
                dest_int = int(dest_hex, 16)
                mask_int = int(mask_hex, 16)
            except ValueError:
                continue

            # Skip default routes (mask=0 matches everything)
            if mask_int == 0:
                continue

            # Find a LOCAL IP that falls within this subnet
            for ip_str in local_ips:
                ip_parts = ip_str.split(".")
                if len(ip_parts) != 4:
                    continue
                try:
                    ip_int = (int(ip_parts[3]) << 24 | int(ip_parts[2]) << 16 |
                              int(ip_parts[1]) << 8 | int(ip_parts[0]))
                except ValueError:
                    continue
                if (ip_int & mask_int) == dest_int:
                    # Skip network/broadcast addresses
                    if ip_str.endswith(".0") or ip_str.endswith(".255"):
                        continue
                    return ip_str

    return "N/A"


def _get_external_ip() -> str:
    try:
        response = httpx.get("https://ipinfo.io/ip", timeout=5)
        if response.status_code == 200:
            return response.text.strip()
    except httpx.HTTPError:
        pass
    return "N/A"
