#!/bin/bash
###############################################################################
# SSH solo con la chiave, sulle centraline e sui server (Redmine #770).
#
#   ./scripts/ssh-solo-chiave.sh --centralina <nome> [--centralina <nome> ...] [--apply]
#   ./scripts/ssh-solo-chiave.sh --host <alias ssh> [--host <alias> ...] [--apply]
#   ./scripts/ssh-solo-chiave.sh --tutte [--inventario hosts.json] [--apply]
#   ./scripts/ssh-solo-chiave.sh <bersagli> --rollback [--apply]
#
# Gira dal PC. Oggi le centraline accettano anche la password, e la password
# dell'utente openhab era la stessa ovunque: chi la conosce entra su tutte.
# Lo script spegne l'accesso con password e lascia solo quello con la chiave.
#
# Senza --apply e' una prova a vuoto: per ogni host dice versione di OpenSSH,
# impostazioni di oggi, metodi che il server offre, utenti con le chiavi,
# utenti che perderebbero l'accesso, sezioni Match, e cosa scriverebbe
# (provando le righe nuove con sshd -t su una copia, senza toccare niente).
#
# Con --apply, per ogni host:
#   1. entra con la chiave (BatchMode, IdentitiesOnly) e tiene aperta quella
#      connessione (ControlMaster): tutto passa da li'. Se la chiave non entra
#      non cambia niente: la chiave si installa a mano (ssh-copy-id);
#   2. scrive /etc/ssh/sshd_config.d/00-arfea-solo-chiave.conf (in sshd vale il
#      primo valore letto: il nome con 00 viene prima di 50-cloud-init.conf).
#      Dove sshd_config non ha l'Include (OpenSSH vecchi, Raspbian stretch) o
#      dove le righe di sshd_config prima dell'Include vincono, le mette in testa
#      a sshd_config fra due righe-segnaposto;
#   3. sshd -t e controllo dei valori effettivi (sshd -T); se qualcosa non va,
#      toglie tutto e non ricarica;
#   4. arma un ritorno indietro automatico (ARFEA_SSH_ATTESA secondi, default
#      300) che scatta se dal PC non arriva la conferma: anche se la connessione
#      cade proprio adesso, la centralina torna com'era da sola;
#   5. ricarica sshd. Le sessioni aperte restano;
#   6. dal PC prova una connessione NUOVA con la chiave e una con la sola
#      password, che deve essere rifiutata. Se la chiave non entra piu', torna
#      indietro dalla connessione aperta; se va, conferma e il ritorno
#      automatico si spegne.
# Righe scritte: PasswordAuthentication no, KbdInteractiveAuthentication no (e
# ChallengeResponseAuthentication no prima di OpenSSH 8.7), PermitRootLogin
# prohibit-password (resta "no" se era "no"), X11Forwarding no, MaxAuthTries 3.
#
# Gli host senza OpenSSH (router con dropbear) si saltano. Su un host che non
# e' una centralina (per esempio un Nextcloud), se altri utenti entrano oggi
# con la password e non hanno chiavi, non cambia niente senza
# --conferma-utenti. Con piu' host e --apply si ferma al primo errore
# (--continua per andare avanti).
#
# --rollback toglie le righe messe dallo script e ricarica sshd.
# --chiedi-sudo chiede una volta la password di sudo, per gli host dove sudo la
# vuole (non la stampa e non la scrive da nessuna parte).
# --ssh-config FILE passa a ssh un altro file di configurazione (per le prove).
# Solo per le prove: ARFEA_SSH_PROVA_ROTTA=1 aggiunge "DenyUsers <utente>" alle
# righe nuove, cosi' la connessione nuova non entra e si vede il ritorno indietro.
#
# --centralina e --tutte prendono nome, IP, utente e chiave dall'inventario di
# arfea-manager (default ../arfea-manager/hosts.json accanto al repo);
# --host usa un alias di ~/.ssh/config. Non stampa mai chiavi ne' password.
###############################################################################
set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
INV="$REPO/../arfea-manager/hosts.json"
CENTRALINE=(); HOSTS=(); ALL=false; APPLY=false; ROLLBACK=false
ASK_SUDO=false; CONF_UTENTI=no; CONTINUA=false; SSHCFG=""
ATTESA=${ARFEA_SSH_ATTESA:-300}
ROTTA=no; [[ ${ARFEA_SSH_PROVA_ROTTA:-} == 1 ]] && ROTTA=si   # solo per le prove: rompe la connessione nuova

