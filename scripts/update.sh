#!/bin/bash
###############################################################################
# Aggiorna arfea-controller sulla centralina su cui gira (Redmine #1330).
#
# In ogni progetto un software si aggiorna con scripts/update.sh: questo chiede
# al controller di aggiornarsi, cioe' fa la stessa cosa del pulsante «Aggiorna
# controller» della Web UI, e aspetta la fine. Scaricare, controllare la firma,
# ricostruire e tornare indietro se qualcosa non va restano compito del
# controller e del suo guardiano (MANUALE §4.2).
#
# NON aggiorna OpenHAB, HABApp e gli altri programmi: quelli si aggiornano dalla
# Web UI, sezione Aggiornamenti (MANUALE §4.4).
#
# Sulla centralina (dal controller 1.9.15):
#   sudo bash /opt/docker_store/arfea-controller/scripts/update.sh           # aggiorna e aspetta
#   sudo bash /opt/docker_store/arfea-controller/scripts/update.sh --stato   # solo versione e ultimo esito
#
# Se il controller non risponde: dal PC, scripts/ripara-controller.sh.
# Esce con 0 se il controller e' aggiornato (anche se lo era gia'), con 1 se no.
###############################################################################
set -uo pipefail

DIR="${ARFEA_DIR:-/opt/docker_store/arfea-controller}"
API="${ARFEA_API:-http://127.0.0.1:8888}"
ATTESA="${ARFEA_ATTESA:-1500}"   # secondi: una build da zero su una ODROID-C4 ne chiede parecchi
PASSO="${ARFEA_PASSO:-5}"

die() { echo "ERRORE: $*" >&2; exit 1; }

case "${1:-}" in
  ""|--stato) ;;
  -h|--help) sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die "opzione sconosciuta: $1 (c'e' solo --stato)" ;;
esac

CONF="$DIR/config/arfea.yml"
[[ -e "$CONF" ]] || die "$CONF non c'e': questo script gira sulla centralina. Dal PC si usa scripts/ripara-controller.sh"
[[ -r "$CONF" ]] || die "$CONF non si legge: lancialo con sudo"

# La chiave non va sulla riga di comando di curl: si vedrebbe con ps
auth() {
  local k
  k=$(sed -n 's/^[[:space:]]*api_key:[[:space:]]*//p' "$CONF" | head -n1 \
      | sed -e 's/[[:space:]]#.*$//' -e "s/^[\"']//" -e "s/[\"'][[:space:]]*\$//" -e 's/[[:space:]]*$//')
  printf 'header = "X-API-Key: %s"\n' "$k"
}
api() { curl -sS -K <(auth) --max-time "$1" -X "$2" -w '\n%{http_code}' "$API$3" 2>&1; }
campo() { sed -n "s/.*\"$1\":\"\\([^\"]*\\)\".*/\\1/p" <<<"$2" | head -n1; }
versione() { sed -n 's/^VERSION = "\(.*\)"/\1/p' "$DIR/app/main.py" 2>/dev/null | head -n1; }

if [[ "${1:-}" == --stato ]]; then
  out=$(api 15 GET /api/system/update/status)
  [[ "${out##*$'\n'}" == 200 ]] || die "il controller non risponde come dovrebbe: ${out//$'\n'/ }"
  echo "Controller $(versione). Ultimo aggiornamento: $(campo state "$out") $(campo message "$out")"
  exit 0
fi

echo "Controller $(versione): chiedo l'aggiornamento..."
out=$(api 120 POST /api/system/update); code=${out##*$'\n'}; msg=$(campo message "$out")
[[ "$code" != 000 ]] || die "il controller non risponde su $API. Diagnosi dal PC: scripts/ripara-controller.sh"
[[ "$code" == 200 ]] || die "il controller ha risposto: ${out//$'\n'/ }"
echo "$msg"
if ! grep -q '"success":true' <<<"$out"; then
  [[ "$msg" == "Già aggiornato"* ]] && exit 0
  exit 1
fi

# Durante il rebuild il controller si ferma e riparte: per un po' non risponde nessuno
fine=$((SECONDS + ATTESA)); prima=""
while ((SECONDS < fine)); do
  sleep "$PASSO"
  out=$(api 10 GET /api/system/update/status)
  [[ "${out##*$'\n'}" == 200 ]] || continue
  msg=$(campo message "$out")
  [[ "$msg" == "$prima" ]] || echo "  $msg"
  prima=$msg
  case "$(campo state "$out")" in
    completed) echo "Fatto: controller $(versione)."; exit 0 ;;
    failed|idle) die "aggiornamento non riuscito. Il dettaglio: journalctl -t arfea-update -t arfea-guard -n 80" ;;
  esac
done
die "dopo $((ATTESA / 60)) minuti non e' finito. Guarda: journalctl -t arfea-update -t arfea-guard -n 80"
