#!/usr/bin/env bash
# End-to-end checks against the running stack (production or dev).
#   API_KEY=<key of a normal (non-admin) user> scripts/smoke.sh
#   SCHEME=http ... for the plain-HTTP local mode (dev/compose.local.yml, also through an SSH tunnel).
#   AI_HOST=... or DOMAIN=... override the values from .env (e.g. DOMAIN=localtest.me when testing a server).
#   RESTRICTED_ENDPOINTS=blocked|admin|open: the stack's setting (default: from .env, else blocked).
# No models are preinstalled, so model calls are only tested for the models you name (installed
# beforehand by an admin):
#   EMBED_MODEL=<name>  RERANK_MODEL=<name>  DECISION_MODELS="<name> <name>"  CHAT_MODEL=<name>
#   CURL_CA_BUNDLE=/path/ca.crt if Apache's certificate comes from an internal CA.
# Optional: REVOKED_KEY=<a paused/revoked key> to check it is rejected.
set -uo pipefail
cd "$(dirname "$0")/.."
envval() { grep -E "^$1=" .env 2>/dev/null | cut -d= -f2- | tr -d "'\""; }
DOMAIN="${DOMAIN:-$(envval DOMAIN)}"
if [[ -z "${AI_HOST:-}" ]]; then AI_HOST="$(envval AI_HOST)"; AI_HOST="${AI_HOST:-ai.$DOMAIN}"; fi
SCHEME="${SCHEME:-https}"
RESTRICTED_ENDPOINTS="${RESTRICTED_ENDPOINTS:-$(grep -E '^RESTRICTED_ENDPOINTS=' .env 2>/dev/null | cut -d= -f2)}"
RESTRICTED_ENDPOINTS="${RESTRICTED_ENDPOINTS:-blocked}"
BASE="${SCHEME}://${AI_HOST}"
CURL=(curl -sS -o /tmp/smoke-body.$$ -w '%{http_code}')
EMBED_MODEL="${EMBED_MODEL:-}"
RERANK_MODEL="${RERANK_MODEL:-}"
DECISION_MODELS="${DECISION_MODELS:-}"
fail=0

check() { # name expected actual
  if [[ "$2" == "$3" ]]; then echo "ok   $1 ($3)"; else echo "FAIL $1: expected $2, got $3"; head -c 400 /tmp/smoke-body.$$; echo; fail=1; fi
}

check "readyz"                    200 "$("${CURL[@]}" "$BASE/readyz")"
check "embeddings without key"    401 "$("${CURL[@]}" -X POST "$BASE/v1/embeddings" -H 'Content-Type: application/json' -d '{"model":"x","input":"x"}')"
check "embeddings with bad key"   401 "$("${CURL[@]}" -X POST "$BASE/v1/embeddings" -H 'Authorization: Bearer nope' -H 'Content-Type: application/json' -d '{"model":"x","input":"x"}')"
check "chat without key"         401 "$("${CURL[@]}" -X POST "$BASE/v1/chat/completions" -H 'Content-Type: application/json' -d '{}')"
check "images need a login"      401 "$("${CURL[@]}" -X POST "$BASE/v1/images/generations" -d '{}')"
if [[ "$RESTRICTED_ENDPOINTS" == blocked ]]; then
  check "audio is blocked"         403 "$("${CURL[@]}" -X POST "$BASE/v1/audio/speech" -H "Authorization: Bearer ${API_KEY:-x}" -d '{}')"
fi

if [[ -n "${REVOKED_KEY:-}" ]]; then
  check "revoked key"             401 "$("${CURL[@]}" -X POST "$BASE/v1/embeddings" -H "Authorization: Bearer $REVOKED_KEY" -H 'Content-Type: application/json' -d '{"model":"x","input":"x"}')"
fi

if [[ -z "${API_KEY:-}" ]]; then
  echo "API_KEY not set: skipping authenticated checks (log in at $BASE and create a key)."
  exit $fail
