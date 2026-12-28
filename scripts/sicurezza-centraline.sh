#!/bin/bash
###############################################################################
# Sicurezza delle centraline, dal PC, per la flotta (Redmine #776, #779, #797, #799, #802, #807, #825, #1239).
#
#   ./scripts/sicurezza-centraline.sh aggiornamenti <bersagli> [--apply]
#   ./scripts/sicurezza-centraline.sh aggiornamenti <bersagli> --rollback [--apply]
#   ./scripts/sicurezza-centraline.sh rilievo <bersagli>
#   ./scripts/sicurezza-centraline.sh password-openhab <bersagli> [--apply]
#   ./scripts/sicurezza-centraline.sh cestini <bersagli> [--apply]
#   ./scripts/sicurezza-centraline.sh servizi-vecchi <bersagli> [--forza] [--apply]
#   ./scripts/sicurezza-centraline.sh chiavi-vpn <bersagli> [--apply]
#   ./scripts/sicurezza-centraline.sh oh2 <bersagli> [--parte pacchetto|log4j|nginx|firewall] [--apply]
#   ./scripts/sicurezza-centraline.sh oh2 <bersagli> --parte nginx|firewall --togli [--apply]
#
# bersagli: --centralina <nome> (anche piu' volte), --tutte (inventario di
# arfea-manager), --host <alias di ~/.ssh/config> (anche piu' volte).
#
# aggiornamenti: aggiornamenti automatici SOLO di sicurezza (unattended-upgrades
#   limitato agli archivi di sicurezza, senza Docker, kernel, firmware, openvpn,
#   rete, servizi nativi di produzione; mai riavvii; ogni settimana sulle
#   Raspberry). Senza --apply e' una prova a vuoto: dice com'e' il sistema (anche
#   se e' ancora supportato), cosa e' gia' attivo e quali aggiornamenti di
#   sicurezza si installerebbero oggi e quali resterebbero esclusi. --rollback
#   rimette com'era (timer di apt compresi; toglie unattended-upgrades solo se
#   l'aveva installato lo script).
# rilievo: sola lettura, non cambia mai niente. Problemi rimasti sugli impianti
#   migrati dal vecchio stack: utenti OpenHAB con password banale (admin/admin),
#   Samba acceso con guest, mosquitto anonimo dove il nativo aveva la password,
#   docker-socket-proxy ancora presente; piu' sistema fuori supporto e
#   aggiornamenti automatici di serie senza esclusioni; inode di / sopra l'80%,
#   posta in coda di exim4, dpkg lasciato a meta', righe del cron che usano
#   l'OpenHAB nativo, frontail acceso o i suoi avanzi (Redmine #845, #846, #608).
#   Avvisa e basta, col comando che sistema ogni cosa.
# password-openhab: utenti OpenHAB con password banale (quelli del rilievo).
#   Senza --apply li elenca e prova la console Karaf. Con --apply: password nuova
#   casuale dalla console Karaf, OpenHAB acceso (niente riavvio), sessioni di
#   quell'utente chiuse; la nuova va in .credentials del controller (0600) e sul
#   PC in ~/.arfea/password-openhab.txt (0600), mai a schermo.
# cestini: cartelle .deleted nei dati (vecchi cestini: su un impianto c'era una
#   config VPN con la chiave privata). Senza --apply le elenca coi file piu'
#   recenti; con --apply le cancella.
# servizi-vecchi: Samba e ser2net via da tutte le centraline (#807). La prova a
#   vuoto dice chi li usa adesso; con --apply config salvate, servizi spenti,
#   pacchetti tolti. Uno con un client collegato si salta (--forza: lo stesso).
# chiavi-vpn: la config OpenVPN con dentro le chiavi, leggibile da ogni utente della
#   centralina (#1239). Senza --apply elenca i file con chiavi in /etc/openvpn e i
#   permessi, e le copie della config altrove (conf/scripts di OpenHAB, home), con
#   detto se la chiave e' quella in uso. Con --apply mette a root:root 600 i file di
#   /etc/openvpn; la VPN non si ferma ne' si riavvia. Le copie non le tocca mai.
# oh2: pacchetto di sicurezza per le centraline con OpenHAB 2 nativo, senza
#   controller (lo fa scripts/sicurezza-oh2.sh sull'host, #802). pacchetto (il
#   default) fa con un solo riavvio di OpenHAB: log4j (Log4Shell, #806), nginx
#   (OpenHAB resta sulla 8080 ma solo su 127.0.0.1; da fuori la 8080 passa da un
#   nginx che dalla LAN lascia passare solo l'uso; il nginx di openHABian su
#   80/443 si spegne; #809, #825), firewall (porte di servizio chiuse alla LAN,
#   #808). --parte ne sceglie una. Il firewall si conferma con una connessione SSH
#   nuova: se non entra, dopo 5 minuti si toglie da solo. Dove non c'e' OpenHAB 2
#   nativo acceso non fa niente. --togli (con --parte nginx o firewall) rimette
#   com'era: OpenHAB sulla 8080 per tutti e il nginx di prima, o niente firewall.
#
# Il lavoro sull'host lo fa scripts/sicurezza-host.sh, copiato in /tmp per la
# durata del giro: il perche' di ogni esclusione e' scritto li'.
#
# Opzioni: --inventario FILE, --chiedi-sudo (password di sudo per gli host che
# la chiedono, mai stampata ne' scritta), --continua (con --apply non si ferma al
# primo errore), --ssh-config FILE (per le prove).
###############################################################################
set -u

