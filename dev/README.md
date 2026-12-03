# Local development

Everything in this folder is for running the stack on a workstation. It is not used in production.
Two override files go on top of the production `docker-compose.yml`:

| File | Adds |
|---|---|
| `dev/compose.local.yml` | **No reverse proxy**: Traefik serves plain HTTP on `127.0.0.1:${LOCAL_HTTP_PORT}` only (`http://ai.localtest.me`, `http://auth.localtest.me`), no certificates. Also used on the server for the [SSH tunnel test](../README.md#2-test-privately-through-an-ssh-tunnel-recommended). |
| `dev/compose.testldap.yml` | **A test LDAP directory** (`openldap`) with the users `alice`, `bob` and `carol`, plus `ldap-seed`, which sets their passwords on start. |

Laptop sizing (at most 2 models loaded, 10 min idle unload) is set in `dev/.env.example`. No models are preinstalled;
install them as admin in the LocalAI UI.

## Start with your real LDAP / AD

Use the production `.env` (with your directory's `LDAP_*` settings), `DOMAIN=localtest.me` and `LOCAL_HTTP_PORT=80`:

```bash
docker compose -f docker-compose.yml -f dev/compose.local.yml up -d
```

Then open <http://ai.localtest.me>, choose **Sign in with SSO** and log in with a directory account that passes the
user filter / group. Users must have been synced first: Authentik syncs every 2 h, or press *Run sync* on the LDAP
source in the Authentik admin UI (<http://auth.localtest.me/if/admin/>, user `akadmin`).

## Start with the test directory

```bash
cp dev/.env.example .env
dev/scripts/gen-secrets.sh        # fills the empty secrets, including the test-directory passwords
docker compose -f docker-compose.yml -f dev/compose.local.yml -f dev/compose.testldap.yml up -d
```

Tip (fish): `alias dc 'docker compose -f docker-compose.yml -f dev/compose.local.yml -f dev/compose.testldap.yml'`,
then `dc up -d`, `dc logs -f localai`, …

Passwords and API keys travel unencrypted in this mode. Use it on localhost only.

## Test users

| User | Groups | Result |
|---|---|---|
| `carol` | `ai-api-users`, `ai-admins` | Logs in; LocalAI admin (`LOCALAI_ADMIN_EMAIL`) |
| `alice` | `ai-api-users` | Logs in; normal user |
| `bob` | none | Refused by Authentik |

All share the password in `LDAP_SEED_USER_PASSWORD` (`.env`). The Authentik admin is `akadmin` /
`AUTHENTIK_BOOTSTRAP_PASSWORD`.

## Managing test users

```bash
dev/scripts/ldap-user.sh add dave "Dave Miller" dave@example.org   # prompts for the password
dev/scripts/ldap-user.sh grant dave ai-api-users                   # allow API / key UI login
dev/scripts/ldap-user.sh revoke dave ai-api-users
dev/scripts/ldap-user.sh passwd dave
dev/scripts/ldap-user.sh delete dave
dev/scripts/ldap-user.sh list
```

Each change triggers an Authentik LDAP sync right away, so you don't have to wait for the 2-hourly sync.

## Automated tests

```bash
PW=$(grep ^LDAP_SEED_USER_PASSWORD= .env | cut -d= -f2-)
# Headless SSO login (LocalAI -> Authentik -> LDAP password), prints a fresh 1-day API key:
API_KEY=$(dev/scripts/sso-login.py alice "$PW") SCHEME=http scripts/smoke.sh
dev/scripts/sso-login.py bob "$PW" --expect-denied      # not in ai-api-users
```

## Testing the Apache setup locally

To check changes to the production setup (Apache in front, https), run `docker-compose.yml` without the dev override
behind a local Apache, e.g. the `httpd:2.4` image with `--network host` and the vhost from
`config/apache/embedder-stack.conf.example`, with a self-signed certificate for `ai.localtest.me` / `auth.localtest.me`.
Put the self-signed CA into `config/ca/` so LocalAI trusts it, and run the test scripts with
`SCHEME=https CURL_CA_BUNDLE=<ca.crt> REQUESTS_CA_BUNDLE=<ca.crt>`. You still need the test directory, so keep the
`dev/compose.testldap.yml` override on top.

## Troubleshooting

- **Login loops back to the email/username page after switching between HTTPS (Apache test) and HTTP (dev)**: the browser still holds
  Authentik's `Secure` session cookie from the HTTPS run, and browsers won't let an http:// page replace it. Delete
  the site data for `localtest.me` (Chrome: `chrome://settings/content/all?searchSubpage=localtest.me`), or use a
  private window.
- **Browser forces https://** after an earlier HTTPS visit (HSTS): delete `ai.localtest.me` and `auth.localtest.me`
  at `chrome://net-internals/#hsts`.
- **vllm-cpp models (e.g. Tev1) on this laptop** run on the CPU (`cpu-vllm-cpp-development` is in
  `LOCALAI_BACKENDS`), because the CUDA build of vllm-cpp needs a Blackwell GPU. Expect seconds per request.
