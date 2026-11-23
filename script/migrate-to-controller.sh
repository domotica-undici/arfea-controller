#!/bin/bash

###############################################################################
# migrate-to-controller.sh
#
# Migra una centralina esistente verso la struttura arfea-controller.
# Riconosce due tipi di installazione di partenza e agisce di conseguenza:
#
#   A) DOCKER  — vecchio stack docker-compose (docker-compose-arfea-2.yml):
#                openhab + servizi girano già in container.
#
#   B) NATIVE  — OpenHAB installato "nativo" sul sistema operativo (apt/deb),
#                senza Docker. Cartelle tipiche:
#                  - fino alla 2.5.x:  /etc/openhab2, /var/lib/openhab2,
#                                      /usr/share/openhab2/addons
#                  - dalla 3.x in poi: /etc/openhab,  /var/lib/openhab,
#                                      /usr/share/openhab/addons
#                Servizi systemd nativi tipici: openhab(2), habapp, mosquitto,
#                samba (smbd/nmbd), frontail.
#
# Sequenza (come richiesto):
#   1) Rileva se sul sistema c'è un OpenHAB attivo — via Docker (container)
#      oppure nativo (cartelle /etc/openhab(2) + unità systemd).
#   2) Migra all'ultima versione Docker con arfea-controller.
#
# Cosa fa (comune):
#   - Controlla che ci sia spazio su disco PRIMA di fermare qualunque cosa.
#   - Backup dei dati esistenti (le cartelle native NON vengono eliminate:
#     restano come backup).
#   - Estrae il tarball arfea-controller e configura arfea.yml, con update_url
#     e releases_url SEMPRE valorizzati (la centralina resta sotto OTA).
#   - Avvia il nuovo stack (controller + servizi rilevati).
#
# Cosa fa in più per il caso DOCKER:
#   - Conserva la versione di OpenHAB che girava (immagine del container, del
#     vecchio compose o, se il tag è mobile, quella scritta nell'userdata): la
#     migrazione cambia la struttura, non la versione. L'upgrade si fa dopo, con
#     la release certificata dalla Web UI, che prima fa il backup.
#
# Cosa fa in più per il caso NATIVE:
#   - Installa Docker se assente (può richiedere un reboot + ri-esecuzione).
#   - Copia conf/userdata/addons nativi in /opt/docker_store/openhab (owner 9001).
#   - Migra la config HABApp, abilita sul controller i servizi che erano nativi
#     (habapp, mosquitto, samba), rileva le porte seriali USB (zwave/modbus).
#   - A migrazione riuscita: systemctl stop + disable dei servizi nativi, così
#     al boot parte SOLO lo stack Docker (frontail viene solo fermato/disabilitato,
#     non serve più nelle nuove installazioni).
#
# Cosa NON tocca:
#   - I dati esistenti (vengono copiati/preservati, mai cancellati).
#   - Le cartelle native /etc/openhab(2), /var/lib/openhab(2): restano come backup.
#
# Uso:
#   sudo bash migrate-to-controller.sh
#   sudo bash migrate-to-controller.sh /path/old-compose.yml /path/tarball.tar.xz
#   sudo MIGRATE_MODE=native bash migrate-to-controller.sh   # forza la modalità
#
# Variabili:
#   MIGRATE_MODE=native|docker     forza il flusso
#   MIGRATE_SKIP_SPACE_CHECK=1     prosegue anche se la stima dello spazio non basta
#   MIGRATE_HOOK="comando"         gira con arfea.yml scritto, prima dell'avvio dei
#                                  servizi (preparaArfea-raspberry.sh)
#   ARFEA_UPDATE_URL=…             URL OTA del controller (default: cloud domoticaundici)
###############################################################################

set -e

# ── Parametri ──────────────────────────────────────────────────────────────
OLD_COMPOSE_PATH="${1:-}"
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
TARBALL_PATH="${2:-$SCRIPT_DIR/arfea-controller.tar.xz}"
FORCE_MODE="${MIGRATE_MODE:-}"        # "native" | "docker" per forzare
SKIP_SPACE_CHECK="${MIGRATE_SKIP_SPACE_CHECK:-}"
# update_url non resta mai vuoto: senza, la centralina non riceve più l'OTA e
# nessuno se ne accorge (Redmine #192).
ARFEA_UPDATE_URL="${ARFEA_UPDATE_URL:-https://cloud.domoticaundici.it/ota/arfea-controller.tar.xz}"

OH_UID=9001
OH_GID=9001
DATA_PATH="/opt/docker_store"
DEST="$DATA_PATH/openhab"             # target dei dati OpenHAB nel mondo Docker

timestamp() { date +"%F_%T_%Z"; }
log()  { echo "$(timestamp) $*"; }
warn() { echo "$(timestamp) ATTENZIONE: $*" >&2; }
die()  { echo "ERRORE: $*" >&2; exit 1; }

# Domanda s/n con un default. Con la variabile d'ambiente (si/no) non chiede.
# Se l'input finisce vale il default: preparaArfea-raspberry.sh passa una sola
# risposta (printf 's\n' |), e un read a vuoto sotto set -e chiuderebbe la
# migrazione a meta' (Redmine #779).
ask_yn() {  # ask_yn <variabile> <s|n> <domanda>
  local var=$1 def=$2 q=$3 v ans=""
  v=${!var:-}
  case "$v" in si|s|yes|y|1) return 0 ;; no|n|0) return 1 ;; esac
  read -r -p "$q ($([[ $def == s ]] && echo S/n || echo s/N)): " ans || { ans=""; echo; }
  [[ -n "$ans" ]] || ans=$def
  [[ "$ans" =~ ^[SsYy] ]]
}

# ── Pre-check comuni ────────────────────────────────────────────────────────
[[ $EUID -eq 0 ]] || die "esegui come root (sudo)"