REPO=$(cd "$(dirname "$0")/.." && pwd)
HOSTSCRIPT="$REPO/scripts/sicurezza-host.sh"
INV="$REPO/../arfea-manager/hosts.json"
CMD=${1:-}; shift || true
CENTRALINE=(); HOSTS=(); ALL=false; APPLY=false; ROLLBACK=false
ASK_SUDO=false; CONTINUA=false; SSHCFG=""
PARTI_OH2=(pacchetto log4j nginx firewall); PARTI=(); FORZA=false; TOGLI=false

uso() {
  sed -n '3,16p' "$0" | sed 's/^# \{0,1\}//'
  echo "altre opzioni: --inventario FILE, --chiedi-sudo, --continua, --ssh-config FILE"
}
case "$CMD" in aggiornamenti|rilievo|password-openhab|cestini|servizi-vecchi|chiavi-vpn|oh2) ;; -h|--help) uso; exit 0 ;; *) uso; exit 1 ;; esac
while [[ $# -gt 0 ]]; do
  case "$1" in
    --centralina) [[ -n "${2:-}" ]] || { echo "--centralina vuole il nome dell'inventario"; exit 1; }; CENTRALINE+=("$2"); shift ;;
    --host) [[ -n "${2:-}" ]] || { echo "--host vuole un alias di ~/.ssh/config"; exit 1; }; HOSTS+=("$2"); shift ;;
    --tutte) ALL=true ;;
    --inventario) [[ -f "${2:-}" ]] || { echo "--inventario vuole il file hosts.json di arfea-manager"; exit 1; }; INV=$2; shift ;;
    --apply) APPLY=true ;;
    --rollback) ROLLBACK=true ;;
    --chiedi-sudo) ASK_SUDO=true ;;
    --continua) CONTINUA=true ;;
    --forza) FORZA=true ;;
    --togli) TOGLI=true ;;
    --ssh-config) [[ -f "${2:-}" ]] || { echo "--ssh-config vuole un file"; exit 1; }; SSHCFG=$2; shift ;;
    --parte) [[ " ${PARTI_OH2[*]} " == *" ${2:-} "* ]] || { echo "--parte vuole una di: ${PARTI_OH2[*]}"; exit 1; }; PARTI+=("$2"); shift ;;
    -h|--help) uso; exit 0 ;;
    *) echo "opzione sconosciuta: $1"; uso; exit 1 ;;
  esac
  shift
