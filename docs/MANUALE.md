# ARFEA — Manuale unico

Documentazione operativa completa del sistema domotico ARFEA: installazione,
aggiornamenti, uso dei componenti, comandi Docker e risoluzione dei problemi.
Questo è **l'unico manuale**: se cerchi istruzioni, sono qui.

> Convenzione: i comandi contrassegnati `# sulla board` vanno eseguiti sulla
> centralina (via SSH o console); quelli `# sul PC` sul computer di chi pubblica
> le release.

## Indice

1. [Cos'è e architettura](#1-cosè-e-architettura)
2. [Installazione da zero](#2-installazione-da-zero)
3. [Configurazione: arfea.yml](#3-configurazione-arfeayml)
4. [Aggiornamenti](#4-aggiornamenti)
5. [Comandi Docker comuni](#5-comandi-docker-comuni)
6. [Uso dei componenti](#6-uso-dei-componenti)
7. [Interfaccia web e API REST](#7-interfaccia-web-e-api-rest)
8. [Backup e ripristino](#8-backup-e-ripristino)
9. [Sicurezza](#9-sicurezza)
10. [Risoluzione problemi comuni](#10-risoluzione-problemi-comuni)
11. [Struttura file e riferimenti](#11-struttura-file-e-riferimenti)

---

## 1. Cos'è e architettura

**ARFEA Controller** è un orchestratore Docker leggero (FastAPI/Python) per
centraline domotiche basate su OpenHAB. Gestisce ciclo di vita dei servizi,
backup/ripristino, rete, reboot dell'OS e aggiornamenti, via REST API e web UI.

```
  Host (ODROID-C4 / Armbian o Ubuntu Server)
  ┌─────────────────────────────────────────────────────────┐
  │  docker-compose.yml  →  SOLO il controller               │
  │  ┌────────────────────┐                                  │
  │  │ arfea-controller   │  porta 8888                      │
  │  │ (FastAPI)          │  monta /var/run/docker.sock       │
  │  └─────────┬──────────┘  pid: host + nsenter (host ops)  │
  │            │ Docker API                                   │
  │            ▼  crea/gestisce dinamicamente                 │
  │  openhab(8080,host) · mosquitto(1883)                     │
  │  habapp · zwave-js-ui(8091) · zigbee2mqtt(8090)          │
  │  node-red(1880) · otbr(Thread/Matter)                    │
  └─────────────────────────────────────────────────────────┘
  Dati persistenti: /opt/docker_store/
```

> ⚠️ **Punto chiave da cui derivano molte cose:** l'unico servizio nel
> `docker-compose.yml` è il **controller**. Tutti gli altri container li crea e
> gestisce il controller via Docker API a partire da `arfea.yml`. Quindi
> `docker compose restart openhab` **non funziona** (openhab non è nel compose):
> per gestirlo usa la API del controller o i comandi `docker` diretti (vedi
> [§5](#5-comandi-docker-comuni)).

---

## 2. Installazione da zero

### 2.1 Prerequisiti (centralina già preparata)

L'installer assume un host **già pronto**:
- Docker + plugin `docker compose` installati e attivi.
- Cartella dati `/opt/docker_store`; per OpenHAB i file devono essere di
  proprietà **UID/GID 9001**.
- Eventuali **porte seriali** (Z-Wave/Zigbee/Modbus/Thread) già identificate.
- `curl`, `tar`/`xz`, `python3`; esecuzione come **root** (sudo).
- Rete con uscita internet (pull immagini Docker).

> **Provisioning host**: se parti da una board vergine devi prima preparare OS,
> utenti (`openhab` uid/gid 9001), Docker ed eventuale VPN. Questa fase è
> specifica dell'hardware e **non** è coperta da questo repository.

### 2.2 Installazione (`install.sh`)

Da una copia del repository, sulla centralina preparata:

```bash
sudo ./scripts/install.sh
```

L'installer chiede (o legge da variabili d'ambiente): **API Key** (generata se
non fornita), **URL OTA** e **manifest `releases.json`** (opzionali; vuoti =
funzione OTA disattivata), **WebDAV** per il backup (opzionale), **servizi
opzionali** (habapp, zwave-js-ui, zigbee2mqtt, node-red, otbr) e i relativi
**device seriali**. Poi crea le cartelle, configura `arfea.yml`, deploya lo
skeleton OpenHAB, avvia lo stack, crea l'utente admin OpenHAB (password
**generata** e salvata solo in locale in
`/opt/docker_store/arfea-controller/.credentials`, chmod 600) e importa i widget UI.

Prima di creare l'admin l'installer aspetta che la console di OpenHAB esegua
davvero i comandi `openhab:*` (al primo avvio per un po' rispondono «Command not
found»). Se l'admin c'è già, perché qualcuno l'ha creato dalla UI di OpenHAB
mentre l'installazione girava, la password resta quella scelta lì e in
`.credentials` non ne finisce una inventata (`OPENHAB_ADMIN_STATE=esistente`).
La pagina **«Arfea controller»** e il suo widget li importa il controller
(`POST /api/system/import-ui`): sull'host non serve PyYAML. Se in quel momento
non ci riesce (OpenHAB lento al primo avvio, admin non ancora creato), dal
controller **1.8.18** ritenta da solo ogni 10 minuti finché non riesce (Redmine
#384).

**Installazione non-interattiva** (automazioni/provisioning):

```bash
sudo ARFEA_NONINTERACTIVE=1 \
     ARFEA_SERVICES="habapp,zwave-js-ui" \
     ARFEA_UPDATE_URL="https://cloud.domoticaundici.it/ota/arfea-controller.tar.xz" \
     ARFEA_RELEASES_URL="https://cloud.domoticaundici.it/ota/releases.json" \
     ARFEA_ZWAVE_DEVICE="/dev/ttyACM0" \
     ./scripts/install.sh
```

Variabili: `ARFEA_API_KEY`, `ARFEA_SERVICES`, `ARFEA_UPDATE_URL`,
`ARFEA_RELEASES_URL`, `ARFEA_WEBDAV_URL/USER/PASS`, `ARFEA_ZWAVE_DEVICE`,
`ARFEA_ZIGBEE_DEVICE`, `ARFEA_MODBUS_DEVICE`, `ARFEA_OTBR_DEVICE`,
`ARFEA_OTBR_INFRA_IF`, `ARFEA_DATA_PATH`.

> **OTBR (Thread/Matter)** richiede preparazione host aggiuntiva (IPv6, avahi/
> bluez, `chip-tool`) non gestita dall'installer.

### 2.3 Installazione manuale

```bash
# sulla board
# 1. Cartelle
mkdir -p /opt/docker_store/arfea-controller/{config,backups}
mkdir -p /opt/docker_store/mosquitto/{config,data,log}
mkdir -p /opt/docker_store/openhab /opt/docker_store/zwave-js-ui /opt/docker_store/node-red

# 2. Copia i file del controller (dal repo o dal tarball estratto)
cp -r arfea-controller/* /opt/docker_store/arfea-controller/

# 3. Personalizza arfea.yml (api_key unica, WebDAV, servizi abilitati, seriali)
nano /opt/docker_store/arfea-controller/config/arfea.yml

# 4. Build e avvio (solo il controller: crea lui gli altri container)
cd /opt/docker_store/arfea-controller
docker compose build && docker compose up -d
```

Il controller crea la rete Docker `domotica` e avvia i servizi abilitati.

> Utente generico della repo (senza cloud ARFEA): imposta i tuoi URL in
> `arfea.yml` (`update_url`, `releases_url`, `webdav_*`) **prima** di generare il
> tarball, oppure modificali sulla board.

---

## 3. Configurazione: arfea.yml

`/opt/docker_store/arfea-controller/config/arfea.yml` è il cuore della
configurazione. **Non viene mai sovrascritto dall'OTA** (vedi [§4](#4-aggiornamenti))
ed è protetto anche da un backup off-config automatico (controller ≥ 1.4.0).

### Sezioni

**controller** — impostazioni del controller
```yaml
controller:
  port: 8888
  data_path: /opt/docker_store
  log_level: info
  api_key: "CAMBIARE-CON-CHIAVE-UNICA"   # richiesta per accesso da LAN
  update_url:   "https://.../ota/arfea-controller.tar.xz"  # self-update codice
  releases_url: "https://.../ota/releases.json"            # versioni immagini
  release: "2026.06"
  log_driver: "json-file"   # o "journald": log dei container nel journal (dal 1.8.20)
```

`log_driver` dice dove finiscono i log dei container che crea il controller:
`json-file` (default) in un file accanto al container, al massimo `log_max_size`;
`journald` nel journal dell'host. Sulle Raspberry il journal sta in RAM e così i log
non consumano la microSD ([§4.9](#49-raspberry-pi-col-controller)). Vale per i
container creati o ricreati dopo il cambio.

**network** — rete Docker dei servizi
```yaml
network:
  name: domotica
  subnet: 172.11.0.0/24
  gateway: 172.11.0.1
```

**backup** — WebDAV per l'upload degli archivi
```yaml
backup:
  # Condivisione pubblica Nextcloud: l'indirizzo WebDAV, non il link /s/<token>
  webdav_url: "https://cloud.example.com/public.php/dav/files/<token>"
  webdav_user: "<token>"
  webdav_password: "password della condivisione"
  exclude_paths:
    - "/opt/docker_store/arfea-controller/backups"
```

**dependencies** — auto-dipendenze tra servizi
```yaml
dependencies:
  - when_any_enabled: [zwave-js-ui, zigbee2mqtt]
    then_enable: mosquitto
```

**access_point** — access point wifi di emergenza (vedi [6.11](#611-rete-lan-wifi-e-access-point))
```yaml
access_point:
  enabled: true
  ssid: ""                     # vuoto = ARFEA-<ultime 4 cifre del MAC wifi>
  password: ""                 # vuoto = generata dal controller al primo avvio
  address: 192.168.200.1/24    # deve stare in 192.168.0.0/16
  grace_seconds: 120           # rete wifi assente da quanto prima di accendere l'AP
  retry_seconds: 300           # con l'AP acceso, ogni quanto riprova la rete
```
Si configura anche dalla Web UI. La LAN e la rete wifi invece **non** stanno
qui: vivono nei profili di NetworkManager sull'host (`arfea-lan`, `arfea-wifi`).

**services** — definizione di ogni container (`image`, `volumes`, `ports`,
`environment`, `devices`, `group_add`, `cap_add`, ...). I valori di
`environment` sono sempre stringhe: `true`/`8080` scritti senza virgolette
vengono convertiti (controller ≥ 1.8.0; prima mandavano il controller in crash
loop).

### Tipi di servizio

| Tipo | Comportamento |
|---|---|
| **core** (`core: true`) | Sempre attivo, non disattivabile (openhab) |
| **auto-dipendenza** | Attivato dalle regole `dependencies` (mosquitto) |
| **opzionale** | Attivabile/disattivabile dall'utente (habapp, zwave, zigbee, node-red, otbr) |

### Device seriali (importante)

I device fisici vanno mappati nel container che li usa, con `devices:`.
`network_mode: host` **non** condivide i device: vanno passati comunque.

| Uso | Nome device nel container | Note |
|---|---|---|
| Z-Wave | `/dev/zwave` | symlink/nome libero, mappato dall'host |
| Zigbee | `/dev/zigbee` | symlink/nome libero |
| Thread/Matter (otbr) | `/dev/ttyTHREAD` | regola udev nRF52840 |
| **Modbus (OpenHAB)** | **`/dev/ttyXXX`** (es. `/dev/ttyUSB0`) | **DEVE** essere un vero `/dev/ttyXXX`: la libreria seriale di OpenHAB (nrjavaserial) non accetta symlink arbitrari |

La colonna qui sopra è il nome **dentro il container**. Dal lato dell'**host** si usa
sempre il nome stabile in `/dev/serial/by-id/`, mai `/dev/ttyUSB0`/`/dev/ttyACM0`:
quelli li assegna il kernel nell'ordine in cui trova gli adattatori, e con due
adattatori USB un riavvio può scambiarli. Su un impianto, dopo un riavvio, OpenHAB ha
parlato Modbus con la chiavetta Z-Wave e zwave-js-ui con il cavo RS485 per un mese
(Redmine #243). Il by-id è anche descrittivo
(`usb-FTDI_USB-RS485_Cable_…`, `usb-SONOFF_…_ZWave_Dongle_…`): si vede a colpo
d'occhio quale dispositivo va a quale servizio. `ls -l /dev/serial/by-id/` sull'host
dice a quale tty corrisponde oggi ciascuno.

Esempio (servizio openhab):
```yaml
    group_add:
      - "20"                              # gruppo dialout dell'host
    devices:
      # Modbus RTU: nome stabile sull'host, /dev/ttyUSB0 nel container
      - "/dev/serial/by-id/usb-FTDI_USB-RS485_Cable_ABC12345-if00-port0:/dev/ttyUSB0"
    environment:
      EXTRA_JAVA_OPTS: "-Duser.timezone=Europe/Rome -Djna.nosys=true -Dgnu.io.rxtx.SerialPorts=/dev/ttyUSB0"
```

Dal controller **1.8.8** la Web UI avvisa (card *Da guardare* e pagina
*Dispositivi*) quando un servizio acceso usa il nome del kernel e la porta ha un
by-id. Dice quale dispositivo c'è **oggi** dietro quel nome e propone *Usa il nome
stabile*. Prima di premerlo controlla che quel dispositivo sia quello giusto per il
servizio: se le porte si sono già scambiate, il by-id proposto sarebbe quello
sbagliato e va scelto l'altro. Lo stesso elenco arriva da
`GET /api/system/serial-devices/warnings`.

**ODROID-C4 con Armbian: `/dev/ttyAML1`.** La UART dei pin 8 e 10 (modulo Z-Wave,
XBee di Undici) esiste solo con l'overlay che mette `install.sh`
(`meson-g12b-odroid-uart-ee-a.dtbo`). Lo script lo copiava in
`/boot/dtb/amlogic/overlay/`, la cartella del pacchetto del kernel: dopo un
`apt upgrade` col kernel nuovo, al riavvio la seriale non c'era più e zwave-js-ui
restava senza controller (Redmine #397). Ora sta in `/boot/overlay-user/` con
`user_overlays=` in `/boot/armbianEnv.txt`, dove un aggiornamento non lo tocca. Per
le centraline installate prima, e dopo ogni giro di aggiornamenti:
```bash
./scripts/ripara-ttyaml1.sh --ip 10.0.0.2-70            # prova a vuoto: chi l'ha persa, chi la perderà
./scripts/ripara-ttyaml1.sh --ip 10.0.0.2-70 --apply    # overlay in overlay-user, riavvio dove manca
```
L'`--apply` prova prima l'overlay sul dtb del kernel installato (`fdtoverlay`), tiene
una copia di `armbianEnv.txt` in `/root`, riavvia solo dove `/dev/ttyAML1` manca (non
durante backup, release o self-update) e aspetta la centralina. Il riavvio da solo non
basta: zwave-js-ui, creato dal controller mentre la seriale mancava, è nato senza
`/dev/zwave` e Docker fa ripartire quello (`Failed to open the serial port ... cannot
open /dev/zwave`, Redmine #388). Lo script confronta i servizi che in `arfea.yml`
mappano ttyAML1 coi loro container, ricrea dal controller quelli rimasti senza e
controlla nei log che aprano la seriale. Si lancia anche su una centralina sola (`--centralina <alias>`)
o dalla centralina stessa (`sudo bash ripara-ttyaml1.sh --qui`).

Dal controller 1.9.11 (Redmine #539) il controller guarda gli stessi casi e avvisa,
senza toccare `/boot`: riga nel log all'avvio, stato nella card *Dispositivi* e, se un
servizio acceso o Undici usa ttyAML1, un avviso in *Da guardare*. L'avviso più
importante arriva **prima** del guasto: kernel nuovo installato e non ancora avviato,
senza l'overlay («al prossimo riavvio ttyAML1 sparisce»). Lo stato completo:
`curl -H "X-API-Key: $K" localhost:8888/api/system/ttyaml1`. La correzione resta lo
script qui sopra.

> Modificare `devices`/`environment` richiede un **recreate** del container, non
> un semplice restart (vedi [§5.4](#54-restart-vs-recreate)).

---

## 4. Aggiornamenti

### 4.1 I due canali (capirli è fondamentale)

Il sistema ha **due canali di aggiornamento distinti**, da non confondere:

| | **Aggiorna controller** | **Aggiorna versione (release)** |
|---|---|---|
| Cosa aggiorna | Codice di arfea-controller + file skeleton OpenHAB (items, regole JS, widget) | Le **immagini Docker** dei software (OpenHAB, HABApp, Z-Wave JS UI, ...) |
| Come | Scarica `arfea-controller.tar.xz` da `update_url` | Legge il manifest `releases.json` da `releases_url` |
| Cosa NON tocca | **Mai** `arfea.yml` | Solo i tag `image:` in `arfea.yml` (scrittura chirurgica), su conferma |
| Trigger UI | pulsante *"Aggiorna controller"* | card *"Aggiornamenti"* → *"Applica aggiornamento"* |
| Endpoint | `POST /api/system/update` | `POST /api/system/releases/apply` |

> ⚠️ **"Aggiorna controller" NON aggiorna OpenHAB.** Per portare OpenHAB da
> 5.2.0 a 5.2.1 si usa il secondo canale (release certificate).

### 4.2 Aggiornare il controller

**Prerequisito:** `update_url` valorizzato in `arfea.yml`. Non deve **mai** restare
vuoto, perché una centralina senza non riceve più l'OTA e nessuno se ne accorge: dal
controller **1.8.2**, se lo trova vuoto all'avvio lo rimette al default
(`https://cloud.domoticaundici.it/ota/arfea-controller.tar.xz`) e lo salva. Su un
controller più vecchio col campo vuoto va scritto a mano in `arfea.yml`, seguito da
`docker compose restart arfea-controller`: senza URL non può scaricare la versione
che si ripara da sola.

Stesso discorso per il segnaposto `https://YOUR-SERVER.example.com/...`, che la repo
pubblica metteva al posto dell'host vero fino al 17/07/2026: chi ha installato da
quel clone se lo ritrova in `update_url` o `releases_url` (su un impianto era in
`releases_url`, che così non vedeva nessuna release). Dal controller **1.8.8** vale come
vuoto e all'avvio torna al default; prima va corretto a mano.

- **Automatico all'avvio:** il controller scarica il tarball, confronta l'hash
  SHA256 con l'ultimo applicato (`.update_hash`) e, se diverso, lo applica e si
  riavvia. Se l'hash è invariato non fa nulla.
- **Manuale da UI:** pulsante *"Aggiorna Controller"* nella sezione Sistema.
- **Manuale da terminale** (dal controller **1.9.15**, Redmine #1330): fa la stessa cosa
  del pulsante, mostra i passi e aspetta la fine.
  ```bash
  # sulla board
  sudo bash /opt/docker_store/arfea-controller/scripts/update.sh           # aggiorna
  sudo bash /opt/docker_store/arfea-controller/scripts/update.sh --stato   # versione e ultimo esito
  ```
- **Manuale da API:**
  ```bash
  # sulla board (K = la API key, vedi §7)
  curl -H "X-API-Key: $K" -X POST http://localhost:8888/api/system/update
  journalctl -t arfea-update -f          # segui il rebuild
  ```

**Processo** (dal controller **1.8.16**, Redmine #355): download → confronto hash →
estrazione **saltando `config/`** in una cartella di appoggio accanto al controller
(`.update-staging/`) → `sync` e controllo di ogni file col `MANIFEST.sha256` del
tarball → skeleton in OpenHAB, file per file con un rename e solo se cambia → le
cartelle si scambiano con un rename (le vecchie in `.update-prev/`) → `sync` →
rebuild fatto dal **guardiano** sull'host (`arfea-controller-guard rebuild`, in
un'unità **systemd transitoria**, così sopravvive al riavvio del container
stesso) → riavvio col nuovo codice → solo allora l'hash va in `.update_hash`.

Perché così: su un impianto la corrente è mancata pochi secondi dopo un
self-update (Redmine #354). ext4 teneva ancora in memoria i file appena scritti:
`app/`, `habapp/`, `templates/` e l'immagine appena costruita sono rimasti a 0
byte, e Docker ha scartato il container nuovo («failed to load container mount»
nel journal di docker). Niente controller, e nessuno che lo ricreasse. Ora
un'interruzione in qualunque punto lascia la versione vecchia o la nuova, mai
file vuoti.

- **Tentativi.** Il tarball in corso d'installazione sta in `.update-pending.json`.
  Se il controller nuovo non arriva a partire, al riavvio successivo lo si
  riprova, al massimo **due volte** per tarball; poi si aspetta il prossimo (o
  l'aggiornamento a mano).
- **Il guardiano** (`/usr/local/sbin/arfea-controller-guard`, unità
  `arfea-controller-guard.service` e `.timer`). Lo installa il controller a ogni
  avvio, solo se è cambiato, da `scripts/arfea-controller-guard.sh`.
  - **Nel rebuild** tiene l'immagine del controller che gira (se è sano) come
    `arfea-controller:prev` (fino alla 1.8.16 solo se coincideva con `:latest`), fa `sync` dopo la build e controlla che nell'immagine nuova `app/main.py` sia
    quello del MANIFEST (se no rifà la build senza cache). Poi aspetta
    `/api/health` fino a 10 minuti. Se il nuovo va in crash loop torna a `:prev`
    da solo, e toglie l'immagine rotta. Immagini e cache orfane si tolgono a
    controller nuovo sano.
  - **Ogni 5 minuti** ricrea il container se manca o resta `created` (da
    `:prev` se l'immagine attuale è vuota, con una build se i file su disco
    tornano col MANIFEST). Da un crash loop torna a `:prev`. Un container
    fermato a mano (`docker stop`) non lo tocca.
  - Quello che fa va nel journal (`journalctl -t arfea-guard`) e, al primo avvio
    del controller, in `GET /api/system/repairs`. Lo stato:
    `sudo arfea-controller-guard status`.
  - **Per tenere giù il controller durante una manutenzione:**
    `systemctl stop arfea-controller-guard.timer` (fino al riavvio della
    centralina) oppure `systemctl disable --now arfea-controller-guard.timer`
    (sempre: il controller non lo riaccende finché le unità non cambiano).
- **Spazio** (dal **1.8.17**). Prima di installare (controller) e prima della
  build (guardiano) servono **1500 MB liberi** su `/opt/docker_store`, `/var/lib/docker` e
  `/var/lib/containerd`. Una build da zero, che parte quando cambia l'immagine
  base `python:3.11-slim`, con l'image store di containerd ne usa più di 700: sulla
  centralina di test è morta con «no space left on device» (Redmine #365). Se
  mancano, il controller toglie immagini orfane, poi la cache di build orfana, e
  solo per ultima quella ancora valida (senza, la build riparte da zero). Se ancora
  non bastano, l'aggiornamento non parte, i file restano quelli di prima e lo stato
  (`/api/system/update/status`, widget) dice quanti MB mancano: si libera spazio
  (backup locali vecchi, immagini di versioni non più usate) e si riprova.
- **Pulizia del disco a fine aggiornamento** (dal **1.9.17**, Redmine #1363). Il
  controller nuovo, al suo primo avvio, lancia sull'host la stessa pulizia che si fa
  dopo un aggiornamento dei software ([§4.4](#44-aggiornare-le-versioni-software-dallapp-non-tecnico)):
  aspetta che il guardiano abbia finito, poi toglie copie tar dell'userdata, immagini
  non usate, cache, kernel vecchi e log ruotati. Tiene la cache di build ancora valida:
  con l'archivio `overlay2` di Docker non occupa spazio in più (sono gli stessi strati
  dell'immagine) e la build dell'aggiornamento dopo dura pochi secondi. Non ferma nessun
  servizio. Cosa ha tolto: `journalctl -u arfea-pulizia --no-pager`.
- **All'avvio** il controller controlla i suoi file col `MANIFEST.sha256`. Se
  qualcuno è rotto, riscarica il tarball e, se è della versione che gira, lo
  reinstalla (riparazione in `/api/system/repairs`).

L'aggiornamento **verso** la 1.8.16 lo esegue ancora il codice della versione
precedente, senza queste protezioni: valgono dall'aggiornamento successivo, e il
guardiano c'è dal primo avvio della 1.8.16.

### 4.3 Aggiornamento manuale via tar sull'host (procedura affidabile)

Da usare se il self-update automatico non è praticabile, o come recovery. È il
metodo **più affidabile** perché bypassa `nsenter`. È **obbligatorio** per un
controller più vecchio della **1.2.1**: il suo self-update ricostruisce l'immagine
dentro il cgroup del container, che muore con la recreate, e il controller nuovo
resta in `Created` senza mai partire (quei controller riportano la versione
«1.0.0», Redmine #239).

Prima controlla `docker buildx version`: il Dockerfile usa `$BUILDPLATFORM`, che
senza buildx non esiste, e la build fallisce (ora e a ogni OTA). Le centraline
installate ad aprile 2026 non lo hanno: `apt-get install -y docker-buildx-plugin`,
solo quel pacchetto.

```bash
# sulla board
cd /opt/docker_store/arfea-controller

# 1. METTI AL SICURO la config (l'estrazione manuale sovrascrive TUTTO, config/ inclusa!)
cp config/arfea.yml /tmp/arfea.yml.bak

# 2. estrai il nuovo tarball sopra l'installazione
tar -xJf /tmp/new.tar.xz --strip-components=1 -C /opt/docker_store/arfea-controller/

# 3. RIPRISTINA la tua config (con chiavi/credenziali/servizi reali)
cp /tmp/arfea.yml.bak config/arfea.yml

# 4. porta lo skeleton nella conf di OpenHAB (regole JS, item, script): il
#    self-update lo fa da solo, l'estrazione manuale no
cp -r skeleton-openhab/conf/. /opt/docker_store/openhab/conf/
cp skeleton-openhab/cont-init.d/* /opt/docker_store/openhab/cont-init.d/
chown -R 9001:9001 /opt/docker_store/openhab/conf /opt/docker_store/openhab/cont-init.d

# 5. allinea l'hash così l'auto-update non ritenta inutilmente
sha256sum /tmp/new.tar.xz | awk '{print $1}' > .update_hash

# 6. sync (i file appena scritti devono arrivare su disco PRIMA della build:
#    un'interruzione di corrente li lascerebbe vuoti, Redmine #354), poi rebuild
#    e restart in un'unità systemd, che sopravvive a una sessione SSH che cade.
#    systemd-run NON eredita la cartella corrente: il cd va DENTRO il comando.
sync
systemd-run --unit=arfea-selfupdate --collect bash -c \
  "cd /opt/docker_store/arfea-controller && docker compose up -d --build --force-recreate 2>&1 | logger -t arfea-update; sync; docker image prune -f"
journalctl -t arfea-update -f      # aspetta "Container arfea-controller Started"
```

Con un tarball **≥ 1.8.16** il passo 6 lo fa meglio il guardiano (tiene
`:prev`, controlla l'immagine, aspetta health e torna indietro se serve):
`sync; systemd-run --unit=arfea-selfupdate --collect --wait /bin/bash
/opt/docker_store/arfea-controller/scripts/arfea-controller-guard.sh rebuild`.
Più semplice ancora, dal PC: `./scripts/ripara-controller.sh --centralina <alias>
--apply --forza --tarball <tarball>` fa tutta la procedura, passi 1-6 compresi
([§10.1](#101-aggiornamenti--controller)).

> ⚠️ **Differenza cruciale:** l'estrazione manuale sovrascrive **tutto, `config/`
> compresa**; l'auto-update invece salta `config/`. Per questo il passo 1 e 3
> sono obbligatori. Dal controller **≥ 1.4.0** esiste anche una rete di sicurezza:
> una copia di `arfea.yml` è tenuta fuori da `config/`
> (`/opt/docker_store/arfea-controller/.arfea.yml.bak`) e viene **ripristinata
> automaticamente all'avvio** se `config/arfea.yml` risulta mancante.

### 4.4 Aggiornare le versioni software (dall'app, non tecnico)

1. La card **"Aggiornamenti"** mostra la versione attuale e, se disponibile,
   *"Nuova versione disponibile"*.
2. Per ogni software con update appare un **interruttore** (acceso di default):
   spegni quelli che **non** vuoi aggiornare. Quello che non ha un interruttore
   (codice HABApp, mosquitto, otbr) si aggiorna insieme al resto (controller ≥ 1.8.8).
   Un servizio **spento** non compare: riceve solo la nuova versione in `arfea.yml`,
   senza download né riavvio, e la scarica quando lo si accende. Se cambiano solo
   servizi spenti, l'aggiornamento non fa nemmeno il backup.
   Alcuni software vanno **insieme** (dal controller 1.9.14, Redmine #1328): con
   OpenHAB 5.3 si aggiorna sempre anche HABApp, se è acceso, anche spegnendo il suo
   interruttore. Nella Web UI la casella resta accesa e ferma (*«Si aggiorna insieme a
   openhab»*), e il messaggio finale lo ricorda.
3. Premi **"Applica aggiornamento"**. Sequenza: backup → (migrazioni) → pull nuove
   immagini → riavvio dei servizi aggiornati, OpenHAB per primo → codice HABApp →
   riavvio di HABApp → verifica ripartenza → pulizia del disco (dal controller 1.9.13,
   Redmine #1184). Prima il codice HABApp si installava con OpenHAB appena riavviato
   dal backup: per coniare il token di HABApp serve la console di OpenHAB, che non
   rispondeva, e l'aggiornamento si fermava tutto, anche dove HABApp era spento.
   - Il token di HABApp si conia solo se HABApp è **acceso** e il suo `config.yml`
     non ne ha uno; prima si aspetta OpenHAB fino a 15 minuti. Con HABApp spento il
     token lo conia l'accensione.
   - Se il codice HABApp non si installa (OpenHAB non pronto, download fallito), i
     servizi restano aggiornati e l'aggiornamento finisce **parziale**: la release non
     risulta installata, e un nuovo «Applica» rifà solo il codice.
   - Se un servizio non riparte, torna alla versione di prima lui e chi non era
     ancora ripartito; quelli già ripartiti restano alla nuova (OpenHAB ha già
     aggiornato la sua userdata: tornare indietro sarebbe un downgrade). La pulizia
     non parte.
4. **Segui l'avanzamento nella stessa card** (dal controller 1.8.3). Compare una riga
   *"Aggiornamento in corso"* con la fase (backup, scaricamento, riavvio, …), la
   percentuale, una barra e il dettaglio (versione di destinazione, componente, ora
   di inizio), aggiornata ogni 10 secondi. Il pulsante sparisce finché l'aggiornamento
   gira. Alla fine la riga dice *"Aggiornamento completato"* (verde) o *"Aggiornamento
   non riuscito"* (rosso) con il motivo.
   - Se si aggiorna OpenHAB, la pagina **sparisce per qualche minuto**, mentre OpenHAB
     riparte con la versione nuova: la riga lo annuncia prima. Quando la pagina torna,
     entro un minuto la riga riprende da dove era arrivato il controller.
   - Lo stesso avanzamento si vede nella Web UI del controller (`http://<IP>:8888`,
     card *"Aggiornamento software"*), che resta raggiungibile anche mentre OpenHAB
     si riavvia.

**Centraline a 32 bit (dal controller 1.8.20).** Se un'immagine della release non esiste
per l'architettura della centralina (OpenHAB 5 esce solo per amd64 e arm64), la release
non si propone: la Web UI dice *«La release … non si installa su questa centralina: …
non esiste per la sua architettura (arm)»*, e un apply chiesto lo stesso si ferma prima
del backup. Prima l'aggiornamento partiva, fermava l'impianto per il backup e falliva al
download. Conta l'architettura di Docker, non del kernel: un Raspberry Pi OS a 32 bit
gira spesso su un kernel a 64 bit ([§4.9](#49-raspberry-pi-col-controller)).

**Pulizia del disco a fine aggiornamento (dal controller 1.8.27, Redmine #542).** Un
aggiornamento lascia l'immagine vecchia di ogni servizio aggiornato e, se cambia OpenHAB,
la copia tar dell'userdata che l'immagine OpenHAB scrive in `openhab/userdata/backup`
(300-620 MB). Quando l'aggiornamento è riuscito e ha scaricato almeno un'immagine, il
controller lancia sull'host `scripts/pulizia-post-migrazione.sh --apply --dopo-aggiornamento`
(arriva col tarball del controller) nell'unità transitoria `arfea-pulizia`, che va avanti
anche se il controller si riavvia. Lo script aspetta fino a 30 minuti che OpenHAB sia sano
e che non ci siano backup o altri aggiornamenti in corso, poi fa la parte di manutenzione
della pulizia a mano ([§4.7](#47-migrazione-da-centralina-esistente--arfea-controller)):
copie tar dell'userdata, immagini che nessun container usa e che `arfea.yml` non nomina,
cache di build, kernel non più installati, cache, cache apt, journal oltre 200 MB (col
tetto fisso) e log ruotati. Se intanto è partito un altro aggiornamento, le immagini le
lascia stare: le toglie la pulizia di quello. Non tocca il backup pre-migrazione (è la strada per tornare
indietro dalla migrazione), la vecchia execpipe e il repository NodeSource: quelli restano
alla pulizia a mano, a impianto confermato in esercizio. Il backup fatto dal controller
prima dell'aggiornamento resta. Cosa ha tolto, e lo spazio prima e dopo:
```bash
journalctl -u arfea-pulizia --no-pager
```
Dopo la pulizia l'immagine di prima non è più sulla centralina: tornare alla versione
precedente vuol dire riscaricarla.

> ⚠️ **OpenHAB 5.2.0 e controller fino alla 1.8.2:** i pulsanti del widget ARFEA non
> fanno niente (la regola riceve l'azione vuota: nel log `ARFEA action=` e `unknown
> action ""`). Il controller 1.8.3 corregge la regola; nel frattempo l'aggiornamento
> si applica dalla Web UI del controller o dalla riga di comando qui sotto.

Da riga di comando (equivalente; dal 1.9.0 la API key serve anche da localhost):
```bash
# sulla board
K=$(sudo sed -n 's/^[[:space:]]*api_key:[[:space:]]*//p' /opt/docker_store/arfea-controller/config/arfea.yml | head -1 | tr -d "\"'")   # la chiave (dal 1.9.0 serve anche da localhost)
curl -s -H "X-API-Key: $K" localhost:8888/api/system/releases/check          # cosa è disponibile
curl -s -H "X-API-Key: $K" -X POST localhost:8888/api/system/releases/apply  # aggiorna tutto
curl -s -H "X-API-Key: $K" -X POST 'localhost:8888/api/system/releases/apply?services=openhab,habapp'  # solo alcuni
curl -s -H "X-API-Key: $K" -X POST 'localhost:8888/api/system/releases/apply?exclude=zwave-js-ui'      # tutti tranne questi (1.8.8)
watch -n5 "curl -s -H 'X-API-Key: $K' localhost:8888/api/system/releases/status"   # fase, messaggio, progress (%)
cd /opt/docker_store/arfea-controller && docker compose logs -f --tail 50 arfea-controller   # il dettaglio
```

### 4.5 Certificare e pubblicare una nuova release (interno)

1. Scegli le versioni nuove (es. `openhab/openhab:5.2.0`). **Sempre tag esatti**, mai
   `:latest` né una major mobile come `:11`: l'apply scarica un'immagine solo quando il
   tag cambia, quindi un tag mobile resta per sempre all'immagine del giorno
   dell'installazione, diversa da impianto a impianto. Nel manifest vanno **tutte** le
   immagini (dalla 2026.09.02 anche mosquitto, zigbee2mqtt, node-red, otbr), non solo
   quelle dei servizi accesi. Controlla anche che il tag non sia
   più vecchio di quello che `:latest` dava già agli impianti (Node-RED: `latest` è la
   5.x dal 9/6/2026), per non fare un downgrade.
2. **Leggi i breaking change** dai repo ufficiali (OpenHAB, HABApp, zwave-js-ui,
   zigbee2mqtt, mosquitto, node-red) per il salto. Se prima il tag era mobile, la
   versione di partenza è sconosciuta: si legge dalla prima della major. Quelli che
   toccano gli impianti si verificano sul codice al tag: le note possono dire di più
   o di meno (nella 2026.10.02 il proxy delle sitemap rompeva meno di quanto
   annunciato, e la correzione di ipcamera annunciata per la 5.2.2 nel jar non
   c'era). Se cambia il motore HABApp, il codice ARFEA deve girare **sia sul motore
   vecchio sia sul nuovo** (vedi §6.4) e si prova in locale su entrambi. Si prova
   anche il `config.yml` degli impianti migrati, che non è il template: si
   confrontano fra le due versioni i modelli della config di HABApp
   (`HABApp/config/models/`) e le conversioni dei formati vecchi
   (`HABApp/config/loader.py` e i validator dei modelli). Una conversione tolta ferma
   HABApp dove il file vecchio c'è ancora (2026.10.02, Redmine #828).
   Mosquitto, Node-RED e zwave-js-ui si provano **sugli stessi dati**: si parte con
   l'immagine vecchia, si crea qualcosa, si ferma e si riparte con la nuova sulle stesse
   cartelle (2026.12.09, Redmine #1376). Cosa guardare:
   - Mosquitto: un messaggio *retained* scritto prima c'è ancora; si entra con una
     password sha512 (`mosquitto_passwd -H sha512`) e con una nuova, e non con una
     sbagliata;
   - zwave-js-ui: la chiavetta finta sta nell'immagine
     (`node_modules/zwave-js/bin/mock-server.cjs -c <file dei moduli> -i 0.0.0.0`, e
     `"port": "tcp://<container>:5555"` in `settings.json`). Un comando da MQTT e uno dal
     websocket 3000 cambiano il valore, e i topic sono quelli di prima;
   - Node-RED: un flusso coi tipi di nodo e i pacchetti che usano gli impianti
     (`package.json` e `flows.json`, letti senza modificarli), contro un OpenHAB vero.
3. Se servono fix, scrivi gli script in `migrations/<versione>/pre.sh` (e/o
   `post.sh`) — contratto in [migrations/README.md](../migrations/README.md).
   **Rigenera e ripubblica il tarball** del controller (le migrazioni viaggiano lì).
4. **Collauda su una centralina di test** (apply reale).
5. Porta `latest` alla nuova versione in `releases.json` e pubblicalo. La release nuova
   va **prima** di `2026.08-ESEMPIO`: l'ordine della lista è il percorso di upgrade, e
   dopo l'esempio si attraverserebbero le sue migrazioni.
6. **Digest delle immagini** (consigliato): `./scripts/publish-ota.sh --digests` stampa il
   blocco `"digests": {...}` della release `latest`, da incollare accanto a `"images"`.
   Con il digest l'apply scarica esattamente l'immagine collaudata, anche se qualcuno
   ripubblica lo stesso tag. La prova a vuoto di `publish-ota.sh` li confronta col registro.

**Firma (Redmine #772).** Tarball del controller, codice HABApp e `releases.json` si
firmano con minisign; le centraline rifiutano un file senza firma valida. Serve
`minisign` sul PC (`sudo apt install minisign`) e la chiave privata in
`~/.arfea/ota-principale.key` (o `ARFEA_OTA_KEY=...`), con la sua passphrase:

```bash
# sul PC
./scripts/build-update-tarball.sh        # chiede la passphrase, scrive anche .minisig
./scripts/build-habapp-tarball.sh        # solo se cambia il codice HABApp
./scripts/publish-ota.sh                 # prova a vuoto: firme controllate con le chiavi delle centraline
ssh-add ~/.ssh/<chiave-del-server-OTA>   # ha una passphrase sua; il nome è nello Script Hub, vedi sotto
./scripts/publish-ota.sh --apply         # firma releases.json se serve, carica file + firme
```

Le passphrase sono due: quella della firma (`minisign`) e quella della chiave ssh del
server. La seconda la tiene in memoria `ssh-add`, fino al riavvio del PC. Il comando
completo, col nome della chiave, è nello Script Hub alla voce «Pubblicare sul server
OTA». Se `--apply` si ferma su «Pubblico su …» perché manca la chiave ssh, sul server
non è cambiato niente: si lancia `ssh-add` e poi di nuovo `--apply`.

**Il pacchetto si costruisce dopo l'ultimo commit** (Redmine #1329). `publish-ota.sh`
ricostruisce un pacchetto di confronto e si ferma se quello in `ota/` ha file diversi, o
se nei suoi sorgenti ci sono modifiche non ancora in un commit: elenca i file, e di
solito basta rilanciare `build-update-tarball.sh`. Prima guardava solo il numero di
versione, e la 1.9.13 era uscita senza l'ultima correzione.

**Se nella cartella c'è un altro lavoro non finito**, il pacchetto si costruisce e si
pubblica da una copia pulita del commit, senza toccare quel lavoro (fatto così per la
1.9.18). I codici HABApp e la firma di `releases.json` non stanno in git, quindi si
copiano:

```bash
# sul PC, dalla cartella del repo; al posto di 1.9.18 la versione da pubblicare
git worktree add --detach ~/.cache/arfea-1.9.18 main
cp -p ota/habapp-*.tar.xz* ota/releases.json.minisig ~/.cache/arfea-1.9.18/ota/
cd ~/.cache/arfea-1.9.18
./scripts/build-update-tarball.sh
./scripts/publish-ota.sh
ssh-add ~/.ssh/<chiave-del-server-OTA>
./scripts/publish-ota.sh --apply
```

A pubblicazione riuscita si riporta il pacchetto nel repo e si toglie la copia:

```bash
# sul PC, dalla cartella del repo
cp -p ~/.cache/arfea-1.9.18/ota/arfea-controller.tar.xz* ~/.cache/arfea-1.9.18/ota/releases.json.minisig ota/
git worktree remove --force ~/.cache/arfea-1.9.18
```

Gli script si rifiutano se in `arfea-controller/app/keys/` ci sono chiavi di prova
(`*-PROVA.pub`). Chiavi, rotazione, revoca e cosa fare se una chiave si perde:
[SICUREZZA.md](SICUREZZA.md).

Se una centralina dice «firma … assente sul server», prima controlla dal PC che il
file ci sia (`curl -I https://cloud.domoticaundici.it/ota/releases.json.minisig`).
Fino al controller 1.9.5 lo stesso messaggio usciva anche per un errore di rete di
un momento: se il file c'è, basta ripetere il controllo. Dal 1.9.6 il controller
riprova tre volte, e «assente» vuol dire davvero 404 (Redmine #801).

Il manifest `releases.json` (su `releases_url`): `releases` è la lista ordinata
dalla più vecchia alla più recente; `latest` è la versione bersaglio; ogni release
elenca i tag certificati e opzionalmente `controller_min`, `migrations` e `requires`.

`requires` dice quali servizi non si possono separare (dal controller 1.9.14, Redmine
#1328): `"requires": {"openhab": ["habapp"]}` vuol dire che chi aggiorna OpenHAB
aggiorna anche HABApp. Il controller guarda le release del percorso e quella finale, e
aggiunge il servizio legato solo se è acceso e da aggiornare. Una release con
`requires` deve avere `controller_min` almeno `1.9.14`: un controller più vecchio
ignora il campo.

### 4.6 Adozione su centraline già in produzione
- **`releases_url` mancante:** dal controller **1.3.0** viene iniettato da solo
  all'avvio (derivato da `update_url`). Basta aggiornare il controller e riavviarlo.
- **`update_url` vuoto:** dal controller **1.8.2** viene rimesso al default all'avvio.
  Le centraline migrate con `migrate-to-controller.sh` fino alla 1.8.1 lo avevano
  vuoto di proposito: vanno sistemate a mano (vedi §4.2).
- **Widget "Aggiornamenti" mancante:** dalla 1.3.0 viene reimportato da solo dopo
  un OTA, e dalla 1.8.18 si ritenta ogni 10 minuti finché l'import non riesce.
  Per forzare: `curl -s -H "X-API-Key: $K" -X POST localhost:8888/api/system/import-ui` (K = la API key, §7).

### 4.7 Migrazione da centralina esistente → arfea-controller

Lo script [scripts/migrate-to-controller.sh](../scripts/migrate-to-controller.sh) porta
una centralina **già esistente** dentro la struttura `arfea-controller`. Riconosce
da solo il punto di partenza e agisce di conseguenza:

- **Sorgente DOCKER** — vecchio stack `docker-compose-arfea-2.yml` (openhab e servizi
  già in container).
- **Sorgente NATIVO** — OpenHAB installato "nativo" sul sistema operativo (apt/deb),
  **senza Docker**. Cartelle tipiche:
  - fino alla 2.5.x: `/etc/openhab2`, `/var/lib/openhab2`, `/usr/share/openhab2/addons`
  - dalla 3.x in poi: `/etc/openhab`, `/var/lib/openhab`, `/usr/share/openhab/addons`

Se c'è un container OpenHAB, anche col nome di uno stack di Portainer
(`arfea-openhab-1`), vince il flusso docker: su un impianto passato dal nativo a
Portainer il vecchio OpenHAB nativo è ancora a bordo, spento, e lo script lo sceglieva
al posto dell'impianto in esercizio (Redmine #314). La prova a vuoto si fa rispondendo
`n` alla conferma: rilevamento, piano e controllo dello spazio si vedono prima di
toccare qualunque cosa.

```bash
# sulla board (da eseguire come root)
sudo bash migrate-to-controller.sh                    # rileva da solo la sorgente
echo n | sudo bash migrate-to-controller.sh           # solo il piano, non tocca nulla
sudo bash migrate-to-controller.sh /path/old-compose.yml /path/tarball.tar.xz
sudo MIGRATE_MODE=native bash migrate-to-controller.sh   # forza la modalità
sudo MIGRATE_SKIP_SPACE_CHECK=1 bash migrate-to-controller.sh   # salta il controllo dello spazio
sudo MIGRATE_OH_UPGRADE=1 bash migrate-to-controller.sh   # docker: OpenHAB all'immagine del template (0 = mai)
```

**Dopo la migrazione:** [scripts/migrate-finish.py](../scripts/migrate-finish.py) aspetta che
OpenHAB abbia finito di partire (al primo avvio è lento), avvia i servizi rimasti fermi
(di solito HABApp), reimporta la UI ARFEA, mette la pagina del controller al posto della
vecchia `page_amministrazione` e riavvia Node-RED, i cui nodi openHAB non riprovano dopo
un 401 preso durante l'avvio.

**Indirizzo primario di OpenHAB** (Redmine #317): col controller OpenHAB sta in rete host,
e sull'host ci sono anche i bridge docker (`domotica` 172.11.0.1, quello del controller,
docker0). Senza `primaryAddress` OpenHAB prende il primo indirizzo privato che trova e
scarta gli altri (nel log: `Found multiple local interfaces - ignoring 192.168.x.x`): su
un impianto migrato dal nativo ha preso 172.11.0.1, che dalla LAN non si raggiunge, e gli
Shelly mandano gli eventi a quell'indirizzo. Si imposta l'indirizzo della LAN
(Impostazioni › Rete, oppure da Karaf `config:edit org.openhab.network`,
`config:property-set primaryAddress <ip>/<prefisso>`, `config:update`). Il cambio
riavvia per un attimo i servizi REST: HABApp, se in quel momento sincronizza i thing,
va riavviato.

**Dopo l'arrivo del pacchetto addon** Karaf ricarica i bundle (2-3 minuti). Se dopo
qualche minuto la REST risponde ancora 404 a tutto (nel log `Can't find the request for
... Observer`), si riavvia il container openhab: su un impianto è rimasta rotta finché
non lo si è fatto. Stessa cura se i binding non si installano: su un impianto, dopo
l'arrivo del kar, tutti i thing sono rimasti `HANDLER_MISSING_ERROR` per quasi un'ora
(`feature:list -i` senza binding), e sono tornati col riavvio. Se HABApp è acceso va
riavviato anche lui: perde la connessione mentre crea le regole. Lo stesso vale per un
zwave-js-ui che pubblica senza retain: i valori mandati mentre OpenHAB ripartiva sono
persi, e un suo riavvio li ripubblica.

**Pulizia, a impianto confermato in esercizio:**
[scripts/pulizia-post-migrazione.sh](../scripts/pulizia-post-migrazione.sh) (Redmine #305), dal PC
o dallo Script Hub con `--centralina <alias>` (ripetibile: lo script va da solo via ssh a
ognuna), oppure sulla centralina da root. Per default è una prova a vuoto che elenca cosa
toglierebbe; `--apply` toglie il backup
pre-migrazione `/opt/docker_store-backup-*.tar.gz`, con OpenHAB sano le copie tar
dell'userdata che l'immagine OpenHAB scrive in `openhab/userdata/backup` a ogni cambio di
versione (300-620 MB), le immagini docker che nessun container
usa e che `arfea.yml` non nomina (restano `arfea-controller` e `python:3.11-slim`, che serve
al rebuild OTA) e la cache di build del controller (~475 MB fino alla 1.8.15), sorgenti e initrd di kernel non più installati che nessun pacchetto possiede
(il kernel Hardkernel 4.9 ne lascia 71 MB in `/usr/src` a ogni aggiornamento), le cache di
root e degli utenti e glmark2 (benchmark della GPU compilato quando le ODROID sono state
preparate: per lui c'erano i compilatori), la vecchia *execpipe* (`/opt/mypipe` + `/opt/execpipe.sh` @reboot: il
vecchio OpenHAB in docker ci scriveva comandi che un ciclo eseguiva da root) se nessun
container la monta più, la cache apt, il journal oltre 200 MB e i log ruotati (la storia
di apt e dpkg resta: è l'unico modo di sapere poi quale pacchetto se n'è andato). Al journal
mette anche un tetto fisso di 200 MB (`/etc/systemd/journald.conf.d/arfea.conf`), se nessuno
ne ha già messo uno: ridurlo una volta non basta, perché un servizio che riparte in ciclo lo
riporta a 1 GB in pochi giorni (Redmine #367). Toglie anche il repository apt di NodeSource
(openHABian lo metteva per frontail) quando nodejs non c'è o se ne va con `--pacchetti`. Una
coda di posta di exim4 grande (più di 1000 file o 100 MB in `/var/spool/exim4`) non la tocca:
la segnala, coi comandi per contarla e per togliere i messaggi congelati. Con
`--nativo`, solo col container `openhab` sano, toglie l'OpenHAB nativo, 2.x compreso: i
pacchetti `openhab*` senza purge (il purge cancellerebbe l'utente `openhab`, che su openHABian
possiede `/opt` e `/srv`), le cartelle, i conffile rimasti (`/etc/default/openhab`,
`/etc/openhab-cli`, `/etc/profile.d/openhab.sh`), le unità, i mount `/srv/openhab*`
(anche le righe di `/etc/fstab` di openHABian con OpenHAB 2, Redmine #1126), il
repository apt di OpenHAB con la sua chiave e openHABian (`/opt/openhabian`,
`openhabian-config`, `/etc/openhabian.conf`). Il `~/.bash_profile` di openHABian, che al
login dà `openhab3_is_installed: command not found` e gli errori di `version.properties`,
diventa `.bash_profile.disabled-arfea` (Redmine #398, #399). openHABian resta se qualcos'altro
lo nomina ancora, e `/etc/init.d/openhabian-config` (mette il governor della CPU) se è attivo
all'avvio: lo script lo dice. Con il nativo se ne va anche ciò che sta fuori dalle sue
cartelle:
- le righe del cron che entrano in `/etc/openhab*`, `/var/lib/openhab*`, `/usr/share/openhab*`
  o `/var/log/openhab*` (crontab degli utenti, `/etc/crontab`, `/etc/cron.d`). Senza il
  nativo fallirebbero a ogni giro, e cron manda l'errore per posta: su un impianto la posta
  non partiva, e la coda di exim4 ha finito gli inode del disco (Redmine #846). Prima si fa
  una copia in `/root`, per esempio `/root/crontab-root.prima-della-pulizia`, che si rimette
  con `sudo crontab -u root /root/crontab-root.prima-della-pulizia`. La prova a vuoto elenca
  le righe;
- gli avanzi di frontail (Redmine #608): `/opt/frontail` e i link di npm, se l'unità frontail
  non c'è più e nessun processo li usa; l'utente e il gruppo `frontail`, se non hanno file
  né processi; `/usr/lib/node_modules` intera, se nodejs non è installato (anche quando se
  ne va adesso con `--pacchetti`) e nessun pacchetto ha file lì dentro;
- il riquadro «openHAB Log Viewer» nella UI di OpenHAB, che punta alla 9001 di frontail: le
  righe `org.openhab.core.ui.tiles:frontail-link-*` di `openhab/conf/services/runtime.cfg`
  (copia in `/root/runtime.cfg.prima-della-pulizia`; il file resta di 9001:9001) e le
  proprietà che OpenHAB ha già salvato, tolte dalla console Karaf. Togliere solo le righe
  non basta. Se la console non risponde, la pulizia lo dice e stampa il comando completo
  da lanciare a mano.

Alla fine controlla che del nativo non resti niente (pacchetti,
servizi, processi, cartelle, repository, righe del cron, avanzi di frontail) e scrive cosa è rimasto; senza `--nativo` elenca
cosa c'è ancora. Dopo non si torna più al nativo. Sempre con `--nativo`, quando del nativo
non resta niente, porta a **9001:9001** l'utente e il gruppo `openhab` dell'host: dove c'era
il nativo sono quelli del pacchetto (per esempio 110:115), mentre il container e le
installazioni nuove usano 9001, e un `chown openhab:` fatto a mano darebbe i file di
`/opt/docker_store/openhab` a un utente che il container non è (Redmine #869). Lo fa solo se
l'uid e il gid 9001 sono liberi e nessun processo gira con l'utente; chi ha `openhab` come
gruppo primario lo segue, e i file dell'host con l'uid o il gid vecchi si ripassano, mai in
`/var/lib/docker`, `/var/lib/containerd` e `/opt/docker_store`. Senza `--nativo` lo dice e basta. Con `--pacchetti` toglie i pacchetti che al controller non servono,
ognuno solo se regge la sua condizione: OpenJDK se niente di nativo usa Java (Undici,
OpenHAB, un altro servizio), `linux-firmware` col kernel Hardkernel 4.9 e nessun dispositivo
wifi o bluetooth (da `/media/boot` si avvia senza, e il pacchetto non ha script di rimozione;
una chiavetta wifi ancora in modalità CD-ROM conta come wifi, vedi §6.11 «Un AP fatto a mano»),
nodejs se nessun servizio lo usa, samba nativo con `smbd` spento, ModemManager se non vede un
modem (sonda le seriali di Z-Wave e Zigbee), compilatori, tutti i pacchetti `-dev` e attrezzi per costruire
pacchetti (`debhelper`, `devscripts`, `lintian`, `libtool`, `cmake`, ...) se non c'è `dkms`, nginx
spento; con loro le dipendenze rimaste orfane. Restano quello che serve al controller e agli
script (docker, openvpn, NetworkManager, `python3-yaml`, curl, git, rsync, ...), `usb-modeswitch`
(arriva con ModemManager, ma serve alle chiavette wifi che partono come CD-ROM: Redmine #813), le chiavi dei repository apt, le librerie
dei programmi compilati a mano in `/usr/local` e `/opt` e quello che apt già prima dava per
inutile; se apt volesse togliere altro la rimozione non parte. Su un
impianto ha liberato 2,2 GB (177 pacchetti). Con `--undici-nativo`, solo se il container
`deasy` è sano, toglie Undici nativo: lighttpd, PHP, RXTX, la Java Zulu (le sue librerie armhf
restano: apt rifiuta di toglierle come essenziali), `/opt/undici`, `/etc/undici`, `/var/www` (le copie stanno in
`/opt/docker_store/deasy`), `undici.service`, i dati della vecchia MariaDB in container
rimasti fuori da deasy, i pacchetti di una MariaDB nativa, i dati delle MariaDB di prima
di deasy (i volumi docker che nessun container usa con dentro un database, e
`/var/lib/mysql` quando il pacchetto del server non c'è più, nessun mysqld gira sull'host e
nessun container la monta: al primo giro, se il pacchetto c'è ancora, resta) e la copia del
kit in `/root/deasy-kit`. Su un impianto le MariaDB di prima erano 600 MB. Con `--pacchetti`
o `--undici-nativo`, se niente sull'host usa Java (Undici o OpenHAB nativi, un servizio, un
processo), toglie anche la Java scompattata a mano: `/opt/jdk` (openHABian e Undici
nativo), una JDK sciolta direttamente in `/usr/lib/jvm` (solo le sue voci, mai le cartelle
dei pacchetti), le Zulu in `/root`, con le alternative che puntano lì. Lo script prima
toglieva solo `/usr/lib/jvm/zulu*`, e su due impianti erano rimasti 270-820 MB di Java.
In `/root` non tocca i dump del database di deasy (escluso dal backup del controller) né
gli archivi di Undici; non tocca deasy in docker con la sua Zulu
(`/opt/docker_store/deasy/zulu*.tar.gz`: il kit si copia da lì, e il backup la esclude), i
backup del controller e i volumi docker di servizi in uso. Non parte durante un backup, un
aggiornamento di versione o un aggiornamento del controller. Dal controller 1.8.27 la parte
di manutenzione (tutto tranne backup pre-migrazione, execpipe e NodeSource) la fa da solo
il controller a fine aggiornamento di versione, con `--dopo-aggiornamento`
([§4.4](#44-aggiornare-le-versioni-software-dallapp-non-tecnico)), e dalla 1.9.17 anche dopo
il suo aggiornamento, con in più `--tieni-cache` ([§4.2](#42-aggiornare-il-controller)); l'opzione non si combina
con `--nativo`, `--pacchetti`, `--undici-nativo`.

Per far posto non si usa `docker system prune -a`: toglie anche i container fermi con le loro
immagini (su un impianto la MariaDB di Undici) e i tag esatti di `arfea.yml` quando un
`:latest` punta alla stessa immagine.

**Docker deve funzionare davvero:** prima di fermare qualunque cosa lo script avvia un
container di prova. Su un kernel 4.9 (ODROID-C4 con Ubuntu 22.04) coi cgroup v2 nessun
container parte (`bpf_prog_query(BPF_CGROUP_DEVICE) failed`): la build del controller
falliva coi servizi nativi già fermi. Lo script aggiunge allora
`systemd.unified_cgroup_hierarchy=0` agli argomenti di boot (`/media/boot/boot.ini` o
`/boot/armbianEnv.txt`, copia in `/root`), come hanno le altre centraline, ed esce
chiedendo di riavviare e rilanciare. Abilita anche `docker.service` se non lo è: con il solo
`docker.socket` Docker risponde lo stesso, ma al riavvio controller e OpenHAB partirebbero
solo alla prima chiamata sul socket (Redmine #870).

**UFW con le regole IPv6 a metà** (Redmine #300): con `iptables-nft` sul kernel 4.9 il
modulo `ip6_tables` non si carica da solo, `ufw.service` fallisce a ogni avvio su
`before6.rules` e lascia l'ingresso IPv6 chiuso anche su `lo`. `::1` non risponde, e
chi risolve `localhost` prima in IPv6 (Python, Node) aspetta 20-30 s a ogni chiamata.
Lo script aggiunge a `ufw.service` un drop-in che carica il modulo
(`/etc/systemd/system/ufw.service.d/arfea-ip6tables.conf`) e ricarica il firewall con
`/lib/ufw/ufw-init force-reload`. A mano non si usa `ufw reload`: quando fallisce
scrive `ENABLED=no` in `/etc/ufw/ufw.conf`, e al riavvio il firewall resta spento.

**Sequenza (comune):** installa i prerequisiti che mancano (`xz`, `curl`, `openssl`,
`python3-yaml`: servono dopo lo stop dei servizi, e senza `xz` la centralina restava
ferma a metà) → rileva la sorgente → **controlla lo spazio su disco** →
backup dei dati → estrae il tarball `arfea-controller` → configura `arfea.yml` (API
key generata, `update_url` e `releases_url` **sempre** valorizzati) → build + avvio
dello stack.

- **Spazio su disco:** prima di fermare qualunque servizio lo script stima per
  eccesso cosa scriverà (backup di `/opt/docker_store`, nel caso nativo la copia
  dei dati, il pacchetto addon di OpenHAB da ~1,8 GB fra download ed estrazione, le
  immagini Docker, un margine) e si ferma se non basta. Nel caso nativo le immagini
  del template già scaricate non si contano: scaricarle prima (`docker pull`) accorcia
  il fermo e fa passare il controllo su una eMMC piena. Se la stima è troppo
  prudente: `MIGRATE_SKIP_SPACE_CHECK=1`.
- **OTA:** la centralina migrata resta sotto OTA. Se il controller pubblicato è più
  nuovo del tarball usato per la migrazione, al primo avvio si aggiorna da solo.
- **Docker di Ubuntu:** col `docker.io` mancano `docker compose` e buildx. Lo script li
  installa e aggiorna `docker.io`, ma il pacchetto, senza terminale, non riavvia il
  demone. Resta quello vecchio (API 1.41), che il client nuovo rifiuta («client version
  is too new»), e lo script si sarebbe fermato a metà: ora lo riavvia, e i container
  ripartono da soli. Con Docker 29 le versioni vecchie di Portainer non partono più
  (API minima 1.44). L'installazione è non interattiva (Redmine #315): il postinst di
  `docker.io` chiede «Automatically restart Docker daemon?» sul terminale di dpkg, e
  con lo script in un'unità systemd nessuno rispondeva (due impianti fermi lì, prima
  di toccare i servizi). Passando a mano da `docker.io` a `docker-ce`, dopo il cambio
  `docker.socket` può restare non funzionante e il demone non parte: `systemctl
  daemon-reload`, `systemctl reset-failed docker.socket docker.service`, `systemctl
  restart docker.socket`, `systemctl start docker`.
- **Portainer si toglie** dove si trova, con immagine e dati: nel mondo controller non
  serve, e un «Start» dello stack da Portainer rimetterebbe in piedi il vecchio
  impianto accanto al controller, con le stesse porte. I dati restano nel backup, e un
  volume Docker con nome si salva in un tar accanto. I container che gestiva e che
  restano fuori dal controller non si fermano.
- **Seriali per by-id:** il lato host del mapping si scrive per `/dev/serial/by-id`
  quando il tty ne ha uno; il percorso nel container resta quello delle config.
- **IP dei container:** gli indirizzi della rete dei vecchi compose scritti nelle
  configurazioni non valgono più (i container passano sulla rete del controller).
  Lo script li corregge: il broker MQTT di OpenHAB (file `.things` e JSONDB) diventa
  `localhost`, `mqtt.host` di zwave-js-ui e `mqtt.server` di zigbee2mqtt diventano
  `mosquitto`. Un `listener` di mosquitto legato all'IP fisso del vecchio container
  (su un impianto `listener 1883 172.11.0.7`: col nuovo IP «Address not available» e
  broker in loop di riavvio) passa a `0.0.0.0`. Nella config di HABApp un url di
  OpenHAB su `localhost`/`127.0.0.1` (il vecchio HABApp in rete host) o sull'IP del
  vecchio container openhab passa al gateway (Redmine #330): col controller HABApp sta
  sulla rete `domotica`, il controller riscrive la config solo se manca il token, e su
  due impianti HABApp non si è mai collegato, senza un errore nel log. Nei flow di Node-RED il broker diventa `mosquitto`, e l'IP del vecchio
  container openhab diventa il gateway della rete del controller (OpenHAB ora sta sulla
  rete dell'host). Se il vecchio Node-RED stava sulla rete dell'host, `localhost` e
  `127.0.0.1` (controller openHAB, websocket, broker) passano al gateway o a
  `mosquitto`: sulla rete del controller `localhost` è il container stesso. Con deasy
  a bordo, l'indirizzo di Undici nel flow «Deasy Connection Parameters» diventa `deasy`. Il gateway della bridge di default (`172.17.0.1`, con cui un container
  raggiungeva un mosquitto nativo) diventa `mosquitto` per zwave-js-ui e zigbee2mqtt,
  mentre in OpenHAB resta: dalla rete dell'host funziona ancora.
- **WebDAV:** la migrazione **non** imposta le credenziali WebDAV: finché non si
  compilano (Web UI, sezione *Backup*, dal controller 1.8.9; oppure `arfea.yml`)
  il backup resta solo locale.

**In più per la sorgente DOCKER:** la versione di OpenHAB **resta quella che girava**
(immagine del container, del vecchio compose o, se il tag è mobile come `latest`,
quella scritta nell'userdata). La migrazione cambia la struttura, non la versione:
l'upgrade si fa dopo, dalla card *"Aggiornamento software"*, che prima fa il backup.
Gli altri servizi (zwave-js-ui, zigbee2mqtt, mosquitto) prendono invece le versioni
del template, cioè quelle della release certificata.
- Il vecchio compose è quello del container openhab (label del compose), anche
  dentro il volume di Portainer (`/data/compose/N` nel container). Altrimenti si cerca
  in `/opt/docker_store/docker-compose-arfea-2.yml`, `docker-compose-arfea.yml` o
  `docker-compose.yml`, oppure si passa come primo argomento. I container si
  riconoscono dal servizio del compose, non solo dal nome: gli stack di Portainer li
  chiamano `<stack>-<servizio>-1`, e zwave-js-ui a volte è il servizio `zwave`.
  frontail si toglie (nessun servizio nel controller).
- **OpenHAB 3.x non si conserva:** col controller non girerebbero né HABApp 25 né le
  regole JS ARFEA. Si passa all'immagine del template, e OpenHAB aggiorna l'userdata al
  primo avvio, con le stesse correzioni del flusso nativo (Jython, JS Scripting,
  doppioni, persist) e la lista delle cose da guardare a mano. Anche con una Blockly di
  OpenHAB 3: va aperta e salvata dalla UI, per rigenerare il codice.
  `MIGRATE_OH_UPGRADE=1|0` forza la scelta.
- **HABApp:** se il vecchio container montava la config altrove (per esempio
  `/opt/docker_store/habapp/config`) la si porta in `openhab/conf/habapp`, dove la cerca
  il controller, con i ritocchi del flusso nativo. I params del codice vecchio avevano
  le valvole on/off come nomi semplici (`- valveX`), e il codice 25.12 vuole
  `- name: valveX`: con una stringa la creazione del termostato fallisce. Lo script le
  converte, tenendo l'originale in `thermo.yml.prima-della-migrazione`.
- **Container del vecchio stack che il controller non gestisce** (per esempio la
  MariaDB di Undici dentro lo stack): restano accesi, e il vecchio progetto non si
  chiude con un `down`, che li toglierebbe; si tolgono solo i container ARFEA.
- **Node-RED** di una major diversa da quella del template resta alla sua immagine
  (i nodi aggiuntivi in `/data` sono installati per il suo Node). L'aggiornamento si
  fa dalla release, dopo aver provato i flow.
- **zigbee2mqtt** di una major diversa da quella del template resta alla sua versione
  (Redmine #333): da 1.x a 2.x converte la configurazione e cambia l'API MQTT
  (disponibilità, payload legacy) che usano i thing. Il salto si fa dalla release,
  dopo le note di rilascio.
- Le porte seriali di zwave-js-ui e zigbee2mqtt si riprendono dai container vecchi
  **con il percorso interno**: se zigbee2mqtt vedeva la chiavetta come
  `/dev/ttyUSB0` resta `/dev/ttyUSB0`, perché è quello scritto nella sua
  `configuration.yaml` (prima si forzava `/dev/zigbee` e Zigbee non partiva).
- **Rete Zigbee predefinita** (Redmine #387): se la `configuration.yaml` di
  zigbee2mqtt non ha una `network_key` propria, il resoconto finale lo mette fra le
  cose da verificare. Lo script non la cambia: la rete nuova si fa dalla Web UI e
  i dispositivi vanno riassociati (§6.6).
- **Frontend di zigbee2mqtt** (Redmine #393): il controller pubblica la 8090
  dell'host sulla 8080 del container. Un vecchio compose che teneva il frontend
  sulla 8090 anche dentro il container (`frontend.port: 8090`) lasciava
  zigbee2mqtt acceso ma la sua pagina irraggiungibile (#389). Lo script porta
  `frontend.port` alla porta mappata, con l'originale in
  `configuration.yaml.prima-della-migrazione`. Un impianto migrato prima si
  corregge a mano, a container fermo:
  `sed -i '/^frontend:/,/^[^ ]/ s/^\(  port:\) 8090$/\1 8080/'` sulla config, poi
  `docker start zigbee2mqtt`.
- **Script `cont-init.d` dell'host** (Redmine #322): se il vecchio compose montava una
  cartella dell'host su `/etc/cont-init.d` (su un impianto `/etc/cont-init.d` con lo
  script che installava `ffmpeg`, che serve al binding ipcamera per le istantanee), il
  controller monta la sua `openhab/cont-init.d` e quegli script restano fuori: le
  telecamere vanno OFFLINE («FFmpeg Snapshots Stopped»). Oggi si copiano a mano in
  `/opt/docker_store/openhab/cont-init.d` con un nome diverso da `20-arfea-custom` (il
  controller copia solo i suoi file e non toglie gli altri), resi non fatali senza
  rete: l'entrypoint li esegue sotto `set -e`.
- Lo skeleton OpenHAB (`arfea.items`, regole JS ARFEA, script, `cont-init.d`) si
  installa subito, senza sovrascrivere file già presenti: prima arrivava solo col
  primo OTA di versione, e nel frattempo mancavano item e regole ARFEA.

**In più per la sorgente NATIVA:**
1. **Installa Docker** se assente (repo apt Ubuntu/Debian). Se il daemon non parte
   senza riavvio, lo script esce chiedendo un **reboot + ri-esecuzione** (le cartelle
   native non vengono toccate, quindi riprende da capo senza danni). Se Docker c'è ma
   è il `docker.io` di Ubuntu, che non ha né `docker compose` né buildx, installa
   `docker-compose-v2` e `docker-buildx` (e aggiorna `docker.io`: i container già
   presenti ripartono) **prima** di fermare qualunque servizio.
2. Copia `conf`/`userdata`/`addons` in `/opt/docker_store/openhab/` con owner
   **9001:9001** (escludendo `cache`/`tmp`/`logs` e il pacchetto
   `openhab-addons-X.Y.Z.kar` della versione nativa: quello della versione giusta lo
   scarica il controller). **Le cartelle native NON vengono cancellate: restano come
   backup.**
3. **Servizi companion** (verificati sull'OS con `systemctl`/`pgrep`):
   - `habapp`, `mosquitto` → **abilitati sul controller** + `stop`+`disable` nativo;
     `samba` invece si ferma e basta: sul controller non c'è più (§6.2);
   - `frontail` → **solo `stop`+`disable`** (non più necessario, nessun servizio controller);
   - `nodered` (Node-RED nativo) → **servizio node-red del controller**. La cartella
     utente (flow, credenziali, nodi aggiunti; `~<utente>/.node-red` o quella di
     `--userDir`) passa in `/opt/docker_store/node-red` con owner 1000, e l'immagine
     resta alla versione nativa se la major è diversa dal template. Il container usa
     sempre `flows.json`: il flow attivo del nativo (`flowFile` di `settings.js`, o il
     `flows_<hostname>.json` dei `settings.js` vecchi) viene copiato con quel nome,
     credenziali comprese (prima Node-RED partiva col flow vuoto, Redmine #349). Nei flow
     `localhost` diventa il gateway della rete del controller, e con deasy a bordo
     l'indirizzo di Undici diventa `deasy`;
   - la config HABApp viene individuata (da `ExecStart --config` o path comuni) e copiata
     in `openhab/conf/habapp`, con gli stessi ritocchi del container compagno (vecchie
     regole di sistema, `logging.yml`, `thermo.yml`, carichi NC; dal 05/10 anche nel
     flusso nativo, Redmine #339). Nel `config.yml` la cartella dei log assoluta
     diventa `log` e un broker MQTT su `localhost` diventa `mosquitto`. Un `config.yml`
     del formato vecchio (senza token) lo rigenera il controller, che dal 1.8.15 tiene
     il broker MQTT di quello precedente. Un'unità `habapp` abilitata ma senza config
     né regole (un HABApp nativo rotto) non accende HABApp sul controller.
   - **mosquitto**: si porta il suo `mosquitto.db` (i retained: il pacchetto Debian ha
     la persistenza accesa), solo se il controller estratto è almeno il 1.8.11. Con
     uno più vecchio il broker partirebbe senza leggerlo, e al primo avvio con la
     persistenza caricherebbe valori vecchi di giorni. Se il nativo aveva utenti
     (`password_file`) e ACL, si portano nel broker del controller (config dal
     template più `password_file` e `acl_file`), e l'accesso anonimo resta com'era
     sul nativo (Redmine #779): il broker non diventa anonimo senza dirlo. Bridge,
     PSK, certificati e listener oltre la 1883 non si portano: lo script lo dice e
     chiede se continuare (default no, prima di toccare qualunque cosa;
     `MIGRATE_MOSQUITTO_SENZA_EXTRA=si` per andare avanti).
   - **utenti OpenHAB con password banale** (il nome utente, `admin`, `openhab`,
     `habopen`, `password`; il vecchio stack creava `admin/admin`): ricevono una
     password casuale, scritta a OpenHAB fermo in `users.json` come fa
     `changePassword`; la nuova è in `/opt/docker_store/arfea-controller/.credentials`.
     Vale anche nel flusso docker. `MIGRATE_CAMBIA_PASSWORD_OH=no` la lascia com'è,
     con un avviso.
   - **Container compagni**: se accanto al nativo gira un vecchio compose con container
     che si chiamano come i servizi del controller (`habapp`, `zwave-js-ui`,
     `zigbee2mqtt`, `node-red`, `mosquitto`), sono loro a fare il lavoro (su un
     impianto la termoregolazione girava nel container HABApp, con l'unità nativa
     spenta e una config vecchia). Lo script li prende in carico: servizio acceso sul
     controller, seriale con il percorso interno del container, config HABApp quella
     montata nel container (non quella dell'unità nativa), dati copiati nelle cartelle
     del controller se stavano altrove. Prima dell'avvio chiude il loro compose
     (`down`, che toglie anche la rete: spesso ha la stessa subnet di `domotica` e il
     controller non riuscirebbe a crearla); se il compose ha anche altri container,
     toglie solo i compagni e lo segnala. Un Node-RED compagno resta alla sua versione,
     come quello nativo. Un compagno con un altro nome (su un impianto `nodered`, un
     container sciolto) si rinomina prima di lanciare lo script
     (`docker rename nodered node-red`), altrimenti resta fuori dal controller e si
     tiene la porta 1880.
4. **Porte seriali USB** (zwave/modbus): rilevate da `EXTRA_JAVA_OPTS` (solo le righe
   attive: il file del pacchetto ha un esempio commentato con `/dev/ttyS0`, che sulla
   C4 è la console seriale), dalle `things`/jsondb e dai nodi presenti. Una seriale già
   usata da un container che resta fuori dal controller (es. un vecchio
   `zwavejs2mqtt`) non viene mappata, e il container viene elencato. Mappate **1:1** nel container openhab (non
   rimappate su `/dev/zwave`, così le config dei binding nativi restano valide);
   aggiorna `gnu.io.rxtx.SerialPorts` e il GID di `dialout`. Vengono mappati solo i
   device **fisicamente presenti**; quelli referenziati ma assenti vengono segnalati.
5. **Solo se openhab risulta in esecuzione** dopo l'avvio → `systemctl disable` dei
   servizi nativi (così al boot parte **solo** lo stack Docker). In caso contrario
   NON disabilita nulla e stampa le istruzioni di rollback.
6. **Pulizia banner openhabian**: disattiva gli script di login in `/etc/profile.d` e
   `/etc/update-motd.d`, svuota `/etc/motd`, rinomina in `.bash_profile.disabled-arfea` il
   `~/.bash_profile` di openHABian (carica `/opt/openhabian` e stampa il logo: togliergli
   solo delle righe lasciava `openhab3_is_installed: command not found`, Redmine #399),
   rimuove le righe `FireMotD`/`version.properties` da `bashrc`/`profile` — elimina gli
   errori al login SSH (`FireMotD: command not found`,
   `sed: can't read .../version.properties`, welcome ASCII di openHAB). Tutto
   **reversibile**: i file toccati sono copiati in `arfea-controller/backups/login-banners-*`.

**Salto di versione (OpenHAB 3.x nativo → 5.x):** OpenHAB parte con l'immagine del
template e aggiorna da solo l'userdata al primo avvio (lo strumento di upgrade passa
per tutte le versioni intermedie). Prima di avviarlo lo script prepara la copia:

| Cosa | Perché |
|---|---|
| script Jython da `automation/jsr223/python` a `automation/jython`, librerie in `automation/jython/lib` | dal 4.2/5.x il Jython legge solo lì, e gli script rimasti in `jsr223` **non si caricano, senza un errore nel log** |
| JS Scripting aggiunto agli addon | lo vogliono `arfea_controller.js` e `arfea_system.js` e le trasformazioni `JS(...)`; il 3.x non ce l'ha |
| item doppioni di `arfea.items` tolti dal JSONDB | il vecchio HABApp ARFEA (e il Jython ARFEA 2.x di OpenHAB 2) li creava via REST (`users_list`, `send_message`, `timeSlot`, ...). Da un OpenHAB 2.x il file è ancora `org.eclipse.smarthome.core.items.Item.json`: lo rinomina l'aggiornamento al primo avvio (Redmine #844) |
| `default = ...` tolto da Strategies nei `.persist` | dal 5.1 rende il file illeggibile (solo se ogni voce ha già le sue strategie, altrimenti lo segnala) |
| log di HABApp relativi, vecchie regole `system/arfea.py`, `system/time.py`, `tools/tools.py` messe da parte | percorsi dell'host inesistenti nel container (HABApp in loop); le regole le sostituiscono `arfea_system.js` e `aasystem/tools.py` |
| `logging.yml` di un HABApp vecchio (con `MemoryHandler`) messo da parte | HABApp 25 lo segnala come errore a ogni avvio, e con tutto a ERROR non si vedono gli avvisi; il controller mette il suo (WARN) |
| carichi `type: NC` in `params/loads.yml` scritti `'NO'` | nel codice nativo, 24.11 e 25.04 l'inversione NC non girava mai (OFF = carico staccato, come NO); nel codice 25.12.x gira sullo stesso item e il carico commuta all'infinito (Redmine #303). Originale in `loads.yml.prima-della-migrazione` |
| config di Felix FileInstall col percorso nativo degli addon messe da parte | su un OpenHAB 3.x nativo la userdata ne ha una col nome a UUID che punta a `/usr/share/openhab/addons`: il FeatureInstaller legge da lì la cartella degli addon, nel container non esiste e **nessun addon si installa** («Could not determine addons folder…», thing HANDLER_MISSING_ERROR) |

Alla fine stampa cosa resta **da guardare a mano**:
- **regole UI in JavaScript**: dal 4.0 `application/javascript` è GraalJS, non più
  Nashorn. Tipico: `getStatus() == 'OFFLINE'` su un enum Java non è più vero, serve
  `getStatus().toString()`;
- **thing MQTT Home Assistant** creati prima del 4.3 (`mqtt:homeassistant_...`): dal 5.0
  cambiano gli ID dei canali e dal 5.1 il binding è a parte (lo installa l'upgrade).
  Si eliminano, si riapprovano dall'inbox (`homeassistant:device:...`) e si
  ricollegano gli item. Eliminare un thing **non** cancella i suoi collegamenti:
  restano nel JSONDB e puntano a canali che non esistono più, ed è da lì che si
  ricostruisce la mappa. Il canale nuovo si chiama `<objectid>#sensor` (o solo
  `<objectid>` per gli interruttori, es. `switch_1`), dove `objectid` è nella
  configurazione del canale vecchio; il `state_topic` va confrontato con quello della
  discovery retained. Su un impianto migrato: 29 item ricollegati così, tutti verificati;
- se il log dice *Graal JavaScript language not initialized*, riavviare il container
  openhab (JS Scripting installato a caldo).

**Impianti con deasy/Undici** (Redmine #280): Undici sta sempre in docker, nel suo
compose in `/opt/docker_store/deasy` (container `deasy`, `mariadb`, `autoheal`), che resta
suo e non lo gestisce il controller. A migrazione finita lo script:
- mette il compose sulla rete del controller (`domotica`) al posto della sua rete
  esterna (per esempio `shared_network`) e lo riavvia. Node-RED, che fa da ponte fra
  OpenHAB e Undici, continua a chiamarlo `deasy`; la copia del compose resta in
  `docker-compose.yml.prima-della-migrazione`;
- esclude `deasy/mariadb/database` dal backup del controller. Copiato a caldo sarebbe
  inutilizzabile, e il database lo salva a mano chi gestisce deasy.

**Undici nativo → docker**: [scripts/deasy-to-docker.sh](../scripts/deasy-to-docker.sh) (prova a
vuoto per default, `--apply` per eseguire). Prende il **kit**, cioè Dockerfile, compose,
lighttpd, libreria RXTX, Java e watchdog copiati da un impianto dove Undici gira già in
docker, e l'immagine `deasy-deasy` caricata con `docker load`. Porta in
`/opt/docker_store/deasy` `/opt/undici`, `/etc/undici`, `/var/www` e il database: dump e
import da una MariaDB nativa, oppure spostamento della cartella dati da un container.
Adatta il compose (seriale, `/etc/undici` montata, credenziali, rete), ferma il nativo,
avvia i container, installa il watchdog col log del container ed esclude il database dal
backup. Undici resta fermo un minuto o due; niente si cancella, e alla fine lo script
stampa come tornare indietro. Comandi per copiare kit e immagine nel catalogo dello
Script Hub.

Casi visti sugli impianti (Redmine #316):
- il vecchio container della MariaDB si chiama già `mariadb`, come quello del kit: lo
  script lo ferma e lo rinomina `mariadb-prima-deasy` prima di avviare il compose;
- MariaDB in un container in rete host, con `db.host` a un indirizzo dell'host (per
  esempio `172.17.0.1`, il gateway di docker0): si prende il container in rete host che
  monta `/var/lib/mysql`;
- il cron che riaccende Undici nativo può chiamarsi `check_undici.sh` o
  `undici_whatchdog.sh`: si commentano entrambi, altrimenti riaccenderebbe il nativo e
  si prenderebbe la seriale della XBee;
- dati della MariaDB già in `/opt/docker_store/deasy/mariadb` (uno stack di Portainer
  «deasy» con la sola MariaDB): restano dove sono, e lo script non si ferma su «esiste
  già» se la cartella contiene solo quelli;
- MariaDB con un IP fisso fra i primi della rete del controller (`db.host=172.11.0.2`):
  il controller crea `domotica` senza riservare indirizzi, e al riavvio quell'IP può
  prenderlo un altro container (su un impianto mosquitto). La MariaDB non riparte
  («Address already in use», e `restart: always` non riprova un avvio fallito), Undici
  nativo muore sulla connessione al database. Lo script riconosce il container anche
  fermo, per l'IP fisso, e solo se monta `/var/lib/mysql`;
- container della MariaDB tolto (per esempio da `docker system prune -a`, che toglie i
  container fermi e le loro immagini) ma dati rimasti nella cartella montata: si passa
  la cartella con `--db-data` (e la sua `/home/store` con `--db-store`);
- un servizio del compose senza rete (`autoheal` nel kit) farebbe creare a compose la
  rete `deasy_default`: sul kernel 4.9 con `iptables-nft` la creazione fallisce
  (`RULE_INSERT failed`) e deasy non parte col nativo già fermo (su un impianto 2
  minuti di fermo). Lo script mette ogni servizio senza rete su quella del controller.

Con poco spazio (l'immagine deasy pesa 1,9 GB) si può migrare prima il controller e
Undici dopo la pulizia: la MariaDB in un container sciolto resta accesa, e Node-RED, che
raggiungeva Undici su `172.17.0.1`, lo raggiunge ancora dalla rete del controller. Non
se la MariaDB ha un IP fisso fra i primi della rete (vedi sopra): al primo riavvio
Undici si ferma, quindi lì Undici va in docker subito. Per far posto non serve
`docker system prune -a`: toglie anche i container fermi, le loro immagini e i tag
esatti di `arfea.yml` quando un `:latest` punta alla stessa immagine.
Quando Undici passa in docker, nel flow «Deasy Connection Parameters» l'indirizzo va
cambiato a mano in `deasy`.

Undici usa la porta 80 e la seriale della XBee: nessun conflitto col controller.
Sull'host possono restare il watchdog `undici-watchdog.service`, che serve, e avanzi del
nativo come `php5.6-fpm`, `lighttpd` e `undici.service`, da disattivare.

**Un vecchio zwavejs2mqtt → zwave-js-ui del controller** (fatto su un impianto migrato):
fermare il vecchio container e togliergli il riavvio automatico
(`docker update --restart=no zwavejs2mqtt && docker stop zwavejs2mqtt`), copiare il suo
store (`/home/<utente>/store`) in `/opt/docker_store/zwave-js-ui` e nel `settings.json`
cambiare solo `zwave.port` → `/dev/zwave` e `mqtt.host` → `mosquitto` (il container sta
sulla rete Docker del controller). Restano le **chiavi di sicurezza S0/S2**, i nomi dei
nodi e il nome del client MQTT, quindi i topic e la discovery Home Assistant non
cambiano. Mai avviare zwave-js-ui con la config di default su una chiavetta già in
uso: senza chiavi re-intervista i nodi sicuri senza sicurezza.

Trappole viste sullo stesso impianto, prima di approvare i thing Home Assistant:
- **`gateway.ignoreLoc` di zwave-js-ui deve restare `false`** se i nomi dei nodi si
  ripetono (tre «allagamento», quattro «movimento» in stanze diverse). Salvando la
  pagina impostazioni della UI 11.x può diventare `true`: i topic perdono la stanza
  e nodi diversi scrivono sugli stessi topic e sulle stesse discovery.
- **Discovery vecchie nel database di mosquitto**: il broker migrato (o un periodo
  con `ignoreLoc`) si porta dietro discovery retained di nomi che il gateway non usa
  più. Il binding le unisce a quelle giuste nello stesso thing e i canali nascono
  doppi o con suffissi (`water_binary_sensor#sensor`). Prima di approvare:
  `mosquitto_sub --retained-only -t 'homeassistant/+/+/+/config'`, e ogni nodeid che
  il gateway non pubblica più si cancella con `mosquitto_pub -r -n -t <topic>`
  (salvandolo prima su file).
- Nel binding Home Assistant 5.2.1 modificare la configurazione di un thing, o
  disattivare il broker, può bloccare lo smontaggio degli handler (*Disposing handler
  … takes more than 5000ms* ogni 10 s): si sblocca solo riavviando il container
  openhab.

> ⚠️ **Salto di major (2.x → 5.x):** i dati vengono comunque copiati e l'immagine
> OpenHAB 5.x prova l'upgrade automatico dell'userdata, ma da OpenHAB 2.x può
> servire una **revisione manuale** di things/binding. Lo script lo segnala e va
> sempre verificato il funzionamento dopo l'avvio. Verifica anche i parametri di
> connessione (OpenHAB/MQTT) in `openhab/conf/habapp/config.yml`.

> Lo script è **incluso nel tarball** (`arfea-controller/scripts/migrate-to-controller.sh`):
> se lo lanci dalla directory del repo/`scripts/` con il tarball accanto lo usa
> direttamente, altrimenti lo rigenera al volo con `build-update-tarball.sh`.

### 4.8 Raspberry con OpenHAB nativo (senza controller)

Le Raspberry Pi 3 con Raspbian 9/10 a 32 bit e OpenHAB 2.x nativo restano fuori dal
controller: le immagini OpenHAB 5.x escono solo per arm64 e amd64 (servirebbe
reinstallare il sistema a 64 bit), 1 GB di RAM è poco per OpenHAB 5 con Java 21, docker
e controller, una SD da 8 GB non regge il pacchetto addon (~600 MB più l'estrazione) e
HABApp (~1,2 GB), e da OpenHAB 2.x le regole che chiamano script dell'host con `sudo`
(access point, LCD) vanno riscritte. Si passano al controller cambiando la centralina,
oppure reinstallando la Raspberry con Raspberry Pi OS a 64 bit su una microSD nuova
([§4.9](#49-raspberry-pi-col-controller)).

**Pulizia:** [scripts/pulizia-raspberry.sh](../scripts/pulizia-raspberry.sh) (Redmine #325),
dal PC o dallo Script Hub con `--centralina <alias>` (ripetibile), oppure sulla Raspberry
da root. Per default è una prova a vuoto; `--apply` toglie:

- il **desktop** (LXDE/PIXEL, lightdm, Xorg, Chromium e le applicazioni delle immagini
  «with desktop», con i pacchetti che ne dipendono), che gira anche senza schermo. Resta
  se c'è uno schermo collegato (EDID sull'HDMI, display DSI, touch), se un browser è in
  esecuzione, se un crontab o un servizio usa il display, o con `--tieni-desktop`. Senza
  HDMI la Raspberry risponde «Unk-Composite» (uscita composita): non è uno schermo.
  L'avvio passa a `multi-user.target`, e se ne vanno cache e profili di Chromium degli
  utenti. Le librerie X che servono alla Zulu 8 di OpenHAB (`libx11-6`, `libxtst6`, …)
  restano;
- `oracle-java8-jdk`, se il java di sistema è un altro e nessuno lo usa;
- i pacchetti che apt dà già per inutili, compresi i kernel vecchi;
- cache apt, journal oltre 200 MB, log ruotati. I log grandi ancora in uso li segnala
  soltanto.

Restano OpenHAB, il Java in uso, la rete (dhcpcd, wpa_supplicant, hostapd, dnsmasq,
NetworkManager), openvpn, ssh, samba, nginx, ser2net, nodejs, mosquitto, docker, kernel e
firmware, le chiavi dei repository e i pacchetti dei servizi in esecuzione (eseguibile e
librerie caricate). La simulazione segna questi pacchetti come installati a mano in una
copia dello stato di apt: con `nome+` apt li porterebbe alla versione candidata, e su una
Raspberry con pacchetti più nuovi della candidata non trovava soluzione; con
`nome=versione` per l'autoremove non contano, e la simulazione arrivava a togliere un
migliaio di pacchetti (fermata dal controllo sugli essenziali). Se apt volesse togliere
altro, o installare e aggiornare qualcosa, la rimozione non parte. Su una Raspberry 3 con
il desktop se ne vanno circa 210 pacchetti (450-770 MB): con cache apt e log ruotati la SD
da 8 GB ha recuperato da 0,9 a 1,9 GB. Togliendo lo splash di avvio, da `cmdline.txt`
spariscono `quiet splash plymouth.ignore-serial-consoles`: è atteso, e lo script lo dice;
ogni altro cambio a `cmdline.txt` o `config.txt` lo segnala da controllare prima di
riavviare. Con `--apply` dal PC lo script gira sulla Raspberry in un'unità
`systemd-run` (log in `/var/tmp/pulizia-raspberry.log`): se la VPN cade, apt non resta a
metà.

### 4.9 Raspberry Pi col controller

Con **Raspberry Pi OS a 64 bit** (Debian 12 o 13) una Raspberry Pi 3 o 4 regge il
controller con OpenHAB 5. Provato su una 3B+ da 1 GB, rimettendo su dal suo backup un
impianto col vecchio docker-compose (Redmine #403). Si parte da una microSD nuova (almeno
16 GB) flashata con Raspberry Pi Imager (utente, ssh, rete). Lo script è
`preparaArfea-raspberry.sh`, nella repo privata, e vuole accanto `install.sh`
(fase 1 e setup interattivo) e, per il ripristino, `migrate-to-controller.sh`:

```bash
sudo bash preparaArfea-raspberry.sh                        # fase 1: poi riavvia da sola
sudo bash preparaArfea-raspberry.sh                        # fase 2: setup interattivo
sudo bash preparaArfea-raspberry.sh --ripristina backup.tar.gz   # fase 2: da un vecchio impianto
sudo bash preparaArfea-raspberry.sh --ottimizza            # solo i ritocchi, su una già installata
sudo bash preparaArfea-raspberry.sh --misura 10            # MB scritti sulla SD in 10 minuti
```

**La microSD.** Una scheda si consuma con le scritture, e su una centralina quasi tutte
sono periodiche: log, journal, swap. Lo script le toglie dalla scheda:

- journal di sistema **solo in RAM** (`Storage=volatile`, al massimo 48 MB): si perde a
  ogni riavvio;
- swap **solo zram** (compresso in RAM). Raspberry Pi OS 13 di serie usa `zram+file`, che
  scrive le pagine ferme su `/var/swap`; sul 12 `dphys-swapfile` è un file di swap sulla
  SD e lascia il posto a `systemd-zram-generator`;
- log dei container nel journal, cioè in RAM: `log_driver: journald` in `arfea.yml`
  (controller ≥ 1.8.20, [§3](#3-configurazione-arfeayml)) e, per il controller stesso, un
  `docker-compose.override.yml` che l'OTA non tocca. `docker logs` funziona come prima;
- log di OpenHAB (`userdata/logs`, 64 MB), HABApp (`conf/habapp/log`) e zwave-js-ui
  (`zwave-js-ui/logs`) in **tmpfs**, montati da `/etc/fstab` prima che Docker parta, e
  log4j2 di OpenHAB a file da 4 MB con 2 copie (di serie 16 MB e 7). Un servizio acceso
  dopo dalla Web UI vuole un `--ottimizza`;
- **persistenza rrd4j di OpenHAB in RAM**, come lo zram di openHABian. Senza un
  `rrd4j.persist` OpenHAB salva ogni minuto tutti gli item numerici: sulla 3 della prova
  101 file riscritti ogni minuto, 120 MB all'ora, l'85% di tutto quello che arrivava
  sulla SD dopo aver tolto i log. La cartella `userdata/persistence/rrd4j` sta in tmpfs
  (`arfea-ram-persistenza.service`, che parte prima di Docker e si ferma dopo) e si copia
  sulla SD ogni 6 ore e a ogni spegnimento pulito, file per file con un rename. Il
  prezzo: se manca la corrente si perdono al massimo le ultime 6 ore dei grafici. mapdb
  (gli stati che OpenHAB ripristina all'avvio) resta sulla SD: scrive solo quando un
  valore cambia;
- timer di apt e di man-db spenti (le liste di apt erano decine di MB al giorno),
  `noatime`.

**La RAM.** Con 1 GB OpenHAB ha `-Xms192m -Xmx320m` (i valori di openHABian),
`-XX:TieredStopAtLevel=1 -XX:ReservedCodeCacheSize=64m` (solo il compilatore C1: C2 a
ogni compilazione prende decine di MB) e `-XX:+ExitOnOutOfMemoryError`. Senza schermo
`gpu_mem=16` dà circa 50 MB in più a Linux (`--display` per lasciarlo), e il cgroup della
memoria si accende in `cmdline.txt` (il kernel della Raspberry lo tiene spento, e Docker
senza non misura la memoria dei container). Raspberry Pi OS accende di serie il
**watchdog hardware** (`RuntimeWatchdogSec=1m`): un sistema che resta bloccato un minuto,
per esempio a forza di swap, si resetta da solo. Sulla 3 della prova è successo una volta
con OpenHAB senza le opzioni di C1. Col journal in RAM un reset non lascerebbe traccia:
lo script tiene un registro degli avvii in `/var/log/arfea-avvii.log`, che dice se prima
dell'avvio lo spegnimento è stato pulito o no (watchdog, corrente, blocco). Nel
ripristino si portano solo i servizi che lavoravano: un HABApp senza regole o un
Node-RED con un flow di prova costano 100-150 MB l'uno. Si accendono dopo dalla Web UI,
se servono (`--servizi` per sceglierli subito).

**Z-Wave: binding di OpenHAB, non zwave-js-ui.** Su una Raspberry 3 zwave-js-ui molto
probabilmente non funziona e blocca l'intera centralina. Su una 3B+ a 64 bit (kernel 6.18,
zwave-js-ui 11.24.1, Aeotec Z-Stick Gen5) la Raspberry si pianta 15-20 secondi dopo che il
container apre la chiavetta: niente rete, a volte senza riavvio del watchdog (Redmine #523).
Alimentazione, memoria, `gpu_mem`, driver grafico, frequenza della CPU, soft reset e batteria
della chiavetta sono stati esclusi uno per uno. Col binding Z-Wave di OpenHAB la stessa
chiavetta funziona: zwave-js-ui resta spento (e mosquitto, se serviva solo a lui), la
chiavetta si mappa nel container di OpenHAB per `/dev/serial/by-id` come `/dev/ttyACM0`
(Web UI del controller, Dispositivi di openhab) e il controller è una thing
`zwave:serial_zstick`. Vale finché non si trova una versione di zwave-js-ui che regge; su un
sistema a 32 bit (armv7) non è stato provato. Poi si mettono il controllo della
chiavetta e l'heal spento ([§6.12](#612-z-wave-col-binding-di-openhab)).

**La rete resta a Raspberry Pi OS.** Raspberry Pi OS ha già NetworkManager, col suo
profilo DHCP automatico: il controller non gestisce la rete della Raspberry. Il setup
non propone il passaggio di `arfea-network-nm.sh` ([§6.11](#611-rete-lan-wifi-e-access-point)),
lo script su una Raspberry non fa niente, e `arfea.yml` ha l'access point di emergenza
spento (`access_point.enabled: false`, rimesso anche da `--ottimizza`). Il passaggio,
pensato per netplan e systemd-networkd, su una 3 ha preso per statica la LAN in DHCP e
ha creato `arfea-lan` senza DNS (su Raspberry Pi OS `resolvectl` non c'è), togliendo il
profilo di serie: senza DNS la VPN non trovava più il server (Redmine #522). Dove è già
successo si tolgono `/etc/NetworkManager/conf.d/90-arfea.conf` e il profilo `arfea-lan`
(`/etc/NetworkManager/system-connections/arfea-lan.nmconnection`, anche con la microSD
montata sul PC) e si spegne l'access point in `arfea.yml`: al riavvio NetworkManager
ricrea il suo profilo DHCP. La scheda **Rete** della Web UI dice che la LAN «non è
gestita da NetworkManager» e suggerisce lo script: su una Raspberry è normale.

**Il ripristino** (`--ripristina`) prende il tar.gz di `/opt/docker_store` di un impianto
col vecchio docker-compose, anche uno stack di Portainer: legge il compose
dall'archivio, estrae i dati senza cache e tmp di OpenHAB e senza Portainer né frontail
(restano solo nel backup: Portainer non fa parte di un impianto ARFEA, e sul sistema
nuovo non arriva mai), e lancia `migrate-to-controller.sh` col compose ridotto ai
servizi scelti. La migrazione ricava dagli IP fissi del compose la vecchia rete (che
sulla Raspberry nuova non c'è) e porta i broker MQTT a `mosquitto`/`localhost`; a 64 bit
OpenHAB passa subito alla versione del template, e l'userdata lo aggiorna OpenHAB al
primo avvio. I ritocchi ad `arfea.yml` e le cartelle di log li fa prima del primo avvio
(`MIGRATE_HOOK`): fermare OpenHAB mentre aggiorna l'userdata non si deve. I servizi che
il controller non conosce (un bridge fatto in casa, per esempio) non si portano: lo
script li elenca a fine lavoro.

**Raspbian 9 (stretch) e 10 (buster): l'avanzamento del sistema.** Le Raspberry in giro
non si possono riflashare, e su stretch Docker e il controller non vanno. Prima della fase
1 lo script porta il sistema a **bullseye** (Debian 11), un passo e un riavvio per volta
(stretch → buster → bullseye), restando a 32 bit:

```bash
sudo bash preparaArfea-raspberry.sh            # su stretch/buster: dice cosa farebbe, non tocca niente
sudo bash preparaArfea-raspberry.sh --avanza   # un passo, poi riavvia; si rilancia fino a bullseye
```

Con `--avanza` lo script si sposta da solo in un'unità systemd (`arfea-avanzamento`, log
in `/root/arfea-avanzamento/avanzamento.log`): se cade la connessione apt non resta a metà.
La **VPN** è l'unica strada per la centralina, e non si ferma mai:

- apt non ferma né riavvia openvpn, la rete (dhcpcd, NetworkManager, wpa_supplicant) e ssh:
  per tutto l'aggiornamento lo vieta una `policy-rc.d`, e fino al riavvio gira il processo
  di prima;
- una sentinella, ogni 5 secondi, fa ripartire openvpn se si ferma e rimette com'erano i
  file di `/etc/openvpn` che nessun pacchetto possiede (configurazioni e chiavi) se
  cambiano o spariscono. La cartella intera è fotografata in `/root/arfea-avanzamento`;
- i repository di altri (il vecchio OpenHAB, Zulu, NodeSource) si spengono, quelli di
  Raspbian passano alla versione nuova (`legacy.raspbian.org` per stretch e buster);
- prima del riavvio l'openvpn nuovo prova la configurazione in uno spazio di rete
  isolato, senza collegarsi: opzioni che la versione nuova non ha più, certificati
  rifiutati dal livello di sicurezza di OpenSSL, cifrari che mancano. Se non la accetta
  lo script prova le correzioni note su una copia; se nemmeno così passa, **non
  riavvia**. Controlla anche che i moduli di rete del kernel che partirà ci siano, che
  `config.txt` e `cmdline.txt` siano quelli di prima e che un NetworkManager arrivato con
  l'aggiornamento non prenda la rete a dhcpcd;
- **paracadute**: l'openvpn di prima, con le sue librerie, resta in
  `/var/lib/arfea-openvpn-<versione>`. Dopo il riavvio un timer (a 4, 8, 15 e 30 minuti)
  guarda se il tunnel ha l'indirizzo di prima; se no ferma il nuovo openvpn e fa partire
  quello vecchio con la configurazione di prima. Se ne va da solo a fine fase 2, con la
  VPN nuova su.

Provato in un container Raspbian stretch su una Raspberry, con la configurazione VPN di
una centralina vera (ma `remote 127.0.0.1`, per non collegarsi): stretch → buster →
bullseye in 12 minuti, openvpn mai riavviato (stesso processo da capo a fondo: apt ci ha
provato e `policy-rc.d` l'ha fermato), `/etc/openvpn` intatta, la configurazione
accettata da OpenVPN 2.4.7 e 2.5.1, il paracadute di stretch funzionante sopra bullseye,
dhcpcd al suo posto e nessun NetworkManager. Il riavvio vero e il kernel nuovo un
container non li prova: il primo impianto si avanza con qualcuno raggiungibile vicino.

Servono 1500 MB liberi su `/` e 20 MB su `/boot` (lo script lo controlla prima). Su una
Raspberry con OpenHAB nativo, dopo la fase 1 la fase 2 è `--migra`: l'impianto passa al
controller sul posto (`migrate-to-controller.sh`, flusso nativo) invece del setup da zero,
che si scontrerebbe col nativo sulla porta 8080. Da OpenHAB 2.x le regole vanno riguardate
come in ogni migrazione da 2.x. Oltre bullseye (`--fino-a bookworm|trixie`) lo script va,
tenendo kernel e firmware di bullseye (Raspberry Pi non prevede il passaggio sul posto a
bookworm: cambiano i pacchetti del kernel e `/boot/firmware`), ma non è provato su una
Raspberry vera: prima su una di prova.

**A 32 bit** OpenHAB si ferma alla **4.3.11** (la 5 esce solo per amd64 e arm64) e
Node-RED alla **4.1** con Node 22: lo script li mette in `arfea.yml`. Docker viene dal
repository Debian armhf (quello per Raspbian si è fermato alla 28). Il controller dal
1.8.20 si costruisce anche su arm a 32 bit e non propone le release con immagini che
non esistono per la centralina ([§4.4](#44-aggiornare-le-versioni-software-dallapp-non-tecnico)):
gli aggiornamenti di OpenHAB lì si fermano. Per OpenHAB 5 e per le release certificate
serve il sistema a 64 bit.

### 4.10 Aggiornare Ubuntu sulla centralina

Ubuntu passa da 20.04 a 22.04 e da 22.04 a 24.04 con `scripts/avanza-ubuntu.sh` (Redmine
#1365), **mai con `do-release-upgrade` lanciato a mano**: alla centralina si arriva in SSH
solo dalla VPN, e se dopo il riavvio la VPN, la rete o SSH non tornano bisogna andare sul
posto. Ci si ferma a 24.04. Armbian e Raspberry non sono previsti (per le Raspberry:
[§4.9](#49-raspberry-pi-col-controller)).

Prima: un backup (`scripts/backup-centralina.sh`), e per i primi impianti qualcuno vicino alla
centralina. Dal PC si copia lo script, poi si lavora sulla centralina:

```bash
scp scripts/avanza-ubuntu.sh <utente>@<IP_CENTRALINA>:/tmp/
ssh -t <utente>@<IP_CENTRALINA> 'sudo bash /tmp/avanza-ubuntu.sh'             # prova a vuoto
ssh -t <utente>@<IP_CENTRALINA> 'sudo bash /tmp/avanza-ubuntu.sh --avanza'    # un passo, poi riavvia
ssh -t <utente>@<IP_CENTRALINA> 'sudo bash /root/arfea-avanzamento/avanza-ubuntu.sh --stato'
ssh -t <utente>@<IP_CENTRALINA> 'sudo bash /root/arfea-avanzamento/avanza-ubuntu.sh --conferma'
```

Il lavoro gira nell'unità `arfea-avanzamento`: se cade la connessione va avanti. Il log è
`/root/arfea-avanzamento/avanzamento.log`.

1. **Controlli.** Lo script non parte se mancano 3000 MB su `/`, se la VPN non è accesa
   (`--senza-vpn` dove non c'è), se la centralina esce dal wifi, se è in corso un backup o un
   aggiornamento del controller, o se ci sono servizi fuori da Docker che cambierebbero
   versione, come mosquitto, MariaDB o PHP (`--anche-nativi` per andare avanti).
2. **Aggiornamenti della versione di adesso.** Se chiedono un riavvio lo script riavvia e si
   ferma: si rilancia lo stesso comando. È anche la prova che la centralina torna da sola.
3. **Il passo.** Apt non ferma VPN, rete, firewall e Docker: OpenHAB lavora fino al riavvio.
   Una sentinella ogni 5 secondi rimette i file di `/etc/openvpn`, la VPN, SSH e la rete se
   spariscono. I repository di altri (Docker) restano spenti. `pigz`, che arriva con Docker, è
   messo da parte: quello di 22.04 non va con la `zlib` di 24.04 e bloccherebbe la creazione
   dell'initrd («zlib version less than 1.2.3»).
4. **Controlli prima del riavvio**: l'openvpn nuovo accetta la configurazione, SSH fa entrare
   una connessione nuova con le regole di prima, rete, nomi, firewall, kernel. Se uno non
   passa **non riavvia** e dice cosa sistemare; poi `--riprendi`. Lo stesso comando finisce un
   aggiornamento interrotto dalla corrente.
5. **`--conferma`**, quando è tutto a posto: toglie il soccorso e le copie delle chiavi della
   VPN, e riaccende i repository spenti per la versione nuova.

**Il soccorso** si arma prima di toccare qualcosa e guarda la centralina dopo ogni avvio, a 3
minuti e poi ogni 5, fino a `--conferma`:

| Se manca | Cosa fa |
|---|---|
| la rete | rimette a mano indirizzo e gateway di prima, sulla scheda con lo stesso MAC |
| SSH | lo fa ripartire, se serve con la configurazione di prima |
| la VPN (dopo 7 minuti) | fa partire l'openvpn di prima, copiato in `/var/lib/arfea-soccorso` con le sue librerie e la sua configurazione; se il nome del server non si risolve usa l'IP |

Dopo un riavvio andato male si aspettano quindi **10 minuti** prima di muoversi. Se `--stato`
dice che qualcosa gira col soccorso, si sistema quello che manca prima di riavviare di nuovo.
Il soccorso non ripara un kernel che non parte, una scheda rotta o un cavo staccato.

**ODROID-C4 col kernel 4.9:** da 22.04 Docker parte solo coi cgroup v1. Lo script aggiunge
`systemd.unified_cgroup_hierarchy=0` in `/media/boot/boot.ini` prima del riavvio (l'originale
resta in `/root/arfea-avanzamento/prima`), e non riavvia se è cambiato altro in `/media/boot`.

Provato su macchine virtuali amd64 con riavvii veri, entrando in SSH solo dalla VPN: 20.04 →
22.04 → 24.04 con NetworkManager e con netplan; corrente staccata coi pacchetti a metà;
configurazione che l'openvpn nuovo rifiuta; rete, SSH, `arfea.conf` e risoluzione dei nomi rotti
tutti insieme prima del riavvio (rientrata dopo 8 minuti). **Su una ODROID vera non è ancora
provato**: kernel 4.9 e `boot.ini` erano finti.

---

## 5. Comandi Docker comuni

### 5.1 Il compose (SOLO il controller)

I comandi `docker compose` vanno eseguiti in
`/opt/docker_store/arfea-controller/` e riguardano **solo il controller**.
```bash
# sulla board, in /opt/docker_store/arfea-controller
docker compose ps                       # stato del controller
docker compose up -d                     # avvia (usa l'immagine esistente)
docker compose up -d --no-build          # avvia senza rebuild
docker compose up -d --build --force-recreate   # rebuild + ricrea
docker compose restart arfea-controller  # riavvia il controller
docker compose logs -f arfea-controller  # log del controller
docker compose down                      # ferma e rimuove il controller
```

### 5.2 I container gestiti dal controller (modo corretto: API)

openhab, mosquitto, habapp, zwave-js-ui, zigbee2mqtt, node-red, otbr **non**
sono nel compose: gestiscili dalla web UI, dal widget OpenHAB o via API.
```bash
# sulla board (dal 1.9.0 la API key serve anche da localhost)
K=$(sudo sed -n 's/^[[:space:]]*api_key:[[:space:]]*//p' /opt/docker_store/arfea-controller/config/arfea.yml | head -1 | tr -d "\"'")   # la chiave (dal 1.9.0 serve anche da localhost)
curl -s -H "X-API-Key: $K" localhost:8888/api/services                       # lista + stato
curl -s -H "X-API-Key: $K" localhost:8888/api/services/openhab               # stato singolo
curl -H "X-API-Key: $K" -X POST localhost:8888/api/services/openhab/start    # avvia
curl -H "X-API-Key: $K" -X POST localhost:8888/api/services/openhab/restart  # riavvia (env invariate)
curl -H "X-API-Key: $K" -X POST localhost:8888/api/services/openhab/recreate # RICREA (applica arfea.yml)
curl -H "X-API-Key: $K" -X PUT  localhost:8888/api/services/node-red/enable  # abilita+avvia+dipendenze
curl -H "X-API-Key: $K" -X PUT  localhost:8888/api/services/node-red/disable # disabilita+ferma
curl -s -H "X-API-Key: $K" "localhost:8888/api/services/zigbee2mqtt/logs?lines=80"  # ultime righe del log
```

`start`, `restart` e `recreate` valgono solo per un servizio **acceso** in
`arfea.yml` (dal controller 1.9.10, Redmine #1131). Su un servizio spento
rispondono 409: prima si accende con `enable`, che scrive `arfea.yml` e avvia
anche le dipendenze (mosquitto per zwave-js-ui e zigbee2mqtt). Fino alla 1.9.9
`start` su un servizio spento creava un container che il controller non
considerava suo: la Web UI non lo mostrava, e un zigbee2mqtt partito senza
chiavetta restava in riavvio continuo senza nessun errore in vista.

Una porta che in `arfea.yml` c'è ma sull'host manca (chiavetta staccata, cavo di
sola ricarica) si salta: il servizio parte senza. Dalla 1.9.10 la risposta di
`start` e `recreate` lo dice (`details.missing_devices`). I device si fissano alla
creazione del container: una porta collegata dopo entra solo con un `recreate`.
Lo stato del servizio la elenca in `devices_to_recreate` (Redmine #388).

### 5.3 Comandi `docker` diretti sui container gestiti

Utili per ispezione/debug. Funzionano perché sono normali container Docker.
```bash
# sulla board
docker ps                                  # container attivi
docker ps -a                               # anche fermi/Created/Exited
docker logs -f openhab                      # log runtime
docker restart openhab                       # riavvio semplice (NON riapplica arfea.yml)
docker inspect openhab                        # config completa (device, env, mount, rete)
docker inspect openhab --format '{{json .HostConfig.Devices}}'   # device mappati
docker exec -it openhab bash                  # shell dentro il container
docker exec -u openhab openhab id             # esegui come utente openhab (uid 9001)
docker stats --no-stream                       # CPU/RAM per container
docker exec openhab printenv EXTRA_JAVA_OPTS   # variabile d'ambiente effettiva
```

### 5.4 restart vs recreate

| | `restart` (`docker restart` / `/restart`) | `recreate` (`/recreate`) |
|---|---|---|
| Cosa fa | Riavvia lo stesso container | Distrugge e **ricrea** il container da `arfea.yml` |
| Env/device/volumi | **Restano quelli vecchi** | **Riletti da `arfea.yml`** |
| Quando | Solo per far ripartire il servizio | Dopo aver cambiato `image`, `devices`, `environment`, `volumes`, ecc. |

> Regola pratica: se hai modificato `arfea.yml`, serve **recreate** (via API
> `/recreate` o dalla UI), non un semplice restart. `docker restart` mantiene le
> vecchie variabili d'ambiente e non applica le modifiche.

---

## 6. Uso dei componenti

### 6.1 OpenHAB (core, porta 8080, `network_mode: host`)
Cuore domotico. Regole in JS Scripting (`conf/automation/js/`). File deployati
dallo skeleton: `arfea.items`, `arfea_controller.js`, `linphone_call.sh`, widget.
La regola JS aggiorna gli stati verso il controller ogni 60s (cron).

**Addon a bordo (installazione senza internet).** Di suo OpenHAB scarica il
binding dalla rete nel momento in cui lo si installa: su una centralina senza
linea l'installazione non riesce e l'impianto resta senza quel pezzo. Il
controller tiene percio' in `openhab/addons` il *kar* ufficiale con **tutti** gli
addon della versione in uso — l'equivalente del pacchetto `openhab-addons` delle
installazioni native. Con quello a bordo i binding si installano offline, dalla
UI di OpenHAB come sempre.

- **Quando lo scarica**: all'avvio del controller, alla creazione/recreate del
  container openhab e quando un aggiornamento cambia la versione di OpenHAB (il
  kar deve combaciare col runtime, altrimenti le feature non si risolvono): il
  pacchetto **segue da solo la versione di OpenHAB**. Scarica il nuovo e solo dopo
  toglie il vecchio. Il download e' in background: OpenHAB parte subito e Karaf
  carica il pacchetto a caldo appena compare nella cartella. Dal controller 1.8.4
  lo ricontrolla anche **ogni ora**: se il download era fallito (linea giù proprio
  durante l'aggiornamento), riprova senza aspettare il riavvio del controller.
- **Quanto pesa**: ~600 MB scaricati, ~1,2 GB a bordo (Karaf lo estrae in
  `openhab/userdata/tmp/kar`). Se il disco libero non basta il download non parte
  e il motivo finisce nei log: riempire l'eMMC fermerebbe tutto, OpenHAB compreso.
- **Effetto sull'avvio** (dal controller 1.8.12, Redmine #277): Karaf estrae il
  pacchetto una volta sola, e ai riavvii successivi lo ritrova in
  `userdata/tmp/kar`. Fino alla 1.8.11 `cont-init.d/20-arfea-custom` svuotava
  `userdata/tmp` e `userdata/cache` a ogni partenza, e i danni erano tre:
  - Karaf ripartiva da zero e reinstallava tutti i bundle, e le regole DSL restavano
    sul class loader vecchio (`Invalid class loader from a refreshed bundle`,
    `sendNotification` non trovato);
  - il pacchetto veniva riestratto ogni volta (2-3 minuti in più);
  - senza internet gli addon si ritrovavano solo grazie al kar.

  Ora la cache resta: un riavvio, anche offline, non ha bisogno di nulla da fuori.
  Lo script non fa nemmeno più `apt-get update` a ogni partenza: installa solo
  quello che manca, e senza rete va avanti (l'entrypoint lo esegue sotto `set -e`,
  e un errore fermerebbe OpenHAB).
- **Dove si vede**: card «Addon OpenHAB (offline)» nella Web UI (stato,
  avanzamento, pulsante per scaricarlo a mano se la centralina e' stata
  installata senza linea) e `GET /api/openhab/addons`.
- **Come si disattiva**: `controller.addons_kar_url: ""` in `arfea.yml`. Con un
  tag immagine senza numero di versione (`latest`, `snapshot`) il controller non
  scarica nulla e lo dice: non saprebbe quale kar prendere.
- Il kar **non entra nel backup**: sono MB ri-scaricabili, non dati
  dell'impianto. Dopo un ripristino lo riporta a bordo il controller.

**OpenHAB 5.3 (release 2026.12.07, Redmine #1327).** Cambiano le basi (Karaf 4.5, Jetty
12, Jakarta EE 10), non quello che l'impianto usa. Cose da sapere:
- gli **addon non ufficiali** (`.jar` o `.kar` messi in `openhab/addons`, Marketplace)
  fatti per la 5.2 o prima non funzionano: ne serve uno per la 5.3. Quelli ufficiali li
  porta il kar, che il controller scarica da solo;
- **SmartThings** è stato riscritto e non passa più dal cloud: thing da cancellare e
  rifare. **Mi IO** (Xiaomi) ha cambiato nome a molti canali: i link vanno rifatti;
- **ipcamera**: gli eventi ONVIF si accettano solo dall'indirizzo della telecamera o da
  quelli in `ipWhitelist`;
- **Shelly RGBW2**: il canale `color#hsb` ora comanda anche acceso/spento e luminosità;
- nelle condizioni di una **sitemap** fra item e valore ci vuole uno spazio o `==`:
  `[item-5]` non si legge più;
- il primo avvio scrive nel log due avvisi, su `rsa_json_web_key.json` e `keystore`
  («was accessible to other users»): OpenHAB toglie da solo i permessi di troppo sui
  suoi file segreti. Compaiono una volta e non c'è niente da fare;
- chi non ha un token da amministratore riceve da `/rest/events` solo gli eventi degli
  item. HABApp ha il token; ai nodi di Node-RED bastano quelli.
- OpenHAB usa circa 45 MB di memoria in più della 5.2 (500 MB prima, 550 dopo, stessa
  configurazione): su una Raspberry con 1 GB si guarda che non finisca in swap.

**Sitemap con immagini o video presi da un item (da OpenHAB 5.2.2).** Un
`Image` o un `Video` di una sitemap passa dal proxy di OpenHAB (`/proxy`). Un `url=`
scritto nella sitemap funziona come prima. Se invece l'indirizzo arriva dallo stato
di un item String (`Image item=TelecameraUrl url="..."`), OpenHAB lo usa solo se
l'host è nell'elenco **allowedHosts** (Impostazioni → Impostazioni di sistema →
Sitemap; `host` o `host:porta`, separati da virgola). L'elenco è vuoto di default:
OpenHAB ripiega sull'`url=` della sitemap e lo dice una volta in `openhab.log`
(`URLs from item states are disabled because 'allowedHosts' is empty`). Si
aggiunge solo l'host della telecamera: chiunque possa cambiare quell'item può far
leggere al proxy qualunque pagina di quell'host. L'app, che mostra le sitemap, segue
la stessa regola; le pagine della Main UI non passano dal proxy e non cambiano. Il
controller non scrive l'elenco da solo.

### 6.2 Samba (tolto)
Non c'è più (controller 1.9.4, release 2026.11.02, Redmine #763). Condivideva
`openhab/conf` in scrittura, con utente e password fissi e l'accesso guest: chi era
in LAN poteva scrivere regole in OpenHAB, cioè eseguire codice. Sugli impianti dove
c'era lo toglie l'aggiornamento di versione 2026.11.02 (`remove_services.yml`):
container fermato e cancellato, servizio tolto da `arfea.yml`, immagine tolta. Le
cartelle condivise erano quelle di OpenHAB, quindi non si perde niente. I file di
`openhab/conf` si raggiungono via SSH/SFTP con la chiave.

### 6.3 Mosquitto (auto-dipendenza, porta 1883)
Broker MQTT. Avviato **automaticamente** quando abiliti zwave-js-ui o zigbee2mqtt;
fermato quando nessuno dei due lo richiede più. Host del broker per i client: `mosquitto`.

**Persistenza** (dal controller 1.8.11): i messaggi retained stanno su disco, in
`/opt/docker_store/mosquitto/data/mosquitto.db`. Prima stavano solo in memoria e
sparivano a ogni riavvio del container (reboot, aggiornamento di versione):
zwave-js-ui non li ripubblica quando si ricollega, e gli item MQTT di OpenHAB
restavano `NULL` finché ogni nodo non ritrasmetteva, anche per ore con le testine a
batteria. Il template ha `persistence true`; a un `mosquitto.conf` già presente che
non ne dice nulla il controller aggiunge le due righe all'avvio e alla creazione del
container. Non tocca un file che nomina già la persistenza o che usa `include_dir`, e
non riavvia il broker: la persistenza vale dal suo avvio successivo.

### 6.4 HABApp (opzionale)
Engine di automazione Python. Tre funzioni attivabili **dalla Web UI** (card
*HABApp*), indipendenti fra loro:

| Funzione | Chiave in `arfea.yml` | Regole installate | Configurazione impianto |
|---|---|---|---|
| Termoregolazione | `thermo` | `rules/thermostats/` + `lib/thermostats/` | `params/thermo.yml` |
| Irrigazione | `irrigation` | `rules/irrigation/` + `lib/irrigation/` | `params/irrigation.yml` |
| Controllo carichi | `loads` | `rules/loads/` + `lib/loads/` | `params/loads.yml` |

**Come funziona.** I sorgenti arrivano con l'OTA del controller (in
`arfea-controller/habapp/<versione>/`, come lo skeleton OpenHAB): abilitare
HABApp **non richiede rete** e le regole sono sempre quelle della versione del
controller in esecuzione. Alla creazione del container il controller deploya in
`openhab/conf/habapp` **solo** le funzioni scelte, più la base comune
(`lib/system/`). Togliere una funzione ne rimuove le regole; le regole
specifiche cliente eventualmente presenti (`accessControl/`, `infraRed/`, ...)
non vengono toccate.

**Autenticazione (non è opzionale).** HABApp deve autenticarsi: openHAB concede
alle richieste anonime il solo ruolo `USER` (`implicitUserRole`, attivo di
default), mentre queste regole creano item e scrivono metadata ad ogni avvio —
endpoint riservati ad ADMIN, che risponderebbero `403`. Il controller conia da
solo un API token admin (console Karaf) e lo scrive in `config.yml` nel campo
`user` (con `password` vuota, come vuole HABApp). Avviene **una volta sola**: se
in `config.yml` c'è già un token valido, il file non viene più toccato — quindi
un `config.yml` personalizzato (location, mqtt) sopravvive agli aggiornamenti.

**Configurazione degli impianti.** Quali termostati, quali zone, quali carichi
si definisce nei `params/*.yml`, editabili dalla Web UI (validazione YAML +
riavvio automatico di HABApp). Non serve più mettere le mani nei file via Samba.
Il controller non li sovrascrive mai: se manca, ne crea uno vuoto (`{}`).

**Priorità del distacco dei carichi.** `params/loads.yml` dice solo quali carichi
si possono staccare; l'ordine sta nell'item `loads_setup`, scritto dall'utente.
La regola scorre l'elenco dal primo: il primo carico acceso è il primo a staccarsi,
e quando la potenza torna disponibile si riattaccano in ordine inverso. Lo si
imposta dal widget **`widget_loadsManager`** (dal controller 1.8.21 lo importa il
controller su ogni impianto; va aggiunto a una pagina): massima potenza
disponibile, poi si toccano i carichi dal meno importante e **SALVA**. Senza
widget basta mandare a `loads_setup` un comando con i nomi degli item separati da
virgola, nello stesso ordine (`a1_lineaCondizionatore,a2_forno`): la regola
ricostruisce l'elenco e accoda i carichi non nominati.

**Carichi NC.** Per la regola un carico acceso (`ON`) è collegato. Dal codice 26.10.3
`type: NC` vale come `NO`, con una riga di avviso in `HABApp.log` (Redmine #303). Nel
codice 25.12.x e 26.10.x fino al .2 la regola rispondeva a ogni cambio di stato del
carico col comando opposto, e il relè commutava all'infinito. Un contatto davvero
normalmente chiuso si inverte sul collegamento dell'item (un profilo sul link), non
nella regola.

**Isteresi della termoregolazione.** Una zona chiama il generatore (caldaia in
inverno, chiller in estate) quando la temperatura passa il setpoint di più di
`deltaSetpoint` (0,2 °C di default): in inverno sotto setpoint − 0,2. Smette quando
lo supera dall'altra parte: in inverno sopra setpoint + 0,2. In mezzo tiene la
scelta di prima. Le valvole on/off della zona seguono la chiamata: aperte finché la
zona chiama, chiuse dopo. Con la finestra aperta la valvola si chiude e la zona non
chiama più. Il generatore si accende se almeno una zona chiama. Fino al codice
26.10.0 nella fascia di mezzo la valvola si chiudeva ma la chiamata restava: con la
valvola chiusa la stanza non arrivava a setpoint + 0,2, e la caldaia restava accesa con
tutte le valvole chiuse. Dal codice 26.10.1 (release 2026.12.01, Redmine #977) le stanze
arrivano a setpoint + 0,2 prima di chiudere.

**Cambio di stagione.** Dal codice 26.10.3 (Redmine #515), in riscaldamento si chiudono
le valvole on/off del freddo (`<termostato>_onoffvalves_cool`), e in raffrescamento
quelle del caldo. Prima, passando da una stagione all'altra, le valvole dell'altra
stagione restavano com'erano, anche aperte. Si chiudono solo quelle non già chiuse, e
mai una valvola che sta in tutti e due i gruppi (impianti con le stesse valvole per
caldo e freddo).

**Antigelo.** Sotto la temperatura antigelo (`antiFreezeTemp`, 6 °C di default, solo in
inverno) la zona apre la valvola e, dal codice 26.10.2, **accende la caldaia** (Redmine
#979): prima la accendeva solo un'altra zona che chiamava. Vale in MAN e in AUTO, non con
il termostato su OFF, e anche con la finestra aperta. Fino al codice 26.10.0 una zona
rimasta in antigelo per più di un minuto non ne usciva più, e la valvola restava aperta
per sempre (Redmine #978).

**Zona senza temperatura.** Un sensore guasto non deve accendere la caldaia. Dal codice
26.10.2 una temperatura che manca (`NULL` all'avvio), lo 0 tondo e i valori impossibili
(sotto −30 o sopra 60, come il −127 delle sonde 1-Wire) non contano: la zona non chiama
la caldaia e chiude valvole e fancoil, finché non arriva una temperatura vera. Le testine
dei radiatori restano come sono, perché si regolano col loro sensore. In `HABApp.log` si
legge «temperatura mancante o non valida, la zona resta ferma». Prima quella zona
restava con la valvola aperta: se una stanza non scalda più dopo l'aggiornamento, si
guarda per primo il suo sensore. Con `NULL` e `UNDEF` arrivati dopo l'avvio vale invece
l'ultima temperatura letta.

**Programma settimanale.** Le fasce stanno in `<termostato>_wSchedule` (inverno) e
`<termostato>_sSchedule` (estate), e le scrive il widget con un comando a
`thermoSetupTemp`: `add;<termostato>;<W|S>;<giorni, 0 = lunedì>;<temperatura>;<ora>` e
`del;<termostato>;<w|s>;<posizione>;<giorno>;<ora>`. Dal codice 26.10.2: le fasce stanno
sempre in ordine di orario; una fascia alla stessa ora di un'altra ne cambia la
temperatura; una cancellazione toglie una fascia sola (Redmine #1100); un orario sbagliato
(25:00, 24:00) non si aggiunge, e se c'era già si salta con una riga nel log. Prima un
orario sbagliato fermava la regolazione di tutti i termostati e lasciava la caldaia
com'era (Redmine #1099).

**Manuale a tempo.** `<termostato>_override` è la durata in ore: alla scadenza il
termostato passa da MAN ad AUTO. Dal codice 26.10.2 (Redmine #1101) mettere OFF o AUTO
annulla la durata (prima un termostato spento si riaccendeva alla scadenza), e un riavvio
di HABApp riprende il conto da dove era (prima restava in MAN per sempre).

**Widget del termostato.** Non lo importa il controller: si incolla a mano dove non c'è.
I file sono `widgets/widget_termostato.yaml` (un termostato) e
`widgets/widget_impiantiTecnici.yaml` (stagione, antigelo, isteresi, finestre).
1. Nella Main UI, da amministratore: *Strumenti per sviluppatori → Widget* (*Developer
   Tools → Widgets*) e il pulsante **+** in basso a destra. Se il widget c'è già, lo si apre.
2. Nel riquadro di sinistra si seleziona tutto (Ctrl+A), si incolla il file intero e si
   preme *Salva* (Ctrl+S). Il nome del widget (`uid`) è scritto nel file e non si cambia.
3. In una pagina si aggiunge il widget e si scelgono i parametri: *Thermostat name* (il
   gruppo del termostato, il `name` di `thermo.yml`), *Title* (il nome da mostrare, se
   vuoto si ricava da quello), e cosa sa fare (*heat*, *cool*, *dry*, *fan*, *HR* =
   umidità). *Temperature sensor* serve solo se l'item non è `<termostato>_temperature`.

Serve la termoregolazione di HABApp, che crea gli item. Una modifica ai due file va
riportata anche in `skeleton-openhab/userdata/jsondb/uicomponents_ui_widget.json`.
`python3 scripts/controlla-widget.py` cerca gli errori che OpenHAB non segnala, e lo lancia
anche l'hook pre-commit.

**«Aggiungi schedule» non si apre** (OpenHAB 5.3.0, Redmine #1367). Il widget installato prima
del 30/12/2026 ha `accordionItem: false` in quella riga: fino alla 5.2.5 la Main UI lo ignorava,
dalla 5.3.0 lo rispetta. Si corregge in *Impostazioni → Strumenti per sviluppatori → Widget →
widget_termostato*, mettendo `accordionItem: true` sopra `title: Aggiungi schedule`, poi *Salva*,
oppure incollando il widget nuovo. Nei widget più vecchi, in *Orario di inizio* si legge
«TypeError: can't access property...»: si toglie la riga `defaultValue: =loop.timeSlots['start']`.
Chi ha la pagina aperta la ricarica.

**Motore e codice.** L'immagine HABApp (il motore) e il codice ARFEA hanno versioni
diverse e si aggiornano anche separati. Il codice deve girare **sul motore di prima e
su quello nuovo**: il tarball del controller porta a bordo il codice nuovo, e il
controller lo installa all'avvio anche dove l'immagine è ancora la vecchia, prima che
qualcuno applichi la release. Il codice 26.10.0 (release 2026.10.02) gira su HABApp
25.12.0 e 26.10.1, e così il 26.10.2 e il 26.10.3; il 26.10.3 anche sulla 26.11.0
(release 2026.12.05, Redmine #1149), il 26.10.4 sulla 26.11.0 e sulla 26.12.0 (release
2026.12.06, Redmine #1160), e anche sulla 26.12.1 con OpenHAB 5.3.0 (release
2026.12.07, Redmine #1327), il 26.10.5 su 25.12.0 e 26.12.1. Dalla 26.x HABApp vuole Python 3.12 (l'immagine ha il 3.13),
`Rule.get_items()` non è più statico, `MqttPublishOptions(...)` diventa
`self.mqtt.publish_options(...)`, `HABApp.Parameter`/`DictParameter` passano a
`HABApp.parameters.*`, e Point, HSB e RGB non si confrontano più con le tuple
(`.to_tuple()`). Le regole scritte a mano per un impianto (`accessControl/`,
`infraRed/`, le regole native copiate da una migrazione) il controller non le tocca:
prima di passare un impianto a HABApp 26 si controlla che non usino quelle API.
`./scripts/prova-habapp.sh` fa girare il codice in locale sui due motori.

Cambia anche il formato di `config.yml`. HABApp 26 rifiuta quello scritto dal vecchio
HABApp, che la 25.12 convertiva da sola in memoria: `client_id` nella sezione `mqtt`
(oggi si chiama `identifier`) e un topic con la QoS vuota (`- - '#'` e sotto `  - `).
HABApp resta in riavvio continuo, e nel log del container si legge «validation errors
for ApplicationConfig». Dal 1.9.8 il controller lo converte da solo, nel provisioning
e a ogni avvio (Redmine #828). Tocca solo la sezione `mqtt`, il significato resta
uguale, e prima fa una copia in `config.yml.bak-<epoca>-<lettere a caso>`. Una forma che non sa
convertire (per esempio `- ['#', null]`) la lascia com'è e lo scrive nel log: va
corretta a mano.

**Errore `function.params` nel log di HABApp.** OpenHAB 5 manda l'evento di un gruppo
con una funzione senza parametri (SUM, MAX, EQUALITY) senza il campo `params`, e HABApp
(25.12 e 26.x fino alla 26.11.0) lo scarta con un errore di validazione. HABApp 26.12.0
lo accetta (segnalato da noi, spacemanspiff2007/HABApp#531): con la release 2026.12.06
l'errore sparisce. Un gruppo
creato mentre HABApp gira entra nel suo registro solo al riavvio dopo; le regole ARFEA
leggono i gruppi via REST e non ne risentono. Dal codice 26.10.3 i gruppi SUM e MAX
delle regole ARFEA (`gIrrigation_valves_management`, `<termostato>_analogvalves`) si
riscrivono solo se sono cambiati: niente più errore a ogni avvio (Redmine #518, #829).

**OpenHAB 5.3 vuole HABApp 26.12.1 o più nuovo** (Redmine #1328). OpenHAB 5.3 ha uno
stato nuovo dei thing, `AUTHORIZATION_PENDING`: lo usano per esempio l'account Alexa o
Home Connect quando il collegamento va rifatto. HABApp fino alla 26.12.0 non lo conosce:
basta un thing in quello stato e rifiuta tutto l'elenco dei thing (`Error 1 validation
error for tuple[ThingResp, ...]` in `HABApp.log`), non si collega più a OpenHAB e la
termoregolazione si ferma. La release 2026.12.07 li aggiorna insieme (`requires`,
[§4.5](#45-certificare-e-pubblicare-una-nuova-release-interno)); a mano non si porta mai
a 5.3 solo OpenHAB.

**Errori al primo avvio di un termostato.** Con item nuovi (impianto nuovo, termostato
aggiunto) le regole scrivono i valori di default, e fino al codice 26.10.3 l'evento di
quel valore poteva arrivare a chi l'aveva scritto prima della fine della sua
inizializzazione: un traceback nel log, valore comunque giusto. Dal 26.10.4 quel primo
evento si salta (`skip_own_default` in `lib/system/utils.py`), e LSTAT e fancoil
Viessmann con il display o i bit di stato ancora senza valore non toccano il
dispositivo, senza errore (Redmine #1155).

**I valori salvati vengono prima di quelli di fabbrica** (codice 26.10.5, Redmine #1366).
Al primo avvio di una versione nuova di OpenHAB gli addon si reinstallano, e mapdb, che
ripristina i valori degli item di `gPersistence`, può partire dopo HABApp. HABApp trovava gli
item vuoti e ci scriveva i valori di fabbrica; OpenHAB non ripristina un item che ha già un
valore. Il 28/12/2026, col passaggio a OpenHAB 5.3.0, su più impianti sono tornati vuoti i
programmi dei termostati, e di fabbrica i limiti di temperatura, i programmi dell'irrigazione,
`maxPower` (3 kW), l'antigelo (6 °C). Dal 26.10.5 termostati, zone e carichi aspettano mapdb, al
massimo 15 minuti, e su un item vuoto mettono il valore salvato; quello di fabbrica solo se non
ce n'è uno. Nel log si legge «aspetto che OpenHAB carichi i valori salvati». Un impianto senza
mapdb aspetta i 15 minuti a ogni riavvio di OpenHAB: mapdb va installato sempre.

Su un impianto già colpito i valori di prima di solito ci sono ancora:

1. nella persistenza, finché nessuno cambia quell'item (sostituire indirizzo e nome):
   `curl 'http://<centralina>:8080/rest/persistence/items/<termostato>_wSchedule?serviceId=mapdb'`;
2. nel backup che il controller ha fatto prima dell'aggiornamento. **Prima di un altro backup o
   aggiornamento se ne mette da parte una copia**: la centralina tiene solo l'ultimo.

Si rimettono scrivendo lo stato dell'item, senza riavvii: HABApp li usa entro un minuto.
`curl -X PUT -H 'Content-Type: text/plain' --data '<valore>' 'http://<centralina>:8080/rest/items/<termostato>_wSchedule/state'`

**Manuale a tempo con HABApp dalla 26.11** (Redmine #1368). Fino al codice 26.10.4 un
termostato in manuale a tempo non regolava più fino alla scadenza: `job.remaining()` di HABApp
va in errore (`'whenever.TimeDelta' object has no attribute 'py_timedelta'`, una volta al minuto
in `HABApp.log`). Il codice 26.10.5 calcola il tempo rimasto senza quella funzione. Dove c'è
ancora il codice vecchio si usa il manuale senza durata.

**Il comando del widget si esegue una volta sola** (codice 26.10.5, Redmine #1371). «Aggiungi» e
«Cancella» scrivono un comando nell'item `thermoSetupTemp`. Fino al 26.10.4 il comando restava lì:
dove mapdb salva tutti gli item, e non solo `gPersistence`, tornava dopo un riavvio di OpenHAB e
HABApp lo rieseguiva. Due programmi svuotati dal passaggio alla 5.3.0 sono rimasti così con la sola
ultima fascia aggiunta. Ora, eseguito il comando, nell'item si legge `fatto`.

`./scripts/prova-habapp-salvati.sh` rifà i tre casi in locale.

**Log.** `logging.yml` è deployato solo se manca, con livello **WARN**. Se lo
alzi a DEBUG per diagnosticare un impianto, un riavvio del container non te lo
riporta a WARN.

> Le **fasce giornaliere** (`timeSlots`/`timeSlot`/`isHoliday`/`holidayName`)
> **non** sono in HABApp: vivono in `conf/automation/js/arfea_system.js` dello
> skeleton, quindi funzionano su ogni impianto anche senza HABApp. Il vecchio
> `rules/aasystem/time.py` che le gestiva, rimasto sugli impianti installati prima
> della 1.6.0, girava insieme al JS (su un impianto andava in errore due volte al
> minuto). Dal controller **1.8.8** lo si toglie da solo, all'avvio e nel
> provisioning, se `arfea_system.js` è a bordo: diventa `time.py.obsoleto` nella
> stessa cartella, che HABApp non carica.
>
> Dal controller **1.8.23** lo stesso vale per `rules/aasystem/arfea.py`, il codice
> ARFEA 3.0.2 rimasto sugli impianti migrati: diventa `arfea.py.obsoleto`. Quello che
> faceva (item di sistema, messaggi, livello delle batterie, wifi e indirizzi) lo
> fanno lo skeleton e il controller. A ogni avvio di HABApp rimetteva i tag semantici
> sui gruppi aggregatori (`gLights` come Lightbulb, `gShutters` come Blinds, …), e ogni
> luce risultava anche parte di un equipment che non esiste: anche quei tag il
> controller li toglie da solo (riparazioni automatiche, §10.2). Gli item che la regola aveva creato (`wifi_*`, `eth0ip`,
> `HABApp_Ping`, …) restano: si tolgono a mano, impianto per impianto, dopo aver
> controllato che nessun widget o regola li usi (Redmine #519).

### 6.5 Z-Wave JS UI (opzionale, porta 8091)
Dove la chiavetta è del binding Z-Wave di OpenHAB, e zwave-js-ui non c'è, vale il
[§6.12](#612-z-wave-col-binding-di-openhab). Lì c'è anche come passare da quello a zwave-js-ui.

Nella pagina di onboarding:
- porta = `/dev/zwave`
- host broker MQTT = `mosquitto`
- definire le **chiavi di crittografia** (S0/S2)
- zona/region = **Europe**

**Nuova intervista di un nodo dopo un aggiornamento.** Quando cambia il file di un
dispositivo nel driver, zwave-js-ui segna il nodo con «config changed», ma non lo
reintervista da solo: il nodo resta com'era. Una nuova intervista (dal pulsante
*Re-interview*) applica il file nuovo, e può spostare i valori su un altro
endpoint: cambiano allora i topic MQTT e i channel del binding zwavejs, e gli item
collegati smettono di funzionare. Prima di reintervistare un nodo su un impianto
in esercizio si leggono le note della release, e dopo si ricontrollano gli item.
Caso noto (zwave-js-ui 11.27.1, release 2026.12.02, Redmine #981): sul Qubino Flush
Dimmer Plus (ZMNHDD) il dimmer passa dall'endpoint 0 all'endpoint 1; i comandi
all'endpoint 0 vengono ignorati e i suoi topic restano fermi.

### 6.6 Zigbee2MQTT (opzionale, porta 8090)
Nella pagina di onboarding → serial:
- nome porta = `/dev/zigbee`
- stack = `ember`

Il template scrive anche `baudrate: 115200` e `rtscts: false` (dal controller
1.9.10, Redmine #1133). Sono i valori del manuale dei dongle SONOFF con EmberZNet
(Dongle-E, Dongle Plus MG24, Dongle Max), e gli stessi che zigbee2mqtt usa quando
mancano: una config esistente senza quelle righe funziona uguale.

Con un adattatore deCONZ (ConBee, RaspBee) serve `serial.baudrate: 38400` in
`configuration.yaml`: dalla 2.14.3 zigbee2mqtt, senza, parte a 115200 e non si
avvia (Redmine #982).

**«Failed to start EZSP layer with status=HOST_FATAL_ERROR»** vuol dire che il
chip Zigbee non ha risposto sulla porta: non è un errore della config di
zigbee2mqtt. Prima di toccarla si guarda che il container abbia la porta giusta
(*Log* e note nella card Servizi, §7) e che il dongle abbia il firmware **Zigbee
NCP** (da coordinatore). Un firmware doppio Zigbee + Thread (MultiPAN), uno Thread
(RCP) o uno da router non parlano EZSP: il dongle resta muto a ogni velocità, e
zigbee2mqtt non li supporta.

Caso visto (Redmine #1130): un **SONOFF Dongle Max** (Dongle-M) è arrivato col
firmware doppio Zigbee + Thread. Col firmware Zigbee NCP (*Operation Mode* =
*Zigbee Coordinator Mode*) funziona via USB con la config del template. Il modo e
il firmware si cambiano dalla console web del dongle, che vuole un cavo di rete o
il wifi: lo si lascia alimentato dalla USB della centralina e si collega anche al
router. Sulla sua porta USB c'è anche l'ESP32 del dongle: DTR e RTS lo riavviano,
quindi non si usano programmi che le muovono. Via rete invece si usa
`port: tcp://<IP del dongle>:6638`, e in `arfea.yml` zigbee2mqtt resta senza
`devices`.

Cambiato il firmware, se il dongle lavora via USB **lo si toglie dalla rete**:
cavo staccato e wifi spento. In rete la porta 6638 dà il chip Zigbee a chiunque
sia nella LAN, senza password, e anche la console web resta raggiungibile. Su un
impianto il dongle è rimasto sul wifi di casa dopo il cambio (Redmine #1135). Se
deve lavorare via rete, si mette una password alla console web, ma la 6638
resta aperta a tutta la LAN: dove si può, meglio la USB.

**Ogni impianto ha la sua rete Zigbee** (Redmine #387). Senza `network_key`,
`pan_id` ed `ext_pan_id` in `configuration.yaml` zigbee2mqtt usa i suoi valori
fissi: chiave pubblica (scritta nei suoi sorgenti), PAN `0x1A62`, PAN esteso
`0xDDDDDDDDDDDDDDDD`, uguali su ogni impianto che non li cambia. Due centraline
vicine sono allora la stessa rete: appena un coordinatore si ferma (riavvio,
aggiornamento, chiavetta staccata) i suoi dispositivi passano all'altro, ed è
successo con due centraline in laboratorio. Con la chiave pubblica, poi, chiunque
nel raggio radio legge e falsifica i messaggi.

- Il template del controller ha `GENERATE` per tutti e tre: al primo avvio
  zigbee2mqtt li sostituisce con valori casuali e li scrive nel file. Vale per le
  centraline nuove e per zigbee2mqtt acceso per la prima volta (la config si copia
  dal template solo se manca).
- Una rete predefinita già in esercizio il controller **non la cambia mai da sé**:
  la segnala nel log all'avvio e nella Web UI (*Impianto → Rete Zigbee*, avviso
  rosso in *Stato*). Cambiarla vuol dire riassociare tutti i dispositivi, e lo
  decide chi è sull'impianto.
- **Rete nuova** (pulsante *Crea una rete Zigbee nuova*, o
  `POST /api/system/zigbee-network/new`): zigbee2mqtt si ferma, la config prende
  `GENERATE` e database, stato e backup del coordinatore vanno in
  `zigbee2mqtt/data/rete-precedente-<data>/` con una copia della config (per
  tornare indietro). Al riavvio la chiavetta forma la rete nuova. I nomi dei
  dispositivi restano: zigbee2mqtt li lega all'indirizzo IEEE nella sezione
  `devices:` della config, che non si tocca, e OpenHAB non vede differenze.
- **Riassociazione:** dal frontend (porta 8090) *Permit join (All)*, poi reset di un
  dispositivo alla volta (Aqara: tasto premuto circa 5 s finché il LED lampeggia).
  Durante l'interview gli Aqara si addormentano: un tocco al tasto ogni 2-3 secondi
  finché zigbee2mqtt non la dà per finita.
- La cartella `zigbee2mqtt/data` non si copia mai da un impianto a un altro: si
  porta dietro la rete, chiave compresa. Si riusa solo sulla stessa centralina o
  sulla centralina che la sostituisce.

### 6.7 Node-RED (opzionale, porta 1880)
Flussi low-code. Attivabile da UI/widget.

Dalla release 2026.12.09 (Node-RED 5.0.12, Redmine #1376):

- le modifiche ai flussi e il collegamento dell'editor si accettano solo dalla pagina di
  Node-RED stesso, aperta con lo stesso indirizzo. Con `http://<centralina>:1880` non
  cambia niente. Un proxy davanti a Node-RED deve passare `Host` o `X-Forwarded-Host`,
  se no l'editor si apre ma resta scollegato e il salvataggio dà 403;
- `flows.json` diventa leggibile solo dal suo proprietario (utente 1000, permessi 0600):
  sull'host si legge con `sudo`.

### 6.8 OTBR / Thread + Matter (opzionale)
OpenThread Border Router. Richiede la configurazione IPv6/udev fatta dallo script
di setup. Device Thread: `/dev/ttyTHREAD`. Commissioning Matter con `chip-tool`.

### 6.9 Chiamata di emergenza (linphone)
OpenHAB può fare una **chiamata vocale di emergenza** via SIP con messaggio TTS
**offline**.

- linphone (`linphone-cli`) e il TTS girano **dentro il container OpenHAB**
  (`network_mode: host` → SIP/RTP senza problemi di NAT).
- TTS: default `espeak-ng` (sempre disponibile, offline); se presente `pico2wave`
  (voce migliore) viene preferito automaticamente.
- Installazione/registrazione al boot in `cont-init.d/20-arfea-custom`, **solo se
  abilitato**. **Dopo la prima abilitazione serve un restart del container OpenHAB.**

Configurazione dalla web UI (card **Telefono di emergenza**) o `PUT /api/linphone/config`:

| Campo | Descrizione |
|---|---|
| `enabled` | Attiva la funzione |
| `sip_host` | Server SIP (es. `voip.eutelia.it`) |
| `sip_username` / `sip_password` | Credenziali SIP |
| `emergency_number` | Numero di default |
| `message` | Testo letto durante la chiamata |
| `call_timeout` | Secondi di attesa risposta |
| `repeat` | Ripetizioni del messaggio |

Trigger da OpenHAB:
- Item `arfea_emergency_call` (Switch): `ON` → chiama con i default.
- Item `arfea_emergency_message` (String): se valorizzato, sovrascrive il messaggio.
- Da regole JS: `doEmergencyCall('messaggio', '+39...')`.

### 6.10 Integrazione OpenHAB (file skeleton)

| File | Percorso in OpenHAB | Funzione |
|---|---|---|
| `arfea.items` | `conf/items/arfea.items` | Item stati servizi, rete, backup, emergenza |
| `arfea_controller.js` | `conf/automation/js/arfea_controller.js` | Comunicazione col controller |
| `linphone_call.sh` | `conf/scripts/linphone_call.sh` | Chiamata emergenza (TTS + SIP) |
| `widget_arfea_controller.yaml` | Widget (import da UI) | Pannello amministrazione |
| `widgets/widget_termostato.yaml` | Widget (si incolla a mano, §6.4) | Termostato: stato, programma, manuale a tempo |
| `html/semantic/<tag>.svg` | `conf/html/semantic/` (URL `/static/semantic/<tag>.svg`) | Sfondi delle card della Home, uno per tag semantico |

**Sfondi delle card della Home (dal controller 1.8.7).** La Home della Main UI
genera da sola una card per ogni Location e per ogni tipo di Equipment e di
Property. Di suo le colora con un colore fisso; il controller assegna a ognuna
l'immagine del suo tag semantico (sorgenti in `openhab-semantic-icons/`, 267
immagini da 1200×400, una per ogni tag di OpenHAB). Lo fa scrivendo
`backgroundImage` nella pagina `ui:page/home`, all'avvio e poi ogni 10 minuti,
così le Location nuove prendono lo sfondo senza fare niente.
- Un tag senza immagine (un tag personalizzato) prende quella del tag padre:
  una `Location_Indoor_Room_Taverna` avrebbe lo sfondo di `Room`.
- Una card con un'immagine o un colore scelti a mano (Impostazioni → Pagine →
  Home) **non viene toccata**: vale la scelta dell'utente. Per togliere lo
  sfondo a una card basta darle un colore.
- Se la pagina Home non esiste ancora il controller la crea con le impostazioni
  di default della UI. Dove si vede: Impostazioni → Pagine → Home, oppure
  `GET /rest/ui/components/ui:page/home` (i `backgroundImage` sotto `/static/semantic/`).
  Provato su un impianto: 26 card (7 Location, 7 Equipment, 12 Property).

> Ownership: ogni file sotto `/opt/docker_store/openhab/` DEVE restare
> `9001:9001` (UID/GID del container OpenHAB). Le cartelle che un aggiornamento
> porta per la prima volta nascevano di root (con la 1.8.7 `conf/html/semantic`):
> dal controller **1.8.8** nascono 9001, e all'avvio il controller riporta a
> `9001:9001` tutto ciò che in `openhab/conf` è di root.

### 6.11 Rete: LAN, wifi e access point

Dalla Web UI (schede **Rete**, **Wifi**, **Access point di emergenza**) si
gestisce la rete della centralina. Il controller non la configura da sé: la fa
configurare a **NetworkManager** sull'host (via `nsenter` + `nmcli`), quindi la
configurazione resta valida anche a controller spento.

**Prerequisito: rete gestita da NetworkManager.** Armbian e Ubuntu Server
nascono con netplan + systemd-networkd, che non sanno cercare reti wifi né fare
da access point. Il passaggio si fa una volta per centralina. **Non sulle
Raspberry Pi**: lì la rete resta a Raspberry Pi OS e lo script non fa niente
([§4.9](#49-raspberry-pi-col-controller), Redmine #522).

**Dalla Web UI** (controller 1.8.4): se NetworkManager manca, la scheda **Rete**
lo dice e propone *"Installa e attiva ora"* o *"Installa, attiva al prossimo
riavvio"*. Il controller lancia sull'host lo stesso script di sotto, in un'unità
systemd transitoria (`arfea-network-install`), e la pagina mostra i passi fino
all'esito. Con *"al prossimo riavvio"* alla fine propone *"Riavvia ora"*. Serve
internet, per scaricare i pacchetti. Durante il passaggio la pagina può non
rispondere per qualche secondo: l'IP resta lo stesso.

**Da riga di comando**, se la Web UI non è raggiungibile:

```bash
# sulla board (le centraline preparate con lo script di setup ARFEA lo fanno già in fase 2)
sudo /opt/docker_store/arfea-controller/scripts/arfea-network-nm.sh            # subito, con rollback
sudo /opt/docker_store/arfea-controller/scripts/arfea-network-nm.sh --boot     # al prossimo riavvio
sudo /opt/docker_store/arfea-controller/scripts/arfea-network-nm.sh --rollback # torna a netplan/networkd
```

Lo script riprende la configurazione in uso (stesso MAC e stesso client-id DHCP,
quindi **stesso IP**, oppure lo stesso IP statico), salva i file netplan in
`/var/backups/arfea-network/<data>/` e spegne systemd-networkd. Il passaggio
gira in un'unità systemd: se la sessione SSH cade, arriva comunque in fondo; se
entro 90 s il gateway non risponde, rimette tutto com'era da solo. Con `--boot`
il controllo lo fa un servizio al riavvio (`arfea-network-verifica`): se entro 4
minuti il router non risponde, torna indietro da solo. Log in
`/var/log/arfea-network.log`.

**Centralina in rete col wifi (dal controller 1.9.16, Redmine #1352).** Se il wifi
che collega la centralina al router è scritto in netplan, lo script lo porta a
NetworkManager insieme al cavo: stessa rete, stessa password, stesso IP. Prima lo
perdeva. Su Ubuntu 24.04 lo script di prima falliva sempre, anche col cavo, e con
`--boot` avrebbe lasciato la centralina senza rete: da Ubuntu 23.10 NetworkManager
salva i suoi profili in `/etc/netplan/90-NM-*.yaml`, e lo script li cancellava
insieme agli altri. Su una centralina con Ubuntu 24.04 si usa solo lo script della
1.9.18 o più nuovo: fino alla 1.9.17 il ritorno indietro (automatico o con
`--rollback`) lasciava senza rete una centralina collegata solo col wifi (Redmine #1364).

Lo script si ferma prima di cambiare qualcosa se: il router non risponde già
adesso, systemd-networkd gestisce anche altre schede, la rete wifi usa un accesso
aziendale (utente e password). Una scheda wifi che fa da access point per altri
dispositivi resta com'è.

Se il wifi è l'unica strada per arrivare alla centralina, il passaggio si fa con
qualcuno sul posto.

 Senza questo passaggio le schede della Web UI mostrano "NetworkManager non
installato" e il resto del controller funziona come prima.

**DHCP bloccato su Ubuntu 20.04 (Redmine #537).** NetworkManager 1.22, quello delle
ODROID-C4 con Ubuntu 20.04, ha un client DHCP interno difettoso. Se il router non
risponde al rinnovo del lease (spento, in riavvio) o lo rifiuta, il client non prende
più un indirizzo: nel journal `selecting lease failed: -131` una volta al minuto, poi
la centralina resta senza IP finché il cavo non si stacca o NetworkManager non riparte.
Un impianto è rimasto 15 giorni fuori dalla VPN con la rete fisica sana. `dhclient`
non ha il difetto, e su queste centraline lo mette lo script:

```bash
./scripts/ripara-dhcp-nm.sh --tutte                    # prova a vuoto: C4 con Ubuntu 20.04 dell'inventario
./scripts/ripara-dhcp-nm.sh --tutte --apply            # dhclient e riavvio di NetworkManager
./scripts/ripara-dhcp-nm.sh --centralina <alias> --apply
```

Scrive `/etc/NetworkManager/conf.d/90-arfea-dhcp.conf` (`dhcp=dhclient` e, come default,
il client-id `mac` che usava il client interno) e riavvia NetworkManager in un'unità
systemd. Se entro 2 minuti indirizzo, route e gateway non ci sono, toglie il file e
torna com'era. Il 02/11/2026 è passato su 15 C4: rete di nuovo su in 5-6 secondi, 14
con lo stesso IP. Su una il router ha dato un indirizzo nuovo, e il vecchio è rimasto
sulla scheda fino alla scadenza del lease (24 ore). Una C4 con Ubuntu 20.04 che entra
in flotta va passata dallo script. Dal controller 1.8.26 c'è anche una rete di
sicurezza: col cavo collegato e la LAN in DHCP ma senza indirizzo da 5 minuti, il
watchdog riattiva il profilo (al massimo ogni mezz'ora) e lo annota fra le riparazioni.

Per capire perché una centralina sparisce dalla VPN:
- `journalctl -u NetworkManager | grep "selecting lease failed"` trova questo guasto;
- `read UDP [EHOSTUNREACH]` o `[ENETUNREACH]` di openvpn, col router che risponde ma
  col DNS muto, vuol dire che manca la linea internet del cliente. La VPN si riaggancia
  da sola;
- `journalctl -k` vede solo l'avvio in corso: i cavi staccati degli avvii precedenti si
  trovano con `journalctl _TRANSPORT=kernel | grep "eth0: Link is"`.

**LAN (DHCP / IP statico).** Dopo *Applica* hai **2 minuti per confermare**. Se
non confermi (per esempio perché con i nuovi valori la centralina non è più
raggiungibile) NetworkManager rimette **da solo** la configurazione di prima
(checkpoint con rollback automatico). Se cambi indirizzo, apri la Web UI sul
nuovo IP e conferma da lì: la pagina te lo propone.

**Wifi.** *Cerca reti*, scegli, password, *Collega*. Se la connessione fallisce
(password errata, rete non trovata) la rete di prima resta com'era. *Dimentica*
scollega e cancella la rete configurata. Con **LAN e wifi attivi insieme vince
la LAN** (metrica 100 contro 600): il traffico passa dal cavo e il wifi resta di
riserva. Se il cavo si stacca, il traffico passa sul wifi da solo.

**Ripristino automatico del wifi (dal controller 1.9.16, Redmine #1352).** Vale
quando la scheda wifi **collega la centralina al router**, chiunque la gestisca:
NetworkManager, netplan o `wpa_supplicant@`. Nasce da un impianto dove la chiavetta
si è ricollegata al router ma non ha più ricevuto un indirizzo: la centralina è
rimasta fuori rete 35 minuti, finché non le hanno tolto la corrente (Redmine #1347).

| Quando | Cosa fa il controller |
|---|---|
| Da 3 minuti senza collegamento o senza indirizzo | Rifà il collegamento al router |
| Indirizzo presente ma router muto da 10 minuti | Rifà il collegamento al router |
| Dopo altri 3 minuti ancora niente | Fa ripartire la scheda USB: la prima volta solo la parte wifi, le volte dopo tutta la chiavetta |
| Ancora niente | Ripete tutto dopo 30 minuti, poi 1, 2, 4 ore, poi ogni 6 ore |
| La rete non si vede (router spento, centralina spostata) | Non tocca niente: la scheda è sana e rientra da sola |
| La scheda non vede nessuna rete da 15 minuti | Fa ripartire la scheda |
| La scheda è sparita dal sistema da 2 minuti, ma la chiavetta è inserita | Fa ripartire la chiavetta |

Una scheda wifi non USB non si può far ripartire: si rifà solo il collegamento. Se la
gestisce un programma che il controller non riconosce (per esempio
`/etc/network/interfaces`), il guasto si segnala e basta. La centralina **non si
riavvia mai da sola**. Lo stato è nella scheda *Wifi*; quello che è stato fatto resta
nello storico delle riparazioni (`GET /api/system/repairs`). Sulla centralina:

```bash
docker logs arfea-controller 2>&1 | grep -E "wifi_guard|Riparazione automatica \(rete\)"
journalctl -u arfea-wifi-reset      # le volte che ha fatto ripartire la scheda USB
```

**Wifi di netplan: serve il controller 1.9.18 (Redmine #1364).** Con la 1.9.16 e la
1.9.17 il ripristino poteva lasciare fuori rete la centralina fino al riavvio. Le
cause erano due, trovate provando su una chiavetta vera:

- **NetworkManager si prendeva la scheda.** Il profilo dell'access point di emergenza
  (`arfea-ap`) finisce in `/etc/netplan/90-NM-*.yaml`, e per netplan la scheda diventa di
  NetworkManager. Appena la scheda ripartiva la prendeva lui, e il servizio
  `netplan-wpa-<scheda>` si fermava con `ctrl_iface exists and seems to be in use`.
  Ora il controller gliela toglie prima. Lo si vede con `nmcli device`: `unmanaged`.
- **Una protezione che la chiavetta non sa fare** (802.11w). netplan la chiede a tutte le
  schede. Le Realtek RTL8821CU col driver del kernel 4.9 si agganciano e cadono subito,
  con `Failed to configure IGTK to the driver`. Ora il controller guarda se la scheda ha il
  cifrario che serve (`iw phy`: `CMAC (00-0f-ac:6)`) e, se manca, si collega senza. Cambia
  solo il file in `/run/netplan`, che si rifà a ogni avvio. Lo stesso vale per le reti
  scelte dalla Web UI e per `arfea-network-nm.sh`.

Se una centralina così va fuori rete e il controller è più vecchio, si riavvia. Per vedere
che cosa è successo:

```bash
sudo journalctl -u 'netplan-wpa-*' -n 50 --no-pager
```

**A cosa serve la scheda wifi.** Il controller lo legge dalla configurazione, a ogni
minuto, e si comporta così:

| La scheda wifi | Ripristino automatico | Access point di emergenza |
|---|---|---|
| Collega la centralina al router, gestita da NetworkManager | Sì | Sì, se manca anche la LAN |
| Collega la centralina al router, gestita da netplan o altro | Sì | No |
| Fa da access point per altri dispositivi (`create_ap`, `hostapd`, un profilo NetworkManager fatto a mano) | No, non si tocca | **Mai**, nemmeno se il cavo si stacca |
| Libera | — | Sì, se manca la LAN |

**Access point di emergenza.** Serve a raggiungere la centralina quando non la
si trova in rete (cliente che cambia router, password wifi cambiata, centralina
nuova senza cavo). Il watchdog del controller:

| Situazione | Cosa fa |
|---|---|
| **LAN collegata col cavo** | Non accende mai l'AP, nemmeno se la rete wifi configurata manca (dal 1.9.16) |
| Rete wifi configurata ma non si vede da `grace_seconds` (default 2 min), LAN scollegata | Accende l'AP |
| Rete wifi configurata che si vede ma non fa entrare (password cambiata, router bloccato), LAN scollegata | Prima prova il ripristino automatico, poi accende l'AP: circa 8 minuti (dal 1.9.16) |
| Nessuna rete wifi configurata **e** LAN scollegata da `grace_seconds` | Accende l'AP |
| AP acceso, **nessuno collegato**, ogni `retry_seconds` (default 5 min) | Spegne l'AP ~10-20 s, cerca la rete: se c'è si collega e l'AP resta spento, altrimenti lo riaccende |
| AP acceso con **qualcuno collegato** | Non tocca nulla (sta configurando) |
| AP acceso, LAN tornata, nessuno collegato | Spegne l'AP |
| AP che non parte (profilo che NetworkManager non accetta, indirizzo in conflitto) | Riprova dopo `retry_seconds`, non a ogni giro |
| La scheda fa già da access point per altri dispositivi, o la gestisce netplan | Niente AP e niente *Collega* dalla Web UI |

Fino al 1.9.11, su un impianto con la wifi di netplan e senza cavo, il watchdog
credeva la centralina fuori rete e provava ad accendere l'AP ogni 10 secondi. La
modifica del profilo falliva sempre (`netplan generate failed`), e in un mese
NetworkManager era arrivato a quasi 1 GB di memoria. Se la modifica fosse
riuscita, l'AP avrebbe tolto la wifi a systemd-networkd e la centralina sarebbe
uscita dalla rete, VPN compresa (Redmine #1177). Su un controller più vecchio
il rimedio è spegnere l'AP di emergenza (*Abilitato* off, o `PUT /api/network/ap`
con `enabled: false`); la memoria già presa torna riavviando la centralina.

Per configurare una rete nuova tramite l'AP:
1. dal telefono/PC collegati alla rete `ARFEA-XXXX` (nome e password nella Web
   UI, sezione *Access point*, in `/root/arfea-credentials.txt` e nel pannello
   info di arfea-manager dopo una scansione);
2. apri `http://192.168.200.1:8888` e inserisci la API key;
3. *Wifi* → *Cerca reti* (con l'AP acceso l'elenco è quello dell'ultima
   scansione; *Aggiorna* spegne l'AP per ~15 s e poi ti ricolleghi), scegli la
   rete, password, *Collega*;
4. l'AP si spegne e il telefono si scollega: se la connessione riesce la
   centralina è sulla nuova rete (IP dal router); se fallisce l'AP si riaccende
   in pochi secondi e nella scheda *Wifi* trovi il motivo.

L'AP serve **solo** a raggiungere la centralina: non instrada verso la LAN né
verso internet. Si può anche accendere a mano (*Accendi ora*: resta su almeno
10 minuti) o disattivare del tutto (*Abilitato* off).

**Hardware.** La scheda wifi deve supportare la modalità AP (`iw list` →
*Supported interface modes* contiene `AP`). Provata la chiavetta USB Realtek
RTL8821CU (driver `rtw88_8821cu`) su ODROID-C4/Armbian trixie. Una sola radio
non fa client e AP insieme: per questo l'AP si spegne per qualche secondo quando
cerca la rete.

**Un AP fatto a mano sull'host (create_ap / linux-wifi-hotspot).** Alcuni
impianti vecchi hanno un AP permanente per i propri dispositivi (per esempio su
`wlan0`, servizio `create_ap` con `/etc/create_ap.conf`).
Per non litigare con NetworkManager la scheda è esclusa (`unmanaged-devices=
interface-name:wlan0` in `NetworkManager.conf`). Dal controller 1.9.16 la scheda si
riconosce da sola e l'AP di emergenza non parte; su un controller più vecchio
conviene spegnerlo (*Abilitato* off), per non avere tentativi falliti a ogni caduta
della LAN. Trappola: se in
NetworkManager la radio wifi è spenta (`nmcli radio wifi` → `disabled`,
`WirelessEnabled=false` in `/var/lib/NetworkManager/NetworkManager.state`), a ogni
avvio NM rimette il blocco rfkill anche sulla scheda esclusa e create_ap esce con
*Operation not possible due to RF-kill*. Si risolve con `sudo nmcli radio wifi on`
(resta salvato) e `sudo systemctl enable --now create_ap`.

Altra trappola: create_ap che riparte ogni 5 secondi con *'wlan0' is not a WiFi
interface*, e `lsusb` che mostra la chiavetta come `0bda:1a2b ... (Driver CDROM Mode)`
(c'è un `/dev/sr0`). Molte chiavette Realtek, la RTL8821CU compresa, si accendono come
un CD-ROM coi driver per Windows, e solo `usb-modeswitch` le passa a wifi (`0bda:c820`,
driver `8821cu`). Senza il pacchetto la chiavetta resta CD-ROM dal primo riavvio, e con
lei il wifi di create_ap e i dispositivi che ci stanno (su un impianto Shelly e sensore
del gas, Redmine #813). Subito: `sudo eject /dev/sr0`, poi create_ap riparte da solo. Per
i riavvii: `sudo apt-get install --no-install-recommends usb-modeswitch
usb-modeswitch-data`, che ha la regola udev per `0bda:1a2b`.

### 6.12 Z-Wave col binding di OpenHAB

Alcuni impianti non usano zwave-js-ui: la chiavetta è collegata al binding Z-Wave di
OpenHAB (thing `zwave:serial_zstick`). Sono le centraline con OpenHAB 2 nativo, le
Raspberry 3 ([§4.9](#49-raspberry-pi-col-controller)) e alcuni impianti migrati. Lì
servono due cose, e le mette dal PC lo stesso script,
[scripts/chiavetta-zwave.py](../scripts/chiavetta-zwave.py) (anche dallo Script Hub). Dove c'è
zwave-js-ui lo script dice «non serve» e non tocca niente.

**1. Il controllo della chiavetta ogni 30 minuti** (Redmine #1231). La chiavetta può
smettere di trasmettere mentre in OpenHAB i moduli restano ONLINE: su un impianto il
riscaldamento è rimasto fermo senza nessun avviso. Ai minuti 7 e 37 il controllo chiama
quattro moduli a corrente:

- se uno risponde, la chiavetta funziona e non succede niente;
- se nessuno risponde per 12 minuti, scrive un avviso e riprova al giro dopo. Tanta
  pazienza serve: con dei moduli muti la chiavetta può restare occupata per minuti, e poi
  torna da sola;
- al secondo giro fallito di fila fa la ricerca Z-Wave (un minuto) e, se non basta,
  riavvia OpenHAB;
- se la chiavetta non prende più nemmeno i dati dalla porta USB, riavvia OpenHAB subito,
  senza ricerca: lì la ricerca resterebbe ferma anche lei;
- se il ripristino non riesce, i tentativi si diradano: 3, 3, 6, 12, 24, 72, 168 ore.

| OpenHAB | Che cosa si installa |
|---|---|
| 4 e 5 in docker | la regola `zwave_chiavetta.js` in `openhab/conf/automation/js`. Il riavvio di OpenHAB lo chiede al controller; dove il controller non c'è lo fa l'host con `arfea-riavvia-openhab.path` |
| 2 nativo | lo script `/usr/local/sbin/arfea-zwave-chiavetta`, col servizio e il timer `arfea-zwave-chiavetta` |

```bash
# sul PC, nella cartella del repo
python3 scripts/chiavetta-zwave.py stato --tutte                               # sola lettura
python3 scripts/chiavetta-zwave.py installa --centralina <centralina>          # prova a vuoto
python3 scripts/chiavetta-zwave.py installa --centralina <centralina> --apply  # installa e fa subito un controllo vero
python3 scripts/chiavetta-zwave.py togli --centralina <centralina> --apply
```

Nei primi 15-20 minuti dopo un avvio di OpenHAB non si controlla e non si installa: il
binding sta ancora interrogando i moduli. Che cosa ha fatto si legge sulla centralina:

```bash
# OpenHAB 4 e 5
sudo grep 'Z-Wave:' /opt/docker_store/openhab/userdata/logs/openhab.log
# OpenHAB 2
sudo journalctl -u arfea-zwave-chiavetta
sudo /usr/local/sbin/arfea-zwave-chiavetta --prova
```

Una chiavetta che torna con un altro nome (`/dev/ttyACM1` al posto di `/dev/ttyACM0`) il
controllo non la recupera, perché il riavvio di OpenHAB non basta: si riavvia la
centralina (Redmine #1232).

Una chiavetta che si blocca di nuovo pochi minuti dopo ogni riavvio va staccata e
riattaccata a mano, con OpenHAB fermo: dal PC non le si può togliere corrente, e se lo fa
ancora va cambiata. Per capire se è lei, sulla centralina:

```bash
# «tty_wait_until_sent» che resta lì per più di un minuto: la chiavetta non prende i dati
sudo sh -c 'grep -l tty_wait_until_sent /proc/[0-9]*/task/*/wchan 2>/dev/null'
```

Dopo un riavvio di OpenHAB il binding interroga da capo tutti i moduli. Con più di 40
moduli può volerci qualche ora, e intanto i comandi arrivano con qualche secondo di
ritardo: su questi impianti OpenHAB si riavvia solo se serve.

**2. L'heal notturno spento** (Redmine #1234). Ogni notte alle 2 il binding chiede a ogni
modulo i suoi vicini. Con un modulo che non risponde riprova senza fermarsi mai, e ogni
tentativo occupa la chiavetta fino a 75 secondi: con più moduli muti i comandi di casa
arrivano in ritardo tutto il giorno. Si mette `heal_time=-1` sulla chiavetta. I tentativi
già partiti finiscono solo riavviando OpenHAB: lo fa `--riavvia`, e solo dove ce ne sono.

```bash
# sul PC, nella cartella del repo
python3 scripts/chiavetta-zwave.py heal --tutte                                          # prova a vuoto
python3 scripts/chiavetta-zwave.py heal --centralina <centralina> --riavvia --apply
```

La copia dei thing di prima resta in `/var/backups/arfea-chiavetta-zwave/`. Se la chiavetta
è definita in un file `.things`, `heal_time=-1` si scrive lì a mano.

---

**Passare dal binding di OpenHAB a zwave-js-ui** (fatto su un impianto, Redmine #1354).
La rete Z-Wave sta nella chiavetta, quindi i moduli non si riassociano. Gli item restano
gli stessi: cambiano solo i collegamenti ai canali. Non sulle Raspberry 3
([§4.9](#49-raspberry-pi-col-controller)).

1. Backup dal controller. Salvare a parte l'elenco dei collegamenti
   (`GET /rest/links`): serve per tornare indietro.
2. Disabilitare in OpenHAB la thing `zwave:serial_zstick`, dare la chiavetta a
   zwave-js-ui con le stesse chiavi di sicurezza, installare il binding `zwavejs` e
   aggiungere il suo gateway. Accendere *Configuration channels* sul gateway solo se
   qualche item usa un parametro del modulo.
3. Aspettare che zwave-js-ui finisca di interrogare i moduli (*Interview: Complete*). Un
   modulo a batteria lo fa quando si sveglia. **Il thing si approva dalla inbox solo
   dopo**: prima nasce senza canali.
4. Per ogni item aggiungere il collegamento al canale nuovo, confrontare il valore con
   quello di zwave-js-ui, e solo allora togliere quello vecchio.
5. Togliere il controllo della chiavetta, che col binding fermo scrive solo errori:
   `python3 scripts/chiavetta-zwave.py togli --host <alias> --apply`.
6. A impianto confermato, togliere le vecchie thing `zwave:*`.

Canali che non sono quelli che sembrano:

- **movimento** dei Fibaro Motion Sensor: `notification-home-security-motion-sensor-status`.
  `binary-sensor-any` c'è, ma resta fermo;
- **porta o finestra**: `notification-access-control-door-state-simple` è uno Switch. Per
  un item Contact il collegamento vuole il profilo JS
  `| input === 'ON' ? 'OPEN' : input === 'OFF' ? 'CLOSED' : null`;
- **contatori**: i canali `meter-value-<numero>` hanno lo stesso nome a due a due. Quello
  giusto si riconosce dal valore e dall'unità.

**Un modulo che non finisce mai l'intervista.** Se nel log di zwave-js-ui si ferma sempre
sullo stesso parametro (`querying parameter #10 value...`, poi `The node did not
respond`), il file del dispositivo può elencare un parametro che quel modulo non ha.
Visto sul contatore Qubino ZMNHTD, parametro 10. Si copia il file del dispositivo dalla
[raccolta di zwave-js](https://github.com/zwave-js/zwave-js/tree/master/packages/config/config/devices),
alla versione del driver in uso, si toglie quel parametro, lo si mette in
`/opt/docker_store/zwave-js-ui/config/` e si riavvia zwave-js-ui. Il file personale vince
su quello di serie, quindi va tolto quando la raccolta viene corretta.

**Contatore Qubino ZMNHTD: due versioni dell'hardware** (Redmine #1357). Quelle vecchie non
hanno la sicurezza S2 e **non si aggiornano**: lo dice
[Qubino](https://qubino.freshdesk.com/support/solutions/articles/44002265798-smart-meter-s-smart-plug-and-rgbw-dimmer-ota-update).
zwave-js-ui propone il firmware 80.1 anche a loro; l'invio arriva al 100%, il modulo non
conferma mai e dopo 5 minuti la procedura fallisce. Prima di provare si guarda
l'etichetta: senza codice QR DSK non si aggiorna. Da lontano: fra le classi del nodo deve
esserci *Security 2* (visto: hardware 1 e firmware 6.7 senza S2, hardware 65 e firmware
80.1 con S2).

I vecchi si bloccano anche: smettono di mandare misure e, se interrogati, rispondono zero a
tutto, anche alla tensione, mentre la radio funziona e i kWh continuano a contare dentro.
Secondo altri utenti tornano togliendo e ridando corrente al contatore, ma il blocco si
ripete.

## 7. Interfaccia web e API REST

### Web UI
`http://<IP_CENTRALINA>:8888`. Richiede la API key completa da qualsiasi rete, VPN
compresa (dal 1.9.0; la chiave di OpenHAB non basta), che resta salvata nel browser
(«Esci» la dimentica). Raggiungibile solo da LAN o VPN.

Dal controller 1.8.6 è divisa in **cinque sezioni**. Sul telefono si scelgono dalla
barra in basso, su uno schermo grande dalla barra a sinistra, con le card su due
colonne. L'indirizzo ricorda la sezione (`…:8888/#rete`), quindi si può aprire
direttamente. Dalla 1.8.10 porta il logo ARFEA (anche come icona della scheda del
browser) e la barra delle sezioni ne prende i colori: blu scuro, con la sezione
aperta in arancione.

| Sezione | Cosa c'è |
|---|---|
| **Stato** | *Da guardare*: gli avvisi che chiedono attenzione (servizio fermo, aggiornamento disponibile o in corso, scelta in sospeso, backup non riuscito, rete da sistemare, HABApp senza token, porta seriale mappata con un nome che può cambiare al riavvio o che manca, servizio spento col container ancora lì, rete Zigbee predefinita); un tocco porta alla sezione giusta. Poi i servizi, dati della centralina e IP, riavvio del sistema operativo. |
| **Impianto** | HABApp (funzioni attive), configurazione dell'impianto (`params/*.yml`), porte seriali dei dispositivi, rete Zigbee (con zigbee2mqtt acceso: rete propria o predefinita, rete nuova su richiesta, §6.6), telefono di emergenza. |
| **Rete** | LAN, wifi, access point di emergenza; installazione di NetworkManager se manca. |
| **Aggiornamenti** | Versioni dei software (release certificate, con avanzamento e scelta *continua senza backup / ferma*), **Software installato** (dal 1.9.13: versione di ogni servizio letta dall'immagine che gira, «da ricreare» se in `arfea.yml` ce n'è un'altra, codice HABApp, controller, sistema operativo, modello, kernel, Docker), controller, pacchetto addon offline. |
| **Backup** | Backup manuale, ripristino dell'ultimo backup della centralina (l'unico che resta e l'unico che si ripristina; dal 1.9.0 non si scarica), destinazione WebDAV (URL, utente, password). |

Un pallino sulla sezione (arancione = da guardare, rosso = problema) segnala dove
c'è qualcosa in sospeso anche senza aprirla.

**Card Servizi** (dal controller 1.9.10, Redmine #1132). Un tocco su un servizio
apre le sue azioni:

| Servizio | Azioni |
|---|---|
| acceso in `arfea.yml` | *Avvia* (se è fermo), *Riavvia*, *Ricrea*, *Log*, *Spegni* (non per openhab, né per mosquitto acceso solo perché serve a un altro servizio) |
| spento, ma col container | *Accendi*, *Log*, *Ferma* (toglie il container) |
| spento, senza container | *Accendi* (in fondo, sotto *Servizi spenti*) |

Dopo *Avvia*, *Riavvia*, *Ricrea* e *Accendi* la pagina guarda il servizio per 20
secondi. Se si ferma o Docker lo riavvia, lo dice e mostra le ultime righe del log.
*Log* mostra le ultime 80 righe, senza ssh. Sotto il nome del servizio compaiono
le cose da sapere: porta non collegata, porta collegata dopo l'avvio (serve
*Ricrea*), riavvii continui, servizio spento col container ancora lì. Prima della
1.9.10 la card aveva solo il riavvio, e non mostrava i servizi spenti in
`arfea.yml` neppure quando il loro container girava.

### API REST
Base: `http://<IP>:8888/api` — documentazione interattiva su `http://<IP>:8888/docs`.

**Autenticazione** (dal controller 1.9.0, Redmine #765, #766): la chiave
nell'header `X-API-Key` serve a **ogni** connessione, da qualsiasi rete: LAN,
VPN, localhost, reti docker. Prima localhost, reti docker e VPN entravano senza
chiave, e via IPv6 Docker faceva arrivare da una rete docker anche la LAN.

| Chiave (`arfea.yml`, sezione `controller`) | Cosa apre |
|---|---|
| `api_key` | Tutta l'API e la Web UI: tecnici, script sull'host, arfea-manager |
| `openhab_api_key` | Solo le azioni del widget di OpenHAB: stato, avvio/riavvio/accensione dei servizi, VPN, riavvio, aggiornamenti certificati, backup, ripristino dell'ultimo backup, chiamata d'emergenza. Il resto risponde 403 |
| nessuna | Solo `/api/health`; il resto risponde 401 |

Gli IP pubblici restano bloccati (403) anche con la chiave giusta. Se una chiave
manca, è vuota o ha il segnaposto del template (`CAMBIARE-...`), il controller
la genera all'avvio e la scrive in `arfea.yml`; una chiave scelta a mano resta.
La chiave di OpenHAB il controller la scrive anche in
`openhab/userdata/arfea/controller-api-key` (9001:9001, 0600), dove la leggono le
regole JS: solo dopo il primo avvio di OpenHAB, perché l'immagine popola la
userdata solo se è vuota. Da riga di comando sulla centralina:

```bash
K=$(sudo sed -n 's/^[[:space:]]*api_key:[[:space:]]*//p' /opt/docker_store/arfea-controller/config/arfea.yml | head -1 | tr -d "\"'")
curl -s -H "X-API-Key: $K" localhost:8888/api/system/info
```

**Endpoint principali:**

| Metodo | Endpoint | Funzione |
|---|---|---|
| GET | `/api/health` | Healthcheck: l'unica rotta senza chiave, risponde solo `{"status":"ok"}` |
| GET | `/api/services` · `/api/services/{n}` | Lista / stato servizio |
| POST | `/api/services/{n}/start` · `/restart` · `/recreate` | Avvia / riavvia / ricrea; 409 se il servizio è spento (dal 1.9.10) |
| GET | `/api/services/{n}/logs?lines=80` | Ultime righe del log del container (massimo 500); solo con la chiave completa |
| PUT | `/api/services/{n}/enable` · `/disable` | Abilita / disabilita (+dipendenze) |
| GET | `/api/system/network` · `/api/system/info` | Rete / hostname, uptime, versione |
| GET | `/api/system/versions` | Software installato: per ogni servizio immagine di `arfea.yml`, immagine del container, versione e `to_recreate`; codice HABApp, controller, sistema operativo, modello, kernel, Docker (dal 1.9.13) |
| POST | `/api/system/reboot` | Riavvia l'OS |
| POST | `/api/system/update` | Self-update del controller |
| GET/POST | `/api/system/releases/check` · `/apply` · `/status` | Aggiornamento immagini |
| POST | `/api/system/import-ui` | Reimporta widget/pages |
| GET | `/api/system/zigbee-network` | Rete di zigbee2mqtt: predefinita o propria, PAN, dispositivi (la chiave non esce mai) |
| POST | `/api/system/zigbee-network/new` | Rete Zigbee nuova: i dispositivi vanno riassociati (§6.6) |
| GET | `/api/system/openhab-boot` | `stuck` vero se OpenHAB è partito senza le sue feature e la REST non risponde (dal 1.9.11, §10.1) |
| POST | `/api/system/openhab-boot/clear-cache` | Ferma OpenHAB, svuota `userdata/cache` e `userdata/tmp`, lo riavvia; 409 fuori da quel caso |
| GET | `/api/system/ttyaml1` | Seriale ttyAML1 delle C4 con Armbian: stato, livello, chi la usa (dal 1.9.11, §3) |
| GET | `/api/openhab/addons` | Stato del pacchetto addon offline (+ avanzamento download) |
| POST | `/api/openhab/addons/download?force=` | Scarica il pacchetto addon (background) |
| POST | `/api/backup/run` · GET `/status` · `/list` | Backup (`/list` dà solo l'ultimo) |
| POST | `/api/backup/restore[?backup_name=<ultimo>]` | Ripristino dell'ultimo backup della centralina |
| GET/PUT | `/api/backup/config` | Destinazione WebDAV (la password non esce mai) |
| GET/PUT | `/api/linphone/config` · GET `/status` · POST `/call?number=&message=` | Emergenza (con la chiave di OpenHAB solo il numero configurato) |
| GET | `/api/system/lan-guard` | Interfacce dei servizi: regole, servizio per servizio, mosquitto in LAN (§9.4) |
| PUT | `/api/services/{name}/lan-access` | Eccezione `{"lan_access": true\|false\|null}` (§9.4) |
| POST | `/api/services/{name}/lan-open` · `/lan-close` | Apertura temporanea in LAN `{"minutes": 120}` (max 480) |
| GET | `/api/system/vpn/certificates` | Scadenza dei certificati della VPN (§9.5) |
| GET | `/api/habapp/status` | Funzioni HABApp, versione sorgenti, stato token |
| PUT | `/api/habapp/functions` | Sceglie le funzioni attive (ricrea HABApp) |
| GET/PUT | `/api/habapp/params/{thermo\|irrigation\|loads}` | Configurazione impianto (YAML) |
| GET | `/api/network/status` | LAN, wifi, access point, watchdog, modifica LAN in attesa |
| PUT | `/api/network/lan` · POST `/lan/confirm` · `/lan/rollback` | DHCP/IP statico (da confermare entro 2 min) |
| GET | `/api/network/wifi/scan?force=` | Reti visibili (con AP acceso: ultima scansione) |
| POST/DELETE | `/api/network/wifi/connect` · `/api/network/wifi` | Collega / dimentica la rete wifi |
| PUT | `/api/network/ap` · POST `/ap/start` · `/ap/stop` | Configura / accendi / spegni l'access point |

---

## 8. Backup e ripristino

**Backup** (UI "Esegui Backup" o `POST /api/backup/run`):
0. **Controlla lo spazio su disco** prima di fermare qualunque cosa (dal controller
   1.8.4): stima l'archivio per eccesso e, se non c'è posto, **toglie i backup
   locali vecchi**, dal più vecchio. Se non basta nemmeno così si ferma lì, con
   l'impianto acceso, e lo dice.
1. Mette **in pausa** i servizi che girano (dal controller 1.9.14, Redmine #1185;
   `docker pause`): i processi si congelano dove sono e i file non cambiano mentre si
   scrive l'archivio. Un servizio che non si mette in pausa si ferma, come prima.
2. Crea un `tar.gz` di `/opt/docker_store`, **cifrato con age** (`.tar.gz.age`,
   Redmine #771): il file in chiaro non esiste mai, nemmeno per un attimo
3. Toglie la pausa: i servizi riprendono da dove erano, **senza ripartire da capo**
   (riavvia solo quelli che si erano dovuti fermare)
4. Carica su WebDAV (se configurato)

Fino al 1.9.13 il backup fermava e ricreava tutti i container (il pacchetto 1.9.13
pubblicato era stato costruito prima di questa modifica): OpenHAB ripartiva da
capo, e l'impianto restava fermo per minuti a ogni backup e a ogni aggiornamento di
versione. Ora il fermo dura quanto l'archivio, e in un aggiornamento OpenHAB riparte
solo se la release ne cambia la versione. Cosa resta da sapere:

- durante la pausa gli eventi dei dispositivi non arrivano (come col fermo di prima);
- i file sono quelli del momento della pausa, come dopo una mancanza di corrente: un
  file che un programma stava scrivendo finisce a metà nell'archivio. Il rischio è lo
  stesso di una mancanza di corrente, che quei programmi devono già reggere;
- alla ripresa i client MQTT possono ricollegarsi al broker: per lui è passato il
  tempo massimo di silenzio;
- se il controller si riavvia a metà backup, al suo avvio toglie la pausa ai servizi
  rimasti congelati e lo annota fra le riparazioni (`GET /api/system/repairs`).

Il **ripristino** invece ferma i servizi, come prima: sovrascrive i loro file.

Sulla centralina resta **solo l'ultimo backup completo**: lo storico sta su WebDAV,
e su una eMMC da 16 GB ogni archivio in più toglie spazio a immagini e
aggiornamenti. Se il caricamento su WebDAV non riesce, il backup lo segnala ma
**l'archivio locale resta valido**. Un archivio rimasto a metà, per esempio col
disco pieno, viene cancellato.

**Prima di un aggiornamento di versione** il backup è il punto di ripristino:
- caricamento su WebDAV fallito, archivio locale integro → l'aggiornamento
  **continua** e alla fine lo dice;
- spazio insufficiente anche togliendo i backup vecchi → l'aggiornamento si
  **ferma e chiede** (widget di OpenHAB o Web UI): *"Continua senza backup"*, a
  proprio rischio, oppure *"Ferma l'aggiornamento"*. Senza risposta entro 30
  minuti si ferma da solo.

**WebDAV di Nextcloud:** `webdav_url` è l'indirizzo WebDAV della condivisione,
`https://<host>/public.php/dav/files/<token>`, con utente `<token>` e la password
della condivisione. Il link `https://<host>/s/<token>` è la pagina web: un
caricamento lì risponde **401**. Fino al controller 1.8.3 era il default degli
installer, e con quello nessun backup arrivava su WebDAV. Dalla 1.8.4 il
controller converte da solo il link nell'indirizzo WebDAV all'avvio e lo salva.

**Destinazione WebDAV dalla Web UI** (dal controller 1.8.9): la sezione *Backup*
ha la card *"Destinazione WebDAV"* con URL, utente e password, che il controller
scrive in `arfea.yml` (`PUT /api/backup/config`). Valgono dal backup successivo,
senza riavvio. La password non torna mai alla pagina: il campo resta vuoto, e
lasciarlo vuoto la mantiene. Un link di condivisione Nextcloud incollato lì viene
convertito nell'indirizzo WebDAV già al salvataggio; URL vuoto = backup solo sulla
centralina. Durante un backup o un ripristino il salvataggio è rifiutato.

L'impianto resta fermo solo per l'archiviazione (passi 1-2): l'upload avviene a
container riavviati, perche' l'archivio su disco e' gia' completo e coerente e
mezzo giga su una linea domestica sono decine di minuti. L'upload ha un tetto di
30 minuti oltre il quale viene interrotto e il backup segnalato fallito: senza,
un trasferimento che avanza a singhiozzo non fa scattare nessun timeout e resta
appeso, bloccando anche l'aggiornamento di versione che lo aspetta.

**Backup cifrati** (Redmine #771). L'archivio lo aprono le chiavi aziendali
(`arfea-controller/app/keys/backup-*.pub`: principale e di riserva) e la chiave della
centralina, che il controller genera la prima volta in
`arfea-controller/chiave-backup/centralina.agekey` (0600) e usa per il ripristino.
Sul WebDAV va lo stesso file cifrato. Senza `age` nell'immagine o senza una chiave
aziendale il backup non parte, e l'impianto resta acceso. Aprire un backup a mano,
sul PC, con la chiave aziendale:

```bash
# sul PC
age -d -i ~/.arfea/backup-principale.key arfea-backup-XXXX.tar.gz.age | tar -tzv            # elenco
mkdir /tmp/backup && age -d -i ~/.arfea/backup-principale.key arfea-backup-XXXX.tar.gz.age | tar -xz -C /tmp/backup
```

I backup in chiaro fatti prima (`.tar.gz`) si riconoscono ancora: l'ultimo si
ripristina, e il primo backup cifrato lo toglie dalla centralina. Quelli sul WebDAV
vanno tolti a mano.

**I backup non si scaricano** (dal controller 1.9.0, Redmine #767): contengono
chiavi, token e password, e chi apre la Web UI o OpenHAB non deve poterli
leggere. Il download dalla Web UI (la freccia, col link a tempo del 1.8.13, #302)
non c'è più, e nemmeno `GET /api/backup/download/<FILE>`. La copia sul PC si fa
con `backup-centralina.sh` (qui sotto), che passa da ssh.

**Ripristino** (Web UI, widget o `POST /api/backup/restore`): si ripristina **solo
l'ultimo backup della centralina**, quello che il controller propone. Niente nome
scelto da fuori (se arriva un nome diverso dall'ultimo, 400), niente archivi
caricati da fuori, niente ripristino dal WebDAV, che è in solo caricamento.
1. Controlla tutto l'archivio, prima di fermare qualcosa: un percorso assoluto o
   con `..` ferma il ripristino; link che puntano fuori e file speciali si saltano.
   Un archivio cifrato si decifra al volo con la chiave della centralina, due volte
   (controllo, poi estrazione): se è stato cambiato o tagliato, age lo scopre al
   controllo e l'impianto non si ferma
2. Ferma tutti i container
3. Estrae l'archivio in `/opt/docker_store`, con proprietari e permessi, tranne la
   cartella `arfea-controller/`: codice, `arfea.yml` con le chiavi e i backup
   restano quelli di adesso (il log lo dice)
4. Riavvia i servizi abilitati, anche se il ripristino si ferma a metà

La cartella `backups` resta sempre fuori dall'archivio, e così ogni
percorso in `exclude_paths`, a qualsiasi profondità. Fino al controller 1.8.4
valeva solo per le cartelle di primo livello di `/opt/docker_store`, quindi ogni
backup conteneva quello precedente.

Fuori dall'archivio stanno il pacchetto addon di OpenHAB
(`openhab/addons/*.kar`, vedi [6.1](#61-openhab-core-porta-8080-network_mode-host)), le
sue copie estratte da Karaf (`openhab/userdata/kar`, `openhab/userdata/tmp/kar`) e
la cache di OpenHAB (`userdata/cache`, `userdata/tmp`: si rigenerano, e una cache
ripristinata da un altro momento non combacerebbe coi bundle installati). Con le
copie dentro, un backup era passato da ~460 MB a
2,15 GB e aveva riempito il disco. Dalla 1.8.17 restano fuori anche le copie tar
dell'userdata che l'immagine OpenHAB scrive in `openhab/userdata/backup` a ogni cambio di
versione (il controller fa già un backup suo prima di un aggiornamento) e la Java del kit
di deasy, `deasy/zulu*.tar.gz` (170 MB, serve solo a ricostruire l'immagine): su un
impianto erano gran parte di un backup da 654 MB (Redmine #366). Il pacchetto addon è fatto di
~600 MB ri-scaricabili in qualsiasi momento, non dati dell'impianto. Tenerli
dentro raddoppierebbe l'archivio e il tempo di trasmissione, mandando l'upload
oltre il tetto dei 30 minuti — cioe' facendo fallire i backup su linea lenta. Al
ripristino lo riporta a bordo il controller al primo avvio con la linea attiva:
fino a quel momento la centralina e' come una senza pacchetto, gli addon si
installano solo online.

**Backup dal PC, anche senza controller** (Redmine #338):
[scripts/backup-centralina.sh](../scripts/backup-centralina.sh) `--centralina <alias>` si
collega via ssh e porta l'archivio sul PC, in `~/Scaricati/arfea-backup` (o `--dest`).
Dallo Script Hub (*Scaricare il backup di una centralina*) a fine esecuzione il browser
lo scarica da solo, e il link resta nella pagina per 7 giorni. Riconosce da solo la
centralina:

- **col controller** l'archivio è quello del controller, stesso contenuto e stesso
  formato (`/opt/docker_store` senza kar, tmp e cache di OpenHAB, backup locali ed
  `exclude_paths`). Per ripristinarlo dalla Web UI lo si copia in
  `/opt/docker_store/arfea-controller/backups/` togliendo dal nome il prefisso con
  l'alias;
- **OpenHAB nativo** (openHABian sulle Raspberry, 2.x e successivi) e **vecchio
  docker-compose**: un `tar.gz` coi percorsi assoluti (senza la `/` iniziale) di `/etc`,
  userdata di OpenHAB senza tmp, cache, kar e i backup vecchi di `openhab-cli`
  (`/var/lib/openhab2/backups`, 40-160 MB), i jar manuali degli addon, `/opt` (con
  `/opt/docker_store`), home e `/root` senza cache, `/usr/local`, `/var/www`, i
  retained di mosquitto, i crontab, `config.txt`/`cmdline.txt` o `boot.ini`. I database
  MariaDB/MySQL in esecuzione, nativi o in container, ci vanno come dump
  (`arfea-backup/db-*.sql.gz`), e i loro file restano fuori. In `arfea-backup/` ci sono
  anche `LEGGIMI.txt` con il ripristino, l'elenco dei pacchetti
  (`pacchetti-manuali.txt`), servizi, rete e dischi. Restano fuori, perché si
  reinstallano, il Java di openHABian (`/opt/jdk`), `/opt/openhabian`, il venv di
  HABApp e `/opt/vc`, e i log. Su una Raspberry sono 10-20 MB e un minuto.

Per default è **a caldo**: non si ferma niente, e l'archivio passa direttamente
nell'ssh senza occupare spazio sulla SD (come `openhab-cli backup`, che non ferma
OpenHAB). Con `--ferma` fa come il controller: OpenHAB nativo e i container restano
fermi mentre l'archivio si crea sulla centralina, poi ripartono e l'archivio si
scarica; sulle centraline col controller lo chiede al controller stesso, via API (e
il controller prova anche il caricamento su WebDAV, se impostato). Se sulla centralina
manca lo spazio per l'archivio, `--ferma` non ferma niente. Lo script ignora la
connessione che cade: i servizi fermati ripartono comunque.

Ripristino di OpenHAB su una centralina nativa:

```bash
sudo systemctl stop openhab2
sudo tar -xzpf <archivio> -C / etc/openhab2 var/lib/openhab2 usr/share/openhab2/addons
sudo systemctl start openhab2
```

Su un sistema nuovo `/etc` non si ripristina intero: si prendono i file che servono
(rete, VPN, samba, crontab) e si reinstallano i pacchetti di `pacchetti-manuali.txt`.
L'archivio contiene segreti (chiavi della VPN, `/etc/shadow`, chiavi ssh).

---

## 9. Sicurezza

**Principi:** minima superficie (solo IP privati); la API key serve da qualsiasi
rete, senza sorgenti fidate (dal 1.9.0, Redmine #765); OpenHAB ha una chiave sua
che apre solo le azioni del widget (#766), così chi prende OpenHAB non cambia
`arfea.yml`, device, rete o WebDAV; i backup non si scaricano e si ripristina solo
l'ultimo (#767); reboot da remoto via OpenHAB Cloud → regola JS → controller con
la chiave di OpenHAB. Dal 1.9.1 le interfacce dei servizi accessori si
raggiungono solo dalla VPN (§9.4), e con la chiave di OpenHAB la chiamata
d'emergenza va solo al numero configurato.

**Checklist nuova installazione:**
- [ ] `api_key` unica in `arfea.yml` (vuota o col segnaposto la genera il
      controller, insieme a `openhab_api_key`)
- [ ] Credenziali WebDAV configurate, da Web UI → *Backup* o in `arfea.yml` (o
      vuote per disabilitare l'upload)
- [ ] Porta 8888 **non** esposta su internet (no port forwarding)
- [ ] OpenVPN/WireGuard configurato per l'accesso remoto, con la config solo di root
      (§9.3, «Chiavi della VPN»)
- [ ] `update_url` punta a un server **fidato** (il tarball viene estratto ed
      eseguito) e non è vuoto: senza, la centralina non riceve più l'OTA
- [ ] Con zigbee2mqtt: rete Zigbee propria, non quella predefinita (Web UI →
      *Impianto → Rete Zigbee*, §6.6)
- [ ] Access point di emergenza: password annotata (o cambiata) e rete in
      `192.168.0.0/16` (il validatore rifiuta 10.x e 172.16.x, che fino al 1.8.27
      erano reti fidate senza chiave)
- [ ] SSH solo con la chiave: «Configura chiave SSH» in arfea-manager subito dopo
      la registrazione; entro 15 minuti la password si spegne da sola (§9.1)
- [ ] Aggiornamenti automatici di sicurezza accesi (li accende il setup; per le
      centraline di prima, §9.2)

### 9.1 SSH solo con la chiave

Dal setup (`install.sh`, Redmine #770):

- la password dell'utente `openhab` è diversa per ogni centralina, generata in
  fase 1, mostrata nel riepilogo finale e scritta in `/root/arfea-credentials.txt`.
  Serve una volta sola, per «Configura chiave SSH» in arfea-manager;
- già dalla fase 1: niente login di root, niente X11, `MaxAuthTries 3`, niente
  keyboard-interactive (`sshd_config.d/00-arfea-solo-chiave.conf`), LLMNR spento;
- la password SSH la spegne la centralina da sola: il timer
  `arfea-ssh-chiudi-password` (ogni 15 minuti) aspetta nel log di sshd un
  «Accepted publickey» per l'utente, cioè la prova che fa arfea-manager subito
  dopo aver caricato la chiave, e solo allora scrive `PasswordAuthentication no`
  in testa al file, prova `sshd -t`, ricarica e si spegne
  (`journalctl -t arfea-ssh`). Senza un accesso con chiave non tocca niente.

Per le centraline installate prima, o per controllare e forzare, dal PC:

```bash
./scripts/ssh-solo-chiave.sh --centralina <nome>                  # prova a vuoto
./scripts/ssh-solo-chiave.sh --centralina <nome> --apply
./scripts/ssh-solo-chiave.sh --tutte                               # tutto l'inventario, a vuoto
./scripts/ssh-solo-chiave.sh --host <alias> --chiedi-sudo --apply  # un server, sudo con password
./scripts/ssh-solo-chiave.sh --centralina <nome> --rollback --apply
```

- `--centralina` e `--tutte` prendono IP, utente e chiave dall'inventario di
  arfea-manager (`../arfea-manager/hosts.json`); `--host` usa un alias di
  `~/.ssh/config`.
- Lo script entra con la chiave. Se la chiave non entra non cambia niente: va
  installata a mano (`ssh-copy-id`).
- Scrive `/etc/ssh/sshd_config.d/00-arfea-solo-chiave.conf`:
  `PasswordAuthentication no`, `KbdInteractiveAuthentication no`,
  `PermitRootLogin prohibit-password` (resta `no` dove era `no`),
  `X11Forwarding no`, `MaxAuthTries 3`. In sshd vale il primo valore letto: il
  file con `00-` viene prima di `50-cloud-init.conf`, che su Ubuntu riaccende
  la password. Dove `sshd_config` non ha l'`Include` (Raspbian stretch) le
  righe vanno in testa a `sshd_config`, fra due righe-segnaposto.
- Prima di ricaricare sshd arma un ritorno indietro automatico di 5 minuti:
  se la conferma dal PC non arriva (connessione caduta), l'host torna com'era
  da solo. Dopo il reload prova una connessione **nuova** con la chiave: se non
  entra, torna indietro subito. Le sessioni aperte non cadono.
- Mostra chi perde l'accesso (utenti con password e senza chiave) e le sezioni
  `Match` che riaccendono la password per qualcuno: quelle non le tocca, e il
  riepilogo dice «fatto, da vedere». Su un host che non è una centralina (un
  Nextcloud), se qualcuno perde l'accesso non cambia niente senza
  `--conferma-utenti`.
- Salta gli host senza OpenSSH (i router con dropbear). Con più host e
  `--apply` si ferma al primo errore (`--continua` per andare avanti).

Con `MaxAuthTries 3` un client che prova tante chiavi una dopo l'altra resta
fuori: negli alias di `~/.ssh/config` serve `IdentitiesOnly yes`. La cartella
`~/.ssh` del PC (chiavi e `config`) apre tutta la flotta: permessi 700 per la
cartella e 600 per le chiavi, e una copia cifrata fuori dal PC.

### 9.2 Aggiornamenti di sicurezza del sistema

Le centraline non avevano aggiornamenti di sicurezza automatici (Redmine #776).
Le nuove li ricevono dal setup (`install.sh` fase 2; sulle
Raspberry `preparaArfea-raspberry.sh`, a fine fase 2). Per quelle già installate,
dal PC:

```bash
./scripts/sicurezza-centraline.sh aggiornamenti --tutte                    # prova a vuoto
./scripts/sicurezza-centraline.sh aggiornamenti --centralina <nome> --apply
./scripts/sicurezza-centraline.sh aggiornamenti --centralina <nome> --rollback --apply
```

- **Solo sicurezza:** unattended-upgrades con le sole origini di sicurezza della
  distribuzione (Ubuntu `-security` ed ESM, Debian-Security), in
  `/etc/apt/apt.conf.d/52arfea-aggiornamenti-sicurezza`.
- **Esclusi** anche quando arriva una correzione di sicurezza:
  - Docker: riavvia il demone e tutti i container;
  - kernel, firmware, dtb, u-boot, initramfs: un boot rotto non si recupera da remoto;
  - openvpn: è l'unica strada per arrivare alla centralina;
  - rete e firewall: NetworkManager, wpasupplicant, hostapd, dnsmasq, ufw, nftables;
  - apparmor e cloud-init;
  - Java, MariaDB, lighttpd, PHP e mosquitto nativi: servizi di produzione che non si
    riavviano da soli.

  Questi si aggiornano a mano, quando c'è qualcuno a seguirli.
- **Mai riavvii automatici.** needrestart, durante gli aggiornamenti automatici,
  elenca soltanto.
- **Cadenza:** ogni giorno; sulle Raspberry ogni settimana, per le scritture sulla
  microSD (i timer di apt spenti dalla fase 1 vengono riaccesi).
- **Fuori supporto:** Debian bullseye (dal 09/2026 l'archivio di sicurezza non è più
  su `deb.debian.org`: apt dà 404) e stretch si segnalano e si saltano. Lo stesso per
  Raspbian, che non ha un archivio di sicurezza separato. Ubuntu 20.04 è fuori dal
  supporto standard: le correzioni arrivano solo con Ubuntu Pro (ESM). Va aggiornato
  il sistema ([§4.10](#410-aggiornare-ubuntu-sulla-centralina)).

La prova a vuoto mostra per ogni host:
- il sistema e fino a quando è supportato;
- se c'è già unattended-upgrades con la config di serie, che non ha esclusioni e può
  aggiornare docker.io o il kernel;
- quali aggiornamenti di sicurezza si installerebbero oggi e quali resterebbero esclusi.

### 9.3 Rilievo di sicurezza degli impianti migrati

La migrazione (`migrate-to-controller.sh`) dal 18/11/2026 fa questo da sola:
- cambia le password banali di OpenHAB;
- ferma Samba, che sul controller non c'è più (§6.2);
- porta utenti e ACL di un mosquitto nativo;
- toglie ogni docker-socket-proxy.

Sugli impianti migrati prima, gli stessi problemi si trovano **senza toccare niente**:

```bash
./scripts/sicurezza-centraline.sh rilievo --tutte
```

Per ogni host segnala:
- **OpenHAB**: utenti con password banale. Si confronta l'hash di `users.json`,
  senza provare ad accedere;
- **Samba** acceso con guest;
- **mosquitto** anonimo dove il nativo di prima aveva la password;
- **docker-socket-proxy** ancora presente;
- **chiavi private dentro `openhab/conf`** (solo i nomi dei file, mai il
  contenuto): su un impianto c'era una copia della config OpenVPN con la chiave;
- **servizi `openvpn@<nome>` abilitati senza il loro file di config**: ripartono
  all'infinito e riempiono il journal. Si spengono con
  `sudo systemctl disable --now openvpn@<nome>`;
- **chiavi della VPN leggibili da tutti**: file con chiavi in `/etc/openvpn` che non
  sono solo di root (Redmine #1239). Si chiudono con l'azione `chiavi-vpn`, qui sotto;
- **regole che mettono il valore di un item in un comando di sistema** senza
  controllarlo (Redmine #1242): chi scrive l'item (dal cloud; con OpenHAB 2 anche dalla
  LAN, senza password) fa eseguire comandi suoi. Si corregge la regola a mano, come in
  «Valori degli item nei comandi», qui sotto;
- **item con dentro la chiave del cloud o una password** (Redmine #1243): il rilievo
  confronta il valore degli item coi segreti che stanno sulla centralina e stampa solo i
  nomi. Si tolgono come in «Niente segreti negli item», qui sotto;
- **regole con una password di accesso in chiaro** (`sshpass`), anche nelle copie
  automatiche di `userdata/jsondb/backup` (Redmine #1243);
- sistema fuori supporto e aggiornamenti automatici di serie senza esclusioni;
- **inode di `/`** in uso (Redmine #845): sopra l'80% è un problema. Su un impianto li
  aveva finiti la posta di cron (809.818 file), con 4,7 GB ancora liberi, e apt si è
  fermato a metà. Il rilievo dà il comando per vedere dove sono:
  `sudo du --inodes -x -d 3 / 2>/dev/null | sort -n | tail -15`;
- **posta in coda di exim4** (`/var/spool/exim4/input` e `msglog`): con più di 1000 file
  o 100 MB è un problema. Di solito sono errori di cron mai consegnati. Il rilievo dà i
  comandi per contarla (`sudo exim4 -bpc`; `sudo exim4 -bp | grep -c frozen`) e per
  togliere i messaggi congelati:
  `sudo exim4 -bp | awk '/frozen/ {print $3}' | sudo xargs -r exim4 -Mrm`;
- **dpkg lasciato a metà** (Redmine #845): pacchetti non configurati (`dpkg --audit`) o
  dpkg interrotto (file in `/var/lib/dpkg/updates`). Da lì ogni apt si ferma, anche gli
  aggiornamenti di sicurezza. Prima si liberano spazio e inode, poi
  `sudo dpkg --configure -a && sudo dpkg --audit`;
- **righe del cron che usano l'OpenHAB nativo** (`/etc/openhab*`, `/var/lib/openhab*`,
  `/usr/share/openhab*`, `/var/log/openhab*`; Redmine #846): tolto il nativo falliscono a
  ogni giro e mandano la posta dell'errore. Il rilievo dice se la cartella non c'è più;
- **frontail** (Redmine #608): acceso, perché mostra i log di OpenHAB sulla 9001 senza
  password; spento, i suoi avanzi (`/opt/frontail`, i link di npm, `/usr/lib/node_modules`
  senza nodejs, l'utente e il gruppo `frontail`, il riquadro «openHAB Log Viewer» nella UI
  di OpenHAB).

Righe del cron e avanzi di frontail li toglie `pulizia-post-migrazione.sh --nativo`
(§4.7, «Pulizia, a impianto confermato in esercizio»). Il rilievo stampa il comando: sulla
centralina, se il controller vi ha già portato una pulizia che lo fa; se no dal PC, per
esempio `./scripts/pulizia-post-migrazione.sh --centralina <alias ssh> --nativo` (prova a
vuoto), poi lo stesso con `--apply`.

Le correzioni si decidono impianto per impianto: in produzione si avvisa, non si
tocca. Per tre problemi c'è un'azione dello stesso script, con la prova a vuoto
per default.

#### Password banali di OpenHAB

```bash
./scripts/sicurezza-centraline.sh password-openhab --tutte            # prova a vuoto
./scripts/sicurezza-centraline.sh password-openhab --centralina <nome> --apply
```

La prova a vuoto dice, per ogni utente di OpenHAB, se la password è banale, nota
(è in `.credentials` del controller ed è quella giusta) o non nota, e se la
basic auth del REST è accesa (allora app e script possono entrare con utente e
password). Controlla anche che la console Karaf risponda. Con `--apply`
(Redmine #799), per ogni utente con password banale:
- password nuova casuale (20 caratteri) dalla console Karaf, con OpenHAB acceso:
  niente riavvio;
- controllo sull'hash di `users.json` che la password nuova sia quella giusta;
- sessioni di quell'utente chiuse: chi era entrato nella Main UI deve rientrare.
  I token API restano (li usano HABApp, il controller e gli script);
- la password va in `/opt/docker_store/arfea-controller/.credentials` (0600) e
  sul PC in `~/.arfea/password-openhab.txt` (0600). A schermo non compare.

Chi entrava con la password vecchia (un tecnico, l'app del cliente con l'admin)
deve usare quella nuova. Se la console Karaf ha una password diversa da quella
di serie, l'azione si ferma senza cambiare niente.

Un utente con cui entra un servizio acceso non si tocca (Redmine #826): HABApp
con `user` e `password` in `config.yml` invece del token, o il nodo controller
di Node-RED con utente e password. Cambiando la password si fermerebbero: su un
impianto il vecchio HABApp della termoregolazione, su due il ponte di Node-RED
verso Undici. Il riepilogo dice «da vedere»: prima si passa il servizio al
token, poi si cambia la password. Funziona anche sul vecchio compose (container
`<progetto>-openhab-1`): lì non c'è il controller, e la password sta solo sul PC.

arfea-manager mostra la password dell'admin nel pannello info, sopra openHAB
Cloud: la legge da `.credentials` o dalla copia sul PC, e solo se combacia con
OpenHAB.

#### Cartelle `.deleted`

```bash
./scripts/sicurezza-centraline.sh cestini --tutte                     # prova a vuoto
./scripts/sicurezza-centraline.sh cestini --tutte --apply
```

Una cartella `.deleted` è un vecchio cestino: niente la usa, ma OpenHAB legge
quello che sta sotto `conf/` e il backup se la porta dietro. Su un impianto in
`openhab/conf/.deleted/scripts` c'era una config OpenVPN con la chiave privata
(Redmine #797). Si cercano in `/opt/docker_store`, `/etc/openhab*`,
`/var/lib/openhab*` e `/srv`. La prova a vuoto dice per ognuna quanti file,
quanto pesa, se ci sono chiavi private, e i cinque file più recenti. Con
`--apply` le cancella e lo scrive nel journal (`journalctl -t arfea-sicurezza`).

#### Chiavi della VPN

```bash
./scripts/sicurezza-centraline.sh chiavi-vpn --tutte                  # prova a vuoto
./scripts/sicurezza-centraline.sh chiavi-vpn --centralina <nome> --apply
```

La config del client OpenVPN (`/etc/openvpn/arfea.conf`) ha dentro la chiave privata
della centralina e la chiave `tls-crypt`, che è una sola per tutta la VPN. Chi le legge
può entrare nella VPN al posto della centralina. Copiata a mano, la config resta
leggibile da ogni utente (644), e spesso è di `arfea`, `pi` o `openhab` (Redmine #1239).
Chi la può anche scrivere fa eseguire comandi da root al riavvio della VPN.

La prova a vuoto dice, per ogni file con chiavi in `/etc/openvpn`, permessi e
proprietario, e se la chiave è quella in uso. Poi elenca le **copie** della config fuori
da lì: di solito in `conf/scripts` di OpenHAB, dove la lascia il rinnovo del certificato,
nelle copie di `jsondb` e nelle home. Le chiavi non si stampano mai. Con `--apply`:
- i file con chiavi di `/etc/openvpn` diventano di root, con permessi 600. Il contenuto
  non cambia, e com'erano prima resta nel journal (`journalctl -t arfea-sicurezza`);
- la VPN non si ferma e non si riavvia. Dopo una caduta della linea si ricollega come
  prima: OpenVPN legge la config da root solo quando parte;
- le copie **non si toccano**: si guardano e si tolgono a mano, impianto per impianto.
  Finché ci sono, la chiave resta leggibile da lì;
- un file che la VPN dopo non potrebbe più leggere non si tocca, e il riepilogo lo dice:
  servizio che non parte da root (`User=`), o chiavi in un file a parte con `user` e
  senza `persist-key`.

Per mettere una config VPN su una centralina, o cambiarla, dal PC:

```bash
scp arfea.conf <utente>@<IP_CENTRALINA>:/home/<utente>/arfea.conf
ssh -t <utente>@<IP_CENTRALINA> 'sudo install -o root -g root -m 600 /home/<utente>/arfea.conf /etc/openvpn/arfea.conf && rm /home/<utente>/arfea.conf'
```

La config nuova vale dal riavvio del servizio: `sudo systemctl restart openvpn@arfea`.
Se si è collegati dalla VPN la connessione cade, e con una config sbagliata la centralina
non torna più: si fa con qualcuno raggiungibile sul posto. `systemctl reload` con queste
config non funziona, nemmeno prima di chiudere i permessi.

Provato in Docker con un server VPN di prova, su Debian 9 (OpenVPN 2.4.0) e Ubuntu 22.04
(2.5): ricollegamento dopo una caduta, riavvio del servizio e della macchina.

**Valori degli item nei comandi** (Redmine #1242). Gli item di testo li scrive chiunque
abbia l'account cloud dell'impianto, e con OpenHAB 2 anche chi è in LAN. Il blocco sul
cloud e il filtro in LAN fermano l'amministrazione, non la scrittura degli item. Quindi in
una regola il valore di un item non va mai in una shell (`/bin/sh -c`) o in un `sed` così
com'è. Si legge **una volta sola** in una variabile, si controlla, e si usa la variabile:

```
// Rule DSL (OpenHAB 2)
val String codice = admin_code.state.toString
if (codice.matches("[0-9A-Za-z]{1,32}")) {
    if (codice != "NULL" && codice != "UNDEF") executeCommandLine("... '" + codice + "' ...", 5000)
} else {
    logWarn("arfea", "admin_code: valore scartato, sono ammessi solo lettere e numeri")
}
```

In Jython: `re.match(r'[0-9A-Za-z]{1,32}\Z', str(event.itemState))`. Con `\Z` e non `$`,
che lascia passare un a capo in fondo. In `system_operations.sh` il livello di log passa
da `valid_level` (solo lettere). Scritto il file, OpenHAB lo ricarica da solo: con le DSL
su una Raspberry può volerci più di un minuto, e le regole «System started» di quel file
ripartono. La prova: si scrive nell'item un valore non valido, per esempio `prova-1242!`,
e nel log deve uscire «valore scartato».

**Niente segreti negli item** (Redmine #1243). Il valore di un item lo legge chiunque abbia
l'account cloud dell'impianto, e con OpenHAB 2 anche chi è in LAN, senza password. Una
password, una chiave o un account non vanno mai in un item, e nemmeno nel testo di una
regola. Chi serve davvero li legge da un file con permessi 0600. Il vecchio pannello
teneva negli item la chiave del cloud (`secret`), la password del wifi (`wifi_wpapsk`,
`wifi_password`) e l'account degli SMS (`SMS_username`, `SMS_password`): sono stati tolti
da tutte le centraline raggiungibili. Per toglierli da un'altra, in quest'ordine:

1. copia dei file che si toccano in una cartella 0700 di root;
2. via le righe che scrivono l'item dalle regole (`settings.rules`, `02settings.py`) e le
   righe che lo mostrano dalle sitemap;
3. si svuota l'item, se no il valore resta nella persistenza mapdb e si legge anche senza
   l'item: `curl -X PUT -H 'Content-Type: text/plain' -d '' http://127.0.0.1:8080/rest/items/SMS_password/state`;
4. via l'item da `settings.items` (o da `settings.py`, poi
   `curl -X DELETE http://127.0.0.1:8080/rest/items/SMS_password`). Il file si scrive
   accanto e si mette al suo posto con un `mv`: OpenHAB non deve leggerlo a metà;
5. controllo che la persistenza non risponda più col valore:
   `curl 'http://127.0.0.1:8080/rest/persistence/items/SMS_password?serviceId=mapdb'`.
   Se risponde anche se l'item non c'è, si ricrea l'item nel gruppo `gPersistence`, si
   svuota e si toglie;
6. nei vecchi `events.log` il valore può esserci ancora: si copre.

Provato su OpenHAB 2.3, 2.4, 2.5.1 e 2.5.12: cambiando `settings.items` gli altri item
tengono il loro valore e nessuna regola parte da sola.

### 9.4 Interfacce dei servizi solo dalla VPN

Dal controller 1.9.1 (Redmine #769) le pagine e le API di zwave-js-ui (8091 e il
websocket 3000), zigbee2mqtt (8090), Node-RED (1880) e otbr (8088, 8081) si
raggiungono solo dalla VPN, dalla centralina e dai container. Dalla LAN la
connessione viene rifiutata. Quelle pagine non chiedono password, e da lì si
comandano i dispositivi, si leggono le chiavi delle reti Z-Wave e Zigbee e si
esegue codice nel container.

- **Dove si vede:** Web UI → *Rete → Interfacce dei servizi*. Per ogni servizio
  le porte (ricavate da arfea.yml) e lo stato: *solo VPN*, *aperta in LAN*,
  *aperta in LAN fino alle …*.
- **Eccezione fissa:** per un servizio che il cliente usa dalla LAN (per esempio
  una dashboard di Node-RED) si sceglie *aperta in LAN*: in arfea.yml diventa
  `lan_access: true`. *Predefinito* toglie la chiave. Va decisa **prima**
  dell'aggiornamento alla 1.9.1 sugli impianti dove serve.
- **Apertura temporanea:** *Apri 2 ore*, per un intervento sul posto senza VPN.
  Si chiude da sola (o con *Chiudi*).
- **Senza VPN e senza Web UI:** un tunnel SSH con la chiave,
  `ssh -L 8091:127.0.0.1:8091 <utente>@<centralina>`, poi `http://localhost:8091`.
- **Mosquitto (1883, 8883):** sugli impianti esistenti resta aperto in LAN, come
  prima, perché ci possono essere dispositivi MQTT in LAN (Shelly, Tasmota, …). Se
  è aperto senza password la Web UI lo segnala e mostra i client LAN visti nelle
  ultime 24 ore. Senza client LAN si può mettere *solo VPN*; con client LAN serve
  una password (`password_file`), da fare a mano coi dispositivi davanti. Le
  installazioni nuove lo hanno chiuso (`lan_access: false` nel template); la
  migrazione (`migrate-to-controller.sh`) lo lascia aperto.
- **otbr:** è in rete host, e le porte si leggono dalle variabili
  `OT_WEB_LISTEN_PORT` e `OT_REST_LISTEN_PORT` del servizio. La seconda è nel
  template dalla 1.9.1: dove otbr è già installato va aggiunta a mano
  (`OT_REST_LISTEN_PORT: "8081"`, il valore di serie), se no l'API REST di otbr
  resta aperta in LAN.
- **Come funziona:** catene `ARFEA-LAN` e `ARFEA-LAN-IN` di iptables e
  ip6tables sull'host, controllate ogni minuto (`iptables -S ARFEA-LAN`). Il
  controller ha bisogno di `NET_ADMIN` (nel `docker-compose.yml` dal 1.9.1, arriva
  col self-update).
- **«REJECT non disponibile nel kernel … chiuse con DROP»:** le porte sono
  chiuse lo stesso, ma chi prova dalla LAN aspetta invece di avere subito un
  rifiuto. Succede quando il kernel è stato aggiornato e la centralina non è
  ripartita: i moduli del kernel in uso non sono più su disco (`ls
  /lib/modules/$(uname -r)` non esiste), e un modulo mai caricato, come
  `ipt_REJECT`, non si carica più. Al primo riavvio, a impianto libero, torna
  REJECT. Fino al controller 1.9.6 in quel caso le regole non entravano e le
  porte restavano aperte alla LAN, con l'errore «Try \`iptables-restore -h'
  …», che non dice la causa (Redmine #805).
- **«RULE_INSERT failed (Invalid argument): rule in chain INPUT»** (fino al
  controller 1.9.6): ODROID-C4 col kernel 4.9 e iptables 1.8.7 su nf_tables. Il
  kernel rifiuta il salto da INPUT verso una catena che ha già le regole con le
  porte. Dal 1.9.7 il controller mette il salto prima delle regole. Un riavvio
  non serve e non basta: serve il 1.9.7 (Redmine #805).

### 9.5 Scadenza del certificato VPN

La VPN è l'unica strada per arrivare alla centralina: quando il suo certificato
(o la CA) scade, la centralina esce dalla VPN. Dal 1.9.1 (Redmine #782) il
controller legge la config del client OpenVPN e avvisa sotto i 60 giorni: Web
UI (*Rete → Interfacce dei servizi* e *Da guardare*), log, item
`arfea_vpn_cert_days` in OpenHAB, `GET /api/system/vpn/certificates`. Non vede
il lato server: CA, certificato del server e CRL si controllano sul server VPN.

### 9.6 Samba e ser2net tolti da tutte le centraline

Dal 19/11/2026 (Redmine #807) Samba e ser2net non ci sono più, su nessuna
centralina. Samba condivideva in scrittura la cartella `conf` di OpenHAB: dalla LAN
si scrivevano regole, cioè si eseguiva codice. ser2net metteva la porta seriale
(Z-Wave, Modbus, XBee) in rete sulla 1470, senza password. I file di OpenHAB si
raggiungono via SSH/SFTP.

```bash
./scripts/sicurezza-centraline.sh servizi-vecchi --tutte            # prova a vuoto
./scripts/sicurezza-centraline.sh servizi-vecchi --tutte --apply
```

La prova a vuoto dice cosa c'è, se è acceso e **chi è collegato adesso**. Con
`--apply`:
- le config vanno in `/var/backups/arfea-servizi-<data>/`;
- i servizi si spengono e si disabilitano, i pacchetti si tolgono con `purge`
  (basta dpkg, senza rete). Se apt non va, i servizi restano spenti e mascherati;
- un servizio con un client collegato in quel momento **non si toglie**: il
  riepilogo lo dice, e si decide. `--forza` lo toglie lo stesso;
- il Samba del controller lo toglie la release 2026.11.02; un container samba del
  vecchio docker-compose si ferma e si cancella, ma va tolto anche dal
  `docker-compose.yml`.

### 9.7 Centraline con OpenHAB 2 nativo (senza controller)

Le Raspberry e le ODROID XU4 con openHABian e OpenHAB 2.x nativo (Redmine #802)
non si possono aggiornare: Raspbian 9 o Ubuntu 18.04, armv7, 1 GB. La sicurezza
si fa chiudendo, col pacchetto `oh2`:

```bash
./scripts/sicurezza-centraline.sh oh2 --tutte                        # prova a vuoto
./scripts/sicurezza-centraline.sh oh2 --centralina <nome> --apply    # una centralina
./scripts/sicurezza-centraline.sh oh2 --centralina <nome> --parte log4j --apply
```

Il pacchetto fa tre cose, con **un solo riavvio** di OpenHAB (qualche minuto fermo
su una Raspberry 3). Sulle centraline col controller non fa niente. Se la
connessione cade a metà (VPN, Ctrl+C sul PC), sulla centralina lo script va
avanti fino in fondo (#830): cosa ha fatto si legge in
`/var/log/arfea-sicurezza-oh2.log`, e la prova a vuoto dice com'è. Il firewall,
senza la conferma del PC, dopo 5 minuti si toglie da solo.

1. **Log4Shell** (#806). OpenHAB 2 ha dentro log4j 2.8.2 (OpenHAB 2.3) o 2.12.1
   (2.5): basta che scriva nel log un testo scelto da fuori, per esempio un comando
   arrivato dal cloud, e apre una connessione verso un server dell'attaccante. Con
   la Java 8u152 delle Raspberry quel server gli fa eseguire codice, e l'utente
   `openhab` ha `sudo` su tutto. Si toglie la classe `JndiLookup.class` dal jar,
   sia dalla copia di sistema sia da quella nella cache di Karaf (gli originali in
   `/var/backups/arfea-log4shell/`). Provato su OpenHAB 2.3 e 2.5 in docker: prima
   un comando con `${jndi:ldap://…}` faceva due connessioni LDAP, dopo nessuna,
   anche con le varianti mascherate. I jar con log4j di altri programmi si
   segnalano e basta.
2. **OpenHAB dietro un filtro** (#809, #825). OpenHAB 2 non ha password: dalla
   LAN chiunque creava una regola. OpenHAB resta sulla **8080**, ma ascolta solo
   su `127.0.0.1` (`OPENHAB_HTTP_ADDRESS` in `/etc/default/openhab2`, copia in
   `/var/backups/arfea-openhab-proxy/`). Le connessioni da fuori alla 8080 il
   kernel le gira (REDIRECT, `arfea-openhab-proxy-rinvio`) a un nginx suo sulla
   18080, il servizio `arfea-openhab-proxy` (config in `/etc/arfea/openhab-proxy/`):
   - dalla VPN dei tecnici (11.8.0.0/24) passa tutto; la centralina che chiama se
     stessa (localhost o il suo IP) va dritta a OpenHAB;
   - dalla LAN solo l'uso: pagine (Basic UI, Classic UI, HABPanel), app, item
     (comandi e stato), sitemap, eventi, grafici, icone. Paper UI, HABmin, thing,
     regole, addon e servizi rispondono 403;
   - per il cliente non cambia niente: indirizzo `http://<ip>:8080`, ricerca
     automatica dell'app, link nelle risposte;
   - il **nginx di openHABian** (80/443 con la password, che inoltra a
     localhost:8080) sarebbe una strada senza filtro: si spegne e i suoi siti
     vanno in `/var/backups/arfea-openhab-proxy/nginx-sistema/` (copia di tutto
     `/etc/nginx` accanto). Il programma nginx resta: lo usa il filtro. Sulla
     flotta quel sito non lo usava nessuno (log vuoti);
   - con ufw acceso le connessioni rinviate passano (ufw vedrebbe la 18080) solo
     se ufw apriva la 8080 a tutti; se no lo script si ferma e non cambia niente;
   - dopo il riavvio aspetta che OpenHAB risponda su sitemap e thing (`/rest/`
     arriva dopo una trentina di secondi, il resto anche minuti dopo: su un
     impianto la prova fatta troppo presto è fallita, #830). Poi si prova da solo:
     richieste finte dalla LAN e dalla VPN al filtro, e un client finto in un
     namespace di rete che chiama la 8080 come un telefono in LAN, fino a sei volte.
     Se non va, rimette tutto com'era, nginx di prima compreso;
   - il rinvio lo rimette il servizio a ogni avvio e un timer ogni 10 minuti. Se
     manca, OpenHAB da fuori non risponde (resta chiuso, non aperto).

   Cosa cambia: `http://<ip>` e `https://<ip>` (il sito di openHABian) e
   `https://<ip>:8443` dalla LAN non vanno più. Le richieste rifiutate finiscono
   in `/var/log/arfea-openhab-proxy-negati.log`. Per rimettere com'era una
   centralina: `./scripts/sicurezza-centraline.sh oh2 --centralina <nome> --parte
   nginx --togli --apply` (un riavvio di OpenHAB).
3. **Firewall** (#808). Dalla LAN si chiudono porte precise: Samba (139, 445) e
   ser2net (1470) se tornassero, language server di OpenHAB (5007), OpenHAB in
   https (8443), Karaf (8101), frontail (9001), Node-RED (1880, solo se non c'è
   la dashboard). Il resto resta com'è. VPN e centralina passano sempre.
   IPv4 e IPv6, catena `ARFEA-OH2`, rimessa a ogni avvio e controllata ogni 10
   minuti. Applicandolo si arma il ritorno indietro: lo script dal PC conferma con
   una connessione SSH **nuova**; se non entra, dopo 5 minuti il firewall si toglie
   da solo. Per toglierlo a mano: `--parte firewall --togli --apply` dal PC,
   oppure sulla centralina `sudo /usr/local/sbin/arfea-firewall-oh2 ritorno`
   (toglie la catena e spegne servizio e timer).

### 9.8 Ricollegare al cloud le centraline con OpenHAB 2

Quando si riavvia il compose di openHAB Cloud sul server, le centraline con
OpenHAB 2.x non si ricollegano da sole (Redmine #1076). Dal PC, con la VPN attiva:

```bash
./scripts/ricollega-cloud-oh2.sh            # toglie e rimette il servizio cloud
./scripts/ricollega-cloud-oh2.sh --reboot   # riavvia OpenHAB (openhab2) via SSH
```

Lo script parte subito su tutte le OpenHAB 2.x che trova nella VPN: **non c'è la
prova a vuoto**. Le altre versioni non le tocca.

Spesso la disinstallazione del servizio cloud non va a buon fine, e la centralina
resta scollegata: con `--reboot` non succede. Gli impianti ripartono tutti insieme
e restano fermi qualche minuto. Si lancia dal PC e non dal server: le centraline
accettano SSH solo con la chiave, e le chiavi stanno sul PC.

---

## 10. Risoluzione problemi comuni

### 10.1 Aggiornamenti / controller

- **"Aggiorna controller" ma OpenHAB non cambia versione** → normale: usa la card
  *"Aggiornamenti"* / `releases/apply` ([§4.1](#41-i-due-canali-capirli-è-fondamentale)).
- **`releases/check` risponde `error`** → `releases_url` non impostato o manifest
  non raggiungibile ([§4.6](#46-adozione-su-centraline-già-in-produzione)).
- **Nessun pulsante "Applica aggiornamento"** → widget non importato
  (`POST /api/system/import-ui`) o nessun aggiornamento disponibile.
- **Controller fermo alla versione di prima, coi file di quella nuova su disco**
  (nel log `Unit arfea-selfupdate.service already exists`, nella Web UI le
  regole delle interfacce mai applicate) → fino al 1.9.6, se una versione nuova
  esce mentre una centralina sta finendo l'aggiornamento precedente, il
  controller resta fermo a metà avvio: niente firewall, watchdog della rete e
  riparazioni. Si sblocca con *Aggiorna controller* o riavviando il controller
  (`docker restart arfea-controller`): finisce l'aggiornamento. Dal 1.9.7 parte
  normale e fa l'aggiornamento nuovo appena finisce il primo (Redmine #811).
  Fra due pubblicazioni del controller, aspetta che la flotta abbia finito la
  prima.
- **OpenHAB non risponde dopo un cambio di versione o una migrazione, e un riavvio
  non lo sistema** (container `unhealthy`, porta 8080 chiusa, nella console Karaf
  solo le feature di base) → al primo avvio con la cache vuota Karaf 4.4.11 può
  perdere il repository delle feature di OpenHAB e segnare l'avvio come fatto
  (Redmine #607). Il segno è in `userdata/cache/org.eclipse.osgi/<n>/data/state.json`:
  `bootDone` vero e nessun repository `org.openhab.distro/distro`. Dal controller
  1.9.11 la Web UI lo dice in *Stato* con il pulsante **Svuota la cache e riavvia
  OpenHAB** (`POST /api/system/openhab-boot/clear-cache`, che rifiuta con 409 se
  OpenHAB non è in quel caso), e il controllo di OpenHAB non lo riavvia invano. A
  mano: `docker stop openhab`, cancellare `/opt/docker_store/openhab/userdata/cache` e
  `/opt/docker_store/openhab/userdata/tmp`, `docker start openhab`; la REST torna in
  un paio di minuti. Di norma cache e tmp non si toccano mai (#277).
- **Upgrade fallito** → lo stato riporta l'errore e dice quali servizi sono tornati
  alla versione di prima e quali restano alla nuova (già ripartiti, dal 1.9.13). Resta
  il backup: si ripristina l'ultimo dalla Web UI (sezione Backup).
- **Upgrade parziale col motivo del codice HABApp** (dal 1.9.13) → i servizi sono
  aggiornati, il codice HABApp no. Si guarda il motivo nella riga dell'aggiornamento
  (di solito OpenHAB non pronto entro 15 minuti) e si preme di nuovo «Applica»: rifà
  solo il codice.
- **L'upgrade "torna indietro" da solo (downgrade)** → risolto dalla 1.4.0. Prima,
  se OpenHAB al primo avvio impiegava più del timeout a diventare `healthy`, il
  rollback lo scambiava per fallimento. Ora un container che **gira** ma non è
  ancora healthy non innesca rollback (scatta solo su crash/exit).
- **Immagine con tag inesistente** → il pull fallisce *prima* di toccare i
  container: il servizio resta sulla versione precedente.

- **Il container del controller non c'è più (OpenHAB gira, il widget no),
  soprattutto dopo un'interruzione di corrente durante o subito dopo un
  aggiornamento** (Redmine #354). Segni: `docker ps -a` senza `arfea-controller`,
  `journalctl -u docker | grep 'failed to load container mount'`, file a 0 byte in
  `/opt/docker_store/arfea-controller/app/`, più avvii ravvicinati in
  `journalctl --list-boots` senza spegnimento nel log. Da un controller ≥ 1.8.16 ci
  pensa il guardiano entro 10 minuti; altrimenti, dal PC:
  ```bash
  ./scripts/ripara-controller.sh --centralina <alias>            # diagnosi, non tocca nulla
  ./scripts/ripara-controller.sh --centralina <alias> --apply    # ripristino
  # centralina senza linea: --tarball ota/arfea-controller.tar.xz (con il .minisig accanto)
  # sulla centralina, senza PC: sudo bash ripara-controller.sh --qui [--apply]
  ```
  Il tarball deve avere una firma valida (Redmine #772): dal PC lo scarica e lo
  verifica il PC, che manda alla centralina solo un tarball controllato; con `--qui`
  serve `minisign` sull'host. `--senza-firma` salta il controllo, solo se si sa cosa
  si fa (per esempio con tutte le chiavi OTA perse, SICUREZZA.md §7.3).
  Riscarica il tarball, lo controlla, rimette file e skeleton senza toccare
  `config/`, ricostruisce in un'unità systemd e verifica immagine, health e
  versione. Il container perso resta come cartella in `/var/lib/docker/containers`:
  Docker la ignora. **Dopo ogni aggiornamento** (e dopo un blackout lì vicino) la
  prova a vuoto dice in un colpo se è tutto a posto. Una centralina che si spegne
  da sola va prima sistemata nell'alimentazione: prima di un aggiornamento,
  `journalctl --list-boots | tail`.

- **Controller resta a una versione vecchia dopo l'update / config sparita.**
  Sintomo tipico di un OTA morto a metà (rebuild fuori da systemd nelle versioni
  vecchie): restano **due container**, il vecchio `Exited` e uno nuovo `Created`
  mai avviato — e se a fare l'update era il codice vecchio, `config/arfea.yml`
  può risultare cancellata. Diagnosi e recovery:
  ```bash
  # sulla board
  docker ps -a --filter name=arfea-controller   # vedi Created/Exited doppi
  ls -la /opt/docker_store/arfea-controller/config/          # arfea.yml c'è?
  ls -la /opt/docker_store/arfea-controller/.arfea.yml.bak   # backup off-config (≥1.4.0)
  # se la config manca, ripristinala dal backup off-config (o da /tmp/arfea.yml.bak):
  cp /opt/docker_store/arfea-controller/.arfea.yml.bak \
     /opt/docker_store/arfea-controller/config/arfea.yml
  # rimuovi i container rotti e riavvia dall'immagine buildata:
  docker rm -f <nome_created> arfea-controller
  cd /opt/docker_store/arfea-controller && docker compose up -d --no-build
  curl -s localhost:8888/api/health          # verifica
  docker exec arfea-controller grep -m1 '^VERSION' /app/app/main.py   # versione runtime
  ```

### 10.2 Servizi

- **Il controller non parte** → `docker compose logs arfea-controller`. Causa
  comune: errore di sintassi in `arfea.yml`.
- **Un servizio non si avvia** → `curl -H "X-API-Key: $K" localhost:8888/api/services/<nome>`,
  controlla `state`. Se un **device USB mappato non è presente sull'host**, la
  creazione del container fallisce.
- **Servizio abilitato ma senza container** (`docker ps -a` non lo elenca) → fino al
  controller 1.8.13 succedeva quando due operazioni sullo stesso servizio si
  sovrapponevano (all'avvio il controller ricreava HABApp mentre un'altra chiamata lo
  avviava): «Conflitto nome», poi «Cleanup fallito ... 404», e nessuno lo ricreava,
  nemmeno l'aggiornamento di versione. Rimedio: `curl -H "X-API-Key: $K" -X POST
  localhost:8888/api/services/<nome>/start`. Dal 1.8.14 le operazioni sullo stesso
  servizio si mettono in fila e un container già sparito non ferma la creazione
  (Redmine #331).
- **Riparazioni automatiche** (dal controller 1.8.14, Redmine #335) → a ogni avvio,
  quindi già alla prima applicazione dell'OTA, il controller cerca e corregge da solo
  i guasti visti nelle migrazioni, solo dove li trova:
  - HABApp con l'url di OpenHAB su `localhost`, `127.0.0.1`, `openhab` o un indirizzo
    che dal container non risponde → gateway della rete del controller, e HABApp
    ricreato (#330);
  - HABApp col broker MQTT su `localhost` (era quello nativo) → `mosquitto`, dal 1.8.15
    (#339);
  - `config.yml` di HABApp nel formato del vecchio HABApp (`client_id`, topic MQTT con
    la QoS vuota), che HABApp 26 rifiuta → formato nuovo con lo stesso significato, e
    HABApp riavviato, dal 1.9.8 (#828);
  - regole HABApp superate (`rules/aasystem/time.py` e, dal 1.8.23, `rules/aasystem/arfea.py`)
    → messe da parte come `<file>.obsoleto`, se `arfea_system.js` è a bordo (#241, #519).
    Fino al 1.8.22 `arfea.py` invece si correggeva, perché non si fermasse su
    `ItemNotEditableError`;
  - tag semantici della vecchia `arfea.py` sui gruppi aggregatori (`gLights` Lightbulb,
    `gShutters` Blinds, `gPlugs` PowerOutlet, `gDoorWindowSensors` Window,
    `gMotionSensors` Motion, `gAlarms` Alarm, `gSmokeSensors` Smoke e Alarm,
    `gFloodSensors` Water e Alarm) → tolti, dal 1.8.23. Solo sui gruppi creati via REST
    (quelli di un `.items` non si toccano), solo quei tag e solo quando la regola non può
    più rimetterli (#519);
  - `listener <porta> <IP>` di mosquitto su un IP fisso → `0.0.0.0` (#324);
  - zwave-js-ui e zigbee2mqtt col broker su un IP di container che non risponde →
    `mosquitto`; zwave-js-ui senza «retain» → acceso (senza, dopo un riavvio di OpenHAB
    gli item MQTT restano `NULL`). Il container si ferma, si corregge il file (copia
    `.bak-<ora>`) e riparte;
  - indirizzo primario di OpenHAB vuoto o su un bridge docker → la scheda della route
    di default (#317), poi HABApp riavviato;
  - thing `ipcamera` senza ffmpeg nel container → installato, e
    `cont-init.d/30-arfea-ffmpeg` per i prossimi avvii (#322);
  - OpenHAB acceso da 15 minuti ma bloccato da 9 (REST che non risponde, binding
    ufficiali non caricati, regole JS ARFEA assenti) → un riavvio, poi HABApp. Al
    massimo uno ogni 6 ore, mai fuori da backup e aggiornamenti, e se gli stessi
    sintomi restano dopo il riavvio non si riprova: nel log «il riavvio non ha
    risolto», da guardare a mano. Dal 1.9.11 un giro che non riesce a guardare tutto
    (REST lenta mentre Karaf ricarica i bundle, token rifiutato) non azzera più i 9
    minuti, e il numero di thing non conta: su un impianto il riavvio era arrivato due
    ore dopo il kar invece che dopo un quarto d'ora (#376). Il log dice quando vede un
    sintomo («riavvio se resta per 9 minuti») e perché non riavvia;
  - OpenHAB partito **senza le sue funzioni** (REST mai su, e nello `state.json` di
    Karaf `bootDone` vero senza il repository `openhab-distro`) → niente riavvio, che
    non serve: avviso nella Web UI con il pulsante «Svuota la cache e riavvia
    OpenHAB», dal 1.9.11 (#607). Vedi [§10.1](#101-aggiornamenti--controller);
  - servizio acceso il cui avvio è fallito (HABApp che aspettava un OpenHAB lento al
    primo avvio dopo una migrazione) → si riprova ogni 5 minuti, dal 1.9.11 (#267). Un
    servizio fermato dall'API o spento non riparte;
  - token di HABApp che OpenHAB non conosce («Unknown API token», per esempio coniato
    col disco pieno) → token nuovo al posto del vecchio in `config.yml` (il resto del
    file non cambia) e HABApp ricreato, dal 1.9.11 (#285). Il controllo è ogni 30
    minuti, vuole due 401 a un minuto di distanza, e al massimo un token nuovo ogni 6
    ore;
  - LAN col cavo collegato, in DHCP ma senza indirizzo da 5 minuti → profilo di
    NetworkManager riattivato, al massimo ogni mezz'ora, dal 1.8.26 (#537). Questa non
    aspetta l'avvio: la guarda il watchdog della rete, anche senza wifi
    ([§6.11](#611-rete-lan-wifi-e-access-point)).

  Cosa ha fatto: `curl -H "X-API-Key: $K" localhost:8888/api/system/repairs` (ultime 50) e nel log del
  controller le righe «Riparazione automatica». Il pacchetto addon dal 1.8.14 parte 10
  minuti dopo l'avvio e vuole 1 GB libero oltre al doppio del kar (#323). Se in quei
  10 minuti cambia la versione di OpenHAB (una release applicata subito dopo un
  aggiornamento del controller) l'attesa riparte e si scarica il kar della versione
  nuova; fino al 1.9.10 non si scaricava niente fino al controllo orario (#402). Il
  pulsante della Web UI chiude l'attesa e scarica subito.
- **OpenHAB non comunica col controller** →
  `docker exec openhab grep ARFEA /openhab/userdata/logs/openhab.log`.
- **Modifiche a `arfea.yml` ignorate** → hai fatto un `restart` invece di un
  `recreate` ([§5.4](#54-restart-vs-recreate)).

### 10.3 Seriale / Modbus (`Could not get port identifier`)

Errore tipico: `ModbusSlaveConnectionFactoryImpl ... Could not get port
identifier, maybe insufficient permissions`. Il messaggio "insufficient
permissions" è **spesso fuorviante**. Diagnostica **in ordine**, dal software
all'hardware:

0. **È il dispositivo giusto?** Se il mapping usa `/dev/ttyUSB0` sull'host, dopo un
   riavvio può essere diventato un altro adattatore: timeout su tutte le letture
   Modbus e, se c'è una chiavetta Z-Wave, zwave-js-ui con `Timeout while waiting
   for an ACK from the controller`. Confronta:
   ```bash
   ls -l /dev/serial/by-id/                                  # quale tty è ogni adattatore, oggi
   docker inspect openhab zwave-js-ui --format '{{.Name}} {{json .HostConfig.Devices}}'
   ```
   Rimedio: mappare per by-id ([§3](#device-seriali-importante)); dal controller 1.8.8
   la Web UI lo segnala da sola.
   Su una ODROID-C4 con Armbian, `/dev/ttyAML1` che manca dopo un aggiornamento del
   kernel è l'overlay perso: `scripts/ripara-ttyaml1.sh` ([§3](#device-seriali-importante)).
1. **Device mappato nel container?**
   ```bash
   docker exec openhab ls -l /dev/ttyUSB0     # deve esistere DENTRO il container
   docker inspect openhab --format '{{json .HostConfig.Devices}}'
   ```
   Se manca: aggiungi `devices:` in `arfea.yml` e **recreate** ([§3](#device-seriali-importante)).
2. **Permessi dell'utente `openhab` (9001)?**
   ```bash
   docker exec -u openhab openhab id          # deve avere 20(dialout)
   docker exec -u openhab openhab sh -c 'test -r /dev/ttyUSB0 && test -w /dev/ttyUSB0 && echo OK'
   ```
   Se manca il gruppo: `group_add: ["20"]` nel servizio openhab + recreate.
3. **Contesa di porta?** Nessun altro processo deve tenere aperta la porta:
   ```bash
   sudo fuser -v /dev/ttyUSB0 ; sudo lsof /dev/ttyUSB0
   ```
4. **Registrazione porta in nrjavaserial** → aggiungi
   `-Dgnu.io.rxtx.SerialPorts=/dev/ttyUSB0` a `EXTRA_JAVA_OPTS` + recreate.
5. **Problema HARDWARE/driver** (se i punti sopra sono tutti OK e fallisce ancora).
   Test decisivo, anche **fuori da Docker**, sull'host:
   ```bash
   sudo stty -F /dev/ttyUSB0                   # "Input/output error" = guasto HW/driver
   sudo dmesg | grep -iE 'cp210|ftdi|ttyUSB|usb .*error'
   ```
   Sintomi di guasto fisico (adattatore CP210x/FTDI): `cp210x_open - Unable to
   enable UART`, `failed set request ... status: -32`, `can't set config #1,
   error -32` (EPIPE). **Nessun software lo risolve.** Rimedi:
   - Scollega e ricollega fisicamente l'adattatore (power-cycle del chip).
   - Collegalo a una **porta USB diretta della board**, non tramite hub
     (l'alimentazione instabile dell'hub è causa tipica di EPIPE sugli SBC).
   - Controlla cavo e cablaggio RS485 (A/B/GND); un guasto sul lato seriale può
     bloccare il chip.
   - Reset USB software (a volte recupera): `echo <busid> | sudo tee
     /sys/bus/usb/drivers/usb/unbind` poi `.../bind` (trova `<busid>` in
     `/sys/bus/usb/devices/`).
   - Dopo il ripristino hardware, **recreate** di openhab così riprende il device fresco.

**Chiavetta Z-Wave Aeotec Z-Stick Gen5 (ZW090)** (Redmine #483, su una Raspberry 3B+):

- **Niente «Soft reset» da zwave-js-ui.** Dopo un soft reset la chiavetta è rimasta in
  uno stato che ha mandato la centralina in un giro di reset del watchdog (una ventina in
  due ore, il ping solo ogni tanto: sulla 3B+ anche la scheda di rete sta sull'USB). Un
  riavvio non basta, perché l'USB resta alimentato: si **toglie corrente** alla centralina
  e la si riaccende. Il registro `/var/log/arfea-avvii.log` mostra i riavvii «NON puliti».
- **Ripristino della memoria della chiavetta** (Backup → Restore NVM): il restore normale
  si ferma con «Did not find a matching NVM 500 parser implementation … SDK 6.61 or higher»
  (ZW0280), perché la Gen5 ha un firmware troppo vecchio per la conversione. Con un
  backup **della stessa chiavetta** si spunta «skip compatibility check» e va. Prima di
  scrivere conviene fermare OpenHAB (memoria libera: un reset a metà scrittura lascia la
  chiavetta da ripristinare di nuovo). Su un impianto la chiavetta aveva perso 4 nodi
  (spariti dalla sua memoria, non solo da zwave-js-ui): il backup del 2023 li ha riportati
  con gli stessi numeri.
- Gli strumenti di zwave-js (`nvmedit`) non leggono la memoria della Gen5. Per confrontare
  due backup: la tabella dei nodi parte dall'offset 248, 5 byte per nodo (nodo *n* a
  248 + 5·(*n*−1): capacità, sicurezza, riservato, classe generica, specifica; tutto a zero
  = nodo assente). Il primo byte col bit 0x80 acceso vuol dire «sempre in ascolto»: un
  modulo alimentato che zwave-js vede come «a batteria» ha lì la scheda sbagliata, e si
  corregge copiando nel backup quella di un nodo identico prima del restore.

**Errori a intermittenza su tutti gli apparecchi: l'orologio del convertitore**
(Redmine #1355). La porta si apre, quasi tutte le letture passano, ma nel log arrivano di
continuo `Last try 3 failed when executing request`, in numero uguale su tutti gli
slave. Se gli apparecchi sono diversi e gli errori uguali, il sospetto è ciò che hanno
in comune: il convertitore USB. Su un impianto un CH340 aveva l'orologio lento di circa
il 3%: a 9600 passavano 7 letture su 10, fra 9660 e 10130 tutte.

OpenHAB accetta solo le velocità standard, quindi si misura e si corregge dall'host, con
[scripts/modbus-velocita.py](../scripts/modbus-velocita.py). Copiarlo sulla centralina,
poi:

1. in OpenHAB (Main UI, Things) disabilitare tutti i bridge `modbus:serial` di quella
   porta: finché la misura gira, quegli apparecchi non si comandano;
2. misurare. Legge soltanto, con gli indirizzi e i registri che usa già l'impianto:
   ```bash
   sudo python3 modbus-velocita.py misura --slave 1,2,3,4 --registri 0:6
   ```
3. riabilitare i bridge;
4. se la misura dice che la velocità è sul bordo, installare il servizio col valore che
   ha trovato, e ricontare gli errori nel log:
   ```bash
   sudo python3 modbus-velocita.py installa --baud 9600 --corretta 9900
   sudo python3 modbus-velocita.py stato
   ```

Il servizio `arfea-modbus-velocita` guarda la porta ogni secondo e, quando OpenHAB la
riapre a 9600, rimette la velocità corretta. Non legge e non scrive dati. Se si ferma si
torna agli errori di prima, niente di peggio; con un convertitore di un altro modello non
fa niente. È un rimedio provvisorio: quello definitivo è **cambiare il convertitore**
(meglio con chip FTDI). Se il nuovo è ancora un CH340, prima si toglie il servizio
(`sudo python3 modbus-velocita.py togli`), se no sbaglierebbe la velocità di quello buono.
Il servizio sta sull'host: dopo una reinstallazione della centralina va rimesso.

### 10.4 Backup

- **Backup troppo grande** → verifica `exclude_paths` con la cartella `backups`.

### 10.5 Self-update

- Verifica che `update_url` sia raggiungibile: `curl -fsSL <URL> -o /dev/null`.
- Log: `docker compose logs arfea-controller | grep -i update`,
  `journalctl -t arfea-update -f` (build) e `journalctl -t arfea-guard` (guardiano,
  dal 1.8.16).
- Cause comuni: URL non raggiungibile, tarball malformato, spazio disco insufficiente.
- «Tarball OTA … gia' tentato 2 volte» nel log: il controller nuovo non è mai
  partito (build fallita o crash loop, e il guardiano è tornato a `:prev`). Si
  guarda `journalctl -t arfea-update -t arfea-guard`, si corregge e si pubblica un
  tarball nuovo (hash diverso), oppure si aggiorna a mano.

---

## 11. Struttura file e riferimenti

```
/opt/docker_store/arfea-controller/
├── docker-compose.yml     # SOLO il controller
├── Dockerfile             # Python 3.11-slim + dbus, curl, iproute2
├── requirements.txt       # FastAPI, uvicorn, docker, pyyaml, httpx, pydantic
├── docs/MANUALE.md        # questo manuale (deployato con il tarball)
├── config/
│   └── arfea.yml          # config principale (persistente, non toccata dall'OTA)
├── .arfea.yml.bak         # backup off-config (auto-restore, controller ≥1.4.0)
├── .update_hash           # hash ultimo OTA applicato (dal 1.8.16: a controller nuovo partito)
├── .update-pending.json   # OTA in corso: hash, versione, tentativi (1.8.16)
├── .update-prev/          # le cartelle della versione prima dell'ultimo OTA (1.8.16)
├── .guard-events          # cosa ha fatto il guardiano, finisce in /api/system/repairs
├── MANIFEST.sha256        # sha256 di ogni file del tarball (1.8.16)
├── scripts/update.sh      # aggiornamento del controller a mano (1.9.15)
├── scripts/arfea-controller-guard.sh  # guardiano: il controller lo installa in
│                                     # /usr/local/sbin con un timer ogni 5 minuti
├── scripts/pulizia-post-migrazione.sh # pulizia del disco: il controller la lancia
│                                     # sull'host a fine aggiornamento, dei software e suo
├── script/                # copia di scripts/, col nome che aveva fino alla 1.9.14
├── backups/               # archivi backup tar.gz
├── migrations/            # script di migrazione per versione
└── app/
    ├── main.py            # FastAPI + endpoint + sicurezza + self-update
    ├── models.py          # modelli Pydantic
    ├── config.py          # load YAML + dipendenze + ordine avvio
    ├── docker_manager.py  # lifecycle container Docker
    ├── backup.py          # backup/restore + WebDAV
    ├── ota_install.py     # installazione OTA che regge un'interruzione di corrente, guardiano
    └── static/index.html  # web UI
```

> **Fino al controller 1.9.14** la cartella si chiama `script/` e `scripts/` non c'è: su
> quelle centraline nei comandi di questo manuale si scrive `script/`. Dalla **1.9.15** ci
> sono tutte e due (Redmine #1330). Nel repo la cartella è `scripts/`, e `script` è un link.

**File nel repo:** documentazione in `docs/`, script in `scripts/`.

| File | Ruolo |
|---|---|
| [scripts/update.sh](../scripts/update.sh) | Aggiorna il controller, sulla centralina (§4.2) |
| [scripts/install.sh](../scripts/install.sh) | Installer autonomo del controller (host già preparato) |
| [scripts/migrate-to-controller.sh](../scripts/migrate-to-controller.sh) | Migra una centralina esistente (docker-compose o OpenHAB nativo) → controller |
| [scripts/build-update-tarball.sh](../scripts/build-update-tarball.sh) | Genera `arfea-controller.tar.xz` (con `MANIFEST.sha256`) e la sua firma `.minisig` |
| [scripts/ota-firma.sh](../scripts/ota-firma.sh) | Funzioni di firma e verifica minisign, incluse dagli script di build e da `publish-ota.sh` |
| [scripts/ripara-controller.sh](../scripts/ripara-controller.sh) | Diagnosi e ripristino del controller su una centralina, dal PC |
| [scripts/chiavetta-zwave.py](../scripts/chiavetta-zwave.py) | Controllo della chiavetta Z-Wave e heal notturno, sugli impianti col binding di OpenHAB, dal PC (§6.12) |
| [scripts/arfea-controller-guard.sh](../scripts/arfea-controller-guard.sh) | Guardiano del controller sull'host (rebuild del self-update, controllo ogni 5 minuti) |
| [ota/releases.json](../ota/releases.json) | Template manifest versioni certificate |
| [migrations/README.md](../migrations/README.md) | Contratto script di migrazione |
| [arfea-controller/config/arfea.yml](../arfea-controller/config/arfea.yml) | Config centrale (protetta dall'OTA) |
| [arfea-controller/app/release_manager.py](../arfea-controller/app/release_manager.py) | Logica check/apply versioni |
| [CLAUDE.md](../CLAUDE.md) | Istruzioni per l'assistente AI (struttura repo) |