uso() {
  sed -n '3,7p' "$0" | sed 's/^# \{0,1\}//'
  echo "altre opzioni: --inventario FILE, --chiedi-sudo, --conferma-utenti, --continua, --ssh-config FILE"
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --centralina) [[ -n "${2:-}" ]] || { echo "--centralina vuole il nome dell'inventario"; exit 1; }; CENTRALINE+=("$2"); shift ;;
    --host) [[ -n "${2:-}" ]] || { echo "--host vuole un alias di ~/.ssh/config"; exit 1; }; HOSTS+=("$2"); shift ;;
    --tutte) ALL=true ;;
    --inventario) [[ -f "${2:-}" ]] || { echo "--inventario vuole il file hosts.json di arfea-manager"; exit 1; }; INV=$2; shift ;;
    --apply) APPLY=true ;;
    --rollback) ROLLBACK=true ;;
    --chiedi-sudo) ASK_SUDO=true ;;
    --conferma-utenti) CONF_UTENTI=si ;;
    --continua) CONTINUA=true ;;
    --ssh-config) [[ -f "${2:-}" ]] || { echo "--ssh-config vuole un file"; exit 1; }; SSHCFG=$2; shift ;;
    -h|--help) uso; exit 0 ;;
    *) echo "opzione sconosciuta: $1"; uso; exit 1 ;;
  esac
  shift
