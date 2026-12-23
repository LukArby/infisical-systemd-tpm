<p align="center">
<img src="assets/banner.svg" alt="infisical-systemd-tpm: Compose secrets from Infisical, with no .env files on disk" width="100%">
</p>

<p align="center">
<a href="https://github.com/LukArby/infisical-systemd-tpm/actions/workflows/ci.yml"><img src="https://github.com/LukArby/infisical-systemd-tpm/actions/workflows/ci.yml/badge.svg" alt="CI status"></a>
<a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-3fb950" alt="MIT license"></a>
<img src="https://img.shields.io/badge/shell-bash-56d4dd" alt="Written in Bash">
</p>

A small systemd unit that pulls a Docker Compose stack's secrets from [Infisical](https://infisical.com) at boot, writes them to an env file on a tmpfs, and starts the stack. The one credential the host has to keep, the machine identity's client secret, is sealed by the host's TPM.

No `.env` files on disk, no long-running agent, no secrets in Git. It is not a vault for the running host: read [what it protects and what it does not](#what-this-protects-and-what-it-does-not) before relying on it.

![Flow: at boot the systemd unit gets the client secret from the TPM, infisical-env logs in to Infisical and exports the secrets to a tmpfs env file, then docker compose starts the stack](docs/images/flow.svg)

The picture has an editable source, [`docs/images/flow.drawio`](docs/images/flow.drawio), that opens in [draw.io](https://app.diagrams.net/). Both come from `python3 tools/make_diagrams.py`.

## Contents

- [What you get](#what-you-get)
- [Requirements](#requirements)
- [Quick start](#quick-start)
- [Adding a stack](#adding-a-stack)
- [How it works](#how-it-works)
- [What this protects, and what it does not](#what-this-protects-and-what-it-does-not)
- [Without a TPM](#without-a-tpm)
- [Recovery](#recovery)
- [Troubleshooting](#troubleshooting)
- [Status](#status)

## What you get

| | |
| --- | --- |
| **No `.env` files on disk** | Env files live in `/run/infisical`, a root-only tmpfs. They are gone at power-off. |
| **TPM-sealed bootstrap credential** | The client secret is encrypted with a key that never leaves the machine's TPM. A copy of the disk cannot open it. |
| **One file per stack** | Adding a stack is a short config file and one `systemctl enable`. No script to copy or edit. |
| **Fails safe** | No TPM, no API, a refused login or an empty export: the previous env file is left as it was and the stack is not recreated. |
| **Nothing in the process list** | The client secret and the access token reach the Infisical CLI through the environment, never as arguments. |

## Requirements

- Linux with systemd 250 or newer (encrypted credentials)
- A TPM 2.0, physical or virtual, with the TPM libraries systemd uses (`libtss2`). A VM that boots with legacy BIOS is fine. See [Without a TPM](#without-a-tpm) if you have none
- [Infisical CLI](https://infisical.com/docs/cli/overview) in root's `PATH`
- Docker with the Compose v2 plugin
- `curl`
- In Infisical: a machine identity with **Universal Auth** and read-only access to the project

## Quick start

**1. Install**

```bash
git clone https://github.com/LukArby/infisical-systemd-tpm.git
cd infisical-systemd-tpm
sudo ./install.sh
```

The installer asks systemd whether a TPM 2.0 is usable (`systemd-creds has-tpm2`) and says which mode it chose. Force the choice with `--tpm` or `--no-tpm`.

**2. Point it at your Infisical**

```bash
sudo nano /etc/infisical-env/infisical-env.conf
```

Set `INFISICAL_API_URL`, `CLIENT_ID` and `PROJECT_ID`. None of the three is a secret.

**3. Seal the client secret**

```bash
sudo infisical-env-seal
```

Paste the client secret at the hidden prompt. It is encrypted straight into `/etc/credstore.encrypted/infisical-client-secret.cred` and never written in plaintext.

**4. Describe your stack**

```bash
sudo install -m 600 examples/myapp.conf /etc/infisical-env/myapp.conf
sudo nano /etc/infisical-env/myapp.conf
```

**5. Use the env file in your compose file**

```yaml
services:
  app:
    image: ghcr.io/example/myapp:1.0.0
    env_file:
      - /run/infisical/myapp.env
```

**6. Enable it**

```bash
sudo systemctl enable --now infisical-env@myapp.service
journalctl -u infisical-env@myapp.service -n 20
```

You should see `myapp: wrote /run/infisical/myapp.env (N variables)` followed by `myapp: stack started`.

Reboot once to confirm the stack comes back by itself.

## Adding a stack

Create a folder in Infisical, for example `/paperless`, then:

```bash
echo 'COMPOSE_DIR=/opt/stacks/paperless' | sudo tee /etc/infisical-env/paperless.conf
sudo chmod 600 /etc/infisical-env/paperless.conf
sudo systemctl enable --now infisical-env@paperless.service
```

The file name is the stack name, and the Infisical folder defaults to `/<stack>`.

| Setting | Where | Default | Meaning |
| --- | --- | --- | --- |
| `INFISICAL_API_URL` | global | required | API base URL, for example `https://infisical.example.com/api` |
| `CLIENT_ID` | global | required | Client ID of the machine identity |
| `PROJECT_ID` | global or stack | required | Infisical project ID |
| `ENVIRONMENT` | global or stack | `prod` | Environment slug |
| `SECRET_PATH` | stack | `/<stack>` | Folder to export |
| `COMPOSE_DIR` | stack | unset | Directory of the compose file. Unset means render only |
| `OUT_DIR` | global | `/run/infisical` | Where env files go |
| `WAIT_SECONDS` | global | `180` | How long to wait for the API at boot |
| `CLIENT_SECRET_FILE` | global | unset | Plaintext secret file, for hosts without a TPM |

To refresh a stack's secrets after changing them in Infisical:

```bash
sudo systemctl restart infisical-env@myapp.service
```

To render the file without touching the containers, run `sudo infisical-env --no-up myapp`. This works by hand only in [no-TPM mode](#without-a-tpm): in TPM mode the sealed secret is available only inside the unit.

### Renamed and derived variables

The export writes every secret in the folder under its own name. When two containers want the same value under different names, or one needs a connection string built from a password, use Infisical [secret references](https://infisical.com/docs/documentation/platform/secret-reference) instead of scripting:

| Key in Infisical | Value |
| --- | --- |
| `POSTGRES_PASSWORD` | the real password |
| `APP_DB_PASSWORD` | `${POSTGRES_PASSWORD}` |
| `DATABASE_URL` | `postgresql://app:${POSTGRES_PASSWORD}@db:5432/app` |

References are resolved at export time.

## How it works

1. `infisical-env@<stack>.service` starts after Docker and the network.
2. A drop-in adds `LoadCredentialEncrypted=`. systemd asks the TPM to decrypt the client secret into a private, memory-backed directory visible only to this unit, for as long as it runs.
3. `infisical-env` waits for `<API>/status`, then logs in with Universal Auth and receives an access token.
4. `infisical export --format=dotenv` writes the stack's folder to a temporary file in `/run/infisical`, which then replaces `<stack>.env` in one rename. Mode `0600`.
5. If `COMPOSE_DIR` is set, `docker compose up -d --force-recreate` runs there, so the containers pick up the fresh values.

The unit is `Type=oneshot` with `RemainAfterExit=yes`, and it retries 15 seconds after a failure.

- **Fast, permanent failures** (wrong client ID, revoked secret) stop after 5 attempts. The unit then stays failed until you run `sudo systemctl reset-failed 'infisical-env@*.service'`.
- **An unreachable API** takes `WAIT_SECONDS` per attempt, so it never trips that limit and is retried until Infisical answers.

Two behaviours worth knowing:

- **Containers with a restart policy come back before the unit runs.** With `restart: unless-stopped` or `always`, Docker restarts the existing containers at boot with the environment they were created with. If Infisical is down, the stack therefore runs with its previous secrets; it is recreated with fresh ones when the unit succeeds. A stack that has never been created does not start without Infisical.
- **Restarting Docker re-runs every instance**, because the unit requires `docker.service`. Each stack is recreated with fresh secrets after a Docker upgrade or restart.

The credential is sealed with `--tpm2-pcrs=` left empty: it is bound to this TPM, not to the firmware or boot state. A kernel, firmware or hypervisor update does not lock you out. The price is in the next section.

## What this protects, and what it does not

**Protects against**

- A copied disk or disk image being used to reach Infisical: the client secret cannot be decrypted without the original TPM.
- Secrets leaking through Git, config management, file-level backups of your stack directories, or a careless `cat .env`.
- Other local users reading the client secret or token from the process list.

**Does not protect against**

- **Application secrets inside Docker's own state.** Docker stores each container's environment in plaintext under `/var/lib/docker/containers/`. A stolen disk, or a backup that includes `/var/lib/docker`, contains the secrets of every created container. This project removes the `.env` copy, not that one. Encrypt the disk and keep Docker's state out of file-level backups.
- **Swap.** A tmpfs can be swapped out. Use encrypted swap or none.
- **Root on the running host.** Root can read `/run/infisical`, restart the unit, or ask the TPM itself.
- **Anyone who can talk to Docker.** `docker inspect` shows a container's environment. Membership of the `docker` group is root-equivalent.
- **Theft of the whole machine, or of a VM together with its virtual TPM state.** With no PCR policy and no PIN, the machine unseals the secret for whoever boots it. Use full-disk encryption if this is in your threat model.
- **A compromised Infisical.**

**Keep the blast radius small**

- One machine identity per host, with read-only access to that host's project only.
- A short access token TTL on the identity. The token is used for a few seconds.
- Restrict the identity to your network with trusted IPs if your Infisical plan offers them.

## Without a TPM

Cloud VMs often have none. Install with `--no-tpm`, then:

```bash
sudo install -m 600 /dev/null /etc/infisical-env/client-secret
sudo nano /etc/infisical-env/client-secret        # paste the secret, one line
echo 'CLIENT_SECRET_FILE=/etc/infisical-env/client-secret' | sudo tee -a /etc/infisical-env/infisical-env.conf
```

The client secret now sits on disk in plaintext, readable by root only. The env files still live on the tmpfs. `infisical-env` refuses the secret file if group or others can read it.

## Recovery

**The whole VM was restored from a backup that includes the virtual TPM state.** Nothing to do. The same is true for anyone else who holds that backup: protect it accordingly.

**The TPM was cleared or replaced, or the host was rebuilt.** The sealed file is useless now, by design. Issue a new secret:

1. In Infisical, open the machine identity, create a new Universal Auth client secret and revoke the old one.
2. On the host, run `sudo infisical-env-seal` and paste the new secret.
3. `sudo systemctl reset-failed 'infisical-env@*.service'`, then start each stack again: `sudo systemctl restart infisical-env@myapp.service`

Some firmware updates clear a firmware TPM. If stacks do not start after one, this is the first thing to check.

## Troubleshooting

| Symptom in `journalctl -u infisical-env@<stack>` | Cause and fix |
| --- | --- |
| The unit fails with a credentials error before any `[infisical-env]` line | systemd could not unseal the credential. Run `systemd-creds has-tpm2`: `+driver`, `+subsystem` and `+libraries` are what matter (`-firmware` is normal on a BIOS-booted VM). Then see [Recovery](#recovery). |
| `Start request repeated too quickly`, or the unit stays `failed` | The retry limit was hit. Fix the cause, then `sudo systemctl reset-failed infisical-env@<stack>.service` and start it again. |
| `no client secret: systemd credential ... is not loaded` | The drop-in is missing (`install.sh --tpm`), or you ran the script by hand in TPM mode. |
| `Infisical API not reachable` | Wrong `INFISICAL_API_URL`, DNS or network not up yet. The unit keeps retrying. Raise `WAIT_SECONDS` if your Infisical boots slowly. |
| `refusing OUT_DIR ...` | The output directory is a symlink or belongs to another user. Remove it and let the unit create it. |
| `login to Infisical failed` | Wrong `CLIENT_ID`, revoked or expired client secret, or a trusted-IP rule. |
| `export returned no secrets` | Wrong `PROJECT_ID`, `ENVIRONMENT` or `SECRET_PATH`, or the identity cannot read that folder. |
| `refusing ...: writable by group or others` | `chmod 600` the config file. It is sourced as root. |
| The container has the variable, but `${VAR}` in the compose file is empty | `env_file` feeds the container, not compose interpolation. Use the final variable names in Infisical. |

Do not run Infisical itself, or anything Infisical needs in order to start, from this unit: it would wait for itself.

## Status

This is the pattern I run in my own homelab, repackaged so that it needs no editing to adopt. The packaging is new: expect rough edges and please open an issue when you find one.

What has been exercised so far, on Ubuntu 24.04 (systemd 255) in a VM with a virtual TPM against a self-hosted Infisical: TPM detection, sealing and unsealing, login, export, the failure path that keeps the previous env file, install and uninstall. Not yet exercised outside the test suite: starting a stack from the unit, a full reboot, and the no-TPM mode.

The env file is always written for root. If you run `docker compose` by hand against it, use `sudo`.

Tests run without root, network or Infisical:

```bash
tests/run.sh
```

## Uninstall

```bash
sudo ./uninstall.sh
```

Configuration in `/etc/infisical-env` and the sealed credential are kept. Running containers are not touched.

## License

[MIT](LICENSE)
