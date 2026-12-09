# Vaultwarden su Azure Container Apps

Vaultwarden con database SQLite replicato in continuo su Azure Blob Storage da
Litestream. Niente VM, niente database gestito.

Due modalità di accesso (`ACCESS` in `config.env`):

- **tailscale** (predefinita): nessun ingresso pubblico. Vaultwarden è pubblicato
  solo nel tuo tailnet su `https://vault.<tailnet>.ts.net`, con certificato HTTPS
  di Tailscale. Il container resta sempre acceso.
- **public**: URL di Container Apps su internet, con scale-to-zero.

```
Client Bitwarden (con Tailscale attivo) ──WireGuard──▶ tailnet
                                  │ https://vault.<tailnet>.ts.net
                                  ▼
             Azure Container Apps · 1 replica · nessun ingresso pubblico
             ┌──────────────────────────────────────────────┐
             │ entrypoint.sh: lock esclusivo, ripristino DB  │
             │ litestream replicate ──exec──▶ vaultwarden    │  uid 10001, porta 8080
             │ tailscaled (userspace) ──serve──▶ :8080       │
             │ /data (effimero) · /secrets (Key Vault)       │
             │ /files (allegati e Send) · /tsstate (nodo)    │
             └──────────────────────────────────────────────┘
                    │ managed identity, nessuna chiave
                    ▼
   Storage "db" (solo Entra ID, ZRS, versioning, soft delete 30 gg)
     ├─ litestream/  replica continua (~1 s), ripristino a un istante: 7 giorni
     ├─ snapshots/   copia notturna verificata (job di backup), 365 gg
     └─ locks/       lease dell'istanza che scrive
```

## Sicurezza

- **Nessun avvio con vault vuoto.** Se il replica non contiene backup il container
  si rifiuta di partire (salvo `ALLOW_EMPTY_START=true`, usato solo al primo
  deploy). Se il ripristino fallisce (identità, permessi, rete) si ferma con errore.
- **Nessuna superficie pubblica** (modalità tailscale): la pagina di login non è
  raggiungibile da internet; entrano solo i dispositivi approvati nel tuo tailnet.
- **Backup protetti.** L'app può cancellare solo nel container `litestream` (lo fa
  Litestream per i file vecchi): i file cancellati restano recuperabili 30 giorni
  come versioni precedenti, che l'app non può eliminare. Le copie notturne stanno
  in `snapshots`, dove app e job possono solo aggiungere.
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

- **tailscale** (sempre acceso): ~4 CHF/mese se Azure considera la replica "a
  riposo" (CPU < 0,01 vCPU e traffico in entrata < 1000 byte/s), fino a ~12 CHF/mese
  altrimenti. Storage, Key Vault e log costano centesimi.
- **public** con scale-to-zero: gratis fino a ~200 ore di accensione al mese.

## Tailscale: primo collegamento

1. Console Tailscale → DNS: attiva **HTTPS Certificates** (MagicDNS è già attivo).
2. Dopo il deploy, il log del container mostra `To authenticate, visit: https://login.tailscale.com/a/...`:
   apri il link e approva il nodo `vault`.
3. Console Tailscale → Machines → `vault` → **Disable key expiry** (altrimenti dopo
   180 giorni il nodo va riapprovato).
4. Sui dispositivi: Tailscale attivo, nel client Bitwarden "Self-hosted" con
   `https://vault.<tailnet>.ts.net`.

Lo stato del nodo è su Azure Files (`tailscale`), fuori dai backup.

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

## Problemi noti

- **`compaction failed ... non-contiguous transaction ids`** nei log: il replica
  contiene file scritti da due istanze nello stesso momento (successo una volta,
  prima del lock). I ripristini funzionano dagli snapshot completi, ma conviene
  ripartire da un replica pulito: con il vault vuoto basta fermare l'app,
  cancellare `litestream/vaultwarden/` (restano versioni precedenti per 30 giorni)
  e riavviare con `allowEmptyStart=true`; con dati, prima ripristinare il database
  e poi ricaricarlo come primo snapshot.