done
if [[ ${#CENTRALINE[@]} -eq 0 && ${#HOSTS[@]} -eq 0 ]] && ! $ALL; then uso; exit 1; fi
[[ $ATTESA =~ ^[0-9]+$ ]] && (( ATTESA >= 20 )) || { echo "ARFEA_SSH_ATTESA deve essere un numero di secondi, almeno 20"; exit 1; }

TMPD=$(mktemp -d /tmp/ssc.XXXXXX)
trap 'rm -rf "$TMPD"' EXIT
REMOTE="$TMPD/remoto.sh"

# --------------------------------------------------------------------------- sull'host
# Argomenti: modo utente indirizzo-del-client conferma-utenti attesa.
# Modi: rilievo, applica, conferma, ritorna, ritorno-automatico,
# rollback-rilievo, rollback. L'ultima riga e' sempre "ESITO|<stato>|<nota>".
cat >"$REMOTE" <<'REMOTE_EOF'
set -u
MODE=$1; U=${2:-root}; A=${3:-127.0.0.1}; CONF_UTENTI=${4:-no}; ATTESA=${5:-300}; ROTTA=${6:-no}
CFG=/etc/ssh/sshd_config
DROP=/etc/ssh/sshd_config.d/00-arfea-solo-chiave.conf
M1='# >>> arfea-ssh-solo-chiave (Redmine #770): righe di ssh-solo-chiave.sh, si tolgono con --rollback'
M2='# <<< arfea-ssh-solo-chiave'
COPIA=/run/arfea-ssh-solo-chiave.sh     # questo script, per il ritorno automatico
PIDF=/run/arfea-ssh-ripristino.pid
UNIT=arfea-ssh-ripristino
log() { echo "   $*"; }
info() { [[ $MODE == rilievo ]] && echo "   $*"; return 0; }   # il rilievo si mostra una volta sola
esito() { echo "ESITO|$1|$2"; exit 0; }

SSHD=$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)
[[ -x $SSHD ]] || esito "non OpenSSH" "sshd non c'e' (dropbear?): salto"
ver=$({ "$SSHD" -V 2>&1 || true; } | grep -om1 'OpenSSH_[0-9]*\.[0-9]*' | cut -d_ -f2)
vmaj=${ver%%.*}; vmin=${ver#*.}
vnum=$(( ${vmaj:-0} * 100 + ${vmin:-0} ))

eff() {  # config effettiva per l'utente e l'indirizzo di questa connessione; $1 = file alternativo
  local f=()
  [[ -n ${1:-} ]] && f=(-f "$1")
  "$SSHD" -T "${f[@]}" -C "user=$U,host=$A,addr=$A" 2>/dev/null || "$SSHD" -T "${f[@]}" 2>/dev/null
}
problemi() {  # da sshd -T su stdin: cosa permette ancora l'accesso senza chiave
  awk '
    $1=="passwordauthentication"          && $2!="no" {print "PasswordAuthentication " $2}
    $1=="kbdinteractiveauthentication"    && $2!="no" {print "KbdInteractiveAuthentication " $2}
    $1=="challengeresponseauthentication" && $2!="no" {print "ChallengeResponseAuthentication " $2}
    $1=="permitrootlogin"                 && $2=="yes" {print "PermitRootLogin yes"}
    $1=="x11forwarding"                   && $2!="no" {print "X11Forwarding " $2}
    $1=="maxauthtries"                    && $2+0>3   {print "MaxAuthTries " $2}
  ' | paste -sd, - | sed 's/,/, /g'
}
valore() { eff | awk -v k="$1" '$1==k {print $2; exit}'; }
righe() {
  local prl mat
  prl=$(valore permitrootlogin)
  case "$prl" in
    no|forced-commands-only) ;;
    *) if (( vnum >= 700 )); then prl=prohibit-password; else prl=without-password; fi ;;
  esac
  mat=$(valore maxauthtries)
  [[ $mat =~ ^[0-9]+$ ]] && (( mat <= 3 )) || mat=3
  echo "PasswordAuthentication no"
  echo "KbdInteractiveAuthentication no"
  (( vnum < 807 )) && echo "ChallengeResponseAuthentication no"
  echo "PermitRootLogin $prl"
  echo "X11Forwarding no"
  echo "MaxAuthTries $mat"
  # solo per le prove (ARFEA_SSH_PROVA_ROTTA=1 sul PC): la connessione nuova non entra
  [[ $ROTTA == si ]] && echo "DenyUsers $U"
  return 0
}
ha_include() { grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$CFG"; }
nostro() { local s=(); [[ -f $DROP ]] && s+=("file $DROP"); grep -qF "$M1" "$CFG" && s+=("righe in testa a $CFG"); echo "${s[*]:-}"; }
centralina() { [[ -d /opt/docker_store || -d /etc/openhab || -d /etc/openhab2 ]] || id openhab >/dev/null 2>&1; }
togli() {
  rm -f "$DROP"
  grep -qF "$M1" "$CFG" && sed -i '\|^# >>> arfea-ssh-solo-chiave|,\|^# <<< arfea-ssh-solo-chiave|d' "$CFG"
  return 0
}
ricarica() {
  "$SSHD" -t || return 1
  if [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1; then
    local u
    for u in ssh sshd; do
      systemctl is-active -q "$u.service" 2>/dev/null && systemctl reload "$u.service" && return 0
    done
  fi
  service ssh reload >/dev/null 2>&1 && return 0
  service sshd reload >/dev/null 2>&1 && return 0
  local pf
  for pf in /run/sshd.pid /var/run/sshd.pid; do
    [[ -s $pf ]] && kill -HUP "$(cat "$pf")" 2>/dev/null && return 0
  done
  return 1
}
arma() {  # ritorno indietro automatico fra ATTESA secondi, se non arriva la conferma
  disarma
  install -m 700 "$0" "$COPIA"
  if [[ -d /run/systemd/system ]] && command -v systemd-run >/dev/null 2>&1; then
    systemd-run --quiet --unit="$UNIT" --on-active="$ATTESA" /bin/bash "$COPIA" ritorno-automatico \
      && { log "ritorno automatico armato: $ATTESA s (unita' $UNIT)"; return 0; }
  fi
  setsid nohup bash -c "sleep $ATTESA; bash $COPIA ritorno-automatico" >/dev/null 2>&1 </dev/null &
  echo $! >"$PIDF"
  log "ritorno automatico armato: $ATTESA s (processo $!)"
}
disarma() {
  if command -v systemctl >/dev/null 2>&1; then
    systemctl stop "$UNIT.timer" >/dev/null 2>&1
    systemctl reset-failed "$UNIT.timer" "$UNIT.service" >/dev/null 2>&1
  fi
  # setsid: il processo e' capo del suo gruppo, cosi' va via anche lo sleep
  [[ -s $PIDF ]] && { kill -- "-$(cat "$PIDF")" 2>/dev/null || kill "$(cat "$PIDF")" 2>/dev/null; }
  rm -f "$PIDF" "$COPIA"
  return 0
}
utenti() {  # "nome|chiavi|password" per gli utenti con una shell di login
  local akf name x uid gid gecos home shell nk p pw
  akf=$(eff | awk '$1=="authorizedkeysfile" {$1=""; print substr($0,2); exit}')
  [[ -n $akf ]] || akf=".ssh/authorized_keys .ssh/authorized_keys2"
  while IFS=: read -r name x uid gid gecos home shell; do
    case "$shell" in ""|*/nologin|*/false|*/sync|*/shutdown|*/halt) continue ;; esac
    nk=0
    for p in $akf; do
      p=${p//%h/$home}; p=${p//%u/$name}; p=${p//%%/%}
      [[ $p == /* ]] || p="$home/$p"
      [[ -f $p ]] && nk=$(( nk + $(grep -cvE '^[[:space:]]*(#|$)' "$p") ))
    done
    pw=$(awk -F: -v u="$name" '$1==u {print $2}' /etc/shadow 2>/dev/null)
    case "$pw" in ""|'!'*|'*'*) pw=no ;; *) pw=si ;; esac
    echo "$name|$nk|$pw"
  done </etc/passwd
}
match_blocchi() {
  local f
  for f in "$CFG" /etc/ssh/sshd_config.d/*.conf; do
    [[ -f $f ]] || continue
    awk -v f="$f" '
      /^[[:space:]]*(#|$)/ {next}
      tolower($1)=="match" {m=$0; sub(/^[[:space:]]+/, "", m); next}
      m!="" && tolower($1) ~ /^(passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|permitrootlogin|authenticationmethods)$/ {
        print f ": " m " -> " $1 " " $2 }' "$f"
  done
}

case "$MODE" in
  conferma)
    disarma; esito "fatto" "ritorno automatico spento" ;;
  ritorna)
    disarma; togli
    ricarica && esito "tornato com'era" "righe tolte, sshd ricaricato"
    esito "errore" "righe tolte ma sshd non si ricarica: vedere a mano" ;;
  ritorno-automatico)
    togli; ricarica
    logger -t arfea-ssh "ssh-solo-chiave: nessuna conferma dal PC, configurazione di sshd tornata com'era" 2>/dev/null
    rm -f "$PIDF" "$COPIA"
    exit 0 ;;
  rollback-rilievo)
    n=$(nostro)
    [[ -n $n ]] && esito "da togliere" "$n"
    esito "niente da togliere" "nessuna riga di ssh-solo-chiave" ;;
  rollback)
    n=$(nostro)
    [[ -n $n ]] || esito "niente da togliere" "nessuna riga di ssh-solo-chiave"
    disarma; togli
    ricarica && esito "tolto" "$n"
    esito "errore" "righe tolte ma sshd non si ricarica: vedere a mano" ;;
esac

# ---- rilievo (anche prima dell'applica)
osname=$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-?}")
info "OpenSSH ${ver:-?}, $osname"
if centralina; then info "e' una centralina"; else info "NON e' una centralina: guardare bene gli utenti qui sotto"; fi
info "oggi per $U: $(eff | awk '$1 ~ /^(passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication|permitrootlogin|x11forwarding|maxauthtries)$/ {printf "%s %s, ", $1, $2}' | sed 's/, $//')"
if ha_include; then info "sshd_config ha l'Include di sshd_config.d: file $DROP"; else info "sshd_config senza Include di sshd_config.d: righe in testa a $CFG"; fi
n=$(nostro); [[ -n $n ]] && info "ci sono gia' le righe di ssh-solo-chiave: $n"
conchiave=(); persi=()
while IFS='|' read -r name nk pw; do
  (( nk > 0 )) && conchiave+=("$name($nk)")
  [[ $pw == si ]] && (( nk == 0 )) && [[ $name != "$U" ]] && persi+=("$name")
done < <(utenti)
info "utenti con chiavi autorizzate: ${conchiave[*]:-nessuno}"
info "perderebbero l'accesso ssh (hanno la password, nessuna chiave): ${persi[*]:-nessuno}"
mb=$(match_blocchi)
if [[ -n $mb ]]; then
  info "sezioni Match che toccano l'accesso (per chi corrisponde valgono queste):"
  while IFS= read -r l; do info "  $l"; done <<<"$mb"
fi

prima=$(eff | problemi)
if [[ $MODE == rilievo ]]; then
  [[ -z $prima ]] && esito "gia' a posto" "accetta solo la chiave"
  prova=$(mktemp); { righe; cat "$CFG"; } >"$prova"
  if ! out=$("$SSHD" -t -f "$prova" 2>&1); then
    rm -f "$prova"
    log "le righe nuove non passano sshd -t: $out"
    esito "errore" "le righe nuove non passano sshd -t"
  fi
  dopo=$(eff "$prova" | problemi); rm -f "$prova"
  log "scriverebbe: $(righe | paste -sd';' - | sed 's/;/; /g')"
  [[ -n $dopo ]] && esito "errore" "anche con le righe nuove resterebbe: $dopo"
  esito "da cambiare" "oggi: $prima"
fi

[[ $MODE == applica ]] || esito "errore" "modo sconosciuto: $MODE"

# ---- applica
if [[ -z $prima && -z $(nostro) ]]; then esito "gia' a posto" "accetta solo la chiave"; fi
if ! centralina && (( ${#persi[@]} > 0 )) && [[ $CONF_UTENTI != si ]]; then
  esito "da confermare" "non e' una centralina e ${persi[*]} entra/entrano con la password: rilanciare con --conferma-utenti"
fi
bak="$CFG.arfea-$(date +%Y%m%d-%H%M%S)"
cp -a "$CFG" "$bak" && log "copia di sshd_config: $bak"
togli
nuove=$(righe)
modo=""
if ha_include; then
  mkdir -p /etc/ssh/sshd_config.d
  { echo "# ssh-solo-chiave.sh (Redmine #770): solo accesso con la chiave."
    echo "# Si toglie con ssh-solo-chiave.sh --rollback. In sshd vale il primo valore letto."
    echo "$nuove"; } >"$DROP"
  chmod 644 "$DROP"
  modo="file $DROP"
  if ! out=$("$SSHD" -t 2>&1); then
    togli; log "sshd -t: $out"; esito "errore" "sshd -t rifiuta le righe nuove: niente cambiato"
  fi
  rest=$(eff | problemi)
  if [[ -n $rest ]]; then
    log "il file in sshd_config.d non basta (resta: $rest): metto le righe in testa a sshd_config"
    rm -f "$DROP"; modo=""
  fi
fi
if [[ -z $modo ]]; then
  nuovo=$(mktemp)
  { echo "$M1"; echo "$nuove"; echo "$M2"; cat "$CFG"; } >"$nuovo"
  cat "$nuovo" >"$CFG"; rm -f "$nuovo"      # cat >: restano proprietario e permessi
  modo="righe in testa a $CFG"
  if ! out=$("$SSHD" -t 2>&1); then
    togli; log "sshd -t: $out"; esito "errore" "sshd -t rifiuta le righe nuove: niente cambiato"
  fi
fi
rest=$(eff | problemi)
[[ -z $rest ]] || { togli; esito "errore" "anche con le righe nuove resta: $rest (niente cambiato)"; }
arma
if ! ricarica; then
  disarma; togli; ricarica
  esito "errore" "sshd non si ricarica: righe tolte"
fi
# una sezione Match puo' riaccendere la password per qualcuno: lo script non la tocca
mpw=$(match_blocchi | grep -iE ' (passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication) yes$' \
      | sed 's/.*: //' | paste -sd';' - | sed 's/;/; /g')
esito "ricaricato" "$modo${mpw:+ | MATCH: $mpw}"
REMOTE_EOF

# --------------------------------------------------------------------------- dal PC
T_LABEL=(); T_KIND=(); T_DEST=(); T_USER=(); T_IP=(); T_KEY=(); T_PORT=()
SKIPPED=()
add_alias() { T_LABEL+=("$1"); T_KIND+=(alias); T_DEST+=("$1"); T_USER+=(""); T_IP+=(""); T_KEY+=(""); T_PORT+=(""); }
for h in "${HOSTS[@]}"; do add_alias "$h"; done

if [[ ${#CENTRALINE[@]} -gt 0 ]] || $ALL; then
  [[ -f $INV ]] || { echo "inventario non trovato: $INV (usa --inventario)"; exit 1; }
  PYINV="$TMPD/inv.py"
  cat >"$PYINV" <<'PY'
import json, os, sys
inv = json.load(open(sys.argv[1]))
hosts = inv.get("hosts", []) if isinstance(inv, dict) else inv
want = sys.argv[2:]
found = set()
rows = []
for h in hosts:
    name = h.get("name") or h.get("id") or ""
    if want and name not in want and (h.get("id") or "") not in want:
        continue
    found.update({name, h.get("id") or ""})
    key = os.path.expanduser(h.get("identity_file") or "")
    kind = "OK" if key else "NOKEY"
    rows.append("|".join([kind, name, h.get("user") or "", h.get("ip") or "",
                          key, str(h.get("port") or "")]))
for w in want:
    if w not in found:
        rows.append("|".join(["MISSING", w, "", "", "", ""]))
print("\n".join(rows))
PY
  if $ALL; then inv_out=$(python3 -I "$PYINV" "$INV"); else inv_out=$(python3 -I "$PYINV" "$INV" "${CENTRALINE[@]}"); fi
  while IFS='|' read -r kind name user ip key port; do
    [[ -n $kind ]] || continue
    case $kind in
      OK) T_LABEL+=("$name ($ip)"); T_KIND+=(inv); T_DEST+=("$ip"); T_USER+=("$user"); T_IP+=("$ip"); T_KEY+=("$key"); T_PORT+=("$port") ;;
      NOKEY) SKIPPED+=("$name|senza chiave nell'inventario") ;;
      MISSING) SKIPPED+=("$name|non c'e' nell'inventario (per un alias di ~/.ssh/config: --host)") ;;
    esac
  done <<<"$inv_out"
fi
[[ ${#T_LABEL[@]} -gt 0 ]] || { for s in "${SKIPPED[@]}"; do echo "${s%%|*}: ${s#*|}"; done; echo "nessun host da controllare"; exit 1; }

SUDOPW=""
if $ASK_SUDO; then
  read -rsp "Password di sudo (per gli host dove sudo la chiede): " SUDOPW </dev/tty; echo
fi

BASE=(-o BatchMode=yes -o ConnectTimeout=12 -o ServerAliveInterval=15 -o ServerAliveCountMax=3
      -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR)
[[ -n $SSHCFG ]] && BASE=(-F "$SSHCFG" "${BASE[@]}")
filtro() { grep -vE 'post-quantum|store now, decrypt later|openssh.com/pq.html' || true; }

dest() {  # DEST = argomenti di ssh per l'host i
  local i=$1
  DEST=()
  if [[ ${T_KIND[i]} == inv ]]; then
    DEST=(-o IdentitiesOnly=yes -o PubkeyAuthentication=yes -i "${T_KEY[i]}" -l "${T_USER[i]}")
    [[ -n ${T_PORT[i]} ]] && DEST+=(-p "${T_PORT[i]}")
    DEST+=("${T_IP[i]}")
  else
    DEST=("${T_DEST[i]}")
  fi
}
SOCK="$TMPD/m"
apri_master() {  # 0 se entra con la chiave; il messaggio di ssh in $TMPD/err
  dest "$1"
  ssh "${BASE[@]}" -o PreferredAuthentications=publickey -o ControlMaster=yes -o ControlPath="$SOCK" \
      -o ControlPersist=no -fN "${DEST[@]}" </dev/null >/dev/null 2>"$TMPD/err"
}
sul_master() {  # comando sull'host i attraverso la connessione aperta (stdin passa)
  local i=$1; shift
  dest "$i"
  timeout 180 ssh "${BASE[@]}" -o ControlMaster=no -o ControlPath="$SOCK" "${DEST[@]}" "$@" 2>&1 | filtro
  return "${PIPESTATUS[0]}"
}
chiudi_master() { dest "$1"; ssh "${BASE[@]}" -o ControlPath="$SOCK" -O exit "${DEST[@]}" >/dev/null 2>&1; rm -f "$SOCK"; }
nuova_con_chiave() {  # connessione nuova, senza il master
  # </dev/null: da terminale timeout mette ssh in secondo piano, e un ssh che
  # legge dal terminale resta fermo (SIGTTIN) senza che timeout lo sblocchi
  dest "$1"
  timeout 40 ssh "${BASE[@]}" -n -o ControlMaster=no -o ControlPath=none -o PreferredAuthentications=publickey \
      "${DEST[@]}" true </dev/null >/dev/null 2>"$TMPD/err"
}
metodi_senza_chiave() {  # i metodi che il server offre a chi non ha la chiave
  dest "$1"
  local out
  out=$(timeout 40 ssh "${BASE[@]}" -o ControlMaster=no -o ControlPath=none -o PubkeyAuthentication=no \
        -o PreferredAuthentications=password,keyboard-interactive -o NumberOfPasswordPrompts=0 \
        "${DEST[@]}" true 2>&1 </dev/null)
  sed -nE 's/.*Permission denied \(([^)]*)\).*/\1/p' <<<"$out" | tail -1
}

PRE=""; RPATH=""; UTENTE=""; CLIENT=""; SUDO=""
remoto() {  # esegue lo script sull'host i nel modo $2; stampa l'output
  local i=$1 mode=$2 cmd
  cmd="bash $RPATH $mode $UTENTE $CLIENT $CONF_UTENTI $ATTESA $ROTTA"
  case $SUDO in
    root) sul_master "$i" "$cmd" </dev/null ;;
    nopw) sul_master "$i" "sudo -n $cmd" </dev/null ;;
    pw)   printf '%s\n' "$SUDOPW" | sul_master "$i" "sudo -S -p '' $cmd" ;;
  esac
}
esito_di() { grep '^ESITO|' <<<"$1" | tail -1; }
mostra() { grep -v '^ESITO|' <<<"$1"; }

if $ROLLBACK; then
  $APPLY && echo "ROLLBACK: tolgo le righe di ssh-solo-chiave e ricarico sshd" \
         || echo "PROVA A VUOTO del rollback: dico solo cosa toglierei (--apply per toglierle)"
else
  $APPLY && echo "APPLY: sugli host che passano i controlli spengo l'accesso con password" \
         || echo "PROVA A VUOTO: non tocco niente (--apply per spegnere l'accesso con password)"
fi

R_STATO=(); R_NOTA=(); ERRORI=0; FERMO=false
for i in "${!T_LABEL[@]}"; do
  if $FERMO; then R_STATO[i]="non fatto"; R_NOTA[i]="fermo dopo un errore (--continua per andare avanti)"; continue; fi
  echo; echo "== ${T_LABEL[i]}"
  if ! apri_master "$i"; then
    msg=$(filtro <"$TMPD/err" | tail -1)
    case "$msg" in
      *"Permission denied"*) R_STATO[i]="senza chiave"; R_NOTA[i]="la chiave non entra: installarla (ssh-copy-id) e rilanciare" ;;
      *"timed out"*|*"No route"*|*"refused"*|*"resolve"*|*"unreachable"*) R_STATO[i]="non raggiungibile"; R_NOTA[i]=${msg:0:90} ;;
      *) R_STATO[i]="errore"; R_NOTA[i]=${msg:-ssh non entra}; R_NOTA[i]=${R_NOTA[i]:0:90} ;;
    esac
    echo "   ${R_STATO[i]}: ${R_NOTA[i]}"
    continue
  fi
  pre=$(sul_master "$i" 'if [ -x /usr/sbin/sshd ] || command -v sshd >/dev/null 2>&1; then echo SSHD=si; else echo SSHD=no; fi
    command -v bash >/dev/null 2>&1 && echo BASH=si
    echo UTENTE=$(id -un); set -- $SSH_CONNECTION; echo CLIENT=$1
    if [ "$(id -u)" = 0 ]; then echo SUDO=root
    elif sudo -n true >/dev/null 2>&1; then echo SUDO=nopw
    elif command -v sudo >/dev/null 2>&1; then echo SUDO=pw
    else echo SUDO=assente; fi' </dev/null)
  UTENTE=$(sed -n 's/^UTENTE=//p' <<<"$pre"); CLIENT=$(sed -n 's/^CLIENT=//p' <<<"$pre"); SUDO=$(sed -n 's/^SUDO=//p' <<<"$pre")
  if ! grep -q '^SSHD=si' <<<"$pre"; then
    R_STATO[i]="non OpenSSH"; R_NOTA[i]="sshd non c'e' (router con dropbear?): saltato"
    echo "   ${R_NOTA[i]}"; chiudi_master "$i"; continue
  fi
  if ! grep -q '^BASH=si' <<<"$pre"; then
    R_STATO[i]="errore"; R_NOTA[i]="manca bash"; echo "   manca bash"; chiudi_master "$i"; ERRORI=$((ERRORI+1)); continue
  fi
  case $SUDO in
    root|nopw) ;;
    pw) if [[ -z $SUDOPW ]]; then
          R_STATO[i]="saltato"; R_NOTA[i]="sudo vuole la password: rilanciare con --chiedi-sudo"
          echo "   ${R_NOTA[i]}"; chiudi_master "$i"; continue
        fi ;;
    *) R_STATO[i]="errore"; R_NOTA[i]="sudo non c'e' e l'utente non e' root"; echo "   ${R_NOTA[i]}"; chiudi_master "$i"; ERRORI=$((ERRORI+1)); continue ;;
  esac
  RPATH=$(sul_master "$i" 'f=$(mktemp /tmp/arfea-ssh.XXXXXX) && cat >"$f" && echo "$f"' <"$REMOTE" | tail -1)
  if [[ $RPATH != /tmp/arfea-ssh.* ]]; then
    R_STATO[i]="errore"; R_NOTA[i]="non riesco a copiare lo script sull'host"; echo "   ${R_NOTA[i]}"; chiudi_master "$i"; ERRORI=$((ERRORI+1)); continue
  fi

  if $ROLLBACK; then
    mode=rollback-rilievo; $APPLY && mode=rollback
    out=$(remoto "$i" "$mode"); mostra "$out"
    e=$(esito_di "$out"); R_STATO[i]=$(cut -d'|' -f2 <<<"$e"); R_NOTA[i]=$(cut -d'|' -f3- <<<"$e")
    [[ -z $e ]] && { R_STATO[i]="errore"; R_NOTA[i]=$(grep . <<<"$out" | tail -1 | cut -c1-90); }
    if [[ $mode == rollback && ${R_STATO[i]} == tolto ]]; then
      echo "   il server offre oggi: $(metodi_senza_chiave "$i" || true) (oltre alla chiave)"
    fi
  else
    out=$(remoto "$i" rilievo); mostra "$out"
    echo "   senza chiave il server offre: $(metodi_senza_chiave "$i")"
    e=$(esito_di "$out"); R_STATO[i]=$(cut -d'|' -f2 <<<"$e"); R_NOTA[i]=$(cut -d'|' -f3- <<<"$e")
    [[ -z $e ]] && { R_STATO[i]="errore"; R_NOTA[i]=$(grep . <<<"$out" | tail -1 | cut -c1-90); }
    if $APPLY && [[ ${R_STATO[i]} == "da cambiare" ]]; then
      out=$(remoto "$i" applica); mostra "$out"
      e=$(esito_di "$out"); st=$(cut -d'|' -f2 <<<"$e"); nota=$(cut -d'|' -f3- <<<"$e")
      if [[ $st != ricaricato ]]; then
        R_STATO[i]=${st:-errore}; R_NOTA[i]=${nota:-$(grep . <<<"$out" | tail -1 | cut -c1-90)}
      else
        ok=false
        for t in 1 2 3; do nuova_con_chiave "$i" && { ok=true; break; }; sleep 3; done
        if ! $ok; then
          echo "   la connessione NUOVA con la chiave non entra: torno indietro"
          out=$(remoto "$i" ritorna); mostra "$out"
          if nuova_con_chiave "$i"; then
            R_STATO[i]="errore"; R_NOTA[i]="la chiave non entrava con le righe nuove: tornato com'era"
          else
            R_STATO[i]="errore"; R_NOTA[i]="la chiave non entra nemmeno dopo il ritorno: VEDERE SUBITO (ritorno automatico fra $ATTESA s)"
          fi
        else
          met=$(metodi_senza_chiave "$i")
          echo "   connessione nuova con la chiave: entra; senza chiave il server offre: ${met:-?}"
          conf=$(remoto "$i" conferma); e=$(esito_di "$conf")
          if [[ $(cut -d'|' -f2 <<<"$e") != fatto ]]; then
            # il master puo' essere caduto: si riapre e si riprova, se no scatta il ritorno automatico
            chiudi_master "$i"; apri_master "$i" && conf=$(remoto "$i" conferma) && e=$(esito_di "$conf")
          fi
          if [[ $(cut -d'|' -f2 <<<"$e") == fatto ]]; then
            R_STATO[i]="fatto"; R_NOTA[i]="$nota"
            if [[ $nota == *"| MATCH: "* ]]; then
              R_STATO[i]="fatto, da vedere"; R_NOTA[i]="password ancora accesa da una sezione Match: ${nota#*| MATCH: }"
            fi
            if [[ $met == *password* || $met == *keyboard-interactive* ]]; then
              R_STATO[i]="fatto, da vedere"; R_NOTA[i]="offre ancora $met a chi non ha la chiave (sezione Match?)"
            fi
          else
            R_STATO[i]="errore"; R_NOTA[i]="conferma non arrivata: fra $ATTESA s l'host torna com'era da solo"
          fi
        fi
      fi
    fi
  fi
  [[ ${R_STATO[i]} == errore ]] && ERRORI=$((ERRORI+1))
  sul_master "$i" "rm -f $RPATH" </dev/null >/dev/null 2>&1
  chiudi_master "$i"
  if $APPLY && [[ ${R_STATO[i]} == errore ]] && ! $CONTINUA && (( ${#T_LABEL[@]} > 1 )); then FERMO=true; fi
done

echo; echo "== riepilogo"
for i in "${!T_LABEL[@]}"; do
  printf '%-40s %-20s %s\n' "${T_LABEL[i]}" "${R_STATO[i]:-?}" "${R_NOTA[i]:-}"
done
for s in "${SKIPPED[@]}"; do printf '%-40s %-20s %s\n' "${s%%|*}" "saltato" "${s#*|}"; done
(( ERRORI == 0 ))