done
if [[ ${#CENTRALINE[@]} -eq 0 && ${#HOSTS[@]} -eq 0 ]] && ! $ALL; then uso; exit 1; fi
if [[ $CMD == rilievo ]] && { $APPLY || $ROLLBACK; }; then echo "rilievo e' solo lettura: niente --apply ne' --rollback"; exit 1; fi
if [[ $CMD != aggiornamenti ]] && $ROLLBACK; then echo "--rollback vale solo per aggiornamenti"; exit 1; fi
if [[ ${#PARTI[@]} -gt 0 && $CMD != oh2 ]]; then echo "--parte vale solo per oh2"; exit 1; fi
if $FORZA && [[ $CMD != servizi-vecchi ]]; then echo "--forza vale solo per servizi-vecchi"; exit 1; fi
if $TOGLI && { [[ $CMD != oh2 || ${#PARTI[@]} -ne 1 ]] || [[ ${PARTI[0]} != nginx && ${PARTI[0]} != firewall ]]; }; then
  echo "--togli vale solo per oh2 con una --parte nginx o firewall"; exit 1
fi
if [[ $CMD == oh2 ]]; then
  HOSTSCRIPT="$REPO/scripts/sicurezza-oh2.sh"
  [[ ${#PARTI[@]} -gt 0 ]] || PARTI=(pacchetto)
fi
# Password nuove di OpenHAB: sul PC, accanto alla chiave dell'OTA, mai a schermo
PWFILE=${ARFEA_PASSWORD_OPENHAB:-$HOME/.arfea/password-openhab.txt}
[[ -f $HOSTSCRIPT ]] || { echo "manca $HOSTSCRIPT"; exit 1; }

TMPD=$(mktemp -d /tmp/sicc.XXXXXX)
trap 'rm -rf "$TMPD"' EXIT

# --------------------------------------------------------------------------- bersagli
T_LABEL=(); T_KIND=(); T_DEST=(); T_USER=(); T_IP=(); T_KEY=(); T_PORT=()
SKIPPED=()
for h in "${HOSTS[@]}"; do
  T_LABEL+=("$h"); T_KIND+=(alias); T_DEST+=("$h"); T_USER+=(""); T_IP+=(""); T_KEY+=(""); T_PORT+=("")
done
if [[ ${#CENTRALINE[@]} -gt 0 ]] || $ALL; then
  [[ -f $INV ]] || { echo "inventario non trovato: $INV (usa --inventario)"; exit 1; }
  PYINV="$TMPD/inv.py"
  cat >"$PYINV" <<'PY'
import json, os, sys
inv = json.load(open(sys.argv[1]))
hosts = inv.get("hosts", []) if isinstance(inv, dict) else inv
if isinstance(hosts, dict):
    hosts = list(hosts.values())
want = sys.argv[2:]
found = set()
rows = []
for h in hosts:
    if not isinstance(h, dict):
        continue
    name = h.get("name") or h.get("id") or ""
    if want and name not in want and (h.get("id") or "") not in want:
        continue
    found.update({name, h.get("id") or ""})
    key = os.path.expanduser(h.get("identity_file") or "")
    kind = "OK" if key else "NOKEY"
    rows.append("|".join([kind, name, h.get("user") or "", h.get("ip") or "", key, str(h.get("port") or "")]))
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
if $ASK_SUDO; then read -rsp "Password di sudo (per gli host dove sudo la chiede): " SUDOPW </dev/tty; echo; fi

# --------------------------------------------------------------------------- ssh
BASE=(-o BatchMode=yes -o ConnectTimeout=12 -o ServerAliveInterval=15 -o ServerAliveCountMax=4
      -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR)
[[ -n $SSHCFG ]] && BASE=(-F "$SSHCFG" "${BASE[@]}")
filtro() { grep -vE 'post-quantum|store now, decrypt later|openssh.com/pq.html' || true; }
dest() {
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
apri_master() {
  dest "$1"
  ssh "${BASE[@]}" -o PreferredAuthentications=publickey -o ControlMaster=yes -o ControlPath="$SOCK" \
      -o ControlPersist=no -fN "${DEST[@]}" </dev/null >/dev/null 2>"$TMPD/err"
}
sul_master() {  # sul_master <i> <secondi> <comando> (stdin passa)
  local i=$1 t=$2; shift 2
  dest "$i"
  timeout "$t" ssh "${BASE[@]}" -o ControlMaster=no -o ControlPath="$SOCK" "${DEST[@]}" "$@" 2>&1 | filtro
  return "${PIPESTATUS[0]}"
}
chiudi_master() { dest "$1"; ssh "${BASE[@]}" -o ControlPath="$SOCK" -O exit "${DEST[@]}" >/dev/null 2>&1; rm -f "$SOCK"; }

RPATH=""; SUDO=""
# Come remoto, ma con una connessione SSH NUOVA (non la master gia' aperta): serve
# a confermare il firewall solo se si entra ancora da zero.
remoto_nuovo() {  # remoto_nuovo <i> <secondi> <argomenti...>
  local i=$1 t=$2; shift 2
  local cmd="bash $RPATH $*"
  dest "$i"
  case $SUDO in
    root) timeout "$t" ssh "${BASE[@]}" -o ControlPath=none -o ControlMaster=no "${DEST[@]}" "$cmd" </dev/null 2>&1 | filtro ;;
    nopw) timeout "$t" ssh "${BASE[@]}" -o ControlPath=none -o ControlMaster=no "${DEST[@]}" "sudo -n $cmd" </dev/null 2>&1 | filtro ;;
    pw)   printf '%s\n' "$SUDOPW" | timeout "$t" ssh "${BASE[@]}" -o ControlPath=none -o ControlMaster=no "${DEST[@]}" "sudo -S -p '' $cmd" 2>&1 | filtro ;;
  esac
}
remoto() {  # remoto <i> <secondi> <argomenti di sicurezza-host.sh...>
  local i=$1 t=$2; shift 2
  local cmd="bash $RPATH $*"
  case $SUDO in
    root) sul_master "$i" "$t" "$cmd" </dev/null ;;
    nopw) sul_master "$i" "$t" "sudo -n $cmd" </dev/null ;;
    pw)   printf '%s\n' "$SUDOPW" | sul_master "$i" "$t" "sudo -S -p '' $cmd" ;;
  esac
}
esito_di() { grep '^ESITO|' <<<"$1" | tail -1; }
mostra() { grep -vE '^(ESITO|PASSWORD)\|' <<<"$1"; }
salva_password() {  # salva_password <i> <output>: righe PASSWORD|utente|password -> $PWFILE
  local i=$1 u pw n=0
  while IFS='|' read -r _ u pw; do
    [[ -n $u && -n $pw ]] || continue
    ( umask 077; mkdir -p "$(dirname "$PWFILE")"
      [[ -s $PWFILE ]] || printf '# data\tcentralina\tutente\tpassword (OpenHAB, sicurezza-centraline.sh password-openhab)\n' >"$PWFILE"
      printf '%s\t%s\t%s\t%s\n' "$(date +%F_%T)" "${T_LABEL[i]}" "$u" "$pw" >>"$PWFILE" )
    chmod 600 "$PWFILE"; n=$((n + 1))
  done < <(grep '^PASSWORD|' <<<"$2")
  (( n == 0 )) || echo "   password nuove salvate in $PWFILE: $n"
}

case "$CMD:$APPLY:$ROLLBACK" in
  rilievo:*) echo "RILIEVO (sola lettura): problemi rimasti dal vecchio stack e stato degli aggiornamenti" ;;
  password-openhab:false:*) echo "PROVA A VUOTO: utenti OpenHAB con password banale, non cambio niente (--apply per cambiarle)" ;;
  password-openhab:true:*) echo "APPLY: password nuove agli utenti OpenHAB con password banale (salvate in $PWFILE)" ;;
  cestini:false:*) echo "PROVA A VUOTO: cartelle .deleted, non cancello niente (--apply per cancellarle)" ;;
  cestini:true:*) echo "APPLY: cancello le cartelle .deleted" ;;
  servizi-vecchi:false:*) echo "PROVA A VUOTO: Samba e ser2net, non tolgo niente (--apply per toglierli)" ;;
  servizi-vecchi:true:*) echo "APPLY: tolgo Samba e ser2net$($FORZA && echo ', anche se qualcuno e'"'"' collegato')" ;;
  chiavi-vpn:false:*) echo "PROVA A VUOTO: chiavi della VPN leggibili da altri, non cambio niente (--apply per chiuderle)" ;;
  chiavi-vpn:true:*) echo "APPLY: file con chiavi di /etc/openvpn a root:root 600, la VPN resta accesa; le copie altrove non le tocco" ;;
  oh2:false:*) echo "PROVA A VUOTO: pacchetto OpenHAB 2 (${PARTI[*]}), non cambio niente (--apply per applicarlo)" ;;
  oh2:true:*) if $TOGLI; then echo "APPLY: tolgo ${PARTI[*]} e rimetto com'era"; else echo "APPLY: pacchetto OpenHAB 2 (${PARTI[*]}); OpenHAB si riavvia dove serve"; fi ;;
  aggiornamenti:false:false) echo "PROVA A VUOTO: non tocco niente (--apply per attivare gli aggiornamenti di sicurezza)" ;;
  aggiornamenti:true:false) echo "APPLY: aggiornamenti automatici solo di sicurezza sugli host che passano i controlli" ;;
  aggiornamenti:false:true) echo "PROVA A VUOTO del rollback: dico solo cosa toglierei (--apply per toglierlo)" ;;
  aggiornamenti:true:true) echo "ROLLBACK: tolgo la config degli aggiornamenti di sicurezza" ;;
