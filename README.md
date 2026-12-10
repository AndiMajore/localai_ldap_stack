# Embedder stack

A self-hosted, OpenAI-compatible API for **embeddings, reranking, decision models and chat**, with single sign-on
against your LDAP / Active Directory and self-service API keys. Think "Ollama + Open WebUI", run as one Docker
Compose stack behind your existing reverse proxy.

| Endpoint | What | Who |
|---|---|---|
| `POST /v1/embeddings` | text embeddings (any Hugging Face sentence-transformers or GGUF model) | users with an API key |
| `POST /v1/rerank` | reranking (cross-encoders) | users with an API key |
| `POST /v1/systemone` | decision models: `state` + typed `choice` / `score` / `noul` questions → calibrated answers | users with an API key |
| `POST /v1/chat/completions`, `/v1/completions`, `/v1/responses`, `/v1/messages` | chat with installed chat models | users with an API key |
| `POST /v1/images/…` | image generation | **admins only** ¹ |
| video, 3D, sound, text-to-speech, transcription, realtime, agents, … | | **blocked** ¹ |

¹ Default. `RESTRICTED_ENDPOINTS` in `.env` switches these to admins only (`admin`) or to every logged-in user
(`open`, e.g. for testing); see [Access to further endpoints](#access-to-further-endpoints). Everything requires a
login or API key in every setting.

## How it works

```
browser / API client
   │  https://ai.<domain>    https://auth.<domain>
   ▼
Apache (yours: TLS, certificates)
   │  http://127.0.0.1:8081
   ▼
Traefik ──── ai.<domain> ───► LocalAI    models, API, web UI, users, API keys
   └──────── auth.<domain> ─► Authentik  single sign-on ◄── user sync ── LDAP / AD
                                   (both keep their data in Postgres)
```

| Service | Role |
|---|---|
| **Traefik** | Internal router. Sends `ai.<domain>` to LocalAI and `auth.<domain>` to Authentik, blocks unwanted endpoints, makes image generation admin-only, rate-limits per API key. Listens only on `127.0.0.1:8081`. |
| **Authentik** | Login (OIDC) for LocalAI. Syncs users from LDAP/AD and decides who may log in. Configured automatically from `.env`. |
| **LocalAI** | Runs the models and serves the API, the web UI, user accounts and API keys. Loads models on demand and unloads idle ones. |
| **Postgres** | Data of Authentik (config, synced users) and LocalAI (users, hashed API keys, usage). |

**Networks:** `frontend` connects Traefik, Authentik and LocalAI and gives them outbound access (LDAP, model
downloads). `database` is an internal network without outside access; only Postgres, Authentik and LocalAI are on it.
All containers run with `no-new-privileges`; Traefik additionally read-only and without Linux capabilities except
binding its port. LocalAI runs as an unprivileged user (uid 10001) without any capabilities; its start-up step keeps
only the three it needs to hand the volumes over to that user. Its processes and, optionally, its RAM are limited. Container logs are rotated (5 × 20 MB per container).

**Login flow:** a user opens `https://ai.<domain>`, clicks *Sign in with SSO*, logs in on `https://auth.<domain>`
with their directory credentials, and lands back in LocalAI. There they create API keys for scripts and apps.

## Files

```
docker-compose.yml      the stack
.env.example            all settings (copy to .env)
config/                 component configuration, mounted into the containers
  apache/                 example vhosts for the reverse proxy
  authentik/              login setup (LDAP source, OIDC app, access rule, login text), filled from .env
  ca/                     optional extra CA certificates (internal CA)
  postgres/  traefik/     database init, routing rules
scripts/gen-secrets.sh  fills the secrets in .env
```

Development and test tools (test LDAP directory, local mode without proxy, smoke test, example model configs) live on
the `dev` branch.

Day to day you only touch `.env`; models are managed in the LocalAI UI.

## Deployment

### What you need

- A Linux server with Docker (Engine 25+, Compose v2), an NVIDIA GPU and the NVIDIA container toolkit
  (sizing: see [Models](#models)).
- **Two DNS names** pointing at the server, e.g. `ai.example.org` and `auth.example.org` (they may also be in
  different domains, see `AI_HOST`/`AUTH_HOST`), and TLS certificates covering both.
- A reverse proxy on the server that terminates HTTPS. Apache (≥ 2.4.47) is described below; any proxy that meets
  the [requirements](#reverse-proxy-requirements) works.
- Access to your LDAP / Active Directory: a read-only service account (see [LDAP / AD](#ldap--active-directory)).

### 1. Configure

```bash
cp .env.example .env
scripts/gen-secrets.sh     # fills all empty passwords and keys in .env with random values
$EDITOR .env               # at least: DOMAIN, LDAP_*, image tags (see below)
```

### 2. Start

```bash
docker compose up -d
docker compose ps          # all services "healthy", the one-shot authentik-blueprint "Exited (0)"
```

The first start takes a while: Authentik initialises its database (~3–5 min) and LocalAI downloads its backends
(several GB). `docker compose logs -f localai` shows the progress.

### 3. Reverse proxy

Point both hostnames at `http://127.0.0.1:8081` (or `TRAEFIK_HTTP_PORT`). For Apache, start from
[`config/apache/embedder-stack.conf.example`](config/apache/embedder-stack.conf.example):

```bash
sudo a2enmod ssl proxy proxy_http headers rewrite
sudo cp config/apache/embedder-stack.conf.example /etc/apache2/sites-available/embedder-stack.conf
sudo $EDITOR /etc/apache2/sites-available/embedder-stack.conf    # host names, certificate paths, port
sudo a2ensite embedder-stack && sudo apachectl configtest && sudo systemctl reload apache2
```

To test before opening it to everyone, restrict the vhosts first (`Require ip <your network>` in a `<Location />`
block), then lift the restriction.

#### Reverse proxy requirements

| Requirement | Apache directive | Why |
|---|---|---|
| Forward both hostnames, keep the `Host` header | `ProxyPreserveHost On` | Traefik routes by hostname; Authentik/LocalAI build their URLs from it. |
| Tell the stack the public scheme is https | `RequestHeader set X-Forwarded-Proto "https"` | Otherwise the login redirects to `http://` URLs and fails. |
| Pass WebSockets | `ProxyPass … upgrade=websocket` | The Authentik login UI and LocalAI's live logs use them. |
| Long timeouts | `ProxyTimeout 3600` | The first request to a model includes loading it; video generation can take long. |
| Reachable from containers | Apache listens on `*:443` | LocalAI itself calls `https://auth.<domain>` (through the proxy) to verify logins. A host firewall must allow the stack's `frontend` network (interface `br-stack-front`) to reach port 443 on the host, e.g. nftables in the input chain: `iifname "br-stack-front" ip daddr <gateway> tcp dport 443 accept`, where `<gateway>` is the address `docker compose exec -u 10001 localai getent hosts auth.<domain>` prints. The broader `iifname "br-*" tcp dport 443 accept` (every Docker network) works too. Symptom if blocked: *Sign in with SSO* gives 404, and `docker compose exec localai curl https://auth.<domain>` times out. |

If the proxy's certificate comes from an internal CA, put the CA certificate (PEM) into `config/ca/` so LocalAI
trusts it.

### 4. First login and admin

Open `https://ai.<domain>` and sign in with a directory account. **The first user to log in becomes LocalAI admin.**
To make this independent of who comes first, set `LOCALAI_ADMIN_EMAIL` to that person's email (from the directory).
More admins: as admin, *Users* page in LocalAI → change role. Members of an LDAP group do **not** become admin
automatically.

Then check with a normal user's API key:

```bash
curl -sS https://ai.<domain>/v1/models -H "Authorization: Bearer <key>"
```

## Configuration (`.env`)

`scripts/gen-secrets.sh` fills the secrets (`PG_PASS`, `LOCALAI_DB_PASS`, `AUTHENTIK_SECRET_KEY`,
`AUTHENTIK_BOOTSTRAP_PASSWORD`, `LOCALAI_OIDC_CLIENT_SECRET`); you set the rest. Put values containing `\`, `$`,
spaces or parentheses in **single quotes** (Compose would alter them otherwise). After changing `.env`, run
`docker compose up -d` again; the Authentik settings are re-applied automatically.

### General

| Variable | Default | Meaning |
|---|---|---|
| `DOMAIN` | – | Base domain. The stack is served as `ai.${DOMAIN}` and `auth.${DOMAIN}`. |
| `LOGIN_TITLE` | Authentik's default | Heading of the login page, e.g. `'Use your username or your email address'`. |
| `AI_HOST`, `AUTH_HOST` | `ai.${DOMAIN}`, `auth.${DOMAIN}` | Set these instead if the two names don't share a domain, e.g. `ai.testlocation1.de` and `auth.testauth.com`. |
| `TRAEFIK_HTTP_PORT` | `8081` | Local port the reverse proxy forwards to (`127.0.0.1` only). |
| `TRAEFIK_TAG`, `AUTHENTIK_TAG` | pinned versions | Image versions. |
| `LOCALAI_TAG` | `master-gpu-nvidia-cuda-12` | LocalAI image. Decision models need a `master` build; on Blackwell GPUs use `master-gpu-nvidia-cuda-13`. Pin a digest in production. |
| `LOCALAI_GPUS` | `all` | GPUs LocalAI may use: `all`, or IDs as listed by `nvidia-smi`, e.g. `1` or `0,1`. |
| `LOCALAI_MEM_LIMIT` | `0` (no limit) | Max. system RAM for LocalAI and its backends, e.g. `64g`. Not GPU memory. If reached, the largest backend process is killed. |
| `LOCALAI_PIDS_LIMIT` | `4096` | Max. processes and threads for LocalAI and its backends. |
| `LOCALAI_REQUIRE_BACKEND_INTEGRITY` | `true` | Install only backend images signed by LocalAI's release pipeline (Sigstore). Unsigned or foreign images are refused. |
| `LOCALAI_DISABLE_BACKEND_INSTALL` | `false` | `true` freezes the installed backends: no installs or upgrades, not even from the UI. |
| `LOCALAI_BACKENDS` | `cuda12-transformers,cuda12-rerankers,cuda12-llama-cpp-development` | Backends installed on start. Prefix must match the image (`cuda12-`, `cuda13-`, `cpu-`); llama-cpp must be the `-development` build. |
| `AUTHENTIK_BOOTSTRAP_EMAIL` | – | Email of Authentik's local admin `akadmin` (admin UI: `https://auth.<domain>/if/admin/`). |

### LDAP / Active Directory

Users and groups come from your existing directory; nothing is written to it.

| Variable | Example | Meaning |
|---|---|---|
| `LDAP_URL` | `ldaps://ldap.example.org:636` | Server. `ldap://…:389` with `LDAP_START_TLS=true` also works. |
| `LDAP_BIND_DN` / `LDAP_BIND_PASSWORD` | `cn=svc-ai,ou=services,dc=example,dc=org` or AD short form `'AD\svc-ai'` (one backslash) | Read-only service account. |
| `LDAP_BASE_DN` | `dc=example,dc=org` | Where to search. |
| `LDAP_USER_DN` / `LDAP_GROUP_DN` | `ou=people` / `ou=groups` | Optional sub-trees of the base DN; empty = whole base DN. |
| `API_USERS_GROUP` | `ai-api-users` | Only members of this group may log in. **Empty** = everyone matching `LDAP_USER_FILTER` may log in. |
| `LDAP_USER_FILTER` | see below | Which entries are users (synced into Authentik). |

**Directory type.** The defaults fit OpenLDAP-style directories. For Active Directory set:

```bash
LDAP_USER_FILTER='(&(objectClass=user)(!(objectClass=computer)))'
LDAP_GROUP_FILTER=(objectClass=group)
LDAP_UNIQUENESS_FIELD=objectSid
LDAP_USERNAME_ATTRIBUTE=sAMAccountName     # or uid, if your AD has it
LDAP_NAME_ATTRIBUTE=displayName
```

**Restricting access**, two ways:

- **Group** (default): set `API_USERS_GROUP` to a directory group. The group must be found by the group search
  (below `LDAP_BASE_DN`).
- **Filter**: put the restriction into the user filter and leave `API_USERS_GROUP` empty. Useful when the group lives
  in another part of the directory, or you already have a filter from another app:
  ```bash
  LDAP_USER_FILTER='(&(objectClass=User)(!(userAccountControl:1.2.840.113556.1.4.803:=2))(memberOf=CN=ai-users,OU=Groups,DC=ad,DC=example,DC=org))'
  API_USERS_GROUP=
  ```

**When changes reach the stack:** passwords and disabled accounts are checked live at every login. New users and
group/filter changes arrive with the next sync (every 2 h); to sync immediately, use *Run sync* on the LDAP source in
the Authentik admin UI (*Directory → Federation & Social login*). If the directory's certificate is from an internal
CA, import it there under *System → Certificates* and select it on the LDAP source.

### LocalAI

| Variable | Default | Meaning |
|---|---|---|
| `LOCALAI_ADMIN_EMAIL` | empty | This user becomes admin on login. Empty: only the first login becomes admin. |
| `HF_TOKEN` | empty | Hugging Face token for **gated** models (e.g. FLUX.1): accept the model's terms on huggingface.co with the account the token belongs to. Use a fine-grained token with read access only. |
| `LOCALAI_DEFAULT_API_KEY_EXPIRY` | `180d` | Lifetime of new API keys (empty = never). Limits how long keys of people who left keep working. |
| `LOCALAI_WATCHDOG_IDLE_TIMEOUT` | `20m` | Unload a model after this idle time. |
| `LOCALAI_MAX_ACTIVE_BACKENDS` | `4` | Max. models in GPU memory at once (least recently used is evicted). Size to your GPU, see [Models](#models). |
| `API_RATE_AVERAGE` / `API_RATE_BURST` | `20` / `60` | Requests per second per API key, and burst. |

### Access to further endpoints

Text (chat/completions), embeddings, rerank and decisions are always available to every user with an API key.
Everything else LocalAI can serve (image/video/3D/sound generation, text-to-speech, transcription, realtime, agents,
fine-tuning, …) is controlled by `RESTRICTED_ENDPOINTS`:

| `RESTRICTED_ENDPOINTS` | Images | Video, 3D, sound, speech, agents, … |
|---|---|---|
| `blocked` (default) | admins only | `403` for everyone |
| `admin` | admins only | admins only |
| `open` | every logged-in user | every logged-in user |

Change it in `.env` and run `docker compose up -d` (Traefik is recreated with the new setting). "Admins only" works by
Traefik asking LocalAI, before each request, whether the request's login belongs to an admin. Unlocking an endpoint
only makes it reachable: the feature also needs a backend and model, installed by an admin (e.g. the `diffusers`
backend plus a gallery model tagged *image-generation* or *video-generation*; `whisper` for transcription).

## Using the API

Users create keys in the LocalAI UI (*API keys*). Keys work with any OpenAI client:

```python
from openai import OpenAI
client = OpenAI(base_url="https://ai.example.org/v1", api_key="<key>")
client.embeddings.create(model="bge-m3", input=["hello", "world"])
```

```bash
curl https://ai.example.org/v1/rerank -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' -d '{
  "model": "bge-reranker-v2-m3", "query": "refund for broken order",
  "documents": ["shipping times", "refunds for damaged goods", "password reset"], "top_n": 2}'

curl https://ai.example.org/v1/systemone -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' -d '{
  "model": "laya-llama-cpp",
  "state": "My order arrived broken and I want my money back.",
  "questions": {
    "team":    {"type": "choice", "instructions": "Which team handles this?",
                "criteria": {"billing": "Payments and refunds", "shipping": "Delivery and damaged goods"}},
    "refund":  {"type": "noul",   "instructions": "The customer asks for a refund"},
    "urgency": {"type": "score",  "instructions": "How urgent?", "criteria": ["low", "medium", "high"]}}}'
```

`GET /v1/models` lists the installed models.

## Models

**No models are preinstalled.** Admins install them in the LocalAI UI (*Models*: from the gallery, or imported from
Hugging Face); only the backends (inference engines) are installed on start (`LOCALAI_BACKENDS`).

- **Embedders / rerankers:** any Hugging Face sentence-transformers model (`backend: transformers`,
  `type: SentenceTransformer`) or cross-encoder (`backend: rerankers`); GGUF via `backend: llama-cpp`. Good starting
  points: `bge-m3` and `bge-reranker-v2-m3`.
- **Decision models** only run if their architecture is supported: `llama-cpp` (gallery: `laya-llama-cpp`,
  `kev-4b-llama-cpp`, `lev-llama-cpp`, `nimble-9b-v3-llama-cpp`) on any GPU, `vllm-cpp` (Tev1, GLiNER2.5-Decide, …)
  on Blackwell GPUs or, slowly, on the CPU (`cpu-vllm-cpp-development` in `LOCALAI_BACKENDS`). Tev1 needs
  `backend: vllm-cpp`, `known_usecases: [decisions]`, `engine_args.hf_overrides.architectures: [Tev1Model]` and
  `context_size: 2048`.
- **Check imported configs:** the UI's Hugging Face import often guesses `backend: vllm` and `known_usecases: [chat]`
  for non-chat models.

**GPU memory.** Models load on their first request and unload after `LOCALAI_WATCHDOG_IDLE_TIMEOUT`. At most
`LOCALAI_MAX_ACTIVE_BACKENDS` stay loaded; the limit counts models, not memory, so size it to the models you install.
For example bge-m3 and bge-reranker-v2-m3 need ~2.3 GB each, Kev-4B ~3 GB, Laya ~0.5 GB: four such models fit in
~10 GB, so `4` suits a 16–24 GB GPU. Too high a value shows up as `cudaMalloc failed: out of memory`.

## Operations

- **Logs / status:** `docker compose ps`, `docker compose logs -f <service>`.
- **Commands inside LocalAI** (e.g. installing a backend by name) run as LocalAI's own user. As root they fail with
  `Permission denied`, because the container has no capabilities to override file permissions:
  `docker compose exec -u 10001 localai /local-ai backends install <name>`.
- **Backup:** the volumes `postgres` (users, keys, configuration) and `localai-data` (the secret API keys are hashed
  with; without it, existing keys stop working). Models and backends can be downloaded again.
- **Revoking access:** removing someone from the directory group (or filter) stops new logins after the next sync.
  Their existing API keys keep working until they expire, or until an admin disables the user on LocalAI's *Users*
  page.

### Updates

Images and backends change only when you decide:

- **Images:** pin the tested LocalAI image by digest. To pin the one that runs now:
  ```bash
  docker inspect --format '{{index .RepoDigests 0}}' $(docker compose images -q localai)
  ```
  It prints `localai/localai@sha256:…`; append the `sha256:…` part to the tag in `.env`, e.g.
  `LOCALAI_TAG=master-gpu-nvidia-cuda-13@sha256:…`.
  To update: set the new tag or digest, `docker compose pull && docker compose up -d`, test, then pin the new digest.
  Traefik and Authentik are pinned to versions in `.env` (`TRAEFIK_TAG`, `AUTHENTIK_TAG`).
- **Backends** are installed once and never upgraded automatically. Every install (on start from `LOCALAI_BACKENDS`, or
  by an admin in the UI) must carry a valid signature of LocalAI's release pipeline (`LOCALAI_REQUIRE_BACKEND_INTEGRITY`).
  Upgrade them deliberately in the UI (*Backends*) after an image update. To freeze a tested set completely, set
  `LOCALAI_DISABLE_BACKEND_INSTALL=true`.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| LDAP sync fails with `invalidCredentials` / `data 52e` | Wrong bind DN or password. In `.env`, single-quoted values are literal: `'AD\account'` needs **one** backslash. Test with `ldapwhoami -H <LDAP_URL> -x -D '<bind dn>' -W`. |
| LDAP sync fails with `noSuchObject` | `LDAP_BASE_DN` / `LDAP_USER_DN` / `LDAP_GROUP_DN` point to a non-existent location. |
| User exists in LDAP but can't log in | Not matched by `LDAP_USER_FILTER`, not in `API_USERS_GROUP`, or no sync yet. The LDAP source in Authentik shows the last sync. |
| Login ends on an `http://` URL / issuer error | Reverse proxy misses `X-Forwarded-Proto https` or `ProxyPreserveHost On`. |
| *Sign in with SSO* gives 404, or LocalAI logs OIDC errors | LocalAI can't reach `https://auth.<domain>` through the proxy (firewall, Apache not on `*:443`, internal CA → `config/ca/`). Test: `docker compose exec localai curl -sS https://auth.<domain>/application/o/localai/.well-known/openid-configuration`. |
| `HTTP 403` in the UI | The endpoint is blocked or admin-only; see `RESTRICTED_ENDPOINTS`. |
| Model fails: `check_tensor_dims` / `wrong number of tensors` | Release `llama-cpp` backend instead of `-development`. Fix `LOCALAI_BACKENDS`, remove the old one (`docker compose exec localai rm -rf /backends/cuda12-llama-cpp`), restart. |
| Model fails: `no kernel image is available` / `sm_120 is not compatible` | Backend build doesn't match the GPU. On Blackwell: `LOCALAI_TAG=master-gpu-nvidia-cuda-13` and `cuda13-*` backends; remove old `cuda12-*` ones from `/backends`. `vllm-cpp` CUDA builds need Blackwell. |
| Model fails: `cudaMalloc failed: out of memory` | Lower `LOCALAI_MAX_ACTIVE_BACKENDS`. |
| Model download fails with `401` / "Cannot access gated repo" | Gated model: accept its terms on huggingface.co and set `HF_TOKEN` in `.env` (then `docker compose up -d`). |
| `load is in cooldown after a recent failure` | LocalAI waits after failed loads. Fix the config, then wait or `docker compose restart localai`. |
| Backend install fails: `strict integrity: gallery "Official backend library" has no verification policy` | The installation was created by an image that registered LocalAI's backend library, which has no signature check. Switch to the signed gallery once: `docker compose exec -u 10001 localai /local-ai library disable official-backends`, then `… library enable localai-backends`, then `docker compose restart localai`. |
| LocalAI won't start: `invalid catalog configuration` | A file under `/data/addons` was written by root (e.g. `docker compose exec` without `-u 10001` before the capabilities were dropped). Fix: `docker compose run --rm --no-deps --cap-add DAC_READ_SEARCH --entrypoint chown localai -R 10001:10001 /data/addons`, then start again. |
| A backend dies with exit code 137 / `signal: killed`, or the log shows `fork: Resource temporarily unavailable` | `LOCALAI_MEM_LIMIT` or `LOCALAI_PIDS_LIMIT` reached. Check with `docker stats` and raise the value. |
| Services stay "starting" on the first start | Normal for a few minutes (database setup, backend downloads). |