# Strumenti che servono DOPO lo stop dei servizi (estrazione del tarball, API key,
# lettura del compose): se ne manca uno la centralina resta ferma a meta'. Su un
# impianto mancava xz, e l'estrazione sarebbe fallita coi container gia' fermi
# (Redmine #260). Si installano qui, prima di toccare qualunque cosa.
ensure_prerequisites() {
  local pkgs=()
  command -v xz      &>/dev/null || pkgs+=(xz-utils)
  command -v curl    &>/dev/null || pkgs+=(curl)
  command -v openssl &>/dev/null || pkgs+=(openssl)
  python3 -c "import yaml" &>/dev/null || pkgs+=(python3-yaml)
  [[ ${#pkgs[@]} -eq 0 ]] && return 0
  log "Installazione dei prerequisiti mancanti: ${pkgs[*]}"
  { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}"; } >/dev/null 2>&1 \
    || die "non riesco a installare ${pkgs[*]}: installali a mano e rilancia (nessun servizio è stato toccato)"
}
ensure_prerequisites

# Tarball: se manca ma c'è build-update-tarball.sh accanto, generalo al volo.
if [[ ! -f "$TARBALL_PATH" ]]; then
  if [[ -x "$SCRIPT_DIR/build-update-tarball.sh" ]]; then
    log "Tarball non presente: lo genero con build-update-tarball.sh ..."
    _tmpbuild=$(mktemp -d)
    "$SCRIPT_DIR/build-update-tarball.sh" "$_tmpbuild" >/dev/null
    TARBALL_PATH="$_tmpbuild/arfea-controller.tar.xz"
  fi
fi
[[ -f "$TARBALL_PATH" ]] || die "tarball non trovato in $TARBALL_PATH (passalo come 2° argomento)"

# ═════════════════════════════════════════════════════════════════════════════
# HELPER YAML (condivisi)
# ═════════════════════════════════════════════════════════════════════════════

# Abilita un servizio (enabled: false -> true) nel blocco del servizio dato.
enable_service() {
  awk -v svc="  ${1}:" '$0==svc{i=1} i&&/enabled:/{sub(/false/,"true");i=0} {print}' \
    "$2" > "$2.t" && mv "$2.t" "$2"
}

# Riscrive integralmente la lista "devices:" del SOLO servizio openhab.
#   $1 = file yml
#   $2 = lista device separati da newline ("src:tgt" ciascuno); vuota = rimuove
#        del tutto le voci device (il container parte senza seriali).
set_openhab_devices() {
  local f="$1" devlist="$2" has=0
  [[ -n "${devlist//[$'\n\r\t ']/}" ]] && has=1
  # Il template non ha piu' "devices:" nel blocco openhab (le porte si aggiungono
  # dalla Web UI): senza la chiave l'awk qui sotto non trovava dove scrivere e le
  # seriali rilevate sparivano in silenzio (Redmine #265). Si inserisce allora
  # il blocco subito dopo "network_mode: host".
  if [[ "$has" == 1 ]] && ! awk '/^  openhab:[[:space:]]*$/{f=1;next} f&&/^  [A-Za-z0-9_-]+:[[:space:]]*$/{f=0} f&&/^    devices:[[:space:]]*$/{found=1} END{exit !found}' "$f"; then
    awk -v devlist="$devlist" '
      BEGIN { n = split(devlist, D, "\n") }
      /^  openhab:[[:space:]]*$/ { inoh = 1 }
      inoh && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ && $0 !~ /^  openhab:/ { inoh = 0 }
      { print }
      inoh && !done && /^    network_mode:[[:space:]]*host/ {
        print "    devices:"
        for (i = 1; i <= n; i++) if (D[i] != "") print "      - \"" D[i] "\""
        done = 1
      }
    ' "$f" > "$f.t" && mv "$f.t" "$f"
    return 0
  fi
  awk -v devlist="$devlist" -v has="$has" '
    BEGIN { n = split(devlist, D, "\n") }
    /^  openhab:[[:space:]]*$/ { inoh = 1 }
    inoh && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ && $0 !~ /^  openhab:/ { inoh = 0 }
    {
      if (inoh && $0 ~ /^    devices:[[:space:]]*$/) {
        skip = 1
        if (has == "1") {
          print "    devices:"
          for (i = 1; i <= n; i++) if (D[i] != "") print "      - \"" D[i] "\""
        }
        next
      }
      if (skip == 1 && $0 ~ /^      -[[:space:]]/) { next }   # scarta vecchie voci
      if (skip == 1) skip = 0                                 # fine lista device
      print
    }
  ' "$f" > "$f.t" && mv "$f.t" "$f"
}

# Imposta il valore di -Dgnu.io.rxtx.SerialPorts nel EXTRA_JAVA_OPTS di openhab.
set_rxtx_ports() {
  local f="$1" ports="$2"
  if grep -q -- '-Dgnu\.io\.rxtx\.SerialPorts=' "$f"; then
    sed -i -E "s#-Dgnu\.io\.rxtx\.SerialPorts=[^\" ]*#-Dgnu.io.rxtx.SerialPorts=${ports}#" "$f"
  elif [[ -n "$ports" ]]; then
    # Il template non la ha piu': si aggiunge in coda a EXTRA_JAVA_OPTS del solo
    # blocco openhab (Redmine #265).
    awk -v ports="$ports" '
      /^  openhab:[[:space:]]*$/ { inoh = 1 }
      inoh && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ && $0 !~ /^  openhab:/ { inoh = 0 }
      inoh && !done && /^      EXTRA_JAVA_OPTS: "/ { sub(/"[[:space:]]*$/, " -Dgnu.io.rxtx.SerialPorts=" ports "\""); done = 1 }
      { print }
    ' "$f" > "$f.t" && mv "$f.t" "$f"
  fi
}

# Imposta il GID di dialout (group_add) del container openhab, se diverso da 20.
set_dialout_gid() {
  local f="$1" gid="$2"
  [[ "$gid" =~ ^[0-9]+$ && "$gid" != "20" ]] || return 0
  sed -i -E "s#^(      - \")20(\")#\1${gid}\2#" "$f"
}

# API key + canali OTA (comune ai due flussi).
configure_yml_base() {
  local YML="$1"
  ARFEA_API_KEY=$(openssl rand -hex 16)
  sed -i "s|CAMBIARE-CON-CHIAVE-UNICA|${ARFEA_API_KEY}|" "$YML"
  # update_url SEMPRE valorizzato (Redmine #192). Prima qui si svuotava, per non
  # auto-aggiornare il controller al primo avvio: la centralina migrata restava
  # fuori dall'OTA per sempre. Se il controller pubblicato è più nuovo del
  # tarball usato qui, al primo avvio si aggiorna da solo: è voluto.
  sed -i "s|^  update_url:.*|  update_url: \"${ARFEA_UPDATE_URL}\"|" "$YML"
  sed -i "s|^  releases_url:.*|  releases_url: \"${ARFEA_UPDATE_URL%/*}/releases.json\"|" "$YML"
  grep -qE '^  update_url: "https?://' "$YML" || die "update_url non impostato in $YML"
  # Mosquitto resta raggiungibile dalla LAN, com'era prima della migrazione: ci
  # possono essere dispositivi MQTT in LAN (Redmine #769). Il template delle
  # installazioni nuove lo chiude; con un template piu' vecchio non c'e' niente da fare.
  awk '/^  mosquitto:[[:space:]]*$/ { m = 1; print; next }
       m && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { m = 0 }
       m && /^    lan_access:[[:space:]]*false/ { sub(/false/, "true") }
       { print }' "$YML" > "$YML.t" && mv "$YML.t" "$YML"
}

# Scrive l'immagine di UN servizio (la prima riga image: del suo blocco). Non
# dipende dal tag del template, che cambia a ogni release. Ritorna 0 solo se la
# riga risulta scritta.
set_service_image() {
  local f="$1" svc="$2" img="$3"
  awk -v img="$img" -v svc="$svc" '
    $0 ~ "^  " svc ":[[:space:]]*$" { insvc = 1; print; next }
    insvc && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { insvc = 0 }
    insvc && !done && /^    image:/ { print "    image: \"" img "\""; done = 1; next }
    { print }
  ' "$f" > "$f.t" && mv "$f.t" "$f"
  grep -qF "    image: \"$img\"" "$f"
}
set_openhab_image() { set_service_image "$1" openhab "$2"; }

# Immagine di un servizio nel template (o in un arfea.yml): "" se non c'e'.
template_image_of() {
  awk -v s="$2" '$0 ~ "^  "s":[[:space:]]*$" {f=1; next}
                 f && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {f=0}
                 f && /^    image:/ {gsub(/^    image:[[:space:]]*|"/, ""); print; exit}' "$1"
}

# Lato host di un mapping "host:container[:perm]" scritto per /dev/serial/by-id,
# se il tty ne ha uno: col nome del kernel un riavvio puo' scambiare due
# adattatori (Modbus e Z-Wave fermi un mese su un impianto, Redmine #243). Il
# percorso nel container resta quello che le config usano.
stable_dev_map() {
  local m="$1" host rest link
  host="${m%%:*}"; rest="${m#*:}"
  if [[ "$host" =~ ^/dev/tty(USB|ACM)[0-9]+$ && -d /dev/serial/by-id ]]; then
    for link in /dev/serial/by-id/*; do
      if [[ "$(readlink -f "$link")" == "$host" ]]; then echo "$link:$rest"; return 0; fi
    done
  fi
  echo "$m"
}

# Versione di OpenHAB scritta nell'userdata (quella con cui i dati sono allineati).
openhab_userdata_version() {
  local vp="$DEST/userdata/etc/version.properties"
  [[ -f "$vp" ]] || return 0
  awk -F: '/openhab-distro/ { gsub(/[[:space:]]/, "", $2); print $2; exit }' "$vp"
}

# ── Spazio libero, prima di toccare qualunque cosa (Redmine #191) ───────────
# Stima per eccesso di cosa scrive la migrazione: il backup di /opt/docker_store
# (tar.gz in /opt: nel caso peggiore non comprime), nel caso nativo la copia di
# conf/userdata/addons, il pacchetto addon di OpenHAB (~600 MB scaricati che
# Karaf estrae in ~1,2 GB) e le immagini Docker. Su una eMMC da 16 GB quasi
# piena la migrazione si fermerebbe a metà, coi servizi vecchi già fermi.
KAR_MB=1800
MARGIN_MB=500
mb_of()           { du -sm "$@" 2>/dev/null | awk '{ s += $1 } END { print s + 0 }'; }
existing_parent() { local d="$1"; while [[ ! -e "$d" ]]; do d=$(dirname "$d"); done; echo "$d"; }
free_mb_of()      { df -Pm "$1" | awk 'NR == 2 { print $4 }'; }
mount_of()        { df -P "$1" | awk 'NR == 2 { print $6 }'; }

# Immagini che la migrazione scarica: stima per servizio (arm64, estratte e
# compresse durante il pull), zero per quelle gia' presenti. Conviene scaricarle
# prima, per accorciare il fermo: contarle comunque fermava la migrazione su una
# eMMC con lo spazio giusto (4,0 GB liberi contro 4,4 stimati, Redmine #276).
declare -A IMAGE_MB=([openhab]=900 [habapp]=400 [zwave-js-ui]=400 [zigbee2mqtt]=300
                     [node-red]=300 [mosquitto]=20 [samba]=100)
CONTROLLER_BASE_IMAGE="python:3.11-slim"
images_mb_for() {
  local tpl svc img mb=0
  tpl=$(tar -xJOf "$TARBALL_PATH" arfea-controller/config/arfea.yml 2>/dev/null || true)
  for svc in "$@"; do
    img=$(awk -v s="$svc" '$0 ~ "^  "s":[[:space:]]*$" {f=1; next}
                           f && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ {f=0}
                           f && /^    image:/ {gsub(/^    image:[[:space:]]*|"/, ""); print; exit}' <<<"$tpl")
    # niente immagine nel template: non e' un servizio del controller (docker-socket-proxy)
    [[ -n "$img" ]] || continue
    if docker image inspect "$img" &>/dev/null; then continue; fi
    mb=$((mb + ${IMAGE_MB[$svc]:-300}))
  done
  # controller: base python + i suoi strati
  if docker image inspect "$CONTROLLER_BASE_IMAGE" &>/dev/null; then mb=$((mb + 100)); else mb=$((mb + 230)); fi
  echo "$mb"
}

check_disk_space() {
  local mode="$1" backup_mb=0 native_mb=0 images_mb=1024
  [[ -d "$DATA_PATH" ]] && backup_mb=$(mb_of "$DATA_PATH")
  if [[ "$mode" == native ]]; then
    native_mb=$(du -sm --exclude=cache --exclude=tmp --exclude=logs --exclude='openhab-addons-*.kar' \
                  "$CONF" "$USERDATA" "$ADDONS" 2>/dev/null \
                | awk '{ s += $1 } END { print s + 0 }')
    images_mb=$(images_mb_for openhab "${ENABLE_CTRL[@]}")   # anche OpenHAB e i servizi
  elif [[ -n "${DOCKER_IMG_SVCS+x}" ]]; then
    # shellcheck disable=SC2086
    images_mb=$(images_mb_for $DOCKER_IMG_SVCS)
  fi
  local opt_dir docker_dir
  opt_dir=$(existing_parent "$DATA_PATH")
  docker_dir=$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)
  docker_dir=$(existing_parent "$docker_dir")
  local opt_need=$((backup_mb + native_mb + KAR_MB + MARGIN_MB)) ok=true

  echo "Spazio su disco (stima per eccesso):"
  echo "  backup di $DATA_PATH:    ${backup_mb} MB"
  [[ "$mode" == native ]] && echo "  dati OpenHAB nativi:      ${native_mb} MB"
  echo "  pacchetto addon OpenHAB:  ${KAR_MB} MB"
  echo "  immagini Docker:          ${images_mb} MB"
  echo "  margine:                  ${MARGIN_MB} MB"
  if [[ "$(mount_of "$opt_dir")" == "$(mount_of "$docker_dir")" ]]; then
    local need=$((opt_need + images_mb)) free
    free=$(free_mb_of "$opt_dir")
    echo "  servono ${need} MB su $(mount_of "$opt_dir"), liberi ${free} MB"
    (( free >= need )) || ok=false
  else
    local f1 f2
    f1=$(free_mb_of "$opt_dir"); f2=$(free_mb_of "$docker_dir")
    echo "  servono ${opt_need} MB su $(mount_of "$opt_dir") (liberi ${f1}) e ${images_mb} MB su $(mount_of "$docker_dir") (liberi ${f2})"
    (( f1 >= opt_need && f2 >= images_mb )) || ok=false
  fi
  echo ""
  if ! $ok; then
    if [[ -n "$SKIP_SPACE_CHECK" ]]; then
      warn "spazio insufficiente secondo la stima: proseguo perché MIGRATE_SKIP_SPACE_CHECK è impostato."
    else
      die "spazio insufficiente, nessun servizio è stato toccato. Libera spazio (docker image prune -a, log e backup vecchi in /opt) oppure, se la stima è troppo prudente, rilancia con MIGRATE_SKIP_SPACE_CHECK=1"
    fi
  fi
}

# Attende che il container openhab sia in esecuzione (max ~2 min).
wait_openhab_running() {
  log "Attendo che openhab parta..."
  local tries=0
  while [[ "$(docker inspect -f '{{.State.Running}}' openhab 2>/dev/null)" != "true" ]]; do
    tries=$((tries + 1))
    if [[ $tries -ge 60 ]]; then
      warn "openhab non partito dopo 2 minuti."
      break
    fi
    sleep 2
  done
}

# Importa i widget + pagine ARFEA (sitemap inclusa: il file .sitemap è già
# copiato da deploy_arfea_skeleton in conf/sitemaps). Delega al controller, che
# conia il token admin dalla console Karaf e fa le PUT REST. Non bloccante: il
# controller comunque reimporta i widget nuovi al proprio avvio.
# Header con la chiave del controller per curl -K (fuori dalla riga di comando,
# che si vede con ps). Dal 1.9.0 il controller la vuole anche da localhost e la
# genera al primo avvio se in arfea.yml c'e' il segnaposto (Redmine #765): si
# rilegge a ogni chiamata. Un controller piu' vecchio ignora l'header.
ctrl_auth() {
  local k
  k=$(sed -n 's/^[[:space:]]*api_key:[[:space:]]*//p' "$DATA_PATH/arfea-controller/config/arfea.yml" 2>/dev/null \
      | head -n1 | sed -e 's/[[:space:]]#.*$//' -e "s/^[\"']//" -e "s/[\"'][[:space:]]*\$//" -e 's/[[:space:]]*$//') || k=""
  printf 'header = "X-API-Key: %s"\n' "$k"
}

import_arfea_ui() {
  log "Import widget/pagine ARFEA nella UI di OpenHAB..."
  local tries=0
  while ! curl -fsS --max-time 3 http://localhost:8888/api/health >/dev/null 2>&1; do
    tries=$((tries + 1)); [[ $tries -ge 30 ]] && break; sleep 2
  done
  if curl -fsS --max-time 3 http://localhost:8888/api/health >/dev/null 2>&1; then
    ( curl -K <(ctrl_auth) -s --max-time 240 -X POST http://localhost:8888/api/system/import-ui >/dev/null 2>&1 || true ) &
    log "  import widget/pagine avviato (il controller usa il token Karaf)"
  else
    warn "  controller non raggiungibile su :8888: i widget verranno importati al suo avvio, o con import-ui-components.sh"
  fi
}

# docker compose + buildx (la build del controller li vuole entrambi su ARM),
# garantiti PRIMA di fermare qualunque servizio (Redmine #232). Il docker.io di
# Ubuntu non porta né l'uno né l'altro, e i pacchetti docker-*-plugin esistono
# solo nel repo Docker: prima la build falliva all'avvio del nuovo stack, con i
# servizi vecchi già fermi. Con docker.io si usano i pacchetti Ubuntu
# (docker-compose-v2, docker-buildx) e si aggiorna docker.io insieme: il daemon
# riparte e con lui i container già presenti.
ensure_compose_buildx() {
  if docker compose version &>/dev/null && docker buildx version &>/dev/null; then
    return 0
  fi
  log "Installazione di docker compose e buildx..."
  apt-get update -qq || true
  # Non interattivo: aggiornando docker.io il postinst chiede «Automatically
  # restart Docker daemon?» sul terminale che apt apre per dpkg, non sullo stdin
  # dello script. Lanciato in un'unita' systemd nessuno risponde e resta fermo li'
  # per sempre, col lock di apt (Redmine #315). Il demone lo riavvia lo script qui sotto.
  if dpkg -s docker.io &>/dev/null; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker.io docker-compose-v2 docker-buildx </dev/null || true
  else
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker-compose-plugin docker-buildx-plugin </dev/null || true
  fi
  # Il docker.io di Ubuntu, senza terminale, NON riavvia il demone: resta quello
  # vecchio (API 1.41) e il client nuovo non ci parla piu' ("client version is
  # too new"). Lo script si sarebbe fermato a meta' (Redmine #278).
  if ! docker info &>/dev/null; then
    log "Riavvio del demone Docker (aggiornato col pacchetto): i container ripartono da soli"
    systemctl daemon-reload || true
    systemctl restart docker || true
  fi
  local tries=0
  until docker info &>/dev/null || (( ++tries >= 30 )); do sleep 2; done
  docker info &>/dev/null \
    || die "il demone Docker non risponde dopo l'aggiornamento: nessun servizio è stato toccato."
  docker compose version &>/dev/null \
    || die "docker compose non disponibile: nessun servizio è stato toccato. Installalo e rilancia."
  docker buildx version &>/dev/null \
    || die "docker buildx non disponibile: nessun servizio è stato toccato. Installalo e rilancia."
}

# ═════════════════════════════════════════════════════════════════════════════
# RILEVAMENTO SISTEMA
# ═════════════════════════════════════════════════════════════════════════════

# Docker deve saper avviare un container PRIMA che si fermi qualunque cosa
# (Redmine #290). Su un kernel 4.9 (ODROID-C4 con Ubuntu 22.04) coi cgroup v2
# runc fallisce su ogni container (bpf_prog_query(BPF_CGROUP_DEVICE): il
# controllo dei device via eBPF c'e' dal 4.15): la build del controller e' morta
# coi servizi nativi gia' fermi. Le altre centraline funzionano coi cgroup v1
# (systemd.unified_cgroup_hierarchy=0 negli argomenti di boot): lo si aggiunge e
# si chiede di riavviare e rilanciare, come per l'installazione di Docker.
ensure_docker_runs() {
  local img="python:3.11-slim" err kver
  docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null 2>&1 || true
  if docker run --rm --network none "$img" true >/dev/null 2>&1; then
    log "Docker avvia i container: ok"
    return 0
  fi
  err=$(docker run --rm --network none "$img" true 2>&1 | tail -2 || true)
  kver=$(uname -r | awk -F. '{printf "%d%03d", $1, $2}')
  if [[ "$(stat -fc %T /sys/fs/cgroup/ 2>/dev/null)" == cgroup2fs && "$kver" -lt 4015 ]]; then
    local arg="systemd.unified_cgroup_hierarchy=0" f
    if [[ -f /media/boot/boot.ini ]] && grep -q '^setenv bootargs' /media/boot/boot.ini; then
      f=/media/boot/boot.ini
      if ! grep -q "$arg" "$f"; then
        cp -p "$f" "/root/boot.ini.prima-cgroup-$(date +%Y%m%d_%H%M%S)"
        local last; last=$(grep -n '^setenv bootargs' "$f" | tail -1 | cut -d: -f1)
        sed -i "${last}a setenv bootargs \"\${bootargs} $arg\"" "$f"
      fi
    elif [[ -f /boot/armbianEnv.txt ]]; then
      f=/boot/armbianEnv.txt
      if ! grep -q "$arg" "$f"; then
        cp -p "$f" "/root/armbianEnv.txt.prima-cgroup-$(date +%Y%m%d_%H%M%S)"
        if grep -q '^extraargs=' "$f"; then sed -i "s/^extraargs=\(.*\)/extraargs=\1 $arg/" "$f"
        else echo "extraargs=$arg" >> "$f"; fi
      fi
    else
      die "Docker non avvia i container (kernel $(uname -r) coi cgroup v2): aggiungi $arg agli argomenti di boot, riavvia e rilancia. Nessun servizio e' stato toccato."
    fi
    warn "Docker non avvia i container: kernel $(uname -r) coi cgroup v2."
    echo "  Aggiunto $arg in $f (copia accanto in /root). RIAVVIA la centralina e rilancia:"
    echo "      sudo bash $0"
    echo "  Nessun servizio e' stato toccato."
    exit 2
  fi
  die "Docker non avvia i container ($err): nessun servizio e' stato toccato."
}

# UFW acceso ma con le regole IPv6 a meta' (Redmine #300). Con iptables-nft sul
# kernel 4.9 il modulo ip6_tables non si carica da solo, il match icmp6 manca e
# before6.rules si ferma a meta': ufw.service fallisce a ogni avvio lasciando
# INPUT in DROP senza l'accept su lo. ::1 non risponde, e chi risolve localhost
# prima in IPv6 (Python, Node) aspetta 20-30 s a ogni chiamata. Il modulo si
# carica in un drop-in di ufw.service (DefaultDependencies=no: puo' partire prima
# di systemd-modules-load). "ufw reload" qui non serve: se fallisce mette
# ENABLED=no, e con le catene gia' presenti ricarica solo le regole utente.
ensure_ufw_loopback() {
  command -v ufw >/dev/null 2>&1 || return 0
  grep -qi '^ENABLED=yes' /etc/ufw/ufw.conf 2>/dev/null || return 0
  ip6tables -S ufw6-before-input >/dev/null 2>&1 || return 0   # IPV6=no: niente catene
  if ip6tables -S ufw6-before-input | grep -q -- '-i lo -j ACCEPT'; then return 0; fi
  warn "UFW non ha caricato le regole IPv6 (::1 bloccato): carico ip6_tables e ricarico"
  modprobe ip6_tables 2>/dev/null || true
  mkdir -p /etc/systemd/system/ufw.service.d
  cat > /etc/systemd/system/ufw.service.d/arfea-ip6tables.conf <<'EOF'
# ARFEA (Redmine #300): con iptables-nft sul kernel 4.9 senza ip6_tables le
# regole IPv6 di ufw non si caricano e ::1 resta bloccato
[Service]
ExecStartPre=-/sbin/modprobe ip6_tables
EOF
  systemctl daemon-reload
  /lib/ufw/ufw-init force-reload >/dev/null 2>&1 || true
  if ip6tables -S ufw6-before-input 2>/dev/null | grep -q -- '-i lo -j ACCEPT'; then
    log "UFW: regole IPv6 caricate, ::1 raggiungibile"
  else
    warn "UFW: regole IPv6 ancora non caricate (vedi journalctl -u ufw): localhost puo' essere lento"
  fi
}

svc_present() { systemctl list-unit-files --no-legend "${1}.service" 2>/dev/null | grep -q .; }
svc_active()  { systemctl is-active --quiet "$1" 2>/dev/null; }

# Layout OpenHAB nativo: popola CONF/USERDATA/ADDONS/OH_SUFFIX/NAT_OPENHAB_UNIT.
NATIVE_OH=false
CONF=""; USERDATA=""; ADDONS=""; OH_SUFFIX=""; NAT_OPENHAB_UNIT=""; OH_VERSION=""
detect_native_layout() {
  # Decide il pacchetto installato: dopo un upgrade da 2.5 /etc/openhab2 resta
  # (pacchetto openhab2 in stato rc) accanto a /etc/openhab, e la cartella
  # vecchia vinceva: su un impianto col 5.0.3 lo script vedeva un 2.5.12 e
  # avrebbe copiato la config di cinque anni prima (Redmine #342).
  local inst=""
  if dpkg-query -W -f '${Status}' openhab 2>/dev/null | grep -q "ok installed"; then inst="openhab"
  elif dpkg-query -W -f '${Status}' openhab2 2>/dev/null | grep -q "ok installed"; then inst="openhab2"
  fi
  if [[ -d /etc/openhab && ( "$inst" == openhab || ! -d /etc/openhab2 ) ]]; then
    OH_SUFFIX="";  CONF="/etc/openhab";  USERDATA="/var/lib/openhab";  ADDONS="/usr/share/openhab/addons"
  elif [[ -d /etc/openhab2 ]]; then
    OH_SUFFIX="2"; CONF="/etc/openhab2"; USERDATA="/var/lib/openhab2"; ADDONS="/usr/share/openhab2/addons"
  fi
  # Unità systemd (conferma ulteriore anche se le cartelle sono state spostate)
  if [[ "$OH_SUFFIX" == 2 ]] && svc_present openhab2; then NAT_OPENHAB_UNIT="openhab2"
  elif svc_present openhab;  then NAT_OPENHAB_UNIT="openhab"
  elif svc_present openhab2; then NAT_OPENHAB_UNIT="openhab2"; [[ -z "$CONF" ]] && OH_SUFFIX="2"
  fi
  if [[ -n "$CONF" || -n "$NAT_OPENHAB_UNIT" ]]; then
    NATIVE_OH=true
    [[ -z "$CONF"     ]] && CONF="/etc/openhab${OH_SUFFIX}"
    [[ -z "$USERDATA" ]] && USERDATA="/var/lib/openhab${OH_SUFFIX}"
    [[ -z "$ADDONS"   ]] && ADDONS="/usr/share/openhab${OH_SUFFIX}/addons"
    OH_VERSION="$(dpkg-query -f '${Version}' -W "openhab${OH_SUFFIX}" 2>/dev/null || true)"
  fi
}

# Servizi companion nativi da migrare/fermare/disabilitare.
#   STOP_UNITS  : unità systemd da fermare (early) e disabilitare (a fine ok)
#   KILL_PROCS  : pattern di processi da fermare quando NON c'è unità systemd
#   ENABLE_CTRL : servizi da abilitare in arfea.yml
STOP_UNITS=(); KILL_PROCS=(); ENABLE_CTRL=()
NAT_HABAPP=false; NAT_MOSQUITTO=false; NAT_SAMBA=false; NAT_FRONTAIL=false; NAT_NODERED=false
NAT_HABAPP_UNIT=""
NODERED_NATIVE_VER=""   # versione del Node-RED nativo (l'immagine del controller resta a quella)
NAT_OFF=()   # servizi nativi installati ma spenti: dati copiati, NON accesi sul controller
# Un servizio nativo si accende sul controller solo se sul nativo girava o partiva
# al boot. Installato ma spento vuol dire che qualcuno l'ha fermato: su un impianto
# HABApp era disattivato da un anno, con regole di controllo accessi, e riaccenderlo
# di colpo avrebbe rimesso in funzione automatismi voluti spenti (Redmine #272).
svc_wanted() { svc_active "$1" || systemctl is-enabled --quiet "$1" 2>/dev/null; }
detect_native_services() {
  # OpenHAB core: sempre presente in modalità native
  [[ -n "$NAT_OPENHAB_UNIT" ]] && STOP_UNITS+=("$NAT_OPENHAB_UNIT")

  # HABApp -> abilitato sul controller
  if svc_present habapp; then
    NAT_HABAPP=true; NAT_HABAPP_UNIT="habapp"; STOP_UNITS+=("habapp")
    local hcfg; hcfg=$(detect_habapp_config)
    # Unita' abilitata ma senza config ne' regole (un HABApp nativo rotto,
    # ModuleNotFoundError in loop): sul controller sarebbero 1,2 GB per niente (#339).
    if svc_wanted habapp && [[ -f "$hcfg/config.yml" || -d "$hcfg/rules" ]]; then
      ENABLE_CTRL+=("habapp")
    else
      NAT_OFF+=("habapp")
    fi
  elif pgrep -f 'HABApp' >/dev/null 2>&1; then
    NAT_HABAPP=true; KILL_PROCS+=("HABApp"); ENABLE_CTRL+=("habapp")
  fi

  # Mosquitto -> abilitato sul controller
  if svc_present mosquitto; then
    NAT_MOSQUITTO=true; STOP_UNITS+=("mosquitto")
    if svc_wanted mosquitto; then ENABLE_CTRL+=("mosquitto"); else NAT_OFF+=("mosquitto"); fi
  fi

  # Samba (smbd/nmbd o unità "samba"): si ferma e basta. Sul controller non c'e'
  # piu' (dal 1.9.4, Redmine #763): condivideva openhab/conf in scrittura.
  local sfound=false swanted=false
  for u in smbd nmbd samba smb; do
    if svc_present "$u"; then
      STOP_UNITS+=("$u"); sfound=true
      svc_wanted "$u" && swanted=true
    fi
  done
  if $sfound; then
    NAT_SAMBA=true
    NAT_OFF+=("samba")
  fi

  # Node-RED (nodered.service) -> container del controller, alla stessa versione
  # (Redmine #283: il ponte fra OpenHAB e Undici gira su Node-RED)
  if svc_present nodered; then
    NAT_NODERED=true; STOP_UNITS+=("nodered")
    if svc_wanted nodered; then ENABLE_CTRL+=("node-red"); else NAT_OFF+=("node-red"); fi
  fi

  # Frontail -> solo stop/disable (non più necessario, nessun servizio controller)
  if svc_present frontail; then
    NAT_FRONTAIL=true; STOP_UNITS+=("frontail")
  elif pgrep -f 'frontail' >/dev/null 2>&1; then
    NAT_FRONTAIL=true; KILL_PROCS+=("frontail")
  fi
}

# ── Rilevamento porte seriali usate dall'OpenHAB nativo ─────────────────────
# Union di: EXTRA_JAVA_OPTS (rxtx), riferimenti /dev/tty* e /dev/serial/by-id
# in conf + jsondb, e device fisicamente presenti (ttyUSB*/ttyACM*).
SERIAL_DEVICES=()   # path così come referenziati (usati per il mapping 1:1)

# Container già in esecuzione accanto all'OpenHAB nativo (es. un zwavejs2mqtt
# messo a mano): restano fuori dal controller e si tengono i loro device. Una
# seriale già aperta da un container non va mappata anche in openhab (Redmine #234).
FOREIGN_CONTAINERS=()      # "nome (immagine)"
declare -A FOREIGN_DEVICES=()   # path reale sull'host -> nome del container
# Container "compagni" dell'OpenHAB nativo: un compose messo accanto con HABApp,
# zwave-js-ui, ... che hanno il nome di un servizio del controller. Sono loro a
# fare il lavoro (su un impianto la termoregolazione girava nel container HABApp,
# con l'unita' nativa spenta): il controller li prende in carico con i loro dati
# e le loro seriali, e il loro compose va chiuso prima di avviarlo, perche' stesso
# nome di container e spesso stessa subnet della rete "domotica" (Redmine #273).
COMPANION_MANAGED="habapp zwave-js-ui zigbee2mqtt node-red mosquitto"
COMPANION_NAMES=()                 # servizi del controller che sostituiscono un container
COMPANION_COMPOSE=()               # compose dei container compagni
declare -A COMPANION_DEV=()        # servizio -> "host:container" della prima seriale
declare -A COMPANION_MOUNT=()      # "servizio|path nel container" -> path sull'host
COMPANION_HABAPP_CFG=""            # cartella della config HABApp montata nel container
OLD_DOCKER_SUBNETS=()              # subnet delle reti dei vecchi compose (IP da non tenere)
DOCKER_BRIDGE_SUBNET=""            # subnet della bridge di default (172.17.0.0/16)
OLD_OH_IP=""                       # IP del vecchio container openhab (se non in rete host)
NODERED_WAS_HOST=""                # 1 se il vecchio Node-RED stava sulla rete dell'host (o era nativo)
detect_foreign_containers() {
  command -v docker &>/dev/null && docker info &>/dev/null || return 0
  local name img dev cf m
  while IFS=' ' read -r name img; do
    [[ -z "$name" ]] && continue
    while IFS= read -r dev; do
      [[ -z "$dev" ]] && continue
      FOREIGN_DEVICES[$(readlink -f "$dev" 2>/dev/null || echo "$dev")]="$name"
    done < <(docker inspect -f '{{range .HostConfig.Devices}}{{println .PathOnHost}}{{end}}' "$name" 2>/dev/null || true)
    if [[ " $COMPANION_MANAGED " != *" $name "* ]]; then
      # Portainer non resta: lo toglie remove_portainer (Redmine #278)
      [[ "$img" =~ ^(cr\.portainer\.io/)?portainer/ ]] || FOREIGN_CONTAINERS+=("$name ($img)")
      continue
    fi
    COMPANION_NAMES+=("$name")
    cf=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$name" 2>/dev/null || true)
    if [[ -n "$cf" && " ${COMPANION_COMPOSE[*]} " != *" $cf "* ]]; then COMPANION_COMPOSE+=("$cf"); fi
    COMPANION_DEV[$name]=$(docker inspect -f '{{range .HostConfig.Devices}}{{.PathOnHost}}:{{.PathInContainer}}{{println}}{{end}}' "$name" 2>/dev/null | grep -m1 . || true)
    while IFS='|' read -r m dev; do
      if [[ -n "$m" ]]; then COMPANION_MOUNT["$name|$dev"]="$m"; fi
    done < <(docker inspect -f '{{range .Mounts}}{{.Source}}|{{.Destination}}{{println}}{{end}}' "$name" 2>/dev/null || true)
    if [[ "$name" == habapp ]]; then COMPANION_HABAPP_CFG="${COMPANION_MOUNT[habapp|/habapp/config]:-}"; fi
    # Node-RED compagno: resta alla sua versione come quello nativo (i nodi in
    # /data sono installati per il suo Node); configure_yml_native la scrive se
    # la major e' diversa dal template
    if [[ "$name" == node-red && -z "$NODERED_NATIVE_VER" ]]; then
      NODERED_NATIVE_VER=$(docker exec node-red sh -c 'grep -m1 "\"version\"" /usr/src/node-red/node_modules/node-red/package.json' 2>/dev/null \
                           | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || true)
    fi
  done < <(docker ps --format '{{.Names}} {{.Image}}')

  # I container compagni sono quelli che girano davvero: si accendono sul
  # controller anche se l'unita' nativa corrispondente e' spenta (#272).
  local n
  for n in "${COMPANION_NAMES[@]}"; do
    [[ " ${ENABLE_CTRL[*]} " == *" $n "* ]] || ENABLE_CTRL+=("$n")
    NAT_OFF=("${NAT_OFF[@]/#$n/}")
    if [[ "$n" == habapp ]]; then NAT_HABAPP=true; fi
    if [[ "$n" == mosquitto ]]; then NAT_MOSQUITTO=true; fi
  done
  collect_old_subnets
  return 0
}

# Subnet delle reti Docker create dai vecchi compose (non la bridge di default,
# 172.17.0.0/16: il suo gateway, che per OpenHAB resta valido, si corregge solo
# nelle config dei container).
collect_old_subnets() {
  command -v docker &>/dev/null && docker info &>/dev/null || return 0
  local net
  DOCKER_BRIDGE_SUBNET=$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' bridge 2>/dev/null || true)
  for net in $(docker network ls --filter driver=bridge --format '{{.Name}}'); do
    [[ "$net" == bridge ]] && continue
    while IFS= read -r s; do
      # solo IPv4 (la rete del vecchio compose ha anche una subnet IPv6)
      if [[ "$s" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then OLD_DOCKER_SUBNETS+=("$s"); fi
    done < <(docker network inspect -f '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' "$net" 2>/dev/null || true)
  done
  # Vecchio compose senza piu' le sue reti (ripristino da un backup su una
  # centralina nuova, Redmine #403): gli IP fissi dei servizi dicono quali
  # indirizzi possono stare nelle config (172.11.0.7 di mosquitto in zwave-js-ui
  # e nei .things). Una /24 per indirizzo, come le reti dei vecchi compose.
  if [[ -n "$OLD_COMPOSE_PATH" && -f "$OLD_COMPOSE_PATH" ]]; then
    local line
    while IFS= read -r line; do
      case "$line" in
        net\ *) s="${line#net }"
                [[ " ${OLD_DOCKER_SUBNETS[*]} " == *" $s "* ]] || OLD_DOCKER_SUBNETS+=("$s") ;;
        openhab\ *) [[ -n "$OLD_OH_IP" ]] || OLD_OH_IP="${line#openhab }" ;;
      esac
    done < <(python3 - "$OLD_COMPOSE_PATH" <<'PY' 2>/dev/null || true
import ipaddress, sys, yaml
cfg = yaml.safe_load(open(sys.argv[1])) or {}
nets = set()
for net in (cfg.get("networks") or {}).values():
    for c in (((net or {}).get("ipam") or {}).get("config") or []):
        if c.get("subnet"):
            nets.add(str(ipaddress.ip_network(c["subnet"], strict=False)))
for name, svc in (cfg.get("services") or {}).items():
    for net in ((svc or {}).get("networks") or {}).values() if isinstance((svc or {}).get("networks"), dict) else []:
        ip = (net or {}).get("ipv4_address")
        if ip:
            nets.add(str(ipaddress.ip_network(ip + "/24", strict=False)))
            if (svc.get("container_name") or name) == "openhab":
                print("openhab", ip)
for n in sorted(nets):
    if ipaddress.ip_network(n).version == 4:
        print("net", n)
PY
)
  fi
  return 0
}

# Chiude i compose dei container compagni (container e rete). Se un compose ha
# anche container che il controller non gestisce, si tolgono solo i compagni:
# un "down" spegnerebbe anche quelli.
stop_companion_containers() {
  local cf n others
  for cf in "${COMPANION_COMPOSE[@]}"; do
    others=$(docker ps -a --filter "label=com.docker.compose.project.config_files=$cf" --format '{{.Names}}' \
             | while read -r n; do [[ " ${COMPANION_NAMES[*]} " == *" $n "* ]] || echo "$n"; done)
    if [[ -z "$others" && -f "$cf" ]]; then
      log "  docker compose down: $cf (container e rete del vecchio compose)"
      ( cd "$(dirname "$cf")" && docker compose -f "$cf" down 2>&1 | tail -3 ) || true
    else
      warn "nel compose $cf ci sono anche container che il controller non gestisce ($(echo $others)): tolgo solo i compagni, la sua rete resta"
    fi
  done
  for n in "${COMPANION_NAMES[@]}"; do
    docker rm -f "$n" >/dev/null 2>&1 && log "  container $n tolto (lo sostituisce il servizio del controller)" || true
  done
}

# Dati dei container compagni in cartelle diverse da quelle del controller: si
# copiano dove li cerca il controller (senza cancellare nulla).
copy_companion_data() {
  local key dst src
  declare -A want=(
    ["zwave-js-ui|/usr/src/app/store"]="$DATA_PATH/zwave-js-ui"
    ["zigbee2mqtt|/app/data"]="$DATA_PATH/zigbee2mqtt/data"
    ["node-red|/data"]="$DATA_PATH/node-red"
    ["mosquitto|/mosquitto/config"]="$DATA_PATH/mosquitto/config"
    ["mosquitto|/mosquitto/data"]="$DATA_PATH/mosquitto/data"
  )
  for key in "${!want[@]}"; do
    src="${COMPANION_MOUNT[$key]:-}"; dst="${want[$key]}"
    [[ -n "$src" && -d "$src" ]] || continue
    [[ "$(readlink -f "$src")" == "$(readlink -f "$dst" 2>/dev/null)" ]] && continue
    log "  ${key%%|*}: $src -> $dst"
    mkdir -p "$dst"; cp -a "$src"/. "$dst"/
  done
  return 0
}

# Indirizzi dei container della vecchia rete scritti nelle configurazioni: col
# controller i container cambiano rete e IP. OpenHAB (rete host) raggiunge il
# broker su localhost; zwave-js-ui e zigbee2mqtt, sulla rete del controller, lo
# chiamano per nome. Su un impianto OpenHAB e zwave-js-ui puntavano all'IP fisso
# del container mosquitto (Redmine #273).
fix_container_ip_refs() {
  [[ ${#OLD_DOCKER_SUBNETS[@]} -gt 0 || -n "$DOCKER_BRIDGE_SUBNET" || -n "$NODERED_WAS_HOST" ]] || return 0
  # Gateway della rete del controller: da li' un container raggiunge l'host, e
  # quindi OpenHAB, che col controller sta sulla rete dell'host.
  local gw
  gw=$(awk '/^network:/ {f=1; next} f && /^[^[:space:]]/ {f=0}
            f && /^[[:space:]]+gateway:/ {gsub(/["[:space:]]/, "", $2); print $2; exit}' \
       "$DATA_PATH/arfea-controller/config/arfea.yml" 2>/dev/null || true)
  OLD_OH_IP="$OLD_OH_IP" CTRL_GW="${gw:-172.11.0.1}" NODERED_WAS_HOST="$NODERED_WAS_HOST" \
  DEASY="$( [[ -f "$DATA_PATH/deasy/docker-compose.yml" ]] && echo 1 || true )" \
  python3 - "$DATA_PATH" "$DOCKER_BRIDGE_SUBNET" "${OLD_DOCKER_SUBNETS[@]}" <<'PY' || warn "correzione degli IP dei container non riuscita: controlla i broker MQTT"
import ipaddress, json, re, sys, glob, os
data = sys.argv[1]
bridge = [ipaddress.ip_network(sys.argv[2], strict=False)] if sys.argv[2] else []
nets = [ipaddress.ip_network(s, strict=False) for s in sys.argv[3:]]
def old_ip(h, via_bridge=False):
    # via_bridge: per i container anche il gateway della bridge di default (un
    # mosquitto nativo raggiunto dal container), sul controller mosquitto e' un
    # container della stessa rete e si chiama per nome
    try: return any(ipaddress.ip_address(h) in n for n in nets + (bridge if via_bridge else []))
    except ValueError: return False
def log(m): print("  ip:       " + m)
# zwave-js-ui: settings.json -> mqtt.host
p = f"{data}/zwave-js-ui/settings.json"
if os.path.isfile(p):
    d = json.load(open(p)); h = (d.get("mqtt") or {}).get("host", "")
    if old_ip(h, True):
        d["mqtt"]["host"] = "mosquitto"; json.dump(d, open(p, "w"), indent=2); log(f"zwave-js-ui mqtt.host {h} -> mosquitto")
# zigbee2mqtt: configuration.yaml -> mqtt.server
p = f"{data}/zigbee2mqtt/data/configuration.yaml"
if os.path.isfile(p):
    s = open(p).read(); m = re.search(r"(server:\s*['\"]?mqtts?://)([0-9.]+)", s)
    if m and old_ip(m.group(2), True):
        open(p, "w").write(s.replace(m.group(0), m.group(1) + "mosquitto")); log(f"zigbee2mqtt mqtt.server {m.group(2)} -> mosquitto")
# HABApp: col controller gira sulla rete del controller, non piu' in rete host.
# Un url di OpenHAB su localhost/127.0.0.1 (il vecchio HABApp in rete host) o
# sull'IP del vecchio container openhab non risponde: HABApp non si collega e,
# coi log a WARNING, non lo dice. Su due impianti la termoregolazione e' rimasta
# ferma cosi'. Il controller lo scrive solo se manca il token: qui si corregge.
p = f"{data}/openhab/conf/habapp/config.yml"
gw = os.environ.get("CTRL_GW", "")
if os.path.isfile(p) and gw:
    s = open(p).read()
    def fix_url(m):
        h = m.group(3)
        if h in ("localhost", "127.0.0.1") or old_ip(h):
            log(f"habapp url {h} -> {gw}")
            return m.group(1) + m.group(2) + gw + m.group(4)
        return m.group(0)
    new = re.sub(r"(?m)^(\s+url:\s*['\"]?)(https?://)([A-Za-z0-9.-]+)(:8080)", fix_url, s)
    if new != s:
        open(p + ".prima-della-migrazione", "w").write(s); open(p, "w").write(new)
# mosquitto: un listener legato all'IP fisso del vecchio container non si apre
# piu' («Address not available») e il broker resta in loop di riavvio: su un
# impianto «listener 1883 172.11.0.7». Si ascolta su tutte le interfacce.
for f in glob.glob(f"{data}/mosquitto/config/*.conf"):
    s = open(f).read()
    new = re.sub(r"(?m)^(\s*listener\s+\d+)\s+([0-9.]+)\s*$",
                 lambda m: (m.group(1) + " 0.0.0.0") if old_ip(m.group(2)) else m.group(0), s)
    if new != s:
        open(f + ".prima-della-migrazione", "w").write(s); open(f, "w").write(new)
        log(f"{os.path.basename(f)}: listener sull'IP del vecchio container -> 0.0.0.0")
# OpenHAB: broker MQTT nei file .things e nel JSONDB
for f in glob.glob(f"{data}/openhab/conf/things/*.things"):
    s = open(f).read(); new = s
    for m in re.finditer(r'(Bridge\s+mqtt:broker:[^\[]*\[[^\]]*host\s*=\s*")([0-9.]+)(")', s):
        if old_ip(m.group(2)):
            new = new.replace(m.group(0), m.group(1) + "localhost" + m.group(3)); log(f"{os.path.basename(f)}: broker {m.group(2)} -> localhost")
    if new != s: open(f, "w").write(new)
# Node-RED: broker MQTT -> mosquitto, controller OpenHAB -> gateway della rete
# (Redmine #278: puntavano agli IP fissi dei container di uno stack Portainer)
p = f"{data}/node-red/flows.json"
if os.path.isfile(p):
    oh_ip, gw = os.environ.get("OLD_OH_IP", ""), os.environ.get("CTRL_GW", "")
    # Node-RED che stava sulla rete dell'host (o nativo): sulla rete del
    # controller "localhost" e' il container stesso (Redmine #283)
    was_host, deasy = os.environ.get("NODERED_WAS_HOST") == "1", os.environ.get("DEASY") == "1"
    local = ("localhost", "127.0.0.1")
    flows = json.load(open(p)); ch = False
    for n in flows if isinstance(flows, list) else []:
        t = str(n.get("type", ""))
        if t == "mqtt-broker" and (old_ip(str(n.get("broker", "")), True) or (was_host and n.get("broker") in local)):
            log(f"node-red broker {n['broker']} -> mosquitto"); n["broker"] = "mosquitto"; ch = True
        elif t.startswith("openhab") and n.get("host") and gw and (
                (oh_ip and n["host"] == oh_ip) or (was_host and n["host"] in local)):
            log(f"node-red {t} {n['host']} -> {gw}"); n["host"] = gw; ch = True
        elif t == "websocket-client" and was_host and gw:
            m = re.match(r"^(wss?://)(localhost|127\.0\.0\.1)([:/].*)$", str(n.get("path", "")))
            if m:
                log(f"node-red websocket {m.group(2)} -> {gw}"); n["path"] = m.group(1) + gw + m.group(3); ch = True
        elif t == "function" and deasy:
            # ponte con Undici (flow «Deasy Connection Parameters»): Undici sta
            # nel container deasy, sulla stessa rete di Node-RED
            f = str(n.get("func", ""))
            nf = re.sub(r"""(flow\.set\(\s*["']address["']\s*,\s*["'])(localhost|127\.0\.0\.1|172\.17\.0\.1)(["'])""",
                        r"\1deasy\3", f)
            if nf != f:
                log(f"node-red funzione {n.get('name', '')}: indirizzo di Undici -> deasy"); n["func"] = nf; ch = True
    if ch:
        os.replace(p, p + ".prima-della-migrazione")
        json.dump(flows, open(p, "w"), indent=4)
        st = os.stat(p + ".prima-della-migrazione"); os.chown(p, st.st_uid, st.st_gid)
p = f"{data}/openhab/userdata/jsondb/org.openhab.core.thing.Thing.json"
if os.path.isfile(p):
    t = json.load(open(p)); ch = False
    for uid, v in t.items():
        cfg = v.get("value", {}).get("configuration", {})
        if uid.startswith("mqtt:broker:") and old_ip(str(cfg.get("host", ""))):
            log(f"{uid}: host {cfg['host']} -> localhost"); cfg["host"] = "localhost"; ch = True
    if ch: json.dump(t, open(p, "w"), indent=2)
PY
}

# Rete Zigbee predefinita (Redmine #387): senza network_key in configuration.yaml
# zigbee2mqtt usa la sua chiave fissa, pubblica e uguale su ogni impianto che non
# l'ha cambiata. Qui solo una nota: cambiarla vuol dire riassociare i dispositivi,
# e si decide sull'impianto (il controller la segnala e non la tocca).
zigbee_network_note() {
  local d="$DATA_PATH/zigbee2mqtt/data" key
  [[ -f "$d/configuration.yaml" ]] || return 0
  key=$(awk '
    /^advanced:/ {adv=1; next}
    adv && /^[^[:space:]#]/ {adv=0}
    adv && /^[[:space:]]+network_key:/ {k=1; sub(/^[^:]*:/, ""); buf=$0; next}
    k && /^[[:space:]]+-/ {buf=buf "," $0; next}
    k {k=0}
    END {gsub(/[^0-9A-Za-z,]/, "", buf); sub(/^,+/, "", buf); print buf}' "$d/configuration.yaml")
  if [[ -z "$key" || "$key" == "1,3,5,7,9,11,13,15,0,2,4,6,8,10,12,13" ]]; then
    UPGRADE_NOTES+=("zigbee2mqtt usa la rete Zigbee predefinita (chiave pubblica, uguale ad altri impianti): Web UI, Impianto, «Crea una rete Zigbee nuova», poi riassociare i dispositivi")
  fi
}

# Frontend di zigbee2mqtt (Redmine #393): il controller pubblica la 8090 dell'host
# sulla porta del container scritta in arfea.yml (8080 nel template). Un vecchio
# compose che pubblicava zigbee2mqtt con la stessa porta dentro e fuori lascia
# nella config frontend.port: 8090, e dopo la migrazione zigbee2mqtt gira ma la sua
# pagina non risponde (#389). La porta del frontend diventa quella mappata.
fix_zigbee_frontend_port() {
  local p="$DATA_PATH/zigbee2mqtt/data/configuration.yaml"
  [[ -f "$p" ]] || return 0
  python3 - "$p" "$DATA_PATH/arfea-controller/config/arfea.yml" <<'PY' \
    || warn "porta del frontend di zigbee2mqtt non corretta: se la sua pagina non risponde, frontend.port in $p deve essere 8080"
import os, re, shutil, sys, yaml
p, yml = sys.argv[1], sys.argv[2]
host, want = "8090", 8080
try:
    ports = (yaml.safe_load(open(yml))["services"]["zigbee2mqtt"].get("ports") or [])
    if ports:
        host, _, ct = str(ports[0]).split("/")[0].rpartition(":")
        want = int(ct)
except Exception:
    pass
fe = (yaml.safe_load(open(p)) or {}).get("frontend")
# Frontend spento, «true» di zigbee2mqtt 1.x o senza porta (8080 di default): niente da fare
if not isinstance(fe, dict) or fe.get("port") is None or str(fe["port"]) == str(want):
    sys.exit(0)
s = open(p).read()
new, n = re.subn(r"(?m)^(frontend:[ \t]*\n(?:[ \t]+.*\n|[ \t]*\n)*?[ \t]+port:[ \t]*)['\"]?\d+['\"]?",
                 lambda m: m.group(1) + str(want), s, count=1)
if not n:
    sys.exit(1)
if not os.path.exists(p + ".prima-della-migrazione"):
    shutil.copy2(p, p + ".prima-della-migrazione")
open(p, "w").write(new)
print(f"  zigbee2mqtt: frontend.port {fe['port']} -> {want} (la pagina resta sulla {host or want} dell'host)")
PY
}

# Mosquitto nativo: i retained stanno nel suo mosquitto.db (il pacchetto Debian ha
# la persistenza accesa). Senza, dopo la migrazione gli item MQTT di OpenHAB
# restano NULL finche' ogni nodo zwave non ritrasmette: ore, per le testine a
# batteria (Redmine #275). Il db si porta solo se il controller estratto conosce
# la persistenza: un broker senza non lo legge, e al primo avvio con la
# persistenza caricherebbe valori vecchi di giorni.
#
# Utenti e ACL (Redmine #779): un nativo con password_file non diventa anonimo
# senza dirlo. Il file delle password e quello delle ACL si portano nel broker
# del controller (config dal template, con password_file e acl_file); l'accesso
# anonimo resta come era sul nativo (mosquitto 1.x lo ammette anche con le
# password, se allow_anonymous non dice false; dal 2.0 no). Bridge, PSK,
# certificati e listener oltre la 1883 non si portano: lo si dice prima e si
# chiede se continuare (MIGRATE_MOSQUITTO_SENZA_EXTRA=si per non chiedere).
MOSQ_PW_FILE=""; MOSQ_ACL_FILE=""; MOSQ_EXTRA=""; MOSQ_ANON="true"
detect_native_mosquitto_auth() {
  svc_present mosquitto || return 0
  local confs ver
  confs=$(ls /etc/mosquitto/mosquitto.conf /etc/mosquitto/conf.d/*.conf 2>/dev/null || true)
  [[ -n "$confs" ]] || return 0
  # shellcheck disable=SC2086
  MOSQ_PW_FILE=$(grep -hE '^[[:space:]]*password_file[[:space:]]' $confs | tail -1 | awk '{print $2}' || true)
  # shellcheck disable=SC2086
  MOSQ_ACL_FILE=$(grep -hE '^[[:space:]]*acl_file[[:space:]]' $confs | tail -1 | awk '{print $2}' || true)
  [[ -z "$MOSQ_PW_FILE" || -f "$MOSQ_PW_FILE" ]] || { MOSQ_EXTRA+="password_file($MOSQ_PW_FILE assente) "; MOSQ_PW_FILE=""; }
  [[ -z "$MOSQ_ACL_FILE" || -f "$MOSQ_ACL_FILE" ]] || { MOSQ_EXTRA+="acl_file($MOSQ_ACL_FILE assente) "; MOSQ_ACL_FILE=""; }
  # shellcheck disable=SC2086
  MOSQ_EXTRA+=$(grep -hoE '^[[:space:]]*(connection|psk_file|certfile|per_listener_settings[[:space:]]+true|auth_plugin|plugin)' $confs \
          | awk '{print $1}' | sort -u | tr '\n' ' ' || true)
  # shellcheck disable=SC2086
  if grep -hE '^[[:space:]]*listener[[:space:]]' $confs | awk '$2 != 1883' | grep -q .; then MOSQ_EXTRA+="listener(porte oltre la 1883) "; fi
  # shellcheck disable=SC2086
  MOSQ_ANON=$(grep -hE '^[[:space:]]*allow_anonymous[[:space:]]' $confs | tail -1 | awk '{print $2}' || true)
  if [[ -z "$MOSQ_ANON" ]]; then
    ver=$(mosquitto -h 2>/dev/null | grep -oE 'version [0-9]+' | awk '{print $2}' || true)
    if [[ -n "$MOSQ_PW_FILE" && "${ver:-1}" -ge 2 ]]; then MOSQ_ANON=false; else MOSQ_ANON=true; fi
  fi
  MOSQ_EXTRA=${MOSQ_EXTRA% }
  return 0
}

copy_native_mosquitto() {
  svc_present mosquitto || return 0
  local confs loc file db dst="$DATA_PATH/mosquitto/data" cdir="$DATA_PATH/mosquitto/config"
  local tpl="$DATA_PATH/arfea-controller/templates/mosquitto/mosquitto.conf"
  confs=$(ls /etc/mosquitto/mosquitto.conf /etc/mosquitto/conf.d/*.conf 2>/dev/null || true)
  if [[ -n "$confs" ]]; then
    # shellcheck disable=SC2086
    loc=$(grep -hE '^[[:space:]]*persistence_location[[:space:]]' $confs | tail -1 | awk '{print $2}' || true)
    # shellcheck disable=SC2086
    file=$(grep -hE '^[[:space:]]*persistence_file[[:space:]]' $confs | tail -1 | awk '{print $2}' || true)
  fi
  if [[ -n "$MOSQ_PW_FILE$MOSQ_ACL_FILE" ]]; then
    if [[ -f "$cdir/mosquitto.conf" ]]; then
      UPGRADE_NOTES+=("mosquitto: $cdir/mosquitto.conf c'era gia', utenti e ACL del nativo NON portati: controlla che il broker non sia anonimo")
    elif [[ ! -f "$tpl" ]]; then
      UPGRADE_NOTES+=("mosquitto: manca il template del controller, utenti e ACL del nativo NON portati: il broker parte anonimo")
    else
      mkdir -p "$cdir"
      sed -e "s/^allow_anonymous true/allow_anonymous $MOSQ_ANON/" "$tpl" > "$cdir/mosquitto.conf"
      {
        echo ""
        echo "# Utenti e ACL del mosquitto nativo, portati da migrate-to-controller.sh (Redmine #779)"
        if [[ -n "$MOSQ_PW_FILE" ]]; then cp -p "$MOSQ_PW_FILE" "$cdir/passwd"; echo "password_file /mosquitto/config/passwd"; fi
        if [[ -n "$MOSQ_ACL_FILE" ]]; then cp -p "$MOSQ_ACL_FILE" "$cdir/acl"; echo "acl_file /mosquitto/config/acl"; fi
      } >> "$cdir/mosquitto.conf"
      chown -R 1883:1883 "$cdir"
      chmod 600 "$cdir"/passwd "$cdir"/acl 2>/dev/null || true
      log "  mosquitto: utenti${MOSQ_ACL_FILE:+ e ACL} del nativo portati nel broker del controller (allow_anonymous $MOSQ_ANON)"
      UPGRADE_NOTES+=("mosquitto: utenti${MOSQ_ACL_FILE:+ e ACL} del nativo portati (allow_anonymous $MOSQ_ANON): un servizio nuovo che usa MQTT va configurato con utente e password")
    fi
  fi
  if [[ -n "$MOSQ_EXTRA" ]]; then
    UPGRADE_NOTES+=("mosquitto nativo con $MOSQ_EXTRA: non portati nel broker del controller, rifalli a mano in $cdir se servono")
  fi
  loc="${loc:-/var/lib/mosquitto/}"; db="${loc%/}/${file:-mosquitto.db}"
  [[ -f "$db" ]] || return 0
  if [[ -f "$dst/mosquitto.db" ]]; then
    log "  mosquitto: $dst/mosquitto.db esiste già, non porto $db"
  elif ! grep -q ensure_mosquitto_persistence "$DATA_PATH/arfea-controller/app/docker_manager.py" 2>/dev/null; then
    warn "mosquitto: il controller estratto non ha la persistenza del broker (Redmine #275): i messaggi retained di $db non si portano"
  else
    mkdir -p "$dst"; cp -p "$db" "$dst/mosquitto.db"; chown -R 1883:1883 "$dst"
    log "  mosquitto: $db -> $dst (messaggi retained)"
  fi
  return 0
}

detect_native_serial() {
  local -A seen=(); local d
  local raw=""

  # 1) da /etc/default/openhab(2): gnu.io.rxtx.SerialPorts=/dev/a:/dev/b
  #    Solo righe attive: il file del pacchetto ha un esempio commentato con
  #    /dev/ttyS0, che su una ODROID-C4 esiste (console seriale, gruppo tty) e
  #    finiva mappata in openhab al posto del gruppo dialout (Redmine #235).
  # Solo quello della versione in uso: l'altro e' di un pacchetto tolto (#342).
  for f in "/etc/default/openhab${OH_SUFFIX}"; do
    [[ -f "$f" ]] || continue
    local v
    v=$(grep -hvE '^[[:space:]]*#' "$f" 2>/dev/null \
        | grep -oE 'gnu\.io\.rxtx\.SerialPorts=[^"[:space:]]*' | head -1 || true)
    v="${v#*=}"
    [[ -n "$v" ]] && raw+=$'\n'"${v//:/$'\n'}"
  done

  # 2) da conf (things/*.things, ecc.) e jsondb
  raw+=$'\n'"$(grep -rhoE '/dev/serial/by-id/[A-Za-z0-9_.:-]+' "$CONF" "$USERDATA/jsondb" 2>/dev/null || true)"
  raw+=$'\n'"$(grep -rhoE '/dev/tty(USB|ACM|AML|S)[0-9]+' "$CONF" "$USERDATA/jsondb" 2>/dev/null || true)"

  # 3) device fisicamente presenti
  for d in /dev/ttyUSB* /dev/ttyACM*; do [[ -e "$d" ]] && raw+=$'\n'"$d"; done

  # dedup preservando l'ordine, saltando i device di altri container
  local real
  while IFS= read -r d; do
    [[ -z "$d" ]] && continue
    [[ -n "${seen[$d]:-}" ]] && continue
    seen[$d]=1
    real=$(readlink -f "$d" 2>/dev/null || echo "$d")
    if [[ -n "${FOREIGN_DEVICES[$real]:-}" ]]; then
      log "  $d è usato dal container ${FOREIGN_DEVICES[$real]}: non lo mappo in openhab"
      continue
    fi
    SERIAL_DEVICES+=("$d")
  done <<< "$raw"
}

# ═════════════════════════════════════════════════════════════════════════════
# GARANZIA DOCKER (per il caso native senza Docker)
# ═════════════════════════════════════════════════════════════════════════════
ensure_docker() {
  if command -v docker &>/dev/null && docker info &>/dev/null; then
    # docker info risponde anche col solo docker.socket (attivazione dal socket):
    # con docker.service disabilitato, al riavvio Docker, il controller e OpenHAB
    # partirebbero solo alla prima chiamata sul socket (Redmine #870)
    if ! systemctl is-enabled --quiet docker 2>/dev/null; then
      log "docker.service non parte all'avvio: lo abilito"
      systemctl enable docker 2>/dev/null || warn "systemctl enable docker non riuscito: abilitalo a mano"
    fi
    return 0
  fi
  if command -v docker &>/dev/null; then
    log "Docker presente ma non attivo: avvio il servizio..."
    systemctl enable --now docker 2>/dev/null || true
    docker info &>/dev/null && return 0
  else
    log "Docker non installato: procedo all'installazione..."
    local OS_ID OS_CODENAME
    # shellcheck disable=SC1091
    . /etc/os-release 2>/dev/null || true
    OS_CODENAME="${VERSION_CODENAME:-$(command -v lsb_release >/dev/null && lsb_release -cs 2>/dev/null || echo stable)}"
    case "${ID:-debian}" in
      ubuntu) OS_ID="ubuntu" ;;
      *)      OS_ID="debian" ;;   # debian/armbian/raspbian -> repo debian
    esac
    apt-get update -qq || true
    apt-get install -y -qq ca-certificates curl gnupg
    install -m 0755 -d /etc/apt/keyrings
    rm -f /etc/apt/keyrings/docker.asc
    curl -fsSL "https://download.docker.com/linux/${OS_ID}/gpg" -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${OS_ID} ${OS_CODENAME} stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -qq
    apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker 2>/dev/null || true
    docker info &>/dev/null && return 0
  fi

  # Non è partito: su alcuni sistemi (kernel/moduli) serve un reboot.
  echo ""
  warn "Docker è installato ma il daemon non è ancora attivo."
  echo "  Probabilmente serve un RIAVVIO. Dopo il reboot ri-esegui:"
  echo "      sudo bash $0"
  echo "  Le cartelle native non sono state toccate: la migrazione riprenderà da qui."
  exit 2
}

# ═════════════════════════════════════════════════════════════════════════════
# BACKUP (comune, best-effort su /opt/docker_store se già esistente)
# ═════════════════════════════════════════════════════════════════════════════
BACKUP_FILE=""
backup_docker_store() {
  if [[ -d "$DATA_PATH" ]] && [[ -n "$(ls -A "$DATA_PATH" 2>/dev/null)" ]]; then
    BACKUP_FILE="/opt/docker_store-backup-$(date +%Y%m%d_%H%M%S).tar.gz"
    log "Backup di $DATA_PATH in $BACKUP_FILE (può richiedere alcuni minuti)..."
    tar --warning=no-file-changed -czf "$BACKUP_FILE" -C /opt docker_store 2>/dev/null || true
    [[ -f "$BACKUP_FILE" ]] && log "Backup completato ($(du -h "$BACKUP_FILE" | cut -f1))"
  else
    log "Nessun /opt/docker_store preesistente da backuppare."
  fi
}

extract_tarball() {
  log "Estrazione tarball arfea-controller..."
  mkdir -p "$DATA_PATH/arfea-controller"/{config,backups}
  tar -xJf "$TARBALL_PATH" --strip-components=1 -C "$DATA_PATH/arfea-controller/"
  [[ -f "$DATA_PATH/arfea-controller/config/arfea.yml" ]] || {
    echo "Contenuto del tarball:"; tar -tJf "$TARBALL_PATH" | head -20
    die "arfea.yml non trovato dopo l'estrazione del tarball"
  }
}

# Ritocchi di chi lancia lo script, con arfea.yml scritto e i servizi non ancora
# creati: preparaArfea-raspberry.sh ci mette i log dei container nel journal, le
# cartelle di log in RAM e l'heap di Java (Redmine #403). Dopo, OpenHAB andrebbe
# fermato a meta' del suo primo avvio.
run_migrate_hook() {
  [[ -n "${MIGRATE_HOOK:-}" ]] || return 0
  log "Ritocchi prima dell'avvio: $MIGRATE_HOOK"
  bash -c "$MIGRATE_HOOK" || warn "ritocchi non riusciti ($MIGRATE_HOOK): proseguo"
}

# ═════════════════════════════════════════════════════════════════════════════
# CREDENZIALI + OUTPUT FINALE (comuni)
# ═════════════════════════════════════════════════════════════════════════════

# ── Utenti OpenHAB con password banale (Redmine #779) ────────────────────────
# Il vecchio stack creava l'admin di OpenHAB con password "admin"
# (install.sh) e la migrazione si porta dietro la userdata: con
# l'admin si scrivono regole, cioe' si esegue codice sulla centralina. Si
# riconosce dall'hash di users.json, calcolato come OpenHAB (UserRegistryImpl:
# PBKDF2WithHmacSHA512, 65536 giri, 512 bit; il sale e' la stringa base64 usata
# come byte, non decodificata), e si cambia scrivendo sale e hash nuovi a
# OpenHAB fermo, come fa changePassword (e togliendo le sessioni aperte).
# La password nuova va in .credentials del controller (0600), come per
# install.sh. MIGRATE_CAMBIA_PASSWORD_OH=no la lascia com'e' (solo avviso).
OH_WEAK_USERS=""
weak_openhab_users() {  # weak_openhab_users <users.json>: nomi con password banale
  [[ -f "$1" ]] || return 0
  python3 - "$1" <<'PY' 2>/dev/null || true
import base64, hashlib, json, sys
d = json.load(open(sys.argv[1]))
out = []
for k, v in d.items():
    u = v.get('value', {}) if isinstance(v, dict) else {}
    nome, h, s = u.get('name', k), u.get('passwordHash'), u.get('passwordSalt')
    if not h or not s:
        continue
    for cand in dict.fromkeys([nome, 'admin', 'openhab', 'habopen', 'password']):
        if base64.b64encode(hashlib.pbkdf2_hmac('sha512', cand.encode(), s.encode(), 65536, 64)).decode() == h:
            out.append(nome)
            break
print(' '.join(out))
PY
}
save_oh_password() {  # save_oh_password <utente> <password>
  local f="$DATA_PATH/arfea-controller/.credentials" k
  if [[ "$1" == admin ]]; then k="OPENHAB_ADMIN"; else k="OPENHAB_$(echo "$1" | tr -c 'A-Za-z0-9\n' '_' | tr 'a-z' 'A-Z')"; fi
  (
    umask 077
    { grep -vE "^${k}_(USER|PASS|STATE)=" "$f" 2>/dev/null || true
      echo "${k}_USER=$1"
      echo "${k}_PASS=$2"
      echo "${k}_STATE=cambiata dalla migrazione $(date +%F) (era banale, Redmine #779)"
    } > "$f.nuovo"
    mv -f "$f.nuovo" "$f"
  )
  chmod 600 "$f"
}
fix_weak_openhab_users() {  # fix_weak_openhab_users <users.json>, con OpenHAB fermo
  local f=$1 line u p
  [[ -n "$OH_WEAK_USERS" && -f "$f" ]] || return 0
  if [[ "${MIGRATE_CAMBIA_PASSWORD_OH:-si}" == no ]]; then
    UPGRADE_NOTES+=("OpenHAB: password banale per $OH_WEAK_USERS, lasciata com'era (MIGRATE_CAMBIA_PASSWORD_OH=no): cambiala")
    return 0
  fi
  while IFS=' ' read -r u p; do
    [[ -n "$u" && -n "$p" ]] || continue
    save_oh_password "$u" "$p"
    log "  OpenHAB: password di '$u' cambiata (era banale), la nuova e' in $DATA_PATH/arfea-controller/.credentials"
    UPGRADE_NOTES+=("OpenHAB: la password di '$u' era banale ed e' stata cambiata: la nuova e' in $DATA_PATH/arfea-controller/.credentials (chi entrava con quella vecchia usa questa)")
  done < <(python3 - "$f" $OH_WEAK_USERS <<'PY'
import base64, hashlib, json, os, sys
p, deboli = sys.argv[1], set(sys.argv[2:])
d = json.load(open(p))
nuove = []
for k, v in d.items():
    u = v.get('value', {}) if isinstance(v, dict) else {}
    if u.get('name', k) not in deboli or not u.get('passwordHash'):
        continue
    pw = os.urandom(12).hex()
    salt = base64.b64encode(os.urandom(64)).decode()
    u['passwordSalt'] = salt
    u['passwordHash'] = base64.b64encode(hashlib.pbkdf2_hmac('sha512', pw.encode(), salt.encode(), 65536, 64)).decode()
    if 'sessions' in u:
        u['sessions'] = []
    nuove.append((u.get('name', k), pw))
st = os.stat(p)
tmp = p + '.arfea-nuovo'
with open(tmp, 'w') as fh:
    json.dump(d, fh, indent=2)
os.chown(tmp, st.st_uid, st.st_gid)
os.chmod(tmp, st.st_mode & 0o777)
os.replace(tmp, p)
for n, pw in nuove:
    print(n, pw)
PY
)
}

# A migrazione finita non deve restare nessun docker-socket-proxy (Redmine #779):
# il vecchio compose lo metteva sulla rete "domotica" con POST e CONTAINERS
# accesi, cioe' l'API di Docker (root sull'host) a ogni container della rete.
check_socket_proxy_gone() {
  local sp
  sp=$(docker ps -a --format '{{.Names}} {{.Image}}' 2>/dev/null | awk 'tolower($2) ~ /socket-proxy/ {print $1}' | tr '\n' ' ' || true)
  [[ -n "${sp// /}" ]] || return 0
  warn "docker-socket-proxy ancora presente: ${sp% }"
  UPGRADE_NOTES+=("docker-socket-proxy ancora presente (${sp% }): da' l'API di Docker ai container della sua rete, toglilo (docker rm -f ${sp% })")
}

# Samba non c'e' piu' sul controller (dal 1.9.4, Redmine #763, #779): la
# condivisione di openhab/conf era in scrittura, con utente e password fissi e
# l'accesso guest, e chi era in LAN scriveva regole, cioe' eseguiva codice. Un
# Samba del vecchio impianto si ferma; qui resta solo la nota per chi lo usava.
SAMBA_ON=false
decide_samba() {
  SAMBA_ON=false
  UPGRADE_NOTES+=("Samba fermato e non piu' disponibile (Redmine #763): i file di openhab/conf si raggiungono via SSH/SFTP con la chiave")
}

# Dopo il «Procedere?»: se il mosquitto nativo ha cose che non si portano, ci si
# ferma qui, prima di toccare qualunque cosa.
confirm_mosquitto_extra() {
  [[ -n "$MOSQ_EXTRA" ]] || return 0
  echo ""
  echo "Il mosquitto nativo usa anche: $MOSQ_EXTRA."
  echo "Il broker del controller li avra' solo se li rifai a mano dopo la migrazione"
  echo "(utenti e ACL invece si portano da soli)."
  if ! ask_yn MIGRATE_MOSQUITTO_SENZA_EXTRA n "Continuare la migrazione senza?"; then
    echo "Annullato: niente e' stato toccato. Rilancia con MIGRATE_MOSQUITTO_SENZA_EXTRA=si per continuare."
    exit 0
  fi
}

save_credentials() {
  local CRED_FILE="/root/arfea-credentials.txt"
  cat > "$CRED_FILE" <<EOF
ARFEA - migrazione completata il $(timestamp)

API Key arfea-controller:
  $ARFEA_API_KEY

Backup pre-migrazione:
  ${BACKUP_FILE:-(nessuno)}
EOF
  chmod 600 "$CRED_FILE"
  echo "$CRED_FILE"
}

# ═════════════════════════════════════════════════════════════════════════════
# FLUSSO A — MIGRAZIONE DA DOCKER-COMPOSE (comportamento storico)
# ═════════════════════════════════════════════════════════════════════════════
# ── Stack docker non standard (Redmine #278) ─────────────────────────────────
# Servizio del controller che corrisponde a un nome di servizio o di container
# del vecchio stack. Gli stack di Portainer chiamano i container
# <stack>-<servizio>-1, e zwave-js-ui a volte e' il servizio "zwave". frontail
# non ha un servizio nel controller: si toglie e basta.
svc_alias() {
  case "$1" in
    openhab|habapp|zigbee2mqtt|mosquitto|samba|docker-socket-proxy|frontail) echo "$1" ;;
    zwave|zwave-js-ui|zwavejs2mqtt|zwavejs) echo zwave-js-ui ;;
    node-red|nodered) echo node-red ;;
  esac
  return 0
}
ctrl_service_of() {
  local s
  s=$(svc_alias "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$1" 2>/dev/null || true)")
  [[ -n "$s" ]] || s=$(svc_alias "$1")
  echo "$s"
}

# Compose di uno stack di Portainer: la label del container dice il percorso
# visto da Portainer (/data/compose/N/...), sull'host sta sotto il volume
# montato su /data. Imposta OLD_COMPOSE_PATH, se trovato.
find_portainer_compose() {
  local p="$1" ct src
  [[ "$p" == /data/* ]] || return 0
  for ct in $(portainer_containers); do
    src=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$ct" 2>/dev/null || true)
    if [[ -n "$src" && -z "$OLD_COMPOSE_PATH" && -f "$src${p#/data}" ]]; then OLD_COMPOSE_PATH="$src${p#/data}"; fi
  done
  return 0
}

# Portainer non fa parte di un impianto ARFEA: la gestione dei container e' del
# controller, e un «Start» dello stack da Portainer rimetterebbe in piedi il
# vecchio impianto accanto al controller, con le stesse porte. Si toglie dove lo
# si trova: container, immagine e dati (volume, o cartella sotto $DATA_PATH, e il
# file della password). Restano nel backup della migrazione.
portainer_containers() {
  docker ps -a --format '{{.Names}} {{.Image}}' 2>/dev/null | awk '$2 ~ /^(portainer|cr\.portainer\.io\/portainer)\// {print $1}'
  return 0
}
remove_portainer() {
  local ct img type src name
  for ct in $(portainer_containers); do
    img=$(docker inspect -f '{{.Config.Image}}' "$ct" 2>/dev/null || true)
    local mounts
    mounts=$(docker inspect -f '{{range .Mounts}}{{.Type}}|{{.Source}}|{{.Name}}|{{.Destination}}{{println}}{{end}}' "$ct" 2>/dev/null || true)
    docker rm -f "$ct" >/dev/null 2>&1 || true
    log "  portainer: container $ct tolto"
    while IFS='|' read -r type src name _; do
      [[ -n "$type" ]] || continue
      [[ "$src" == /var/run/docker.sock ]] && continue
      if [[ "$type" == volume && -n "$name" ]]; then
        # un volume non sta in $DATA_PATH, quindi nemmeno nel backup: lo si salva a parte
        local vb; vb="$(dirname "$DATA_PATH")/portainer-$name-$(date +%Y%m%d_%H%M%S).tar.gz"
        if [[ -d "$src" ]] && tar -czf "$vb" -C "$src" . 2>/dev/null; then
          log "  portainer: dati del volume $name salvati in $vb"
          docker volume rm "$name" >/dev/null 2>&1 && log "  portainer: volume $name tolto" || true
        else
          warn "portainer: volume $name non salvato, lo lascio"
        fi
      elif [[ "$type" == bind && "$src" == "$DATA_PATH"/* && -e "$src" ]]; then
        rm -rf "$src" && log "  portainer: $src tolto" || true
      fi
    done <<<"$mounts"
    [[ -z "$img" ]] || { docker rmi "$img" >/dev/null 2>&1 && log "  portainer: immagine $img tolta" || true; }
  done
  return 0
}

# ── deasy/Undici (sistema a parte, Redmine #280, #281) ───────────────────────
# Il suo compose sta in $DATA_PATH/deasy e resta suo, ma entra nella rete del
# controller: Node-RED, che fa da ponte fra OpenHAB e Undici, continua a
# chiamarlo per nome. Il suo database non va nel backup del controller: copiato
# a caldo sarebbe inutilizzabile, e lo salva a mano chi gestisce deasy.
DEASY_DIR="$DATA_PATH/deasy"
# Prima dell'avvio del controller, che l'arfea.yml lo legge solo all'avvio: se lo
# si scrive dopo, al primo salvataggio della config (es. il WebDAV dalla Web UI)
# il controller lo riscrive dalla memoria e l'esclusione sparisce.
deasy_backup_exclude() {
  local YML="$DATA_PATH/arfea-controller/config/arfea.yml" db="$DEASY_DIR/mariadb/database"
  [[ -f "$DEASY_DIR/docker-compose.yml" && -f "$YML" ]] || return 0
  grep -qF "$db" "$YML" && return 0
  python3 - "$YML" "$db" <<'PY' || warn "deasy: $db non escluso dal backup (exclude_paths non trovato): aggiungilo a mano"
import re, sys, yaml
p, db = sys.argv[1:3]
lines = open(p).read().splitlines(keepends=True)
for i, l in enumerate(lines):
    if re.match(r"^  exclude_paths:\s*$", l):
        # stessa indentazione delle voci gia' presenti (il controller le scrive a 2
        # spazi, il template a 4): una lista con indentazioni diverse non e' YAML
        nxt = lines[i + 1] if i + 1 < len(lines) else ""
        ind = re.match(r"^(\s*)- ", nxt).group(1) if re.match(r"^\s*- ", nxt) else "    "
        lines.insert(i + 1, f'{ind}- "{db}"\n')
        new = "".join(lines)
        assert db in (yaml.safe_load(new)["backup"]["exclude_paths"] or [])
        open(p, "w").write(new)
        print(f"  deasy:   {db} escluso dal backup del controller (il database si salva a mano)")
        sys.exit(0)
sys.exit(1)
PY
  return 0
}
setup_deasy() {
  local cf="$DEASY_DIR/docker-compose.yml" YML="$DATA_PATH/arfea-controller/config/arfea.yml"
  [[ -f "$cf" ]] || return 0
  log "deasy: compose in $DEASY_DIR"
  local net
  net=$(awk '/^network:/ {f=1; next} f && /^[^[:space:]]/ {f=0}
             f && /^[[:space:]]+name:/ {gsub(/["[:space:]]/, "", $2); print $2; exit}' "$YML" 2>/dev/null || true)
  net="${net:-domotica}"
  # Reti esterne del compose diverse da quella del controller: se e' una sola si
  # sostituisce il nome (il file resta com'e', commenti compresi)
  local ext
  ext=$(python3 - "$cf" "$net" <<'PY' || true
import sys, yaml
d = yaml.safe_load(open(sys.argv[1])) or {}
nets = [k for k, v in (d.get("networks") or {}).items() if isinstance(v, dict) and v.get("external")]
print(" ".join(n for n in nets if n != sys.argv[2]))
PY
)
  if [[ -z "$ext" ]]; then
    if ! grep -qE "^[[:space:]]+$net:[[:space:]]*\$|^[[:space:]]+- $net[[:space:]]*\$" "$cf"; then
      warn "deasy: il compose non usa reti esterne; mettilo a mano sulla rete $net (external), o Node-RED non lo trova per nome"
    fi
    return 0
  fi
  if [[ "$ext" == *" "* ]]; then
    warn "deasy: il compose usa piu' reti esterne ($ext): mettilo a mano sulla rete $net"
    return 0
  fi
  cp -p "$cf" "$cf.prima-della-migrazione"
  sed -i -E "s/(^|[^A-Za-z0-9_-])$ext([^A-Za-z0-9_-]|\$)/\1$net\2/g" "$cf"
  log "  deasy: rete $ext -> $net nel compose (copia in $cf.prima-della-migrazione)"
  if ( cd "$DEASY_DIR" && docker compose up -d 2>&1 | tail -4 ); then
    log "  deasy: container ricreati sulla rete $net"
    if [[ -z "$(docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' "$ext" 2>/dev/null | tr -d ' ')" ]]; then
      docker network rm "$ext" >/dev/null 2>&1 && log "  deasy: rete $ext tolta (vuota)" || true
    fi
  else
    warn "deasy: docker compose up non riuscito in $DEASY_DIR: controlla (copia del compose in $cf.prima-della-migrazione)"
  fi
  return 0
}

# Gli script Jython di OpenHAB 3 nei percorsi che il 4.2+/5.x legge.
fix_jython_paths() {
  # Le librerie: da OpenHAB 4.2 si cercano in automation/jython/lib e non piu' in
  # automation/lib/python, dove stanno le helper library di OpenHAB 3: senza
  # spostarle ogni "from core.rules import rule" fallisce.
  if [[ -d "$DEST/conf/automation/lib/python" && ! -e "$DEST/conf/automation/jython/lib" ]]; then
    log "  jython:   automation/lib/python -> automation/jython/lib (percorso di OpenHAB 4.2+)"
    mkdir -p "$DEST/conf/automation/jython"
    cp -a "$DEST/conf/automation/lib/python" "$DEST/conf/automation/jython/lib"
  fi
  # ...e gli script: il 5.x li carica SOLO da automation/jython. In
  # automation/jsr223/python restavano li' senza un errore nel log, e con loro le
  # regole di allagamento, allarmi e gas di un impianto (Redmine #237).
  if [[ -d "$DEST/conf/automation/jsr223/python" ]]; then
    local py rel
    while IFS= read -r py; do
      rel="${py#"$DEST/conf/automation/jsr223/python/"}"
      mkdir -p "$(dirname "$DEST/conf/automation/jython/$rel")"
      mv "$py" "$DEST/conf/automation/jython/$rel"
      log "  jython:   script jsr223/python/$rel -> automation/jython/$rel"
    done < <(find "$DEST/conf/automation/jsr223/python" -type f -name '*.py')
  fi
  return 0
}

# Ritocchi a una config HABApp del vecchio codice ARFEA, in $DEST/conf/habapp.
fix_habapp_config() {
  local h="$DEST/conf/habapp"
  [[ -d "$h" ]] || return 0
  local old oldbak="$DATA_PATH/arfea-controller/backups/habapp-regole-vecchie-$(date +%Y%m%d_%H%M%S)"
  # logging.yml di un HABApp vecchio (MemoryHandler, tutto a ERROR): HABApp 25
  # lo segnala come errore a ogni avvio e nasconde gli avvisi. Messo da parte:
  # il controller mette il suo (WARN) quando manca.
  if [[ -f "$h/logging.yml" ]] && grep -q "logging.handlers.MemoryHandler" "$h/logging.yml"; then
    mkdir -p "$oldbak"; mv "$h/logging.yml" "$oldbak/logging.yml"
    log "  habapp:   logging.yml del HABApp vecchio messo da parte in $oldbak (il controller mette il suo)"
  fi
  # Log con percorsi dell'host (/var/log/openhab/HABApp.log): nel container
  # non esistono e HABApp esce subito, in loop (Redmine #236). Un nome
  # relativo finisce in conf/habapp/log.
  if [[ -f "$h/logging.yml" ]] && grep -qE "^[[:space:]]*filename:[[:space:]]*['\"]?/" "$h/logging.yml"; then
    sed -i -E "s#^([[:space:]]*filename:[[:space:]]*['\"]?)/[^'\"[:space:]]*/#\1#" "$h/logging.yml"
    log "  habapp:   logging.yml, file di log relativi (in conf/habapp/log)"
  fi
  # config.yml: cartella dei log assoluta dell'host (/var/log/openhab) e broker
  # MQTT su localhost. Nel container la prima non c'e', e localhost e' il
  # container stesso: il broker e' mosquitto (Redmine #339). Un config.yml del
  # formato vecchio (senza token) lo rigenera comunque il controller.
  if [[ -f "$h/config.yml" ]]; then
    python3 - "$h/config.yml" <<'PY' || warn "config.yml di HABApp non ritoccato: controlla log e broker MQTT"
import re, sys
p = sys.argv[1]; src = open(p).read(); done = []
new, n = re.subn(r"""(?m)^(\s+logging:\s*)(['"]?)/[^'"\s#]*\2""", r"\1log", src, count=1)
if n:
    done.append("cartella dei log -> log")
sec = re.search(r"(?ms)^mqtt:[ \t]*\n(.*?)(?=^\S|\Z)", new)
if sec:
    body = sec.group(1)
    b2 = re.sub(r"""(?m)^(\s+host:\s*)(['"]?)(localhost|127\.0\.0\.1)\2""", r"\1mosquitto", body, count=1)
    if b2 != body:
        new = new[:sec.start(1)] + b2 + new[sec.end(1):]
        done.append("broker MQTT localhost -> mosquitto")
if new != src:
    open(p + ".prima-della-migrazione", "w").write(src); open(p, "w").write(new)
    print("  habapp:   config.yml, " + ", ".join(done))
PY
  fi
  # Regole di sistema del vecchio HABApp ARFEA: nel mondo controller le fanno
  # arfea_system.js + arfea.items e aasystem/tools.py, e tenerle vuol dire
  # averle in doppio (Redmine #237). Messe da parte, non cancellate.
  for old in rules/system/arfea.py rules/system/time.py rules/tools/tools.py; do
    [[ -f "$h/$old" ]] || continue
    mkdir -p "$(dirname "$oldbak/$old")"
    mv "$h/$old" "$oldbak/$old"
    log "  habapp:   $old messa da parte in $oldbak (la sostituisce il controller)"
  done
  # Params del codice vecchio: le valvole on/off erano nomi semplici
  # (onoffvalves: heat: [- valveX]), il codice 25.12.x vuole "- name: valveX" e
  # con una stringa la creazione del termostato fallisce (Redmine #278). Si
  # riscrivono solo quelle righe, e il file si tiene solo se rilegge uguale.
  local t="$h/params/thermo.yml"
  if [[ -f "$t" ]]; then
    python3 - "$t" <<'PY' || warn "thermo.yml non convertito: controlla le onoffvalves (vogliono '- name: ...')"
import re, sys, yaml
p = sys.argv[1]; src = open(p).read()
out, base = [], None
for line in src.splitlines(keepends=True):
    ind = len(line) - len(line.lstrip())
    if re.match(r"^\s*onoffvalves:\s*(#.*)?$", line):
        base = ind
    elif base is not None and line.strip() and ind <= base:
        base = None
    if base is not None:
        m = re.match(r"^(\s*)-\s+([A-Za-z_][A-Za-z0-9_]*)\s*(#.*)?$", line.rstrip("\n"))
        if m:
            line = f"{m.group(1)}- name: {m.group(2)}" + (f"  {m.group(3)}" if m.group(3) else "") + "\n"
    out.append(line)
new = "".join(out)
if new == src:
    sys.exit(0)
def valves(d):
    r = []
    for th in (d or {}).get("thermostats") or []:
        for k, lst in ((th or {}).get("onoffvalves") or {}).items():
            r += [(th.get("name"), k, v if isinstance(v, str) else v.get("name")) for v in lst or []]
    return r
old_v, new_d = valves(yaml.safe_load(src)), yaml.safe_load(new)
ok = valves(new_d) == old_v and all(isinstance(v, dict) for th in new_d.get("thermostats") or []
                                   for lst in ((th or {}).get("onoffvalves") or {}).values() for v in lst or [])
if not ok:
    sys.exit(1)
open(p + ".prima-della-migrazione", "w").write(src)
open(p, "w").write(new)
print(f"  habapp:   params/thermo.yml, {len(old_v)} valvole on/off nel formato del codice 25.12 (- name: ...)")
PY
  fi
  # Carichi "type: NC": nel codice nativo, 24.11 e 25.04 il listener stava
  # sull'item di nome "ON" e l'inversione NC non girava mai (OFF = staccato,
  # come NO). Nel codice 25.12.x gira, e sullo stesso item: il carico commuta
  # all'infinito (Redmine #303). NO conserva quello che l'impianto ha sempre fatto.
  local l="$h/params/loads.yml"
  if [[ -f "$l" ]] && grep -qE "^[[:space:]-]*type:[[:space:]]*['\"]?NC['\"]?[[:space:]]*(#.*)?$" "$l"; then
    cp -p "$l" "$l.prima-della-migrazione"
    sed -i -E "s/^([[:space:]-]*type:[[:space:]]*)['\"]?NC['\"]?[[:space:]]*(#.*)?$/\1'NO'  # era NC, mai applicato dal codice precedente (Redmine #303)/" "$l"
    log "  habapp:   params/loads.yml, carichi NC -> NO (l'inversione NC non e' mai girata, #303)"
  fi
  chown -R "$OH_UID:$OH_GID" "$h"
  return 0
}

run_docker_migration() {
  command -v docker &>/dev/null || die "docker non installato"
  docker info &>/dev/null || die "Docker non attivo. systemctl start docker.service"

  # ── Container del vecchio stack, per servizio del controller (Redmine #278) ──
  local -A CT_OF=()
  local OBSOLETE_CT=() OLD_PROJECT="" n s
  while IFS= read -r n; do
    [[ -n "$n" ]] || continue
    s=$(ctrl_service_of "$n")
    # docker-socket-proxy col POST acceso da' l'API di Docker a ogni container
    # della rete "domotica" (Redmine #779): si toglie anche se ha un altro nome
    if [[ "$s" == frontail ]] \
       || [[ -z "$s" && "$(docker inspect -f '{{.Config.Image}}' "$n" 2>/dev/null)" == *socket-proxy* ]]; then
      OBSOLETE_CT+=("$n")
    elif [[ -n "$s" && -z "${CT_OF[$s]:-}" ]]; then CT_OF[$s]="$n"; fi
  done < <(docker ps --format '{{.Names}}')

  # ── Rileva il vecchio compose: prima quello del container openhab (anche dentro
  # Portainer), poi i percorsi soliti ──
  if [[ -n "${CT_OF[openhab]:-}" ]]; then
    OLD_PROJECT=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "${CT_OF[openhab]}" 2>/dev/null || true)
    local cf
    cf=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "${CT_OF[openhab]}" 2>/dev/null | cut -d, -f1 || true)
    if [[ -z "$OLD_COMPOSE_PATH" && -n "$cf" && -f "$cf" ]]; then OLD_COMPOSE_PATH="$cf"; fi
    find_portainer_compose "$cf"
  fi
  if [[ -z "$OLD_COMPOSE_PATH" ]]; then
    for candidate in \
      /opt/docker_store/docker-compose-arfea-2.yml \
      /opt/docker_store/docker-compose-arfea.yml \
      /opt/docker_store/docker-compose.yml \
      /opt/docker-compose-arfea-2.yml \
      /home/openhab/docker-compose-arfea-2.yml \
      /root/docker-compose-arfea-2.yml
    do
      [[ -f "$candidate" ]] && { OLD_COMPOSE_PATH="$candidate"; break; }
    done
  fi
  if [[ -z "$OLD_COMPOSE_PATH" || ! -f "$OLD_COMPOSE_PATH" ]]; then
    echo "ATTENZIONE: vecchio docker-compose non trovato."
    read -r -p "Procedere comunque (solo stop container + setup controller)? (s/n): " yn
    [[ "$yn" =~ ^[SsYy] ]] || exit 0
    OLD_COMPOSE_PATH=""
  fi

  echo ""
  echo "════════════════════════════════════════════════════════════"
  echo "   MIGRAZIONE verso arfea-controller  (sorgente: DOCKER)"
  echo "════════════════════════════════════════════════════════════"
  echo ""
  echo "Vecchio compose: ${OLD_COMPOSE_PATH:-(non trovato)}${OLD_PROJECT:+  (progetto $OLD_PROJECT)}"
  local PORTAINER_LIST; PORTAINER_LIST=$(portainer_containers | tr '\n' ' ')
  [[ -z "$PORTAINER_LIST" ]] || echo "Portainer ($PORTAINER_LIST): viene tolto, con immagine e dati (restano nel backup)"
  echo "Tarball:         $TARBALL_PATH"
  echo ""

  local MANAGED_NAMES="openhab habapp zwave-js-ui zigbee2mqtt node-red mosquitto samba docker-socket-proxy"
  local ACTIVE=""
  for name in $MANAGED_NAMES; do
    if [[ -n "${CT_OF[$name]:-}" ]]; then
      ACTIVE="$ACTIVE $name"
      [[ "${CT_OF[$name]}" == "$name" ]] || echo "  $name  <-  container ${CT_OF[$name]}"
    fi
  done
  for n in "${OBSOLETE_CT[@]}"; do echo "  $n: non serve piu' (nessun servizio nel controller), viene tolto"; done
  # Container del vecchio progetto che il controller non gestisce (es. la MariaDB
  # di Undici dentro lo stack): restano accesi, e il progetto non si chiude con
  # un "down", che li toglierebbe (Redmine #281)
  local KEEP_CT=()
  if [[ -n "$OLD_PROJECT" ]]; then
    while IFS= read -r n; do
      [[ -n "$n" ]] || continue
      if [[ " ${CT_OF[*]} ${OBSOLETE_CT[*]} " != *" $n "* ]] && [[ -z "$(portainer_containers | grep -x "$n" || true)" ]]; then
        KEEP_CT+=("$n")
      fi
    done < <(docker ps -a --filter "label=com.docker.compose.project=$OLD_PROJECT" --format '{{.Names}}')
  fi
  for n in "${KEEP_CT[@]}"; do echo "  $n: non e' un servizio del controller, resta acceso"; done

  inspect_devices_running() {
    docker inspect "$1" 2>/dev/null | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    if d:
        for dev in (d[0]['HostConfig'].get('Devices') or []):
            print(f\"{dev['PathOnHost']}:{dev['PathInContainer']}\")
except Exception:
    pass
" || true
  }
  parse_compose_services() {
    python3 -c "
import yaml, sys
try:
    with open('$1') as f:
        cfg = yaml.safe_load(f)
    for name, svc in (cfg.get('services') or {}).items():
        print(svc.get('container_name') or name)
except Exception as e:
    sys.stderr.write(str(e))
"
  }
  parse_compose_devices() {
    python3 -c "
import yaml, sys
try:
    with open('$1') as f:
        cfg = yaml.safe_load(f)
    for name, svc in (cfg.get('services') or {}).items():
        cn = svc.get('container_name') or name
        for d in (svc.get('devices') or []):
            if isinstance(d, str):
                parts = d.split(':')
                if len(parts) >= 2:
                    print(f\"{cn}|{parts[0]}:{parts[1]}\")
except Exception as e:
    sys.stderr.write(str(e))
"
  }

  parse_compose_openhab_image() {
    python3 -c "
import yaml, sys
try:
    with open('$1') as f:
        cfg = yaml.safe_load(f)
    for name, svc in (cfg.get('services') or {}).items():
        if (svc.get('container_name') or name) == 'openhab' and svc.get('image'):
            print(svc['image'])
            break
except Exception as e:
    sys.stderr.write(str(e))
"
  }

  if [[ -z "$ACTIVE" && -n "$OLD_COMPOSE_PATH" ]]; then
    echo "Nessun container attivo. Analizzo il vecchio compose..."
    for cn in $(parse_compose_services "$OLD_COMPOSE_PATH"); do
      cn=$(svc_alias "$cn")
      if [[ -n "$cn" ]] && echo "$MANAGED_NAMES" | tr ' ' '\n' | grep -qx "$cn"; then ACTIVE="$ACTIVE $cn"; fi
    done
  fi
  echo "Container rilevati:$ACTIVE"
  echo ""

  # ── Device paths ──
  # Si conserva il mapping intero host:container, non solo il lato host: la config
  # del servizio (serial.port di zigbee2mqtt, zwave.port di zwave-js-ui) punta al
  # percorso DENTRO il container. Forzare /dev/zigbee su un impianto che usava
  # /dev/ttyUSB0 lasciava zigbee2mqtt senza chiavetta (Redmine #260).
  local ZWAVE_DEVICE="" ZIGBEE_DEVICE=""
  local OPENHAB_DEVICES=()
  if [[ -n "${CT_OF[zwave-js-ui]:-}" ]]; then
    ZWAVE_DEVICE=$(inspect_devices_running "${CT_OF[zwave-js-ui]}" | head -1)
  fi
  if [[ -n "${CT_OF[zigbee2mqtt]:-}" ]]; then
    ZIGBEE_DEVICE=$(inspect_devices_running "${CT_OF[zigbee2mqtt]}" | head -1)
  fi
  if [[ -n "${CT_OF[openhab]:-}" ]]; then
    while IFS= read -r line; do
      [[ -n "$line" ]] && OPENHAB_DEVICES+=("${line}:rwm")
    done < <(inspect_devices_running "${CT_OF[openhab]}")
  fi
  if [[ -n "$OLD_COMPOSE_PATH" ]]; then
    while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      local cn="${line%%|*}" dev="${line##*|}"
      case "$(svc_alias "$cn")" in
        zwave-js-ui) [[ -z "$ZWAVE_DEVICE" ]] && ZWAVE_DEVICE="$dev" ;;
        zigbee2mqtt) [[ -z "$ZIGBEE_DEVICE" ]] && ZIGBEE_DEVICE="$dev" ;;
        openhab)
          if ! printf '%s\n' "${OPENHAB_DEVICES[@]}" | grep -q "^${dev}:rwm$"; then
            OPENHAB_DEVICES+=("${dev}:rwm")
          fi ;;
      esac
    done < <(parse_compose_devices "$OLD_COMPOSE_PATH")
  fi

  # Lato host per by-id, dove il tty ne ha uno (Redmine #243, #278)
  [[ -z "$ZWAVE_DEVICE" ]] || ZWAVE_DEVICE=$(stable_dev_map "$ZWAVE_DEVICE")
  [[ -z "$ZIGBEE_DEVICE" ]] || ZIGBEE_DEVICE=$(stable_dev_map "$ZIGBEE_DEVICE")
  local i
  for i in "${!OPENHAB_DEVICES[@]}"; do OPENHAB_DEVICES[$i]=$(stable_dev_map "${OPENHAB_DEVICES[$i]}"); done

  echo "Device paths rilevati:"
  echo "  Z-Wave:   ${ZWAVE_DEVICE:-(nessuno)}"
  echo "  Zigbee:   ${ZIGBEE_DEVICE:-(nessuno)}"
  echo "  OpenHAB:  ${OPENHAB_DEVICES[*]:-(nessuno)}"
  echo ""

  # Immagine OpenHAB da conservare (Redmine #190): container, poi vecchio compose.
  # Un tag mobile (latest, milestone, snapshot) o assente non dice che versione
  # giri, e al primo pull porterebbe una versione diversa da quella dell'userdata:
  # in quel caso vale la versione scritta nell'userdata.
  local OPENHAB_IMAGE_DETECTED
  OPENHAB_IMAGE_DETECTED=$(docker inspect "${CT_OF[openhab]:-openhab}" --format '{{.Config.Image}}' 2>/dev/null || echo "")
  if [[ -z "$OPENHAB_IMAGE_DETECTED" && -n "$OLD_COMPOSE_PATH" ]]; then
    OPENHAB_IMAGE_DETECTED=$(parse_compose_openhab_image "$OLD_COMPOSE_PATH")
  fi
  local oh_tag=""
  [[ "$OPENHAB_IMAGE_DETECTED" == *:* ]] && oh_tag="${OPENHAB_IMAGE_DETECTED##*:}"
  if [[ ! "$oh_tag" =~ ^[0-9]+\.[0-9]+ ]]; then
    local oh_ver; oh_ver=$(openhab_userdata_version)
    if [[ -n "$oh_ver" ]]; then
      [[ -n "$OPENHAB_IMAGE_DETECTED" ]] && echo "Tag mobile ($OPENHAB_IMAGE_DETECTED): uso la versione dell'userdata, $oh_ver"
      OPENHAB_IMAGE_DETECTED="openhab/openhab:$oh_ver"
    fi
  fi
  # OpenHAB 3.x non si conserva: col controller non girano ne' HABApp 25 ne' le
  # regole JS ARFEA. Si passa all'immagine del template (l'userdata la aggiorna
  # OpenHAB al primo avvio) con le correzioni del flusso nativo. Redmine #278.
  local OH_UPGRADE=false oh_major="${OPENHAB_IMAGE_DETECTED##*:}"
  oh_major="${oh_major%%.*}"
  case "${MIGRATE_OH_UPGRADE:-auto}" in
    1|si|yes) OH_UPGRADE=true ;;
    0|no) OH_UPGRADE=false ;;
    *) if [[ "$oh_major" =~ ^[0-9]+$ ]] && (( oh_major < 4 )); then OH_UPGRADE=true; fi ;;
  esac
  if $OH_UPGRADE && [[ -n "$OPENHAB_IMAGE_DETECTED" ]]; then
    echo "OpenHAB $OPENHAB_IMAGE_DETECTED: passa all'immagine del template (upgrade dell'userdata al primo avvio)"
    OPENHAB_IMAGE_DETECTED=""
  elif [[ -n "$OPENHAB_IMAGE_DETECTED" ]]; then
    echo "Immagine OpenHAB conservata: $OPENHAB_IMAGE_DETECTED"
  else
    warn "versione di OpenHAB non rilevata: resterà l'immagine del template e OpenHAB aggiornerà l'userdata al primo avvio."
  fi

  # Config HABApp del vecchio container, se non e' gia' dove la cerca il controller
  local OLD_HABAPP_CFG=""
  if [[ -n "${CT_OF[habapp]:-}" ]]; then
    OLD_HABAPP_CFG=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/habapp/config"}}{{.Source}}{{end}}{{end}}' "${CT_OF[habapp]}" 2>/dev/null || true)
    if [[ -n "$OLD_HABAPP_CFG" && "$(readlink -f "$OLD_HABAPP_CFG")" != "$(readlink -f "$DEST/conf/habapp" 2>/dev/null)" ]]; then
      echo "Config HABApp: $OLD_HABAPP_CFG -> $DEST/conf/habapp"
    else
      OLD_HABAPP_CFG=""
    fi
  fi
  # Node-RED: se la major in uso e' diversa da quella del template resta la sua
  # immagine (i nodi aggiuntivi in /data sono compilati per il suo Node).
  local NODERED_KEEP=""
  if [[ -n "${CT_OF[node-red]:-}" ]]; then
    local nrv nrt
    nrv=$(docker exec "${CT_OF[node-red]}" sh -c 'grep -m1 "\"version\"" /usr/src/node-red/node_modules/node-red/package.json' 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || true)
    nrt=$(tar -xJOf "$TARBALL_PATH" arfea-controller/config/arfea.yml 2>/dev/null | template_image_of /dev/stdin node-red || true)
    nrt="${nrt##*:}"
    if [[ -n "$nrv" && -n "$nrt" && "${nrv%%.*}" != "${nrt%%.*}" ]]; then
      NODERED_KEEP="nodered/node-red:$nrv"
      echo "Node-RED $nrv: resta alla sua versione ($NODERED_KEEP), il template ha la $nrt"
    fi
  fi
  # zigbee2mqtt: stessa regola. Da 1.x a 2.x converte la configurazione e cambia
  # l'API MQTT (disponibilita', payload legacy) che usano i thing di OpenHAB: su un
  # impianto girava la 1.41 e il template ha la 2.x. Il salto si fa dalla release,
  # dopo aver letto le note di rilascio e provato i thing.
  local Z2M_KEEP=""
  if [[ -n "${CT_OF[zigbee2mqtt]:-}" ]]; then
    local zv zt
    zv=$(docker exec "${CT_OF[zigbee2mqtt]}" sh -c 'grep -m1 "\"version\"" /app/package.json' 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || true)
    zt=$(tar -xJOf "$TARBALL_PATH" arfea-controller/config/arfea.yml 2>/dev/null | template_image_of /dev/stdin zigbee2mqtt || true)
    zt="${zt##*:}"
    if [[ -n "$zv" && -n "$zt" && "${zv%%.*}" != "${zt%%.*}" ]]; then
      Z2M_KEEP="koenkk/zigbee2mqtt:$zv"
      echo "zigbee2mqtt $zv: resta alla sua versione ($Z2M_KEEP), il template ha la $zt"
    fi
  fi
  if [[ -n "${CT_OF[node-red]:-}" && "$(docker inspect -f '{{.HostConfig.NetworkMode}}' "${CT_OF[node-red]}" 2>/dev/null)" == host ]]; then
    NODERED_WAS_HOST=1
  fi
  # IP del container openhab sulla vecchia rete: altri container (Node-RED) lo
  # chiamano per indirizzo, e col controller OpenHAB sta sulla rete dell'host.
  OLD_OH_IP=""
  if [[ -n "${CT_OF[openhab]:-}" ]]; then
    OLD_OH_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "${CT_OF[openhab]}" 2>/dev/null | awk '{print $1}' || true)
  fi
  echo ""

  # shellcheck disable=SC2034  # letta da check_disk_space
  DOCKER_IMG_SVCS="$ACTIVE"
  if ! $OH_UPGRADE; then DOCKER_IMG_SVCS="${DOCKER_IMG_SVCS/ openhab/}"; fi
  if [[ -n "$NODERED_KEEP" ]] && docker image inspect "$NODERED_KEEP" &>/dev/null; then
    DOCKER_IMG_SVCS="${DOCKER_IMG_SVCS/ node-red/}"
  fi
  if [[ -n "$Z2M_KEEP" ]] && docker image inspect "$Z2M_KEEP" &>/dev/null; then
    DOCKER_IMG_SVCS="${DOCKER_IMG_SVCS/ zigbee2mqtt/}"
  fi
  check_disk_space docker

  OH_WEAK_USERS=$(weak_openhab_users "$DEST/userdata/jsondb/users.json")
  if [[ -n "$OH_WEAK_USERS" ]]; then
    echo "OpenHAB: password banale per $OH_WEAK_USERS: viene cambiata (la nuova in .credentials del controller)"
    echo ""
  fi
  if [[ " $ACTIVE " == *" samba "* ]]; then
    echo "Samba: si ferma, sul controller non c'e' piu' (i file via SSH/SFTP)"
    echo ""
  fi
  echo "OPERAZIONI CHE VERRANNO ESEGUITE:"
  echo "  1) Backup completo di /opt/docker_store/"
  echo "  2) Stop dei container attivi (i dati NON vengono toccati)"
  echo "  3) Estrazione tarball arfea-controller"
  echo "  4) Configurazione arfea.yml con servizi rilevati + API key generata"
  echo "  5) Avvio del nuovo stack"
  echo ""
  read -r -p "Procedere? (s/n): " confirm
  [[ "$confirm" =~ ^[SsYy] ]] || { echo "Annullato."; exit 0; }
  if [[ " $ACTIVE " == *" samba "* ]]; then decide_samba; fi

  ensure_compose_buildx
  ensure_docker_runs
  ensure_ufw_loopback

  # 1. Backup
  echo ""
  log "[1/5] Backup..."
  backup_docker_store
  [[ -f "$BACKUP_FILE" ]] || die "backup fallito"

  # 2. Stop container vecchi (prima si annotano le subnet delle loro reti: gli IP
  # dei container scritti nelle config vanno corretti, Redmine #273)
  collect_old_subnets
  echo ""
  log "[2/5] Stop container vecchi..."
  if [[ -n "$OLD_COMPOSE_PATH" && ${#KEEP_CT[@]} -eq 0 ]]; then
    # shellcheck disable=SC2086
    ( cd "$(dirname "$OLD_COMPOSE_PATH")" && docker compose ${OLD_PROJECT:+-p "$OLD_PROJECT"} -f "$OLD_COMPOSE_PATH" down 2>/dev/null ) || true
  elif [[ ${#KEEP_CT[@]} -gt 0 ]]; then
    log "Vecchio progetto non chiuso: restano accesi ${KEEP_CT[*]}"
  fi
  for c in $ACTIVE "${CT_OF[@]}" "${OBSOLETE_CT[@]}"; do
    docker stop "$c" >/dev/null 2>&1 || true
    docker rm -f "$c" >/dev/null 2>&1 || true
  done
  log "Container vecchi rimossi"
  remove_portainer

  # 3. Estrai tarball
  echo ""
  log "[3/5] Estrazione tarball arfea-controller..."
  extract_tarball
  # Skeleton OpenHAB (arfea.items, regole JS ARFEA, script, cont-init.d): lo porta
  # l'OTA del controller, ma solo a un aggiornamento di versione; senza, un impianto
  # migrato restava senza item e regole ARFEA fino al primo OTA (Redmine #260).
  deploy_arfea_skeleton
  if [[ -n "$OLD_HABAPP_CFG" ]]; then
    if [[ -f "$DEST/conf/habapp/config.yml" ]]; then
      warn "c'e' gia' una config HABApp in $DEST/conf/habapp: tengo quella, $OLD_HABAPP_CFG resta dov'e'"
    else
      log "  habapp:   $OLD_HABAPP_CFG -> $DEST/conf/habapp"
      mkdir -p "$DEST/conf/habapp"; cp -a "$OLD_HABAPP_CFG"/. "$DEST/conf/habapp"/
    fi
  fi
  [[ -z "${CT_OF[habapp]:-}" ]] || fix_habapp_config
  # Ritocchi validi per ogni versione: doppioni di arfea.items nel JSONDB, JS
  # Scripting per le regole ARFEA, strategia default nei .persist (OpenHAB 5.1+)
  dedupe_managed_items
  ensure_jsscripting_addon
  fix_persist_default
  if $OH_UPGRADE; then
    fix_jython_paths
    collect_upgrade_notes
  fi
  fix_weak_openhab_users "$DEST/userdata/jsondb/users.json"
  chown -R "$OH_UID:$OH_GID" "$DEST/conf" "$DEST/userdata/jsondb" 2>/dev/null || true

  # 4. Configura arfea.yml
  echo ""
  log "[4/5] Configurazione arfea.yml..."
  local YML="$DATA_PATH/arfea-controller/config/arfea.yml"
  configure_yml_base "$YML"

  for name in $ACTIVE; do
    case "$name" in
      docker-socket-proxy) ;;
      habapp|node-red) enable_service "$name" "$YML" ;;
      zwave-js-ui)  enable_service "zwave-js-ui" "$YML" ;;
      zigbee2mqtt)  enable_service "zigbee2mqtt" "$YML" ;;
      mosquitto)    enable_service "mosquitto" "$YML" ;;
    esac
  done

  # La riga d'esempio del template si riconosce per forma, non per seriale: il
  # tarball puo' venire da una versione col seriale vecchio o col segnaposto.
  [[ -n "$ZWAVE_DEVICE" ]]  && sed -i "s|\"/dev/ttyACM0:/dev/zwave\"|\"${ZWAVE_DEVICE}\"|" "$YML"
  [[ -n "$ZIGBEE_DEVICE" ]] && sed -i -E "s|\"/dev/serial/by-id/usb-ITEAD_SONOFF_Zigbee_3\.0_USB_Dongle_Plus_V2_[^\":]*:/dev/zigbee\"|\"${ZIGBEE_DEVICE}\"|" "$YML"
  local want
  for want in "$ZWAVE_DEVICE" "$ZIGBEE_DEVICE"; do
    [[ -z "$want" ]] || grep -qF "$want" "$YML" \
      || warn "mapping $want non scritto in arfea.yml: impostalo dalla Web UI (Impianto → Dispositivi)"
  done

  if [[ ${#OPENHAB_DEVICES[@]} -gt 0 ]]; then
    local devices_block="    devices:"
    for dev in "${OPENHAB_DEVICES[@]}"; do
      devices_block="${devices_block}\n      - \"${dev}\""
    done
    awk -v devs="$devices_block" '
      /network_mode: host/ && !done { print; printf "%s\n", devs; done=1; next }
      { print }
    ' "$YML" > "${YML}.tmp" && mv "${YML}.tmp" "$YML"
  fi

  if [[ -n "$OPENHAB_IMAGE_DETECTED" ]]; then
    if set_openhab_image "$YML" "$OPENHAB_IMAGE_DETECTED"; then
      log "Immagine openhab conservata in arfea.yml: $OPENHAB_IMAGE_DETECTED (l'upgrade si fa dopo, dalla Web UI)"
    else
      warn "non sono riuscito a scrivere l'immagine openhab in arfea.yml: controlla il blocco openhab."
    fi
  fi
  if [[ -n "$NODERED_KEEP" ]]; then
    if set_service_image "$YML" node-red "$NODERED_KEEP"; then
      UPGRADE_NOTES+=("Node-RED resta a $NODERED_KEEP: l'aggiornamento del template si fa dalla release, dopo aver provato i flow")
    else
      warn "immagine di Node-RED non scritta in arfea.yml: controlla il blocco node-red"
    fi
  fi
  if [[ -n "$Z2M_KEEP" ]]; then
    if set_service_image "$YML" zigbee2mqtt "$Z2M_KEEP"; then
      UPGRADE_NOTES+=("zigbee2mqtt resta a $Z2M_KEEP: il passaggio alla major del template si fa dalla release, dopo le note di rilascio e una prova dei thing")
    else
      warn "immagine di zigbee2mqtt non scritta in arfea.yml: controlla il blocco zigbee2mqtt"
    fi
  fi
  log "arfea.yml configurato (API key: $ARFEA_API_KEY)"
  fix_container_ip_refs
  fix_zigbee_frontend_port
  zigbee_network_note
  deasy_backup_exclude
  run_migrate_hook

  # 5. Avvia stack
  echo ""
  log "[5/5] Build e avvio arfea-controller..."
  ( cd "$DATA_PATH/arfea-controller" && docker compose build && docker compose up -d )
  wait_openhab_running
  import_arfea_ui
  setup_deasy
  check_socket_proxy_gone

  local CRED_FILE; CRED_FILE=$(save_credentials)
  echo ""
  echo "═══════════════════════════════════════════════════════════════"
  echo "   MIGRAZIONE COMPLETATA (sorgente: DOCKER)"
  echo "═══════════════════════════════════════════════════════════════"
  echo ""
  echo "  API Key arfea-controller:  $ARFEA_API_KEY"
  echo "  Backup pre-migrazione:     ${BACKUP_FILE:-(nessuno)}"
  echo "  Credenziali salvate in:    $CRED_FILE"
  echo ""
  echo "  Web UI arfea-controller:   http://<IP>:8888"
  echo "  OpenHAB:                   http://<IP>:8080"
  echo ""
  echo "  Stato container:"
  docker ps --format '  {{.Names}}: {{.Status}}'
  echo ""
  echo "  Vecchio compose: ${OLD_COMPOSE_PATH:-N/A}"
  echo "    (puoi rinominarlo/spostarlo per evitare avvii accidentali)"
  [[ -z "$PORTAINER_LIST" ]] || echo "  Portainer tolto ($PORTAINER_LIST): i suoi dati sono nel backup"
  echo ""
  if [[ ${#UPGRADE_NOTES[@]} -gt 0 ]]; then
    echo "  DA VERIFICARE A MANO:"
    for n in "${UPGRADE_NOTES[@]}"; do echo "    - $n"; done
    echo ""
  fi
  if [[ -n "$BACKUP_FILE" ]]; then
    echo "  In caso di problemi, ripristina con:"
    echo "    sudo systemctl disable --now arfea-controller-guard.timer   # se no ricrea il controller"
    echo "    cd $DATA_PATH/arfea-controller && docker compose down"
    echo "    sudo rm -rf $DATA_PATH"
    echo "    sudo tar -xzf $BACKUP_FILE -C /opt"
    echo "    cd <dir-vecchio-compose> && docker compose -f ${OLD_COMPOSE_PATH:-<compose>} up -d"
  fi
  echo ""
}

# ═════════════════════════════════════════════════════════════════════════════
# FLUSSO B — MIGRAZIONE DA OPENHAB NATIVO (nuovo)
# ═════════════════════════════════════════════════════════════════════════════

# Ferma i servizi nativi (prima della copia dati e del boot Docker).
stop_native_services() {
  local u
  for u in "${STOP_UNITS[@]}"; do
    log "  systemctl stop $u"
    systemctl stop "$u" 2>/dev/null || true
  done
  local p
  for p in "${KILL_PROCS[@]}"; do
    log "  pkill -f $p"
    pkill -f "$p" 2>/dev/null || true
  done
}

# Disabilita i servizi nativi (solo a migrazione riuscita): niente autostart.
disable_native_services() {
  local u
  for u in "${STOP_UNITS[@]}"; do
    log "  systemctl disable $u"
    systemctl disable "$u" 2>/dev/null || true
    systemctl stop "$u" 2>/dev/null || true
  done
}

# Rimuove i banner/MOTD lasciati da openhabian che, senza openHAB nativo, danno
# errore al login SSH (es. "FireMotD: command not found",
# "sed: can't read /var/lib/openhab2/etc/version.properties", welcome openHAB).
# Tutto reversibile: i file toccati vengono copiati nel backup prima di agire.
cleanup_login_banners() {
  local ts bak
  ts=$(date +%Y%m%d_%H%M%S)
  bak="$DATA_PATH/arfea-controller/backups/login-banners-$ts"
  mkdir -p "$bak"
  local touched=false

  # 1) script di login openhabian in /etc/profile.d e /etc/update-motd.d
  #    (FireMotD, lettura version.properties, welcome openHAB, ...)
  local pat='FireMotD|version\.properties|openhabian|openhab'
  local dir f
  for dir in /etc/profile.d /etc/update-motd.d; do
    [[ -d "$dir" ]] || continue
    while IFS= read -r f; do
      [[ -f "$f" ]] || continue
      touched=true
      mkdir -p "$bak$dir"
      cp -a "$f" "$bak$dir/" 2>/dev/null || true
      if [[ "$dir" == /etc/update-motd.d ]]; then
        chmod -x "$f" 2>/dev/null || true            # basta togliere l'eseguibile
        log "  banner: disattivato $f"
      else
        mv "$f" "$f.disabled-arfea"                  # profile.d: rinomino
        log "  banner: disattivato $f"
      fi
    done < <(grep -rilE "$pat" "$dir" 2>/dev/null || true)
  done

  # 2) /etc/motd statico con il banner openHAB
  if [[ -f /etc/motd ]] && grep -qiE 'openhab|openhabian' /etc/motd; then
    cp -a /etc/motd "$bak/etc-motd" 2>/dev/null || true
    : > /etc/motd
    touched=true
    log "  banner: svuotato /etc/motd"
  fi

  # 3) il ~/.bash_profile di openHABian: carica /opt/openhabian/functions/helpers.bash
  #    e stampa il logo con la versione dell'OpenHAB nativo. Togliere le sue righe di
  #    FireMotD e version.properties non bastava: al login restavano
  #    "openhab3_is_installed: command not found" e il logo vuoto (Redmine #399).
  #    Si rinomina: bash torna a ~/.profile, che lui stesso caricava in fondo
  local h
  for h in /root /home/*; do
    f="$h/.bash_profile"
    if [[ -f "$f" ]] && grep -qF /opt/openhabian "$f"; then
      cp -a "$f" "$bak/$(echo "$f" | tr / _)" 2>/dev/null || true
      if mv "$f" "$f.disabled-arfea"; then
        touched=true
        log "  banner: disattivato $f"
      fi
    fi
  done

  # 4) righe che invocano FireMotD / version.properties nei bashrc/profile
  local files=(/etc/bash.bashrc /etc/profile)
  for h in /root /home/*; do
    [[ -d "$h" ]] || continue
    files+=("$h/.bashrc" "$h/.profile" "$h/.bash_profile")
  done
  for f in "${files[@]}"; do
    [[ -f "$f" ]] || continue
    if grep -qE 'FireMotD|version\.properties' "$f"; then
      cp -a "$f" "$bak/$(echo "$f" | tr / _)" 2>/dev/null || true
      sed -i -E '/FireMotD/d; /version\.properties/d' "$f"
      touched=true
      log "  banner: ripulite righe in $f"
    fi
  done

  if $touched; then
    log "Banner di login openhabian rimossi (backup in $bak)"
  else
    log "Nessun banner di login openhabian da rimuovere."
  fi
}

# Individua la cartella di config HABApp nativa (da ExecStart o path comuni).
detect_habapp_config() {
  local dir="" exec_line
  if [[ -n "$NAT_HABAPP_UNIT" ]]; then
    exec_line=$(systemctl cat "$NAT_HABAPP_UNIT" 2>/dev/null | grep -E '^\s*ExecStart=' | head -1 || true)
    dir=$(echo "$exec_line" | grep -oE '(-c|--config)[= ]+[^ ]+' | grep -oE '/[^ ]+' | head -1 || true)
  fi
  if [[ -z "$dir" ]]; then
    for c in "$CONF/habapp" /etc/openhab/habapp /etc/openhab2/habapp /opt/habapp/config /opt/habapp /etc/habapp; do
      if [[ -f "$c/config.yml" || -d "$c/rules" ]]; then dir="$c"; break; fi
    done
  fi
  echo "$dir"
}

# Copia i dati OpenHAB nativi nella struttura Docker (owner 9001:9001).
copy_native_data() {
  mkdir -p "$DEST"/{conf,userdata,addons,cont-init.d}

  local have_rsync=false; command -v rsync &>/dev/null && have_rsync=true

  # conf -> /openhab/conf. Se la config HABApp buona e' quella del container
  # compagno e sta gia' in $DEST/conf/habapp, la si mette da parte durante la
  # copia: quella in $CONF/habapp e' dell'unita' nativa, spesso vecchia, e la
  # sovrascriverebbe (token e parametri compresi, Redmine #273).
  local keep_habapp=""
  if [[ -n "$COMPANION_HABAPP_CFG" && -d "$DEST/conf/habapp" \
        && "$(readlink -f "$COMPANION_HABAPP_CFG")" == "$(readlink -f "$DEST/conf/habapp")" ]]; then
    keep_habapp=$(mktemp -d)
    mv "$DEST/conf/habapp" "$keep_habapp/habapp"
  fi
  if [[ -d "$CONF" ]]; then
    log "  conf:     $CONF -> $DEST/conf"
    if $have_rsync; then rsync -a "$CONF"/ "$DEST/conf"/
    else cp -a "$CONF"/. "$DEST/conf"/; fi
  fi
  if [[ -n "$keep_habapp" ]]; then
    rm -rf "$DEST/conf/habapp"
    mv "$keep_habapp/habapp" "$DEST/conf/habapp"; rmdir "$keep_habapp"
    log "  habapp:   tenuta la config del container HABApp ($DEST/conf/habapp), non quella nativa"
  fi
  copy_companion_data
  fix_jython_paths

  # userdata -> /openhab/userdata (escludo cache/tmp/logs: rigenerati e legati
  # alla versione; vanno ripuliti in fase di upgrade)
  if [[ -d "$USERDATA" ]]; then
    log "  userdata: $USERDATA -> $DEST/userdata (escludo cache/tmp/logs)"
    if $have_rsync; then
      rsync -a --exclude 'cache' --exclude 'tmp' --exclude 'logs' "$USERDATA"/ "$DEST/userdata"/
    else
      cp -a "$USERDATA"/. "$DEST/userdata"/
      rm -rf "$DEST/userdata/cache" "$DEST/userdata/tmp" "$DEST/userdata/logs"
    fi
  fi

  # userdata/logs deve esistere PRIMA del primo avvio. L'entrypoint openhab lo
  # crea (copiando dist/userdata) solo se la userdata e' vuota, e dopo la
  # migrazione non lo e' mai. Con userdata a versione diversa dall'immagine
  # parte l'upgrade, che come prima cosa fa "... | tee $OPENHAB_LOGDIR/update.log":
  # senza la dir tee fallisce e, con "set -eu -o pipefail" attivo nell'entrypoint,
  # il container muore prima di avviare openhab.
  mkdir -p "$DEST/userdata/logs"

  # Log di crash JVM lasciati dall'installazione nativa: inutili e finirebbero
  # nel tar di backup che l'upgrade crea in userdata/backup.
  rm -f "$DEST/userdata"/hs_err_pid*.log

  # Config di Felix FileInstall col percorso nativo degli addon (nome a UUID,
  # Karaf 4.3 di OpenHAB 3.x): il FeatureInstaller legge la cartella degli addon
  # da li', nel container non esiste e nessun addon si installa piu' (Redmine
  # #286). Quella giusta (fileinstall~deploy, /openhab/addons) la crea Karaf.
  local fic fibak="$DATA_PATH/arfea-controller/backups/fileinstall-nativo-$(date +%Y%m%d_%H%M%S)"
  for fic in "$DEST/userdata/config/org/apache/felix/fileinstall"/*.config; do
    [[ -f "$fic" ]] || continue
    if grep -qE '^felix\.fileinstall\.dir="?/(usr/share|var/lib|etc)/openhab' "$fic"; then
      mkdir -p "$fibak"; mv "$fic" "$fibak/"
      log "  userdata: config FileInstall col percorso nativo ($(basename "$fic")) messa da parte in $fibak"
    fi
  done

  # addons manuali (kar/jar). NON il pacchetto della distribuzione
  # (openhab-addons-X.Y.Z.kar del pacchetto deb openhab-addons, ~360 MB): è
  # della versione nativa, e il container con un OpenHAB più nuovo se lo
  # troverebbe accanto al suo. Quello giusto lo scarica il controller
  # (app/addons.py) per la versione in uso (Redmine #233).
  if [[ -d "$ADDONS" ]] && [[ -n "$(ls -A "$ADDONS" 2>/dev/null)" ]]; then
    log "  addons:   $ADDONS -> $DEST/addons (escluso il pacchetto openhab-addons-*.kar)"
    if $have_rsync; then rsync -a --exclude 'openhab-addons-*.kar' "$ADDONS"/ "$DEST/addons"/
    else
      cp -a "$ADDONS"/. "$DEST/addons"/
      rm -f "$DEST/addons"/openhab-addons-*.kar
    fi
  fi

  # HABApp: config nativa -> $DEST/conf/habapp
  if $NAT_HABAPP; then
    local hcfg; hcfg="${COMPANION_HABAPP_CFG:-$(detect_habapp_config)}"
    if [[ -n "$hcfg" && -d "$hcfg" ]]; then
      mkdir -p "$DEST/conf/habapp"
      if [[ "$(readlink -f "$hcfg")" != "$(readlink -f "$DEST/conf/habapp")" ]]; then
        log "  habapp:   $hcfg -> $DEST/conf/habapp"
        if $have_rsync; then rsync -a "$hcfg"/ "$DEST/conf/habapp"/
        else cp -a "$hcfg"/. "$DEST/conf/habapp"/; fi
      fi
      fix_habapp_config
    else
      warn "HABApp attivo ma config non trovata: migra a mano le regole in $DEST/conf/habapp"
    fi
  fi

  # Node-RED nativo: cartella utente (flow, credenziali, nodi aggiunti) nel volume
  # del container. Il container gira come utente 1000 e sulla rete del
  # controller: "localhost" nei flow lo corregge fix_container_ip_refs.
  if $NAT_NODERED; then
    local nru nrdir nrhome
    nru=$(systemctl cat nodered 2>/dev/null | awk -F= '/^[[:space:]]*User=/ {print $2; exit}' || true)
    nrdir=$(systemctl cat nodered 2>/dev/null | grep -oE '(--userDir|-u)[= ]+[^ ]+' | grep -oE '/[^ ]+' | head -1 || true)
    if [[ -z "$nrdir" ]]; then
      nrhome=$(getent passwd "${nru:-root}" | cut -d: -f6)
      nrdir="$nrhome/.node-red"
    fi
    if [[ -f "$nrdir/flows.json" || -n "$(ls "$nrdir"/flows*.json 2>/dev/null)" ]]; then
      log "  node-red: $nrdir -> $DATA_PATH/node-red"
      mkdir -p "$DATA_PATH/node-red"
      if $have_rsync; then rsync -a "$nrdir"/ "$DATA_PATH/node-red"/
      else cp -a "$nrdir"/. "$DATA_PATH/node-red"/; fi
      # Il container usa sempre /data/flows.json (FLOWS dell'immagine), il nativo
      # con un settings.js vecchio usava flows_<hostname>.json: Node-RED partiva
      # col flow vuoto, e i localhost dei flow restavano (Redmine #349).
      local nrflow nrcred
      nrflow=$(grep -oE "^[[:space:]]*flowFile:[[:space:]]*['\"][^'\"/]+['\"]" "$nrdir/settings.js" 2>/dev/null \
               | grep -oE "['\"][^'\"]+['\"]" | tr -d "'\"" | head -1 || true)
      if [[ -z "$nrflow" && -f "$nrdir/flows_$(hostname).json" ]]; then nrflow="flows_$(hostname).json"; fi
      if [[ -n "$nrflow" && "$nrflow" != flows.json && -f "$DATA_PATH/node-red/$nrflow" ]]; then
        if [[ -f "$DATA_PATH/node-red/flows.json" ]]; then
          mv "$DATA_PATH/node-red/flows.json" "$DATA_PATH/node-red/flows.json.non-usato"
        fi
        cp -p "$DATA_PATH/node-red/$nrflow" "$DATA_PATH/node-red/flows.json"
        nrcred="${nrflow%.json}_cred.json"
        if [[ -f "$DATA_PATH/node-red/$nrcred" ]]; then
          cp -p "$DATA_PATH/node-red/$nrcred" "$DATA_PATH/node-red/flows_cred.json"
        fi
        log "  node-red: $nrflow -> flows.json (il container usa sempre flows.json)"
      fi
      chown -R 1000:1000 "$DATA_PATH/node-red"
      NODERED_NATIVE_VER=$(grep -m1 '"version"' /usr/lib/node_modules/node-red/package.json /usr/local/lib/node_modules/node-red/package.json 2>/dev/null \
                           | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
      NODERED_WAS_HOST=1
    else
      warn "Node-RED nativo: flow non trovati in $nrdir, copia a mano la cartella utente in $DATA_PATH/node-red"
    fi
  fi

  chown -R "$OH_UID:$OH_GID" "$DEST"
}

# Aggiunge i file skeleton arfea (integrazione controller) SENZA sovrascrivere
# i file del cliente (no-clobber) + cont-init.d (necessario al container).
deploy_arfea_skeleton() {
  local SK="$DATA_PATH/arfea-controller/skeleton-openhab"
  [[ -d "$SK" ]] || { warn "skeleton-openhab assente nel tarball, salto"; return 0; }
  if [[ -d "$SK/conf" ]]; then
    log "  skeleton conf (no-clobber) -> $DEST/conf"
    cp -rn "$SK/conf/." "$DEST/conf/" 2>/dev/null || true
  fi
  if [[ -d "$SK/cont-init.d" ]]; then
    log "  cont-init.d -> $DEST/cont-init.d"
    cp -r "$SK/cont-init.d/." "$DEST/cont-init.d/"
    chmod 755 "$DEST/cont-init.d/"* 2>/dev/null || true
  fi
  chown -R "$OH_UID:$OH_GID" "$DEST/conf"
  # cont-init.d di root: l'entrypoint di OpenHAB la esegue da root (Redmine #773)
  chown -R root:root "$DEST/cont-init.d"; chmod 755 "$DEST/cont-init.d"
}

# ── Ritocchi alla COPIA dei dati nativi, prima del primo avvio (Redmine #237) ──
# Emersi migrando un impianto da OpenHAB 3.3: senza, l'impianto parte ma con
# pezzi fermi. Toccano solo /opt/docker_store/openhab: l'originale nativo resta.

# Item che il vecchio HABApp ARFEA creava via REST (users_list, send_message,
# send_broadcastmessage, timeSlot, ...) e che ora definisce arfea.items: con
# entrambi, a ogni avvio OpenHAB scarta quelli managed con un warning.
dedupe_managed_items() {
  local items_file="$DEST/conf/items/arfea.items"
  local db="$DEST/userdata/jsondb/org.openhab.core.items.Item.json"
  # OpenHAB 2.x: il file ha ancora il nome vecchio, lo rinomina l'aggiornamento
  # al primo avvio del container, dopo questo script (Redmine #844)
  [[ -f "$db" ]] || db="$DEST/userdata/jsondb/org.eclipse.smarthome.core.items.Item.json"
  [[ -f "$items_file" && -f "$db" ]] || return 0
  python3 - "$items_file" "$db" <<'PY' || warn "item doppioni non tolti dal JSONDB: restano, con un warning a ogni avvio"
import json, re, sys
items_file, db = sys.argv[1:3]
names = set(re.findall(r'^[ \t]*[A-Z][A-Za-z]*(?::\S+)?[ \t]+([A-Za-z_][A-Za-z0-9_]*)',
                       open(items_file).read(), re.M))
data = json.load(open(db))
dup = sorted(k for k in data if k in names)
if dup:
    for k in dup:
        del data[k]
    with open(db, "w") as f:          # stesso inode: owner 9001 conservato
        json.dump(data, f, indent=2)
    print("  item:     tolti dal JSONDB i doppioni di arfea.items: " + " ".join(dup))
PY
}

# JS Scripting: senza, arfea_controller.js e arfea_system.js (widget, fasce
# orarie, festivi) non girano, e nemmeno le trasformazioni JS. Un OpenHAB 3.x
# nativo non ce l'ha: la sua trasformazione "javascript" (Nashorn) sparisce col
# 4.0 e nessuno installa il sostituto.
ensure_jsscripting_addon() {
  local cfg="$DEST/userdata/config/org/openhab/addons.config"
  local cfgfile="$DEST/conf/services/addons.cfg"
  # addons.cfg vince sulla config della UI per le chiavi che definisce
  if [[ -f "$cfgfile" ]] && grep -qE '^[[:space:]]*automation[[:space:]]*=' "$cfgfile"; then
    if ! grep -qE '^[[:space:]]*automation[[:space:]]*=.*jsscripting' "$cfgfile"; then
      sed -i -E 's/^([[:space:]]*automation[[:space:]]*=[[:space:]]*)(.*[^[:space:]])[[:space:]]*$/\1\2,jsscripting/' "$cfgfile"
      log "  addon:    JS Scripting aggiunto in services/addons.cfg"
    fi
    return 0
  fi
  [[ -f "$cfg" ]] || return 0
  grep -qE '^automation="[^"]*jsscripting' "$cfg" && return 0
  if grep -qE '^automation="' "$cfg"; then
    sed -i -E 's/^automation="([^"]*)"/automation="\1,jsscripting"/; s/^automation=",/automation="/' "$cfg"
  else
    echo 'automation="jsscripting"' >> "$cfg"
  fi
  log "  addon:    JS Scripting aggiunto agli addon (serve alle regole ARFEA)"
}

# OpenHAB 5.1 non ha più le strategie di default: "default = ..." in Strategies
# rende il .persist illeggibile e la persistenza si ferma. Si toglie solo se ogni
# voce in Items dichiara già le sue strategie; altrimenti lo si segnala.
PERSIST_TODO=()
fix_persist_default() {
  local f
  for f in "$DEST"/conf/persistence/*.persist; do
    [[ -f "$f" ]] || continue
    grep -qE '^[[:space:]]*default[[:space:]]*=' "$f" || continue
    if python3 - "$f" <<'PY'
import re, sys
text = re.sub(r'/\*.*?\*/|//[^\n]*', '', open(sys.argv[1]).read(), flags=re.S)
m = re.search(r'\bItems\s*\{(.*?)\}', text, re.S)
entries = [l.strip() for l in (m.group(1) if m else '').splitlines() if l.strip()]
sys.exit(0 if all('strategy' in e for e in entries) else 1)
PY
    then
      sed -i -E '/^[[:space:]]*default[[:space:]]*=/d' "$f"
      log "  persist:  tolta la strategia default da $(basename "$f") (OpenHAB 5.1+)"
    else
      PERSIST_TODO+=("$(basename "$f")")
    fi
  done
}

# Cosa resta da guardare a mano dopo il salto di versione, da stampare alla fine.
UPGRADE_NOTES=()
collect_upgrade_notes() {
  local n line
  while IFS= read -r line; do
    [[ -n "$line" ]] && UPGRADE_NOTES+=("$line")
  done < <(python3 - "$DEST/userdata/jsondb" <<'PY' 2>/dev/null || true
import json, os, sys
jdb = sys.argv[1]
def load(name):
    p = os.path.join(jdb, name)
    return json.load(open(p)) if os.path.isfile(p) else {}
js = [r["value"].get("name") or uid for uid, r in load("automation_rules.json").items()
      if any((a.get("configuration") or {}).get("type") == "application/javascript"
             for a in r["value"].get("actions", []))]
if js:
    print(f"regole UI in JavaScript ({', '.join(js)}): dal 4.0 girano su GraalJS e non più "
          "su Nashorn (enum Java confrontati con stringhe, Java.type, ...): provale")
ha = [uid for uid in load("org.openhab.core.thing.Thing.json") if uid.startswith("mqtt:homeassistant_")]
if ha:
    print(f"{len(ha)} thing MQTT Home Assistant creati prima del 4.3: nel 5.x cambiano gli ID "
          "dei canali. Ricreali dall'inbox (homeassistant:device:...) e ricollega gli item")
PY
)
  for n in "${PERSIST_TODO[@]}"; do
    UPGRADE_NOTES+=("$n: togli 'default = ...' da Strategies e dai una strategia a ogni voce (OpenHAB 5.1+)")
  done
  UPGRADE_NOTES+=("se nel log di OpenHAB compare 'Graal JavaScript language not initialized', riavvia il container openhab")
}

# NB: le config di default dei servizi (mosquitto.conf, settings.json di
# zwave-js-ui, configuration.yaml di zigbee2mqtt) NON si installano qui.
# Le crea il controller alla creazione del container (_ensure_default_config in
# app/docker_manager.py), che copre anche i servizi accesi dalla Web UI dopo la
# migrazione — cosa che questo script, per definizione, non puo' fare.
# Non reintrodurle: erano duplicate qui e in install.sh e sono andate alla deriva
# (install.sh creava mosquitto.conf, questo script no → broker senza config).

configure_yml_native() {
  local YML="$DATA_PATH/arfea-controller/config/arfea.yml"
  configure_yml_base "$YML"

  # Abilita i servizi companion che erano nativi
  local dedup=" "
  for svc in "${ENABLE_CTRL[@]}"; do
    [[ "$dedup" == *" $svc "* ]] && continue
    dedup+="$svc "
    log "  abilito servizio controller: $svc"
    enable_service "$svc" "$YML"
  done
  # Node-RED nativo di un'altra major: resta alla sua versione (i nodi aggiunti
  # sono installati per il suo Node)
  if [[ -n "$NODERED_NATIVE_VER" ]]; then
    local nrt; nrt=$(template_image_of "$YML" node-red); nrt="${nrt##*:}"
    if [[ -n "$nrt" && "${NODERED_NATIVE_VER%%.*}" != "${nrt%%.*}" ]]; then
      if set_service_image "$YML" node-red "nodered/node-red:$NODERED_NATIVE_VER"; then
        log "  node-red: resta alla $NODERED_NATIVE_VER (il template ha la $nrt)"
        UPGRADE_NOTES+=("Node-RED resta a nodered/node-red:$NODERED_NATIVE_VER: l'aggiornamento del template si fa dalla release, dopo aver provato i flow")
      fi
    fi
  fi
  # Seriali dei container compagni, col percorso interno che la loro config usa
  local zdev="${COMPANION_DEV[zwave-js-ui]:-}" gdev="${COMPANION_DEV[zigbee2mqtt]:-}"
  [[ -z "$zdev" ]] || zdev=$(stable_dev_map "$zdev")
  [[ -z "$gdev" ]] || gdev=$(stable_dev_map "$gdev")
  [[ -n "$zdev" ]] && sed -i "s|\"/dev/ttyACM0:/dev/zwave\"|\"${zdev}\"|" "$YML"
  [[ -n "$gdev" ]] && sed -i -E "s|\"/dev/serial/by-id/usb-ITEAD_SONOFF_Zigbee_3\.0_USB_Dongle_Plus_V2_[^\":]*:/dev/zigbee\"|\"${gdev}\"|" "$YML"

  # Porte seriali: mapping 1:1 (le config dei binding nativi referenziano il
  # path reale, quindi NON rimappiamo su /dev/zwave). rxtx = nomi tty reali.
  # Mappo SOLO i device fisicamente presenti: un device referenziato ma assente
  # farebbe fallire "docker compose up". Quelli mancanti vengono segnalati.
  local devlist="" rxtx="" gid="" missing=""
  local -A rxseen=()
  for d in "${SERIAL_DEVICES[@]}"; do
    local real; real=$(readlink -f "$d" 2>/dev/null || echo "$d")
    if [[ ! -e "$real" ]]; then
      missing+="  - $d"$'\n'
      continue
    fi
    devlist+="$(stable_dev_map "${d}:${d}")"$'\n'
    if [[ "$real" == /dev/tty* && -z "${rxseen[$real]:-}" ]]; then
      rxseen[$real]=1
      rxtx+="${rxtx:+:}$real"
    fi
    [[ -z "$gid" ]] && gid=$(stat -c '%g' "$real" 2>/dev/null || true)
  done

  if [[ -n "$missing" ]]; then
    warn "device seriali referenziati ma NON presenti (non mappati nel container):"
    printf '%s' "$missing" >&2
    echo "         Collegali e aggiungili a mano in arfea.yml (blocco openhab: devices + rxtx)." >&2
  fi

  set_openhab_devices "$YML" "$devlist"
  set_rxtx_ports "$YML" "$rxtx"
  [[ -n "$gid" ]] && set_dialout_gid "$YML" "$gid"

  log "arfea.yml configurato (API key: $ARFEA_API_KEY)"
}

run_native_migration() {
  detect_native_services
  detect_foreign_containers
  detect_native_serial
  detect_native_mosquitto_auth
  OH_WEAK_USERS=$(weak_openhab_users "$USERDATA/jsondb/users.json")

  echo ""
  echo "════════════════════════════════════════════════════════════"
  echo "   MIGRAZIONE verso arfea-controller  (sorgente: NATIVO)"
  echo "════════════════════════════════════════════════════════════"
  echo ""
  echo "OpenHAB nativo rilevato:"
  echo "  Versione pacchetto: ${OH_VERSION:-sconosciuta}   (unità: ${NAT_OPENHAB_UNIT:-n/d})"
  echo "  conf:     $CONF"
  echo "  userdata: $USERDATA"
  echo "  addons:   $ADDONS"
  echo ""
  echo "Servizi nativi rilevati (verrà fatto stop + disable):"
  printf '  - OpenHAB (%s)\n' "${NAT_OPENHAB_UNIT:-processo}"
  _stato() { [[ " ${NAT_OFF[*]} " == *" $1 "* ]] && echo "era spento: dati copiati, NON acceso sul controller" || echo "abilitato su controller"; }
  $NAT_HABAPP    && echo "  - HABApp      -> $(_stato habapp)"
  $NAT_MOSQUITTO && echo "  - Mosquitto   -> $(_stato mosquitto)"
  $NAT_SAMBA     && echo "  - Samba       -> $(_stato samba)"
  $NAT_NODERED   && echo "  - Node-RED    -> $(_stato node-red)"
  $NAT_FRONTAIL  && echo "  - Frontail    -> solo disattivato (non più necessario)"
  if [[ -n "$MOSQ_PW_FILE$MOSQ_ACL_FILE" ]]; then
    echo "  Mosquitto con utenti${MOSQ_ACL_FILE:+ e ACL}: portati nel broker del controller (allow_anonymous $MOSQ_ANON)"
  fi
  [[ -z "$MOSQ_EXTRA" ]] || echo "  Mosquitto usa anche $MOSQ_EXTRA: NON si portano (domanda dopo la conferma)"
  $NAT_SAMBA && echo "  Samba: si ferma, sul controller non c'e' piu'"
  [[ -z "$OH_WEAK_USERS" ]] || echo "  OpenHAB: password banale per $OH_WEAK_USERS: viene cambiata (la nuova in .credentials del controller)"
  echo ""
  echo "Porte seriali rilevate (mapping 1:1 nel container openhab):"
  if [[ ${#SERIAL_DEVICES[@]} -gt 0 ]]; then
    for d in "${SERIAL_DEVICES[@]}"; do echo "  - $d"; done
  else
    echo "  (nessuna) — se usi zwave/modbus verifica manualmente in arfea.yml"
  fi
  echo ""
  if [[ ${#COMPANION_NAMES[@]} -gt 0 ]]; then
    echo "Container accanto all'OpenHAB nativo, presi in carico dal controller (dati e seriali conservati):"
    for d in "${COMPANION_NAMES[@]}"; do echo "  - $d${COMPANION_DEV[$d]:+  (seriale ${COMPANION_DEV[$d]})}"; done
    for d in "${COMPANION_COMPOSE[@]}"; do echo "  il loro compose ($d) viene chiuso prima di avviare il controller"; done
    echo ""
  fi
  local pl; pl=$(portainer_containers | tr '\n' ' ')
  if [[ -n "$pl" ]]; then
    echo "Portainer ($pl): viene tolto, con immagine e dati (restano nel backup). I container che gestiva restano accesi."
    echo ""
  fi
  if [[ ${#FOREIGN_CONTAINERS[@]} -gt 0 ]]; then
    echo "Container già presenti, che restano FUORI dal controller (non vengono toccati):"
    for d in "${FOREIGN_CONTAINERS[@]}"; do echo "  - $d"; done
    echo "  Tengono le loro porte e seriali: prima di abilitare dalla Web UI un servizio"
    echo "  equivalente (zwave-js-ui, zigbee2mqtt, node-red) vanno migrati o fermati a mano."
    echo ""
  fi

  # Avviso versione: salto di major (2.x -> 5.x) può richiedere interventi manuali
  local major="${OH_VERSION%%.*}"
  if [[ -n "$major" && "$major" =~ ^[0-9]+$ && "$major" -lt 4 ]]; then
    warn "OpenHAB nativo major=$major: il salto diretto all'immagine 5.x può"
    echo "         richiedere una revisione manuale di things/binding (soprattutto da 2.x)."
    echo "         I dati vengono comunque copiati; verifica il funzionamento dopo l'avvio."
  fi

  check_disk_space native

  echo "OPERAZIONI:"
  echo "  1) (se assente) installazione Docker"
  echo "  2) Backup /opt/docker_store (se presente) — le cartelle native NON vengono cancellate"
  echo "  3) Stop dei servizi nativi (openhab/habapp/mosquitto/samba/node-red/frontail) e dei container presi in carico"
  echo "  4) Copia conf/userdata/addons (+ habapp) in $DEST (owner 9001:9001)"
  echo "  5) Estrazione tarball + arfea.yml (servizi + porte seriali)"
  echo "  6) Build e avvio dello stack Docker"
  echo "  7) Se tutto ok: systemctl disable dei servizi nativi + pulizia banner openhabian"
  echo ""
  read -r -p "Procedere? (s/n): " confirm
  [[ "$confirm" =~ ^[SsYy] ]] || { echo "Annullato."; exit 0; }
  confirm_mosquitto_extra
  if [[ " ${ENABLE_CTRL[*]} " == *" samba "* ]]; then
    decide_samba
    if ! $SAMBA_ON; then
      local _e=() _s
      for _s in "${ENABLE_CTRL[@]}"; do [[ "$_s" == samba ]] || _e+=("$_s"); done
      ENABLE_CTRL=("${_e[@]}"); NAT_OFF+=("samba")
    fi
  fi

  echo ""; log "[1/7] Verifica/installazione Docker..."
  ensure_docker
  ensure_compose_buildx
  ensure_docker_runs
  ensure_ufw_loopback

  echo ""; log "[2/7] Backup..."
  backup_docker_store

  echo ""; log "[3/7] Stop servizi nativi..."
  stop_native_services
  stop_companion_containers
  remove_portainer

  echo ""; log "[4/7] Copia dati OpenHAB nativi in $DEST..."
  copy_native_data

  echo ""; log "[5/7] Estrazione tarball + configurazione arfea.yml..."
  extract_tarball
  deploy_arfea_skeleton
  # Config HABApp nativa (arrivata con conf/): gli stessi ritocchi del container
  # compagno, prima mancavano nel flusso nativo (Redmine #339).
  if $NAT_HABAPP; then fix_habapp_config; fi
  dedupe_managed_items
  ensure_jsscripting_addon
  fix_persist_default
  collect_upgrade_notes
  fix_weak_openhab_users "$DEST/userdata/jsondb/users.json"
  configure_yml_native
  fix_container_ip_refs
  fix_zigbee_frontend_port
  zigbee_network_note
  copy_native_mosquitto
  deasy_backup_exclude
  run_migrate_hook

  echo ""; log "[6/7] Build e avvio arfea-controller..."
  # Non hard-fail: i servizi nativi sono già fermi; in caso di errore proseguo
  # fino al controllo di stato che stampa le istruzioni di rollback.
  ( cd "$DATA_PATH/arfea-controller" && docker compose build && docker compose up -d ) \
    || warn "build/avvio stack terminato con errore, verifico lo stato..."
  wait_openhab_running

  # Verifica minima di successo: container openhab in esecuzione.
  if [[ "$(docker inspect -f '{{.State.Running}}' openhab 2>/dev/null)" != "true" ]]; then
    echo ""
    warn "openhab non risulta in esecuzione: NON disabilito i servizi nativi."
    echo "  Controlla:  cd $DATA_PATH/arfea-controller && docker compose logs -f openhab"
    echo "  Rollback:   systemctl disable --now arfea-controller-guard.timer; docker compose down;"
    echo "              poi riavvia i servizi nativi con"
    echo "              systemctl start ${NAT_OPENHAB_UNIT:-openhab}"
    exit 1
  fi

  import_arfea_ui
  setup_deasy
  check_socket_proxy_gone

  echo ""; log "[7/7] Disabilito i servizi nativi (autostart solo Docker)..."
  disable_native_services

  log "Pulizia banner di login openhabian (FireMotD, welcome openHAB, ...)..."
  cleanup_login_banners

  local CRED_FILE; CRED_FILE=$(save_credentials)
  echo ""
  echo "═══════════════════════════════════════════════════════════════"
  echo "   MIGRAZIONE COMPLETATA (sorgente: NATIVO)"
  echo "═══════════════════════════════════════════════════════════════"
  echo ""
  echo "  API Key arfea-controller:  $ARFEA_API_KEY"
  echo "  Backup pre-migrazione:     ${BACKUP_FILE:-(nessuno)}"
  echo "  Credenziali salvate in:    $CRED_FILE"
  echo ""
  echo "  Cartelle native preservate come backup (NON cancellate):"
  echo "    $CONF"
  echo "    $USERDATA"
  echo "    $ADDONS"
  echo ""
  echo "  Servizi nativi: fermati e disabilitati (partono solo i container Docker)."
  echo "  Web UI arfea-controller:   http://<IP>:8888"
  echo "  OpenHAB:                   http://<IP>:8080"
  echo ""
  echo "  Stato container:"
  docker ps --format '  {{.Names}}: {{.Status}}'
  echo ""
  if $NAT_HABAPP; then
    echo "  NB HABApp: verifica in $DEST/conf/habapp/config.yml i parametri di"
    echo "     connessione (URL OpenHAB / MQTT) per l'ambiente containerizzato."
  fi
  if [[ ${#UPGRADE_NOTES[@]} -gt 0 ]]; then
    echo ""
    echo "  DA VERIFICARE A MANO:"
    for n in "${UPGRADE_NOTES[@]}"; do echo "    - $n"; done
  fi
  echo ""
}

# ═════════════════════════════════════════════════════════════════════════════
# DISPATCHER
# ═════════════════════════════════════════════════════════════════════════════
main() {
  detect_native_layout

  # OpenHAB in un container, anche col nome di uno stack di Portainer
  # (arfea-openhab-1): su un impianto passato dal nativo a Portainer il vecchio
  # nativo, spento, e' ancora a bordo, e col solo nome "openhab" lo script
  # sceglieva il flusso nativo e migrava quello
  local DOCKER_OH=false n
  if command -v docker &>/dev/null && docker info &>/dev/null; then
    while IFS= read -r n; do
      [[ -n "$n" && "$(ctrl_service_of "$n")" == openhab ]] && DOCKER_OH=true
    done < <(docker ps -a --format '{{.Names}}' 2>/dev/null)
  fi

  local MODE=""
  case "$FORCE_MODE" in
    native) MODE="native" ;;
    docker) MODE="docker" ;;
    *)
      if $DOCKER_OH; then MODE="docker"
      elif $NATIVE_OH; then MODE="native"
      elif command -v docker &>/dev/null && docker info &>/dev/null; then MODE="docker"
      else
        die "nessun OpenHAB rilevato (né container Docker né installazione nativa in /etc/openhab(2)). Forza con MIGRATE_MODE=native|docker."
      fi
      ;;
  esac

  log "Modalità di migrazione: $MODE"
  if [[ "$MODE" == "native" ]]; then
    $NATIVE_OH || detect_native_layout
    $NATIVE_OH || die "modalità native forzata ma nessuna installazione nativa trovata in /etc/openhab(2)."
    run_native_migration
  else
    run_docker_migration
  fi
}

main "$@"
