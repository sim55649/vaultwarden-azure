# Vaultwarden su Azure Container Apps

Vaultwarden con database SQLite replicato in continuo su Azure Blob Storage da
Litestream. Niente VM, niente database gestito: il container può spegnersi quando
nessuno lo usa (scale-to-zero) e restare nella quota gratuita di Container Apps.

```
Client Bitwarden ──HTTPS──▶ Cloudflare (proxy, WAF, Access su /admin)
                                  │ solo IP Cloudflare
                                  ▼
             Azure Container Apps · 1 replica max · scale-to-zero
             ┌──────────────────────────────────────────────┐
             │ entrypoint.sh: lock esclusivo, ripristino DB  │
             │ litestream replicate ──exec──▶ vaultwarden    │  uid 10001, porta 8080
             │ /data (effimero) · /secrets (Key Vault)       │
             │ /files (Azure Files: allegati e Send)         │
             └──────────────────────────────────────────────┘
                    │ managed identity, nessuna chiave
                    ▼
   Storage "db" (solo Entra ID, ZRS, versioning, soft delete 30 gg)
     ├─ litestream/  replica continua (~1 s), mai cancellata
     ├─ snapshots/   copia notturna verificata (job di backup), 365 gg
     └─ locks/       lease dell'istanza che scrive
```

## Sicurezza

- **Nessun avvio con vault vuoto.** Se il replica non contiene backup il container
  si rifiuta di partire (salvo `ALLOW_EMPTY_START=true`, usato solo al primo
  deploy). Se il ripristino fallisce (identità, permessi, rete) si ferma con errore.
- **Backup non cancellabili dall'app.** Le identità dell'app e del job hanno un
  ruolo custom che può leggere e creare blob ma non cancellarli. Litestream ha la
  retention disattivata, versioning e soft delete coprono le sovrascritture.
- **Nessuna chiave dello storage per il DB:** `allowSharedKeyAccess=false`, accesso
  solo con managed identity.
- **Chiave RSA delle sessioni in Key Vault** (RBAC, purge protection): i riavvii non
  disconnettono i client.
- **Vaultwarden senza root**, porta 8080, `no_new_privs`.
- **Un solo processo che scrive.** Prima di ripristinare il database l'istanza
  prende un lease esclusivo su un blob di lock (60 s, rinnovato ogni 15 s). Se
  Container Apps tiene viva una seconda revisione durante un aggiornamento, la
  nuova aspetta che la vecchia si fermi e rilasci il lock. Se il lease non si può
  rinnovare, l'istanza si ferma da sola prima che un'altra possa subentrare.
- **Deploy da GitHub via OIDC**: nessun segreto su GitHub; l'identità di deploy può
  solo aggiornare l'app e il job.
- Audit di Key Vault e delle cancellazioni sullo storage in Log Analytics.

## Costi

Con `MIN_REPLICAS=0` il compute rientra nella quota gratuita mensile finché il
container resta acceso meno di ~200 ore al mese. Storage, Key Vault e log costano
centesimi. Con `MIN_REPLICAS=1` (sempre acceso) circa 4-5 €/mese.

## Struttura

| Percorso | Contenuto |
|---|---|
| `image/` | Dockerfile, configurazione Litestream, entrypoint, script di backup |
| `infra/main.bicep` | Tutte le risorse Azure |
| `config.env` | Impostazioni del deploy (nessun segreto) |
| `scripts/az` | Azure CLI in un container podman |
| `scripts/deploy.sh` | Deploy/aggiornamento dell'infrastruttura |
| `scripts/init-rsa-key.sh` | Genera la chiave RSA e la salva in Key Vault (una volta) |
| `scripts/rollout.sh` | Rilascio di una nuova immagine con rollback automatico |
| `.github/` | Build dell'immagine, rilascio, Dependabot |

## Primo deploy

```bash
scripts/az login
IMAGE=ghcr.io/sim55649/vaultwarden-litestream@sha256:... scripts/deploy.sh deployApp=false
scripts/init-rsa-key.sh
IMAGE=... scripts/deploy.sh allowEmptyStart=true signupsAllowed=true
# crea il tuo account dal web vault, poi chiudi le registrazioni:
scripts/deploy.sh
```

## Aggiornamenti

Dependabot apre una PR quando esce una nuova versione di Vaultwarden o Litestream.
Al merge, GitHub Actions costruisce l'immagine e la rilascia con `rollout.sh`:
aggiorna l'app, ferma le revisioni precedenti (la nuova prende il lock appena la
vecchia lo rilascia), controlla `/alive` e, se non risponde, torna all'immagine
precedente.

## Backup e ripristino

- **Replica continua** (`litestream/`): ogni modifica arriva sul Blob entro ~1 s;
  allo stop del container Litestream ferma Vaultwarden e fa un ultimo sync.
- **Snapshot notturno** (`snapshots/db/*.sqlite3.gz`, `snapshots/files/*.tar.gz`):
  il job ripristina il DB, esegue `integrity_check` e carica una copia compressa.
- **Export cifrato mensile** dal web vault, conservato offline: l'ultima difesa.

Per ripristinare a un momento preciso: `litestream restore -timestamp ...` con
un'identità che abbia accesso in lettura al container `litestream`.

## Comandi utili

```bash
scripts/az containerapp logs show -g rg-vaultwarden -n ca-vw --tail 100
scripts/az containerapp job start -g rg-vaultwarden -n caj-vw-backup
scripts/az containerapp revision list -g rg-vaultwarden -n ca-vw -o table
```
