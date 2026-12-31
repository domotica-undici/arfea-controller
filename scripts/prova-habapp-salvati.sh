#!/bin/bash
###############################################################################
# prova-habapp-salvati.sh — HABApp non cancella i valori salvati, in locale
#
# Rifà in docker i due guasti visti sugli impianti dopo OpenHAB 5.3.0:
#   1. il manuale a tempo di un termostato (Redmine #1368): con HABApp dalla 26.11
#      il ciclo andava in errore e la zona non regolava fino alla scadenza;
#   2. mapdb che parte dopo HABApp (Redmine #1366), come al primo avvio di una
#      versione nuova di OpenHAB: programmi, limiti, maxPower e antigelo
#      tornavano ai valori di fabbrica;
#   3. l'ultimo comando del widget rieseguito quando mapdb arriva con HABApp già
#      acceso (Redmine #1371): rimetteva nel programma una fascia tolta.
# Scrive valori riconoscibili, riavvia OpenHAB senza mapdb, avvia HABApp,
# rimette mapdb e controlla che i valori siano ancora quelli. Poi lo rifà
# riavviando solo OpenHAB, con HABApp acceso.
#
# Uso:
#   ./scripts/prova-habapp-salvati.sh [--motore <tag>] [--codice <revisione>] [--tieni]
#     --motore   tag dell'immagine HABApp (default: quello del template arfea.yml)
#     --codice   revisione git del codice HABApp (default: la copia di lavoro).
#                Con una revisione di prima del 30/12/2026 la prova deve fallire
#     --tieni    lascia accesi i container alla fine
# Esce con 1 se un valore è cambiato. Dura circa 7 minuti. Lavora in $PROVA_DIR
# (default /tmp/arfea-prova-salvati), OpenHAB su 127.0.0.1:18081. Non tocca
# centraline; scarica le immagini che mancano e l'addon mapdb.
###############################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
# shellcheck source=scripts/habapp-subset.sh
source "$SCRIPT_DIR/habapp-subset.sh"

MOTORE="" CODICE="" KEEP=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --motore) MOTORE=$2; shift 2 ;;
    --codice) CODICE=$2; shift 2 ;;
    --tieni) KEEP=true; shift ;;
    -h|--help) sed -n '3,/^#####/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Opzione sconosciuta: $1 (vedi --help)" >&2; exit 2 ;;
  esac
done

W="${PROVA_DIR:-/tmp/arfea-prova-salvati}"
NET=prova-salvati OH=prova-salvati-openhab HB=prova-salvati-habapp
URL=http://127.0.0.1:18081/rest
IDS=(-e USER_ID="$(id -u)" -e GROUP_ID="$(id -g)" -e TZ=Europe/Rome)
TEMPLATE="$REPO_DIR/arfea-controller/config/arfea.yml"

die() { echo "ERRORE: $*" >&2; exit 1; }
img_of() { grep -oE "\"$1:[^\"]+\"" "$TEMPLATE" | tr -d '"' | head -1; }
OH_IMG=$(img_of openhab/openhab)
HB_IMG=$(img_of spacemanspiff2007/habapp)
[[ -n "$MOTORE" ]] && HB_IMG="spacemanspiff2007/habapp:$MOTORE"
[[ -n "$OH_IMG" && -n "$HB_IMG" ]] || die "immagini non trovate nel template"