fi
AUTH=(-H "Authorization: Bearer $API_KEY" -H 'Content-Type: application/json')

check "list models"  200 "$("${CURL[@]}" "$BASE/v1/models" "${AUTH[@]}")"
python3 -I -c 'import json,sys; print("     installed:", ", ".join(m["id"] for m in json.load(open(sys.argv[1]))["data"]) or "(none)")' /tmp/smoke-body.$$ 2>/dev/null

if [[ -n "$EMBED_MODEL" ]]; then
  check "embeddings $EMBED_MODEL" 200 "$("${CURL[@]}" --max-time 900 -X POST "$BASE/v1/embeddings" "${AUTH[@]}" \
    -d "{\"model\":\"$EMBED_MODEL\",\"input\":[\"hello world\",\"hallo welt\"]}")"
  python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print("     dims:", len(d["data"][0]["embedding"]), "vectors:", len(d["data"]))' /tmp/smoke-body.$$ 2>/dev/null
fi

if [[ -n "$RERANK_MODEL" ]]; then
  check "rerank $RERANK_MODEL" 200 "$("${CURL[@]}" --max-time 900 -X POST "$BASE/v1/rerank" "${AUTH[@]}" \
    -d "{\"model\":\"$RERANK_MODEL\",\"query\":\"refund for a broken order\",\"documents\":[\"Shipping times to Europe\",\"How to request a refund for damaged goods\",\"Changing your password\"],\"top_n\":2}")"
  head -c 300 /tmp/smoke-body.$$; echo
fi

for m in $DECISION_MODELS; do
  check "decisions $m" 200 "$("${CURL[@]}" --max-time 900 -X POST "$BASE/v1/systemone" "${AUTH[@]}" -d @- <<JSON
{"model":"$m","state":"My order arrived broken and I want my money back. This is the second time.",
 "questions":{
  "team":{"type":"choice","instructions":"Which team should handle this ticket?",
          "criteria":{"billing":"Payments, invoices and refunds","shipping":"Delivery and damaged goods","product":"How the product works"}},
  "refund_requested":{"type":"noul","instructions":"The customer explicitly asks for a refund"},
  "urgency":{"type":"score","instructions":"How urgent is this ticket?","criteria":["not urgent","somewhat urgent","urgent","critical"]}}}
JSON
)"
  head -c 400 /tmp/smoke-body.$$; echo
done

if [[ -n "${CHAT_MODEL:-}" ]]; then
  check "chat $CHAT_MODEL" 200 "$("${CURL[@]}" --max-time 900 -X POST "$BASE/v1/chat/completions" "${AUTH[@]}" \
    -d "{\"model\":\"$CHAT_MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"Say hello in one word.\"}],\"max_tokens\":16}")"
  head -c 300 /tmp/smoke-body.$$; echo
fi

if [[ "$RESTRICTED_ENDPOINTS" != open ]]; then
  check "images are admin-only (user key)" 403 "$("${CURL[@]}" -X POST "$BASE/v1/images/generations" "${AUTH[@]}" -d '{"model":"x","prompt":"x"}')"
fi
if [[ "$RESTRICTED_ENDPOINTS" == admin ]]; then
  check "video is admin-only (user key)" 403 "$("${CURL[@]}" -X POST "$BASE/video" "${AUTH[@]}" -d '{"model":"x","prompt":"x"}')"
fi
check "user key cannot install models" 403 "$("${CURL[@]}" -X POST "$BASE/models/apply" "${AUTH[@]}" -d '{"id":"localai@laya-llama-cpp"}')"
[[ -z "$EMBED_MODEL$RERANK_MODEL$DECISION_MODELS${CHAT_MODEL:-}" ]] && echo "note: no model names given, model calls were not tested (EMBED_MODEL, RERANK_MODEL, DECISION_MODELS, CHAT_MODEL)."

rm -f /tmp/smoke-body.$$
exit $fail
