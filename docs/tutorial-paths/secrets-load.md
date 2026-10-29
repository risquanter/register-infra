# Load secrets — SOPS + age + YubiKey

**Precondition:** Platform Ready (cluster running, ArgoCD installed), YubiKey attached.  
**Postcondition:** The four application secrets are applied to the cluster as Kubernetes Secrets in the `infra` and `register` namespaces; the cluster is ready for the GitOps rollout.

This doc covers every point (any cluster, any image-repo axis). Run it after the
cluster reaches Platform Ready — before the ArgoCD root App-of-Apps sync — because
the PostgreSQL, Keycloak, and SpiceDB workloads read their credentials at startup
and must find the Secrets already present.

For the cryptographic model, the primitives (age, PIV, ECDH over P-256), the threat
reasoning, and the key-custody rationale, see
[SOPS-YUBIKEY-MODEL.md](../SOPS-YUBIKEY-MODEL.md). This doc is the operational
runbook; that doc is the "why it is safe" reference.

---

## The two-recipient model

SOPS generates a random data key per file, encrypts the file's values with it,
then encrypts that data key **separately to each recipient**. Any one recipient's
private key recovers the data key and decrypts the file. A "recipient" is a public
key listed under `age:` in `.sops.yaml`.

The default is **two recipients**:

| Recipient | Private key lives | Used for |
|---|---|---|
| **Primary — YubiKey** | on the YubiKey PIV chip, non-exportable, touch-to-use | day-to-day encrypt/decrypt on your workstation |
| **Backup — offline age key** | printed / on a USB stick, stored off this machine | recovery if the YubiKey is lost or dies |

With one recipient, losing the key strands every ciphertext. The backup recipient is
the recovery answer — a plain age keypair whose private key never touches a running
machine except during recovery. Nothing automated ever uses it.

> **Dev reduction.** For a throwaway local cluster you *may* run a single recipient
> (YubiKey only) if the encrypted values are all regenerable. The default and
> production path use two.

---

## 0) Install pcscd

`age`, `sops`, and the YubiKey plugin (`age-plugin-yubikey`, pinned in `mise.toml`)
are all installed by `mise install`. The plugin lets age use the YubiKey's PIV applet.
The one dependency mise does not manage is the OS smart-card daemon. `pcscd` is a
systemd service that mediates access to smart card readers at the OS level, and
`libpcsclite-dev` is the C library it exposes to userspace. Neither is a CLI binary
and neither can be installed by mise.

```bash
sudo apt-get install -y pcscd=2.3.3-1 libpcsclite-dev=2.3.3-1
```

Confirm the plugin is on PATH:

```bash
age-plugin-yubikey --version
# Expected: age-plugin-yubikey 0.5.0
```

---

## 1) Harden the YubiKey PIV applet

A factory YubiKey ships with well-known default PIV credentials. Change all three
before generating the age identity — otherwise anyone who briefly has the key can use it.

> **These are PIV credentials, not FIDO2.** The FIDO2 applet is what GitHub uses for
> WebAuthn authentication — it is a completely separate chip applet with its own PIN.
> The commands below only touch the PIV applet, which is what `age-plugin-yubikey` uses.

### Change the PIV PIN

The PIN is what you type to authorize a crypto operation (signing, decryption). Factory default: `123456`.

```bash
ykman piv access change-pin
```

Prompts:
1. **Enter the current PIN** — type `123456` (factory default)
2. **Enter the new PIN** — choose a PIN of 6–8 digits; remember it
3. **Confirm the new PIN** — retype it

### Change the PUK

The PUK (PIN Unblocking Key) is used to reset the PIN if you enter it wrong too many times and it gets blocked. Factory default: `12345678`.

```bash
ykman piv access change-puk
```

Prompts:
1. **Enter the current PUK** — type `12345678` (factory default)
2. **Enter the new PUK** — choose a PUK of 6–8 digits; store it somewhere safe
3. **Confirm the new PUK** — retype it

### Rotate the management key

The management key authorizes administrative operations on the PIV applet (generating keys, importing certificates). `--generate` creates a random key so you never have to know it; `--protect` stores it on the chip behind your PIN so future admin operations just ask for your PIN.

```bash
ykman piv access change-management-key --protect --generate
```

Prompts:
1. **Enter the current management key** — paste the factory default:
   `010203040506070801020304050607080102030405060708`
2. **Enter the PIN** — the new PIV PIN you just set above (to authorize PIN-protection storage)

---

## 2) Generate the primary YubiKey age identity