cleanup() {
  $KEEP && return 0
  docker rm -f "$HB" "$OH" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT

rm -rf "$W"; mkdir -p "$W/oh/conf/"{services,persistence,items} "$W/oh/userdata" "$W/oh/addons" "$W/codice"
SRC="$REPO_DIR/$HABAPP_SRC_REL"
if [[ -n "$CODICE" ]]; then
  VER=$(git -C "$REPO_DIR" show "$CODICE:scripts/habapp-subset.sh" | sed -n 's/^HABAPP_VER="\(.*\)"/\1/p')
  git -C "$REPO_DIR" archive "$CODICE" "habapp/$VER/habapp" | tar -x -C "$W/codice"
  SRC="$W/codice/habapp/$VER/habapp"
fi
echo "OpenHAB $OH_IMG, $HB_IMG, codice ${CODICE:-della copia di lavoro}"

addons() { printf 'package = minimal\npersistence = %s\n' "$1" > "$W/oh/conf/services/addons.cfg"; }
addons mapdb
printf 'org.openhab.persistence:default=mapdb\n' > "$W/oh/conf/services/runtime.cfg"
printf 'Group gPersistence "Persistence"\n' > "$W/oh/conf/items/prova.items"
printf 'Strategies {\n}\nItems {\n  gPersistence*, thermoSetupTemp : strategy = everyChange, restoreOnStartup\n}\n' > "$W/oh/conf/persistence/mapdb.persist"

TOKEN=""
karaf() { echo "$1" | docker exec -i "$OH" /openhab/runtime/bin/client -p habopen 2>&1 | sed 's/\x1b\[[0-9;]*m//g'; }
api() { local m=$1 p=$2; shift 2; curl -s -m 20 -X "$m" -H "Authorization: Bearer $TOKEN" "$URL$p" "$@"; }
st() { api GET "/items/$1/state"; }
put() { api PUT "/items/$1/state" -H 'Content-Type: text/plain' -d "$2" >/dev/null; }
# attendi <descrizione> <giri da 3 secondi> <comando...>
attendi() {
  local what=$1 n=$2 i; shift 2
  for ((i = 0; i < n; i++)); do "$@" && return 0; sleep 3; done
  die "$what: tempo scaduto"
}
rest_su() { curl -sf -o /dev/null "$URL/items"; }
mapdb_su() { api GET /persistence | grep -q mapdb; }
utente_ok() { karaf "openhab:users add admin admin administrator" | grep -qE "User created|already exists"; }
token_ok() { TOKEN=$(karaf "openhab:users addApiToken admin prova$RANDOM arfea" | grep -oE 'oh\.prova[A-Za-z0-9._-]+' | tail -1 || true); [[ -n "$TOKEN" ]]; }
creati() { [[ "$(st TZtrm6_wSchedule)" == *timeSet* && "$(st hbtZonaOrto_schedule)" == *duration* && "$(st maxPower)" =~ ^[0-9] ]]; }
# HABApp aspetta che OpenHAB finisca l'avvio, anche un minuto: contare i secondi non basta
regole_su() { grep -q 'Added rule "ThermoPlant"' "$W/habapp/log/HABApp.log" 2>/dev/null; }
fascia_su() { st TVirtual_wSchedule | grep -q 09:15; }
salvato() { api GET "/persistence/items/TVirtual_wSchedule?serviceId=mapdb" | grep -q 06:30; }

# habapp_su [livello]: con un livello HABApp non aspetta che OpenHAB finisca l'avvio
habapp_su() {
  local d="$W/habapp" livello=${1:-} x
  docker rm -f "$HB" >/dev/null 2>&1 || true
  rm -rf "$d"; mkdir -p "$d/"{rules,lib,params,log,config}
  for x in "${HABAPP_RULE_DIRS[@]}"; do cp -a "$SRC/rules/$x" "$d/rules/"; done
  for x in "${HABAPP_RULE_FILES[@]}"; do mkdir -p "$d/rules/$(dirname "$x")"; cp "$SRC/rules/$x" "$d/rules/$x"; done
  for x in "${HABAPP_LIB_DIRS[@]}"; do cp -a "$SRC/lib/$x" "$d/lib/"; done
  cp "$SCRIPT_DIR/prova-habapp/params/"*.yml "$d/params/"
  sed 's/level: WARN/level: INFO/' "$SRC/logging.yml" > "$d/logging.yml"
  sed -e "s|__ARFEA_OH_URL__|http://$OH:8080|" -e "s|__ARFEA_OH_TOKEN__|$TOKEN|" "$SRC/config.yml" > "$d/config.yml"
  if [[ -n "$livello" ]]; then
    sed -i "s/^        wait_for_openhab: .*/&\n        min_start_level: $livello/" "$d/config.yml"
    grep -q "min_start_level: $livello" "$d/config.yml" || die "min_start_level non scritto in config.yml"
  fi
  find "$d" -name __pycache__ -prune -exec rm -rf {} +
  docker run -d --name "$HB" --network "$NET" "${IDS[@]}" -v "$d:/habapp/config" "$HB_IMG" >/dev/null
}

docker rm -f "$HB" "$OH" >/dev/null 2>&1 || true
docker network create "$NET" >/dev/null 2>&1 || true
docker run -d --name "$OH" --network "$NET" -p 127.0.0.1:18081:8080 "${IDS[@]}" \
  -v "$W/oh/conf:/openhab/conf" -v "$W/oh/userdata:/openhab/userdata" -v "$W/oh/addons:/openhab/addons" "$OH_IMG" >/dev/null
attendi "OpenHAB" 120 rest_su
attendi "utente admin" 100 utente_ok
attendi "token" 60 token_ok
attendi "mapdb" 100 mapdb_su

echo "1. HABApp crea gli item, poi scrivo i valori del cliente"
habapp_su
attendi "item di HABApp" 60 creati
sleep 20
P='[{"day":0,"timeSet":[{"start":"06:30","tset":22.0}]},{"day":1,"timeSet":[]},{"day":2,"timeSet":[]},{"day":3,"timeSet":[]},{"day":4,"timeSet":[]},{"day":5,"timeSet":[]},{"day":6,"timeSet":[]}]'
Z='[{"duration": 7, "rainChance": 0, "soilHumidity": 10, "chrono": ["05:00", "05:00", "05:00", "05:00", "05:00", "05:00", "05:00"]}]'
# un comando del widget, eseguito; poi il programma diventa quello del cliente, senza quella fascia
put thermoSetupTemp "add;TVirtual;w;0;18.5;09:15"
attendi "fascia aggiunta dal comando del widget" 10 fascia_su
sleep 3
COMANDO=$(st thermoSetupTemp)
declare -A V=([TVirtual_wSchedule]="$P" [hbtZonaOrto_schedule]="$Z" [TVirtual_tRanges]='{"min":10,"max":31}' [maxPower]=5 [antiFreezeTemp]=8)
for k in "${!V[@]}"; do put "$k" "${V[$k]}"; done
attendi "valori salvati in mapdb" 20 salvato

KO=0
if [[ "$COMANDO" == fatto ]]; then echo "   bene: il comando del widget non resta nell'item"; else echo "   MALE: resta «$COMANDO»"; KO=1; fi
echo "2. manuale a tempo di 2 ore, due giri delle regole"
put TVirtual_temperature 19; sleep 2; put TVirtual_internalManagement 1; sleep 2; put TVirtual_override 2; sleep 130
SCAD=$(st TVirtual_overrideExpire)
if [[ "$SCAD" =~ ^01:5[0-9]$ ]] && ! grep -q "TVirtual: ciclo del termostato non riuscito" "$W/habapp/log/HABApp.log"; then
  echo "   bene: mancano $SCAD"
else
  echo "   MALE: scadenza «$SCAD», errori del ciclo: $(grep -c 'TVirtual: ciclo del termostato non riuscito' "$W/habapp/log/HABApp.log" || true)"; KO=1
fi
put TVirtual_override 0; put TVirtual_internalManagement 2; sleep 5

echo "3. OpenHAB riparte senza mapdb, HABApp parte, mapdb arriva dopo"
docker stop -t 20 "$HB" >/dev/null; docker stop -t 60 "$OH" >/dev/null
addons ""; docker start "$OH" >/dev/null
attendi "OpenHAB" 120 rest_su
sleep 10
[[ "$(st TVirtual_wSchedule)" == NULL ]] || die "la prova non vale: gli item non sono vuoti senza mapdb"
# Senza mapdb OpenHAB a volte resta al livello di avvio 20, e HABApp di serie aspetta
# il 70 per dieci minuti: qui parte subito, che è il caso da provare
habapp_su 0
attendi "regole di HABApp" 80 regole_su
sleep 20
mapdb_su && die "la prova non vale: mapdb è partito prima di HABApp"
addons mapdb
attendi "mapdb" 60 mapdb_su
sleep 45
controlla() {
  local k
  for k in "${!V[@]}"; do
    if [[ "$(st "$k")" == "${V[$k]}" ]]; then echo "   bene: $k"; else echo "   MALE: $k è diventato $(st "$k" | cut -c1-130)"; KO=1; fi
  done
}
controlla

echo "4. OpenHAB riparte senza mapdb con HABApp acceso, mapdb arriva dopo"
for k in "${!V[@]}"; do put "$k" "${V[$k]}"; done
attendi "valori salvati in mapdb" 20 salvato
docker stop -t 60 "$OH" >/dev/null
addons ""; docker start "$OH" >/dev/null
attendi "OpenHAB" 120 rest_su
sleep 45
[[ "$(st TVirtual_wSchedule)" == NULL ]] || die "la prova non vale: gli item non sono vuoti senza mapdb"
addons mapdb
attendi "mapdb" 60 mapdb_su
sleep 90
controlla
if grep -q "comando del programma non riuscito" "$W/habapp/log/HABApp.log"; then
  echo "   MALE: rieseguito da solo il vecchio comando del widget"; KO=1
fi
[[ $KO == 0 ]] && echo "Tutto bene." || echo "La prova è fallita (log in $W/habapp/log/)."
exit $KO
