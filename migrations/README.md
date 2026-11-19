# Migrazioni di versione (release certificate)

Ogni sottocartella prende il nome di una `version` del manifest `releases.json`
e contiene gli script eseguiti dal controller durante l'apply di quella release:

- `pre.sh`  — eseguito PRIMA del pull/recreate (es. patch a items/regole con
  sintassi cambiata). Se esce con codice ≠ 0, lo step viene annullato (rollback).
- `post.sh` — eseguito DOPO che i nuovi container sono operativi (es. cleanup,
  fix che richiedono il nuovo container già avviato).

- `remove_volumes.yml` — volumi da togliere da arfea.yml (`{servizio: [volume, ...]}`,
  scritti esattamente come in arfea.yml). Li toglie il controller (dal 1.9.1,
  Redmine #773) durante l'apply, nello stesso passo dei tag, e ricrea il servizio.
  Un volume di openhab il cui percorso nel container compare in un file di
  `openhab/conf` dell'impianto resta, e il log lo dice. Serve perché gli script
  non possono toccare arfea.yml (vedi sotto). La release deve avere
  `controller_min` almeno `1.9.1`.

- `remove_services.yml` — servizi da togliere (una lista di nomi). Li toglie il
  controller (dal 1.9.4): ferma e cancella il container, toglie il servizio da
  arfea.yml e prova a togliere l'immagine. Un servizio core non si tocca; se il
  container non si ferma, il servizio resta. La release deve avere
  `controller_min` almeno `1.9.4` (la 2026.11.02 toglie samba, Redmine #763).

Una release puo' avere solo migrazioni, senza software nuovo (come la
2026.11.01): dal controller 1.9.3 la si propone e la si applica lo stesso
(backup, migrazioni, riavvio dei soli servizi toccati). Prima il controllo
diceva "niente da aggiornare" e la migrazione non girava mai (Redmine #773).

## Ambiente disponibile agli script

Il controller li lancia con `bash` e queste variabili:

| Variabile      | Significato                                    |
|----------------|------------------------------------------------|
| `DATA_PATH`    | radice dati persistenti (es. `/opt/docker_store`) |
| `OH_CONF`      | cartella conf di OpenHAB (`$DATA_PATH/openhab/conf`) |
| `FROM_VERSION` | versione di partenza dello step                |
| `TO_VERSION`   | versione di destinazione dello step            |

## Regole importanti

- **Ownership**: ogni file creato/modificato sotto `$DATA_PATH/openhab` DEVE
  restare di proprietà `9001:9001` (UID/GID del container OpenHAB). Lo script è
  responsabile del `chown`.
- **Idempotenza**: gli script devono poter girare più volte senza danni.
- **Niente segreti**: non scrivere credenziali; non toccare `arfea.yml`
  (i tag immagine li gestisce il controller).
- Queste cartelle vengono impacchettate nel tarball OTA e finiscono in
  `$DATA_PATH/arfea-controller/migrations/`.
