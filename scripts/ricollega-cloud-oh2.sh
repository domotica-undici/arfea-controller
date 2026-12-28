#!/bin/bash
###############################################################################
# Ricollega a openHAB Cloud le centraline con OpenHAB 2.x, dal PC (Redmine #1076).
# Si lancia dopo un riavvio del compose sul server: le 2.x non si ricollegano da sole.
#
#   ./scripts/ricollega-cloud-oh2.sh            reinstalla il servizio cloud
#   ./scripts/ricollega-cloud-oh2.sh --reboot   riavvia OpenHAB (openhab2) via SSH
#
# Parte subito, senza prova a vuoto, su tutte le 2.x che rispondono nella VPN.
# Le 2.x sono installate sul sistema, non in docker. Utente e chiave SSH si
# prendono dall'inventario di arfea-manager, cercando l'IP.
###############################################################################

# Configurazione
CURL_TIMEOUT=5
WAIT_SECONDS=90
SUBNET="11.8.1"
REPO=$(cd "$(dirname "$0")/.." && pwd)
INVENTARIO="$REPO/../arfea-manager/hosts.json"

uso() { sed -n '3,11p' "$0" | sed 's/^# \{0,1\}//'; }

REBOOT=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --reboot) REBOOT=true ;;
    -h|--help) uso; exit 0 ;;
    *) echo "opzione sconosciuta: $1"; uso; exit 1 ;;
  esac
  shift
done

if $REBOOT && [[ ! -f $INVENTARIO ]]; then
  echo "inventario di arfea-manager non trovato: $INVENTARIO"
  exit 1
fi

# Funzione: è un openHAB 2.x?
# La 2.x elenca "extensions" fra i link e non ha "runtimeInfo", che c'è dalla 3.0
is_oh2() {
  local ip=$1
  curl -s --connect-timeout $CURL_TIMEOUT -m 30 "http://$ip:8080/rest/" -H "accept: application/json" \
    | jq -e '.runtimeInfo == null and any(.links[]?; .type == "extensions")' &>/dev/null
}

# Funzione: installa o disinstalla il servizio cloud (install/uninstall)
addon_action() {
  local ip=$1
  local action=$2
  local http_code

  http_code=$(curl -s --connect-timeout $CURL_TIMEOUT -m 30 -o /dev/null -w "%{http_code}" -X POST \
    "http://$ip:8080/rest/extensions/misc-openhabcloud/$action" -H "accept: */*")

  if [[ $http_code -eq 200 || $http_code -eq 204 ]]; then
    echo "  ✓ $action riuscito su $ip"
  else
    echo "  ✗ $action fallito su $ip (HTTP code: $http_code)"
  fi
}

# Funzione: riavvia OpenHAB via SSH
reboot_openhab() {
  local ip=$1
  local user key errore

  IFS='|' read -r user key < <(jq -r --arg ip "$ip" \
    'first(.hosts[] | select(.ip == $ip)) | "\(.user)|\(.identity_file)"' "$INVENTARIO")
  if [[ -z $user || -z $key ]]; then
    echo "  ✗ $ip non è nell'inventario di arfea-manager"
    return
  fi

  # PubkeyAuthentication=yes: in ~/.ssh/config è spento per chi non ha un alias, e qui si entra con l'IP
  if errore=$(timeout 300 ssh -o BatchMode=yes -o ConnectTimeout=12 -o ServerAliveInterval=15 \
      -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR \
      -o PubkeyAuthentication=yes -o IdentitiesOnly=yes -i "${key/#\~/$HOME}" \
      "$user@$ip" "sudo -n systemctl restart openhab2" </dev/null 2>&1); then
    echo "  ✓ OpenHAB riavviato su $ip"
  else
    echo "  ✗ riavvio fallito su $ip (${errore:-nessuna risposta})"
  fi
}

# Ping parallelo sulla subnet
echo "=== Scansione subnet $SUBNET.0/24 ==="
declare -a ALIVE_IPS=()
declare -A PING_PIDS

for i in $(seq 1 254); do
  ip="$SUBNET.$i"
  ping -c 1 -W 1 "$ip" &>/dev/null &
  PING_PIDS[$ip]=$!
done

for ip in "${!PING_PIDS[@]}"; do
  if wait "${PING_PIDS[$ip]}"; then
    ALIVE_IPS+=("$ip")
  fi
done

# Ordina gli IP
IFS=$'\n' ALIVE_IPS=($(sort -t. -k4 -n <<< "${ALIVE_IPS[*]}")); unset IFS

echo "  Trovati ${#ALIVE_IPS[@]} host raggiungibili"

# Ricerca delle 2.x
echo ""
echo "=== Ricerca openHAB 2.x ==="
declare -a IPS_TO_PROCESS=()

for ip in "${ALIVE_IPS[@]}"; do
  if is_oh2 "$ip"; then
    echo "  $ip -> openHAB 2.x"
    IPS_TO_PROCESS+=("$ip")
  fi
done

if [[ ${#IPS_TO_PROCESS[@]} -eq 0 ]]; then
  echo ""
  echo "Nessun openHAB 2.x trovato."
  exit 0
fi

if $REBOOT; then
  echo ""
  echo "=== Riavvio di OpenHAB su ${#IPS_TO_PROCESS[@]} dispositivi ==="
  # Tutti insieme: uno alla volta servirebbero anche due minuti per centralina
  for ip in "${IPS_TO_PROCESS[@]}"; do
    reboot_openhab "$ip" &
  done
  wait
else
  echo ""
  echo "=== FASE 1: Disinstallazione su ${#IPS_TO_PROCESS[@]} dispositivi ==="
  for ip in "${IPS_TO_PROCESS[@]}"; do
    addon_action "$ip" "uninstall"
  done

  echo ""
  echo "=== Attendo $WAIT_SECONDS secondi per completare le disinstallazioni... ==="
  sleep $WAIT_SECONDS

  echo ""
  echo "=== FASE 2: Reinstallazione ==="
  for ip in "${IPS_TO_PROCESS[@]}"; do
    addon_action "$ip" "install"
  done
fi

echo ""
echo "=== Operazione completata ==="