```bash
# WHAT: generate a new age identity inside a YubiKey PIV retired slot.
# The private key is created ON the chip — it never touches disk.
# The wizard prompts for slot, PIN policy, and touch policy.
# SECURITY: choose PIN policy "once" and touch policy "always".
# These are fixed at generation time.
age-plugin-yubikey --generate

# WHAT: print the recipient (public key) for .sops.yaml below.
# Copy this output — it looks like: age1yubikey1q...
age-plugin-yubikey --list
```

### Register the identity on this machine

`sops` and `age` need a local identity file that points at the plugin. Without it,
`sops -d` searches the on-disk age key locations, finds nothing, and fails even
though the YubiKey is attached. This is a **per-machine** step, not a per-key one:

```bash
mkdir -p ~/.config/sops/age
age-plugin-yubikey --identity > ~/.config/sops/age/keys.txt
```

Repeat on every workstation that will decrypt with this YubiKey. See
[Using the YubiKey on another machine](#using-the-yubikey-on-another-machine).

---

## 3) Generate the offline backup age key

```bash
# WHAT: generate a plain age keypair for recovery.
# SECURITY: this private key is the recovery path — store it offline and remove
#   the file after recording it. Never commit it.
age-keygen -o /tmp/backup-age-key.txt

# Copy the public key (age1...) from the output for .sops.yaml below.
cat /tmp/backup-age-key.txt
```

Store the backup **private** key off this machine — print it, or write it to a USB
stick kept somewhere separate. Then remove the working copy:

```bash
rm -f /tmp/backup-age-key.txt
```

---

## 4) Configure SOPS with both recipients

```bash
cat > .sops.yaml <<'YAML'
creation_rules:
  - path_regex: infra/secrets/.*\.yaml$
    age: >-
      age1yubikey1qXXXXXXXXXXXX,
      age1XXXXXXXXXXXXXXXXXXXXXX
YAML
# ↑ First recipient: the YubiKey public key from §2 (age-plugin-yubikey --list)
#   Second recipient: the backup public key from §3
```

Commit `.sops.yaml` — the public keys are not secret:

```bash
git add .sops.yaml
git commit -m "chore: SOPS two-recipient config (YubiKey + offline backup)"
```

---

## 5) Create and encrypt the secret files

`sops` opens your `$EDITOR` with a plaintext YAML file; you write the values, save,
and on exit SOPS encrypts them to both recipients. The YAML **keys** stay
human-readable for review; only the **values** are ciphertext.

```bash
sops infra/secrets/postgres.enc.yaml
```
```yaml
apiVersion: v1
kind: Secret
metadata:
  name: postgres-credentials
  namespace: infra
type: Opaque
stringData:
  postgres-password: "POSTGRES_SUPERUSER_PASSWORD"
  keycloak-db-password: "KEYCLOAK_DB_USER_PASSWORD"
```

```bash
sops infra/secrets/keycloak.enc.yaml
```
```yaml
apiVersion: v1
kind: Secret
metadata:
  name: keycloak-credentials
  namespace: infra
type: Opaque
stringData:
  admin-password: "KEYCLOAK_ADMIN_UI_PASSWORD"
```

```bash
sops infra/secrets/spicedb.enc.yaml
```
```yaml
apiVersion: v1
kind: Secret
metadata:
  name: spicedb-credentials
  namespace: infra
type: Opaque
stringData:
  preshared-key: "SPICEDB_PRESHARED_KEY"
  db-password: "SPICEDB_DB_PASSWORD"
  datastore-uri: "postgres://spicedb:SPICEDB_DB_PASSWORD@postgresql.infra.svc.cluster.local:5432/spicedb?sslmode=disable"
```

```bash
sops infra/secrets/spicedb-register.enc.yaml
```
```yaml
apiVersion: v1
kind: Secret
metadata:
  name: spicedb-preshared-key-register
  namespace: register
type: Opaque
stringData:
  spicedb-preshared-key: "SPICEDB_PRESHARED_KEY"
```

> **Why `spicedb-register` repeats the preshared key.** Kubernetes Secrets are
> namespace-scoped: a pod in `register` cannot read a Secret in `infra`. The SpiceDB
> token appears in two SOPS files targeting two namespaces — the same value,
> expressed twice. See [ADR-INFRA-006](../adr/ADR-INFRA-006.md).

Verify and commit the ciphertext:

```bash
# Values should be ENC[...] ciphertext; the sops metadata block should show
# TWO recipient entries (YubiKey + backup).
cat infra/secrets/postgres.enc.yaml

git add infra/secrets/
git commit -m "chore: add SOPS-encrypted secrets (two-recipient)"
```

---

## 6) Apply the secrets to the cluster

Run this at Platform Ready (platform up, ArgoCD installed), before the root App-of-Apps sync.

```bash
# WHAT: pre-create the namespaces so Secrets can be applied before ArgoCD adopts them.
kubectl create namespace infra --dry-run=client -o yaml | kubectl apply -f -
kubectl create namespace register --dry-run=client -o yaml | kubectl apply -f -

# WHAT: decrypt each file and apply it. `sops -d` uses the YubiKey — each
# decryption requires a physical touch on the YubiKey's gold contact.
# When the LED starts blinking, touch it within a few seconds or the
# decryption times out with "Failed to decrypt YubiKey stanza".
# SECURITY: the plaintext exists only in the pipe; never written to disk.
#
# Run these ONE AT A TIME. Each command blinks the YubiKey and waits for a
# touch before printing any output. If you paste them as a block the terminal
# queues the commands, the first touch is consumed, and the rest time out
# with no clear indication of which one failed.
sops -d infra/secrets/postgres.enc.yaml | kubectl apply -f -

# Touch the YubiKey when the LED blinks, then wait for "secret/postgres-credentials created" before running the next line.
sops -d infra/secrets/keycloak.enc.yaml | kubectl apply -f -

sops -d infra/secrets/spicedb.enc.yaml | kubectl apply -f -

sops -d infra/secrets/spicedb-register.enc.yaml | kubectl apply -f -

# VERIFICATION: Secrets exist with the expected keys.
kubectl -n infra    get secret postgres-credentials     -o jsonpath='{.data}' | jq keys
kubectl -n infra    get secret keycloak-credentials     -o jsonpath='{.data}' | jq keys
kubectl -n infra    get secret spicedb-credentials      -o jsonpath='{.data}' | jq keys
kubectl -n register get secret spicedb-preshared-key-register -o jsonpath='{.data}' | jq keys
```

> **On every cluster recreation** you repeat only this section — the keypairs and
> encrypted files already exist. There is no cluster-side age key to re-inject,
> because ArgoCD never decrypts.

---

## Using the YubiKey on another machine

On a new workstation you do **not** re-run §1–§3 — the identity lives on the chip,
the offline backup already exists, and `.sops.yaml` ships in the repo. You only
make the new machine able to talk to the key:

1. Install `age`, `sops`, `age-plugin-yubikey`, and `pcscd` — §0 above, plus `mise install`.
2. Attach the YubiKey and write the per-machine identity file:
   ```bash
   mkdir -p ~/.config/sops/age
   age-plugin-yubikey --identity > ~/.config/sops/age/keys.txt
   ```
3. Clone the repo and decrypt as usual — `sops -d infra/secrets/<file>.enc.yaml`
   prompts for the PIN and a touch.

---

## What lives where

| Artifact | Location | Secret? |
|---|---|---|
| YubiKey private key | YubiKey PIV chip (non-exportable) | yes — hardware-bound |
| Backup private key | offline (paper / USB, off-machine) | yes — recovery only |
| Both public keys | `.sops.yaml` in the repo | no |
| Encrypted secret values | `infra/secrets/*.enc.yaml` in the repo | no — ciphertext |
| Decrypted Kubernetes Secrets | in the cluster (applied in §6) | yes — at rest per env |

---

## Recovery

If the YubiKey is lost or fails, the backup recipient decrypts everything:

```bash
export SOPS_AGE_KEY_FILE=/path/to/restored/backup-age-key.txt
sops -d infra/secrets/postgres.enc.yaml | kubectl apply -f -
# ... etc.
```

Then re-establish the two-recipient model on a new YubiKey: generate a new identity
(§2), update the first recipient in `.sops.yaml`, and
`sops updatekeys infra/secrets/*.enc.yaml` to re-wrap the data keys.

> **If both keys are lost**, the ciphertext is unrecoverable — regenerate every
> secret value from scratch (§5) under fresh recipients. This is the exact failure
> the backup recipient exists to prevent for anything non-regenerable.

---

## Rotation

To rotate a **value** (e.g. a leaked password): `sops infra/secrets/foo.enc.yaml`,
change the value, save, commit, and re-apply (§6). To rotate a **recipient**
(e.g. new YubiKey): update `.sops.yaml` and run
`sops updatekeys infra/secrets/*.enc.yaml`, which re-encrypts each file's data key
to the new recipient set without changing the values. See
[ADR-INFRA-006](../adr/ADR-INFRA-006.md).

---

**Next — point 1 (local-registry):** [gitops-rollout.md](gitops-rollout.md)  
**Next — points 2 and 3 (GHCR):** [ghcr-pull-create.md](ghcr-pull-create.md), then [overlay-ghcr.md](overlay-ghcr.md), then [gitops-rollout.md](gitops-rollout.md)