esac

R_STATO=(); R_NOTA=(); ERRORI=0; FERMO=false
for i in "${!T_LABEL[@]}"; do
  if $FERMO; then R_STATO[i]="non fatto"; R_NOTA[i]="fermo dopo un errore (--continua per andare avanti)"; continue; fi
  echo; echo "== ${T_LABEL[i]}"
  if ! apri_master "$i"; then
    msg=$(filtro <"$TMPD/err" | tail -1)
    case "$msg" in
      *"Permission denied"*) R_STATO[i]="senza chiave"; R_NOTA[i]="la chiave non entra" ;;
      *"timed out"*|*"No route"*|*"refused"*|*"resolve"*|*"unreachable"*) R_STATO[i]="non raggiungibile"; R_NOTA[i]=${msg:0:90} ;;
      *) R_STATO[i]="errore"; R_NOTA[i]=${msg:-ssh non entra}; R_NOTA[i]=${R_NOTA[i]:0:90} ;;
    esac
    echo "   ${R_STATO[i]}: ${R_NOTA[i]}"
    continue
  fi
  pre=$(sul_master "$i" 60 'command -v bash >/dev/null 2>&1 && echo BASH=si
    command -v python3 >/dev/null 2>&1 && echo PY=si
    if [ "$(id -u)" = 0 ]; then echo SUDO=root
    elif sudo -n true >/dev/null 2>&1; then echo SUDO=nopw
    elif command -v sudo >/dev/null 2>&1; then echo SUDO=pw
    else echo SUDO=assente; fi' </dev/null)
  SUDO=$(sed -n 's/^SUDO=//p' <<<"$pre")
  if ! grep -q '^BASH=si' <<<"$pre" || ! grep -q '^PY=si' <<<"$pre"; then
    R_STATO[i]="errore"; R_NOTA[i]="mancano bash o python3"; echo "   ${R_NOTA[i]}"; chiudi_master "$i"; ERRORI=$((ERRORI+1)); continue
  fi
  case $SUDO in
    root|nopw) ;;
    pw) if [[ -z $SUDOPW ]]; then
          R_STATO[i]="saltato"; R_NOTA[i]="sudo vuole la password: rilanciare con --chiedi-sudo"
          echo "   ${R_NOTA[i]}"; chiudi_master "$i"; continue
        fi ;;
    *) R_STATO[i]="errore"; R_NOTA[i]="sudo non c'e' e l'utente non e' root"; echo "   ${R_NOTA[i]}"; chiudi_master "$i"; ERRORI=$((ERRORI+1)); continue ;;
  esac
  RPATH=$(sul_master "$i" 60 'f=$(mktemp /tmp/arfea-sic.XXXXXX) && cat >"$f" && echo "$f"' <"$HOSTSCRIPT" | tail -1)
  if [[ $RPATH != /tmp/arfea-sic.* ]]; then
    R_STATO[i]="errore"; R_NOTA[i]="non riesco a copiare lo script sull'host"; echo "   ${R_NOTA[i]}"; chiudi_master "$i"; ERRORI=$((ERRORI+1)); continue
  fi

  if [[ $CMD == rilievo ]]; then
    out=$(remoto "$i" 600 rilievo)
  elif [[ $CMD == password-openhab ]]; then
    out=$(remoto "$i" 300 password-openhab rilievo)
    if $APPLY && [[ $(esito_di "$out" | cut -d'|' -f2) == "da cambiare" ]]; then
      mostra "$out"
      out=$(remoto "$i" 600 password-openhab applica)
    fi
  elif [[ $CMD == oh2 ]]; then
    # Le parti una dopo l'altra; con --apply un errore ferma le parti dopo su
    # questo host. Il riepilogo mette insieme gli esiti.
    out=""; agg=""; errp=false
    for parte in "${PARTI[@]}"; do
      if $APPLY && $TOGLI; then o=$(remoto "$i" 2400 "$parte" togli)
      elif $APPLY; then o=$(remoto "$i" 2400 "$parte" applica)
      else o=$(remoto "$i" 900 "$parte" rilievo); fi
      e=$(esito_di "$o"); s=$(cut -d'|' -f2 <<<"$e"); n=$(cut -d'|' -f3- <<<"$e")
      if [[ -z $e ]] && $APPLY; then
        # connessione caduta: sulla centralina sicurezza-oh2.sh va avanti fino in fondo
        s=errore; n="connessione persa a meta': sulla centralina lo script va avanti (registro in /var/log/arfea-sicurezza-oh2.log); fra qualche minuto rilancia la prova a vuoto"
      elif [[ -z $e ]]; then
        s=errore; n=$(grep . <<<"$o" | tail -1 | cut -c1-90); n=${n:-nessuna risposta (timeout?)}
      fi
      out+="   [$parte]"$'\n'"$(mostra "$o")"$'\n'
      if $APPLY && [[ $s == "da confermare" ]]; then
        c=$(remoto_nuovo "$i" 120 firewall conferma)
        if [[ $(esito_di "$c" | cut -d'|' -f2) == confermato ]]; then
          out+="   firewall confermato con una connessione SSH nuova"$'\n'; n="$n; firewall confermato"
          if [[ $n == *"NON fatto"* ]]; then s="in parte"; else s=fatto; fi
        else
          out+="   ATTENZIONE: la connessione SSH nuova non conferma ($(grep . <<<"$c" | tail -1 | cut -c1-80)): il firewall si toglie da solo fra 5 minuti"$'\n'
          s=errore; n="$n; firewall NON confermato, si toglie da solo"
        fi
      fi
      agg+="${agg:+; }$parte: $s${n:+ - $n}"
      [[ $s == errore ]] && errp=true
      if $APPLY && [[ $s == errore ]]; then out+="   (mi fermo: le parti dopo non le faccio)"$'\n'; break; fi
    done
    if $errp; then s=errore; elif [[ ${#PARTI[@]} -eq 1 ]]; then :; else s=vedi; fi
    out+="ESITO|$s|$agg"
  elif [[ $CMD == servizi-vecchi ]]; then
    if $APPLY; then out=$(remoto "$i" 900 servizi-vecchi togli "$($FORZA && echo forza)"); else out=$(remoto "$i" 300 servizi-vecchi rilievo); fi
  elif [[ $CMD == chiavi-vpn ]]; then
    if $APPLY; then out=$(remoto "$i" 600 chiavi-vpn applica); else out=$(remoto "$i" 600 chiavi-vpn rilievo); fi
  elif [[ $CMD == cestini ]]; then
    if $APPLY; then out=$(remoto "$i" 900 cestini cancella); else out=$(remoto "$i" 600 cestini rilievo); fi
  elif $ROLLBACK; then
    if $APPLY; then out=$(remoto "$i" 900 aggiornamenti rollback); else out=$(remoto "$i" 300 aggiornamenti rollback-rilievo); fi
  else
    out=$(remoto "$i" 600 aggiornamenti rilievo)
    if $APPLY && [[ $(esito_di "$out" | cut -d'|' -f2) == "da attivare" ]]; then
      mostra "$out"
      echo "   -- applico (apt puo' metterci qualche minuto)"
      out=$(remoto "$i" 1800 aggiornamenti applica)
    fi
  fi
  mostra "$out"
  [[ $CMD == password-openhab ]] && salva_password "$i" "$out"
  e=$(esito_di "$out")
  if [[ -n $e ]]; then
    R_STATO[i]=$(cut -d'|' -f2 <<<"$e"); R_NOTA[i]=$(cut -d'|' -f3- <<<"$e")
  else
    R_STATO[i]="errore"; R_NOTA[i]=$(grep . <<<"$out" | tail -1 | cut -c1-90)
    [[ -n ${R_NOTA[i]} ]] || R_NOTA[i]="nessuna risposta (timeout?)"
  fi
  [[ ${R_STATO[i]} == errore ]] && ERRORI=$((ERRORI+1))
  sul_master "$i" 30 "rm -f $RPATH" </dev/null >/dev/null 2>&1
  chiudi_master "$i"
  if $APPLY && [[ ${R_STATO[i]} == errore ]] && ! $CONTINUA && (( ${#T_LABEL[@]} > 1 )); then FERMO=true; fi
done

echo; echo "== riepilogo"
for i in "${!T_LABEL[@]}"; do
  printf '%-40s %-20s %s\n' "${T_LABEL[i]}" "${R_STATO[i]:-?}" "${R_NOTA[i]:-}"
done
for s in "${SKIPPED[@]}"; do printf '%-40s %-20s %s\n' "${s%%|*}" "saltato" "${s#*|}"; done
(( ERRORI == 0 ))
