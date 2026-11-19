# shellcheck shell=bash
###############################################################################
# Firma dell'OTA con minisign (Redmine #772): funzioni comuni a
# build-update-tarball.sh, build-habapp-tarball.sh e publish-ota.sh.
# Si include con `source`, non si lancia da solo.
#
# Ogni file che le centraline scaricano ed eseguono ha accanto <file>.minisig.
# Il trusted comment (firmato anche lui) e' "<tipo> <versione> timestamp:<epoca>":
#   arfea-controller <VERSION>  |  arfea-habapp <versione>  |  arfea-releases <latest>
#
# Variabili:
#   ARFEA_OTA_KEY      chiave privata minisign (default ~/.arfea/ota-principale.key).
#                      La passphrase si chiede una volta sola, dal terminale (ota_passphrase);
#                      la chiave non entra mai nel repo.
#                      Con la chiave di emergenza: ARFEA_OTA_KEY=~/.arfea/ota-emergenza.key
#   ARFEA_OTA_PROVA=1  accetta le chiavi di prova (*-PROVA.pub): SOLO per le prove
###############################################################################

OTA_KEY="${ARFEA_OTA_KEY:-$HOME/.arfea/ota-principale.key}"

ota_need_minisign() {
  command -v minisign >/dev/null && return 0
  echo "ERRORE: minisign non c'e' (sudo apt install minisign)" >&2
  return 1
}

# ota_keys_check <cartella app/keys>: chiavi presenti e niente chiavi di prova
ota_keys_check() {
  local dir=$1 prova
  prova=$(cd "$dir" 2>/dev/null && ls -- *PROVA* 2>/dev/null | tr '\n' ' ')
  if [[ -n "$prova" && "${ARFEA_OTA_PROVA:-}" != 1 ]]; then
    echo "ERRORE: in ${dir#"$REPO_DIR"/} ci sono chiavi di PROVA: $prova" >&2
    echo "        Una release vera non le deve avere: metti le chiavi vere (app/keys/LEGGIMI.md)." >&2
    echo "        Solo per le prove: ARFEA_OTA_PROVA=1" >&2
    return 1
  fi
  local strani
  strani=$(cd "$dir" 2>/dev/null && ls -A | grep -vE '\.(pub|md)$' | tr '\n' ' ')
  if [[ -n "$strani" ]]; then
    echo "ERRORE: in ${dir#"$REPO_DIR"/} ci sono file che non sono chiavi pubbliche: $strani" >&2
    echo "        (una chiave privata qui finirebbe nel tarball pubblico)" >&2
    return 1
  fi
  compgen -G "$dir/ota-*.pub" >/dev/null || { echo "ERRORE: nessuna chiave ota-*.pub in $dir" >&2; return 1; }
  compgen -G "$dir/backup-*.pub" >/dev/null || { echo "ERRORE: nessuna chiave backup-*.pub in $dir" >&2; return 1; }
}

# Passphrase chiesta una volta sola, dal terminale. minisign la legge da stdin:
# dentro un ciclo `while read ... done <<< "$INFO"` (publish-ota.sh) prendeva una
# riga del ciclo invece della tastiera, e la firma falliva senza aspettare.
# Qui si legge da /dev/tty, si prova subito su un file di prova (3 tentativi) e
# si passa a ogni minisign via stdin. Una chiave senza passphrase (le chiavi di
# prova) firma senza chiedere niente.
OTA_PASSPHRASE=""
OTA_PASSPHRASE_OK=0
ota_passphrase() {
  [[ $OTA_PASSPHRASE_OK == 1 ]] && return 0
  local t n=0
  t=$(mktemp -d)
  echo prova > "$t/f"
  if minisign -S -s "$OTA_KEY" -m "$t/f" -x "$t/f.minisig" </dev/null >/dev/null 2>&1; then
    OTA_PASSPHRASE_OK=1; rm -rf "$t"; return 0
  fi
  if ! { : </dev/tty; } 2>/dev/null; then
    rm -rf "$t"
    echo "ERRORE: la chiave $OTA_KEY ha la passphrase e qui non c'e' un terminale per chiederla" >&2
    return 1
  fi
  while (( n < 3 )); do
    read -rsp "  passphrase di $(basename "$OTA_KEY"): " OTA_PASSPHRASE </dev/tty
    echo >/dev/tty
    if printf '%s\n' "$OTA_PASSPHRASE" | minisign -S -s "$OTA_KEY" -m "$t/f" -x "$t/f.minisig" >/dev/null 2>&1; then
      OTA_PASSPHRASE_OK=1; rm -rf "$t"; return 0
    fi
    echo "  passphrase sbagliata" >/dev/tty
    n=$((n + 1))
  done
  rm -rf "$t"; OTA_PASSPHRASE=""
  echo "ERRORE: passphrase sbagliata tre volte" >&2
  return 1
}

# ota_sign <file> <tipo> <versione>
ota_sign() {
  local f=$1 kind=$2 what=$3
  ota_need_minisign || return 1
  [[ -f "$OTA_KEY" ]] || { echo "ERRORE: chiave privata $OTA_KEY non trovata (ARFEA_OTA_KEY)" >&2; return 1; }
  ota_passphrase || return 1
  echo "  firmo $(basename "$f") («$kind $what») con $OTA_KEY"
  printf '%s\n' "$OTA_PASSPHRASE" \
    | minisign -S -s "$OTA_KEY" -m "$f" -x "$f.minisig" -t "$kind $what timestamp:$(date +%s)" >/dev/null
}

# ota_verify <file> <tipo> <versione> <cartella chiavi> [<file firma>]
# 0 se la firma vale per una chiave della cartella e il trusted comment e' quello
# atteso. Stampa sempre una riga che dice com'e' andata.
ota_verify() {
  local f=$1 kind=$2 what=$3 dir=$4 sig=${5:-$1.minisig} k tc
  [[ -f "$sig" ]] || { echo "manca la firma $(basename "$sig")"; return 1; }
  for k in "$dir"/ota-*.pub; do
    [[ -f "$k" ]] || continue
    [[ "$k" == *PROVA* && "${ARFEA_OTA_PROVA:-}" != 1 ]] && continue
    if tc=$(minisign -V -p "$k" -m "$f" -x "$sig" -Q 2>/dev/null); then
      if [[ "$tc" =~ ^"$kind $what timestamp:"[0-9]+$ ]]; then
        echo "firma valida ($(basename "$k"))"
        return 0
      fi
      echo "firma per «$tc», attesa «$kind $what»"
      return 1
    fi
  done
  echo "firma non valida per nessuna chiave fidata ($(basename "$dir"))"
  return 1
}
