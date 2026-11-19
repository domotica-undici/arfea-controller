# Chiavi pubbliche del controller

Qui stanno SOLO chiavi pubbliche. Le private non entrano mai nel repo: stanno sul
PC di chi pubblica (`~/.arfea/`) e, quelle di riserva e di emergenza, offline.
Dettagli e procedure in `SICUREZZA.md` alla radice del repo.

| File | Formato | A cosa serve |
|---|---|---|
| `ota-principale.pub` | minisign | firma di tarball del controller, `releases.json`, codice HABApp (Redmine #772) |
| `ota-emergenza.pub` | minisign | firma quando la principale è persa o rubata; l'unica che può revocare (`revoked_keys`) |
| `backup-principale.pub` | age (`age1...`) | apre i backup cifrati di tutte le centraline (Redmine #771) |
| `backup-riserva.pub` | age | copia di sicurezza della principale, tenuta offline |

Il controller si fida dei file `ota-*.pub` e cifra per tutti i `backup-*.pub`.

## Chiavi in uso (dal 18/11/2026)

| File | Id / chiave |
|---|---|
| `ota-principale.pub` | minisign `1655F94D14C067BC` |
| `ota-emergenza.pub` | minisign `1BC5FA00308A2701` |
| `backup-principale.pub` | `age1vpnwqw0r6mnutxzs8a2mdgkd0zmr73jy75x9rnrlwn96fr9thqwq4l7ppl` |
| `backup-riserva.pub` | `age1gmy0m0hxy3gr3apt7yxfrqvw8pqsh5h074z6wp0yfzgfyrkemuhserz4dw` |

Le private corrispondenti stanno sul PC di chi pubblica (`~/.arfea/`); quella di
emergenza e quella di riserva vanno tenute offline (cassaforte), non sul PC.

## Chiavi di prova

Un file `*-PROVA.pub` qui dentro e' una chiave di prova e **non va mai in una
release**: `build-update-tarball.sh`, `ota-firma.sh` e `publish-ota.sh` si
rifiutano finche' ce n'e' una (solo per le prove: `ARFEA_OTA_PROVA=1`).

## Cambiare chiave

- **Rotazione:** un controller nuovo, firmato con una chiave ancora fidata, porta
  in questa cartella l'elenco nuovo. Le centraline lo prendono col self-update.
- **Revoca rapida:** `releases.json` firmato con la chiave di **emergenza**, con
  `"revoked_keys": ["<id a 16 cifre>"]`. Le centraline se lo ricordano per sempre
  (`.ota-chiavi-revocate.json` nel data path). Una revoca firmata con la principale
  si ignora: chi ruba la principale non deve poter revocare l'emergenza.
