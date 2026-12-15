# shellcheck shell=bash
# Sterling & Vance's enterprise IdP chain (ENTERPRISE_IDP) and Ledgerline's
# authorization server (RESOURCE_AS), from config/lab.env. Sourced by layers
# 45 and 47 and by demos/bob (docs/IDENTITY-FLOWS.md, docs/GLUU.md).
#
#   ENTERPRISE_IDP  S&V's IdPs, in failover order, each brokered by S&V's
#                   Keycloak (the broker), each configured by its NAME_*
#                   settings (config/lab.env, docs/IDPS.md).
#   ID-JAG          S&V's broker vouches for every S&V user (one issuer for
#                   the apps they reach by Cross App Access), whichever of
#                   S&V's IdPs signed them in; or the user's own IdP does
#                   (XAA_VOUCHER).
#   RESOURCE_AS     Ledgerline's authorization server, by its LEDGERLINE_NAME_*
#                   settings: Ledgerline's own Keycloak (in the lab) or another.
SV_ISSUER="https://idp.$SV_DOMAIN/realms/sterling-vance"

_idp_var() { local v; v="$(echo "$1" | tr '[:lower:]' '[:upper:]')_$2"; echo "${!v:-}"; }
# idp_setting <name> <setting> <default>: a setting, or its default
idp_setting() { local v; v=$(_idp_var "$1" "$2"); printf '%s' "${v:-$3}"; }
# idp_secret <name> <setting>: a credential setting's value; lab:<NAME>_SECRET
# is a secret the lab generates (.lab/secrets.env), by a name of its own: never
# one of the lab's other secrets
idp_secret() {
  local v; v=$(_idp_var "$1" "$2")
  case "$v" in
    lab:*)
      [[ ${v#lab:} =~ ^[A-Z][A-Z0-9_]*_SECRET$ ]] \
        || die "$(echo "$1" | tr '[:lower:]' '[:upper:]')_$2: lab:<NAME> must name a secret of its own, ending in _SECRET"
      lab_secret "${v#lab:}" ;;
    *) printf '%s' "$v" ;;
  esac
}
# idp_discover <issuer>: OpenID configuration, fetched on the host. A lab
# issuer (*.<LAB_TLD>) is checked against the lab CA, not the host's store.
idp_discover() {
  local ca=()
  idp_internal "$1" && ca=(--cacert "$LAB_TRUST")
  curl -sf --max-time 15 ${ca[@]+"${ca[@]}"} "${1%/}/.well-known/openid-configuration" \
    || die "no OpenID discovery at ${1%/}/.well-known/openid-configuration"
}
# as_discover <issuer>: an authorization server's metadata: RFC 8414 (the
# path after the host goes after the well-known name), else OpenID's
as_discover() {
  local ca=() i=${1%/} host path
  idp_internal "$1" && ca=(--cacert "$LAB_TRUST")
  host=$(echo "$i" | sed -E 's#^(https://[^/]+).*#\1#'); path=${i#"$host"}
  curl -sf --max-time 15 ${ca[@]+"${ca[@]}"} "$host/.well-known/oauth-authorization-server$path" \
    || curl -sf --max-time 15 ${ca[@]+"${ca[@]}"} "$i/.well-known/openid-configuration" \
    || die "no authorization server metadata at $host/.well-known/oauth-authorization-server$path or $i/.well-known/openid-configuration"
}

# idp_names: ENTERPRISE_IDP as a list, checked: names (lower case letters
# and digits), each once
idp_names() {
  local n seen=" "
  for n in $(echo "$ENTERPRISE_IDP" | tr ',' ' '); do
    case "$n" in [a-z]*) ;; *) die "ENTERPRISE_IDP: '$n' isn't a name (lower case letters and digits, comma-separated)" ;; esac
    case "$n" in *[!a-z0-9]*) die "ENTERPRISE_IDP: '$n' isn't a name (lower case letters and digits, comma-separated)" ;; esac
    case "$seen" in *" $n "*) die "ENTERPRISE_IDP: '$n' is listed twice ($ENTERPRISE_IDP)" ;; esac
    seen="$seen$n "
  done
  [ "$seen" != " " ] || die "ENTERPRISE_IDP is empty"
  echo "${seen# }" | sed 's/ $//'
}

# idp_chain: ENTERPRISE_IDP, checked, without IdPs that have no issuer
idp_chain() {
  local n out="" names
  names=$(idp_names) || exit 1
  for n in $names; do
    if [ -n "$(_idp_var "$n" ISSUER)" ]; then out="$out $n"; fi
  done
  [ -n "$out" ] || die "ENTERPRISE_IDP: no IdP with an issuer ($ENTERPRISE_IDP)"
  echo "${out# }"
}

# idp_internal <url>: whether it is one of the lab's own hosts (in-cluster,
# through the edge), not on the internet
idp_internal() { case "$(echo "$1" | sed -E 's#^https?://([^/:]+).*#\1#')" in *."$LAB_TLD") return 0 ;; esac; return 1; }

# mcp_exchange <audience>: how a gateway gets the token an MCP server accepts
# (agentgateway oauthTokenExchange, JSON): from agentgateway's STS on
# Enterprise (MCP_TOKEN_ISSUER), as the gateway itself, which only gateways
# may reach; else from S&V's broker as the ai-gateway's own client. The
# subject is the user's verified token, which never goes upstream. A token per
# call: none is cached for reuse (MCP_TOKEN_LIFETIME bounds each one).
mcp_exchange() {
  if [ "$AGW_EDITION" = enterprise ]; then
    jq -nc --arg aud "$1" --arg sts "$AGW_RELEASE" '{backendRef: {kind: "Service", name: $sts, namespace: "agentgateway-system", port: 7777},
      path: "/oauth2/token", grantType: "TokenExchange",
      subjectToken: {source: {expression: "jwt.rawToken.unredacted()"}, tokenType: "Jwt"}, audiences: [$aud],
      cache: {inMemory: {maxEntries: 0}}}'
  else
    jq -nc --arg aud "$1" '{backendRef: {kind: "Service", name: "keycloak", namespace: "sv-identity", port: 80},
      path: "/realms/sterling-vance/protocol/openid-connect/token", grantType: "TokenExchange",
      subjectToken: {source: {expression: "jwt.rawToken.unredacted()"}, tokenType: "AccessToken"}, audiences: [$aud],
      cache: {inMemory: {maxEntries: 0}},
      clientAuth: {clientId: "ai-gateway", method: "ClientSecretBasic", secretRef: {name: "ai-gateway-oidc", key: "clientSecret"}}}'
  fi
}

# mcp_issuer_metadata <path>: the protected-resource metadata for an MCP
# resource at MCP_PUBLIC_URL/mcp/<path> with agentgateway's OAuth issuer
# (Enterprise) as its authorization server, at the resource's own URL. The
# gateway reads the issuer's metadata through itself (the mesh), never from
# the STS's port directly (platform/40-agentgateway/sts.yaml).
mcp_issuer_metadata() {
  jq -nc --arg url "$MCP_PUBLIC_URL/mcp/$1" --arg proxy "http://ai-gateway.agentgateway-system.svc.cluster.local/oauth-issuer" \
    '{"agentgateway.dev/issuer-proxy": $proxy, resource: $url, authorizationServers: [$url],
      scopesSupported: ["openid", "profile", "email"], bearerMethodsSupported: ["header"]}'
}

# mcp_issuer_resources <dir> <path>...: register the front door's MCP
# resources with the issuer (Enterprise; <dir>/issuer/resource.yaml), and
# remove the registrations of any other (all of them on OSS)
mcp_issuer_resources() {
  local dir=$1 r kind; shift
  if [ "$AGW_EDITION" = enterprise ]; then
    for r in "$@"; do
      ISSUER_RESOURCE=$r ISSUER_RESOURCE_METADATA=$(mcp_issuer_metadata "$r") apply_tmpl "$dir/issuer/resource.yaml" \
        || die "the issuer's registration for $r"
    done
  fi
  for kind in "$AGW_BACKEND_KIND" httproute "$AGW_POLICY_KIND"; do
    for r in $(K get "$kind" -n agentgateway-system -l lab.solo.io/issuer-resource -o jsonpath='{range .items[*]}{.metadata.labels.lab\.solo\.io/issuer-resource}{"\n"}{end}' 2>/dev/null | sort -u); do
      [ "$AGW_EDITION" = enterprise ] && case " $* " in *" $r "*) continue ;; esac
      K delete "$kind" -n agentgateway-system -l "lab.solo.io/issuer-resource=$r" >/dev/null
    done
  done
}

# mcp_client_auth <path>: how the front door names the authorization server
# for an MCP resource at MCP_PUBLIC_URL/mcp/<path> (agentgateway
# jwtAuthentication.mcp, YAML flow). Enterprise: agentgateway's OAuth issuer,
# which takes any MCP client (dynamic registration, client ID metadata
# documents, or registered) and signs it in through S&V's broker. OSS: the
# gateway hands every client the one S&V registered at the broker.
mcp_client_auth() {
  if [ "$AGW_EDITION" = enterprise ]; then
    jq -nc --argjson md "$(mcp_issuer_metadata "$1")" '{resourceMetadata: $md}'
  else
    jq -nc '{provider: "Keycloak", clientId: "sv-mcp-client",
      resourceMetadata: {scopesSupported: ["openid", "profile", "email"], bearerMethodsSupported: ["header"]}}'
  fi
}

# ras_external: whether Ledgerline's AS is one the lab reaches over the
# internet, not its own Keycloak
ras_external() { ! idp_internal "$LEDGERLINE_AS_ISSUER"; }

# ras_env: Ledgerline's authorization server's token endpoint and keys
ras_env() {
  local d
  [ -n "$LEDGERLINE_AS_ISSUER" ] \
    || die "RESOURCE_AS=$RESOURCE_AS needs LEDGERLINE_$(echo "$RESOURCE_AS" | tr '[:lower:]' '[:upper:]')_ISSUER in .env"
  # Ledgerline's AS is Ledgerline's, never one of S&V's IdPs or its broker
  local n
  [ "${LEDGERLINE_AS_ISSUER%/}" != "${SV_ISSUER%/}" ] || die "Ledgerline's AS can't be S&V's broker ($SV_ISSUER)"
  for n in $(idp_names); do
    [ "${LEDGERLINE_AS_ISSUER%/}" != "$(idp_setting "$n" ISSUER "" | sed 's#/$##')" ] \
      || die "Ledgerline's AS can't be one of S&V's IdPs ($n: $LEDGERLINE_AS_ISSUER)"
  done
  if ! ras_external; then
    [ "${LEDGERLINE_AS_ISSUER%/}" = "${LEDGERLINE_KEYCLOAK_ISSUER%/}" ] \
      || die "a lab issuer for Ledgerline's AS must be Ledgerline's own Keycloak ($LEDGERLINE_KEYCLOAK_ISSUER)"
    [ "$LEDGERLINE_AS_AUDIENCE" = ledgerline-research ] \
      || die "Ledgerline's own Keycloak names its server ledgerline-research, not $LEDGERLINE_AS_AUDIENCE"
    # Ledgerline's own Keycloak (demos/bob installs it after this runs)
    LEDGERLINE_AS_TOKEN_URL="${LEDGERLINE_AS_ISSUER%/}/protocol/openid-connect/token"
    LEDGERLINE_AS_JWKS_URI="http://keycloak.ledgerline-identity.svc/realms/ledgerline/protocol/openid-connect/certs"
  else
    d=$(as_discover "$LEDGERLINE_AS_ISSUER")
    [ "$(echo "$d" | jq -r .issuer)" = "$LEDGERLINE_AS_ISSUER" ] \
      || die "Ledgerline's AS issuer must match the issuer its discovery states: $(echo "$d" | jq -r .issuer)"
    LEDGERLINE_AS_TOKEN_URL=$(echo "$d" | jq -r .token_endpoint)
    LEDGERLINE_AS_JWKS_URI=$(echo "$d" | jq -r .jwks_uri)
    # rendered into S&V's gateway route: a plain https URL on the issuer's own host
    [[ $LEDGERLINE_AS_TOKEN_URL =~ ^https://([A-Za-z0-9.-]+)(:[0-9]+)?(/[A-Za-z0-9._~/%-]*)?$ ]] \
      && [ "${BASH_REMATCH[1]}" = "$(echo "$LEDGERLINE_AS_ISSUER" | sed -E 's#^https://([^/:]+).*#\1#')" ] \
      || die "Ledgerline's AS: its token endpoint must be a plain https URL on its issuer's host ($LEDGERLINE_AS_TOKEN_URL)"
  fi
  export LEDGERLINE_AS_TOKEN_URL LEDGERLINE_AS_JWKS_URI
  # the other authorization server Ledgerline accepts (LEDGERLINE_ALSO_ISSUER)
  LEDGERLINE_ALSO_JWKS_URI=
  if [ -n "$LEDGERLINE_ALSO_ISSUER" ]; then
    [ -n "$LEDGERLINE_ALSO_AUDIENCE" ] && [ -n "$LEDGERLINE_ALSO_CLIENTS" ] \
      || die "LEDGERLINE_ALSO_ISSUER needs LEDGERLINE_ALSO_AUDIENCE and LEDGERLINE_ALSO_CLIENTS"
    [[ $LEDGERLINE_ALSO_ISSUER == https://* ]] && ! idp_internal "$LEDGERLINE_ALSO_ISSUER" \
      || die "LEDGERLINE_ALSO_ISSUER: an https issuer outside the lab ($LEDGERLINE_ALSO_ISSUER)"
    [ "${LEDGERLINE_ALSO_ISSUER%/}" != "${LEDGERLINE_AS_ISSUER%/}" ] || die "LEDGERLINE_ALSO_ISSUER is RESOURCE_AS's own issuer"
    d=$(as_discover "$LEDGERLINE_ALSO_ISSUER")
    [ "$(echo "$d" | jq -r .issuer)" = "$LEDGERLINE_ALSO_ISSUER" ] \
      || die "LEDGERLINE_ALSO_ISSUER must match the issuer its metadata states: $(echo "$d" | jq -r .issuer)"
    LEDGERLINE_ALSO_JWKS_URI=$(echo "$d" | jq -r .jwks_uri)
    [[ $LEDGERLINE_ALSO_JWKS_URI == https://* ]] || die "LEDGERLINE_ALSO_ISSUER: no https jwks_uri in its metadata"
  fi
  export LEDGERLINE_ALSO_JWKS_URI
}

# tool_check_env: the policy server Ledgerline's gateway asks before each tool
# call (LEDGERLINE_TOOL_CHECK), as the guardrail names it
# (LEDGERLINE_TOOL_CHECK_REF): the lab's example, a Service beside the
# gateway, or one outside the lab, a backend of the gateway's (tool-check.yaml)
# at the addresses its name has now (LEDGERLINE_TOOL_CHECK_ADDRESSES)
tool_check_env() {
  LEDGERLINE_TOOL_CHECK_HOST="" LEDGERLINE_TOOL_CHECK_PORT="" LEDGERLINE_TOOL_CHECK_REF="" LEDGERLINE_TOOL_CHECK_ADDRESSES=""
  export LEDGERLINE_TOOL_CHECK_HOST LEDGERLINE_TOOL_CHECK_PORT LEDGERLINE_TOOL_CHECK_REF LEDGERLINE_TOOL_CHECK_ADDRESSES
  [ -n "$LEDGERLINE_TOOL_CHECK" ] || return 0
  [ "$AGW_EDITION" = enterprise ] || die "LEDGERLINE_TOOL_CHECK needs agentgateway Enterprise (MCP guardrails)"
  if [ "$LEDGERLINE_TOOL_CHECK" = example ]; then
    LEDGERLINE_TOOL_CHECK_HOST=embargo-guard.ledgerline.svc LEDGERLINE_TOOL_CHECK_PORT=4445
    LEDGERLINE_TOOL_CHECK_REF='{"name": "embargo-guard", "port": 4445}'
    return 0
  fi
  [[ $LEDGERLINE_TOOL_CHECK =~ ^https://([^/:]+)(:([0-9]+))?/?$ ]] \
    || die "LEDGERLINE_TOOL_CHECK: example, or https://host[:port] without a path (now $LEDGERLINE_TOOL_CHECK)"
  LEDGERLINE_TOOL_CHECK_HOST=${BASH_REMATCH[1]} LEDGERLINE_TOOL_CHECK_PORT=${BASH_REMATCH[3]:-443}
  LEDGERLINE_TOOL_CHECK_REF=$(jq -nc --arg g "$AGW_BACKEND_GROUP" --arg k "$AGW_BACKEND_KIND" '{group: $g, kind: $k, name: "tool-check"}')
  # the only addresses outside the lab Ledgerline's gateway may reach
  LEDGERLINE_TOOL_CHECK_ADDRESSES=$(python3 -c '
import json, socket, sys
print(json.dumps([{"ipBlock": {"cidr": a + "/32"}} for a in sorted({i[4][0] for i in socket.getaddrinfo(sys.argv[1], None, socket.AF_INET)})]))' \
    "$LEDGERLINE_TOOL_CHECK_HOST" 2>/dev/null) || LEDGERLINE_TOOL_CHECK_ADDRESSES=""
  [ -n "$LEDGERLINE_TOOL_CHECK_ADDRESSES" ] && [ "$LEDGERLINE_TOOL_CHECK_ADDRESSES" != '[]' ] \
    || die "LEDGERLINE_TOOL_CHECK: $LEDGERLINE_TOOL_CHECK_HOST has no address"
}

# trace_env: the evidence Ledgerline's gateway signs (LEDGERLINE_TRACE): its
# signing key (.lab/keys, made if missing), that key as the collector
# registers it (LEDGERLINE_TRACE_JWK, its kid the key's RFC 7638 thumbprint),
# and the only addresses outside the lab the gateway reaches for it: the
# collector's and its token endpoint's, as their names resolve now
# (LEDGERLINE_TRACE_EGRESS)
trace_env() {
  LEDGERLINE_TRACE_JWK="" LEDGERLINE_TRACE_EGRESS=""
  export LEDGERLINE_TRACE_JWK LEDGERLINE_TRACE_EGRESS
  [ -n "$LEDGERLINE_TRACE" ] || return 0
  [ "$AGW_EDITION" = enterprise ] || die "LEDGERLINE_TRACE needs agentgateway Enterprise (gateway plugins)"
  local v
  for v in LEDGERLINE_TRACE LEDGERLINE_TRACE_TOKEN_URL; do
    [[ ${!v} =~ ^https://[^/:]+(:[0-9]+)?/ ]] || die "$v: an https URL with a path (now ${!v:-empty})"
  done
  for v in LEDGERLINE_TRACE_PLUGIN LEDGERLINE_TRACE_PRODUCER LEDGERLINE_TRACE_POINT LEDGERLINE_TRACE_WORKLOAD \
           LEDGERLINE_TRACE_CLIENT_ID LEDGERLINE_TRACE_CLIENT_SECRET; do
    [ -n "${!v}" ] || die "LEDGERLINE_TRACE needs $v"
  done
  ed25519_signing_key ledgerline-trace-producer
  LEDGERLINE_TRACE_JWK=$(openssl pkey -in "$LAB_STATE/keys/ledgerline-trace-producer.key" -pubout -outform DER | tail -c 32 | python3 -c '
import base64, hashlib, json, sys
jwk = {"crv": "Ed25519", "kty": "OKP", "x": base64.urlsafe_b64encode(sys.stdin.buffer.read()).rstrip(b"=").decode()}
kid = "sha256:" + hashlib.sha256(json.dumps(jwk, separators=(",", ":"), sort_keys=True).encode()).hexdigest()
print(json.dumps({**jwk, "kid": kid}))') || die "LEDGERLINE_TRACE: no public key from .lab/keys/ledgerline-trace-producer.key"
  LEDGERLINE_TRACE_EGRESS=$(python3 -c '
import json, socket, sys, urllib.parse
ports = {}
for u in sys.argv[1:]:
    p = urllib.parse.urlsplit(u)
    for i in socket.getaddrinfo(p.hostname, None, socket.AF_INET):
        ports.setdefault(p.port or 443, set()).add(i[4][0])
print(json.dumps([{"to": [{"ipBlock": {"cidr": a + "/32"}} for a in sorted(addrs)],
                   "ports": [{"port": port, "protocol": "TCP"}]} for port, addrs in sorted(ports.items())]))' \
    "$LEDGERLINE_TRACE" "$LEDGERLINE_TRACE_TOKEN_URL" 2>/dev/null) || LEDGERLINE_TRACE_EGRESS=""
  [ -n "$LEDGERLINE_TRACE_EGRESS" ] && [ "$LEDGERLINE_TRACE_EGRESS" != '[]' ] \
    || die "LEDGERLINE_TRACE: no address for the collector or its token endpoint"
}

# idp_client_auth <name>: how S&V authenticates to an upstream: with its keys
# (private_key_jwt) unless the upstream was given a client secret in .env
idp_client_auth() { if [ -n "$(_idp_var "$1" CLIENT_SECRET)" ]; then echo client_secret_post; else echo private_key_jwt; fi; }

# xaa_env: S&V's client key at Ledgerline's AS
xaa_env() {
  realm_signing_key sv-xaa-client
  SV_XAA_CLIENT_CERT=$(pem_body "$LAB_STATE/keys/sv-xaa-client.crt")
  SV_XAA_CLIENT_KID=$(xaa_client_jwks | jq -r '.keys[0].kid')
  export SV_XAA_CLIENT_CERT SV_XAA_CLIENT_KID SV_CLIENT_AT_LEDGERLINE
}

# xaa_secrets: S&V's key for Ledgerline's AS, kept with its egress gateway,
# and its client secret there for an AS that takes no keys
# (LEDGERLINE_NAME_CLIENT_SECRET)
xaa_secrets() {
  K create secret generic xaa-client-key -n agentgateway-system --from-file=signingKey="$LAB_STATE/keys/sv-xaa-client.key" \
    --dry-run=client -o yaml | K apply -f - >/dev/null
  if [ -n "$LEDGERLINE_AS_CLIENT_SECRET" ]; then
    K create secret generic xaa-as-client-secret -n agentgateway-system --from-literal=clientSecret="$LEDGERLINE_AS_CLIENT_SECRET" \
      --dry-run=client -o yaml | K apply -f - >/dev/null
  else
    K delete secret xaa-as-client-secret -n agentgateway-system --ignore-not-found >/dev/null
  fi
}

# xaa_endpoint <https URL>: a static TLS backend on ai-gateway for an
# endpoint of an authorization server (the lab CA for one under .lab), and how
# a route reaches it: {ref, host, path, backend}
xaa_endpoint() {
  local ep
  ep=$(jq -cn --arg u "$1" --arg grp "$AGW_BACKEND_GROUP" --arg kind "$AGW_BACKEND_KIND" '
    ($u | capture("^https://(?<host>[^/:]+)(:(?<port>[0-9]+))?(?<path>/.*)?$")) as $c
    | if $c == null then error("not an https URL: \($u)") else . end
    | ("xaa-" + ($c.host | gsub("[.]"; "-"))) as $n
    | {ref: {group: $grp, kind: $kind, name: $n}, host: $c.host, path: $c.path,
       backend: {name: $n, host: $c.host, port: ($c.port // "443" | tonumber)}}') || die "XAA: $1"
  echo "$ep" | jq -c --arg api "$AGW_BACKEND_API" --arg kind "$AGW_BACKEND_KIND" --arg tld "$LAB_TLD" '.backend
    | {apiVersion: $api, kind: $kind,
       metadata: {name: .name, namespace: "agentgateway-system", labels: {"lab.solo.io/xaa-endpoint": "true"}},
       spec: {static: {host: .host, port: .port},
              policies: {tls: ({sni: .host} + if (.host | endswith(".\($tld)")) then {caCertificateRefs: [{name: "lab-ca-bundle"}]} else {} end)}}}' \
    | K apply -f - >/dev/null || die "XAA: the backend for $1"
  echo "$ep"
}

# xaa_voucher_env <name>: the IdP leg of one voucher (xaa/voucher.yaml):
# S&V's broker, or an IdP in XAA_VOUCHER with S&V's client and key there.
# Sets XAA_V and XAA_IDP_*, and XAA_V_ENDPOINT (its token endpoint's backend,
# if it has one)
xaa_voucher_env() {
  local n=$1 un iss cid xcid alg aud d idp
  export XAA_V=$n XAA_IDP_HOST XAA_IDP_PATH XAA_IDP_REF XAA_IDP_ISSUER XAA_IDP_AUDIENCE XAA_IDP_JWKS \
    XAA_IDP_CLIENT_AUTH XAA_IDP_SCOPES XAA_IDP_SCOPE_LIST XAA_RESOURCES_LINE XAA_IDJAG_MAX_LIFETIME_S
  XAA_V_ENDPOINT=
  if [ "$n" = broker ]; then
    # S&V's broker vouches, as kagent
    XAA_IDP_HOST=keycloak.sv-identity XAA_IDP_PATH=/realms/sterling-vance/protocol/openid-connect/token
    XAA_IDP_REF='{kind: Service, name: keycloak, namespace: sv-identity, port: 80}'
    XAA_IDP_ISSUER="https://idp.$SV_DOMAIN/realms/sterling-vance" XAA_IDP_AUDIENCE=kagent
    XAA_IDP_JWKS="{backendRef: $XAA_IDP_REF, jwksPath: /realms/sterling-vance/protocol/openid-connect/certs, cacheDuration: 5m}"
    XAA_IDP_CLIENT_AUTH='{clientId: kagent, method: ClientSecretBasic, secretRef: {name: kagent-client, key: clientSecret}}'
    XAA_IDP_SCOPES='[xaa-ledgerline, research:read]' XAA_IDP_SCOPE_LIST='["xaa-ledgerline", "research:read"]'
    XAA_RESOURCES_LINE='# resource: none (the broker binds the ID-JAG to Ledgerline by audience)'
    XAA_IDJAG_MAX_LIFETIME_S=$MCP_TOKEN_LIFETIME_S   # the broker's, which S&V sets
    return
  fi
  # an IdP that vouches for its own sign-ins: S&V's client there, with S&V's key
  un=$(echo "$n" | tr '[:lower:]' '[:upper:]')
  case " $(idp_names) " in *" $n "*) ;; *) die "XAA_VOUCHER: $n isn't in ENTERPRISE_IDP ($ENTERPRISE_IDP)" ;; esac
  iss=$(_idp_var "$n" ISSUER) cid=$(_idp_var "$n" CLIENT_ID)
  [ -n "$iss" ] && [ -n "$cid" ] || die "XAA_VOUCHER: $n needs its issuer and S&V's client there (.env)"
  # S&V's client for ID-JAGs there: its sign-in client, or one of its own
  xcid=$(idp_setting "$n" XAA_CLIENT_ID "$cid") alg=$(idp_setting "$n" XAA_CLIENT_ALG PS256)
  [ "$xcid" != "$cid" ] || [ "$(idp_client_auth "$n")" = private_key_jwt ] \
    || die "XAA_VOUCHER: S&V asks $n for ID-JAGs with its key (private_key_jwt), not a client secret: drop the secret, or set its own client for ID-JAGs (${un}_XAA_CLIENT_ID)"
  case "$alg" in PS256|RS256) ;; *) die "XAA_VOUCHER: ${un}_XAA_CLIENT_ALG is PS256 or RS256, not $alg" ;; esac
  d=$(idp_discover "$iss")
  [ "$(echo "$d" | jq -r .issuer)" = "$iss" ] || die "XAA_VOUCHER: the issuer $n's discovery states is $(echo "$d" | jq -r .issuer)"
  case "$(idp_setting "$n" XAA_ASSERTION_AUDIENCE issuer)" in
    issuer) aud=$iss ;;
    token_endpoint) aud=$(echo "$d" | jq -r .token_endpoint) ;;
    *) die "XAA_VOUCHER: ${un}_XAA_ASSERTION_AUDIENCE is issuer or token_endpoint" ;;
  esac
  idp=$(xaa_endpoint "$(echo "$d" | jq -r .token_endpoint)")
  XAA_V_ENDPOINT=$(echo "$idp" | jq -r .backend.name)
  XAA_IDP_HOST=$(echo "$idp" | jq -r .host) XAA_IDP_PATH=$(echo "$idp" | jq -r .path) XAA_IDP_REF=$(echo "$idp" | jq -c .ref)
  XAA_IDP_JWKS="{url: \"$(echo "$d" | jq -r .jwks_uri)\", cacheDuration: 5m}"
  XAA_IDP_ISSUER=$iss XAA_IDP_AUDIENCE=$cid
  XAA_IDP_CLIENT_AUTH="{clientId: \"$xcid\", method: PrivateKeyJwt, privateKeyJwt: {alg: $alg, kid: $(sv_upstream_client_jwks | jq -r '.keys[0].kid'), assertionAudience: \"$aud\", signingKeyRef: {name: xaa-idp-client-key, key: signingKey}}}"
  XAA_IDP_SCOPES='[research:read]' XAA_IDP_SCOPE_LIST='["research:read"]'
  XAA_RESOURCES_LINE="resources: [$XAA_RESOURCE]   # Ledgerline's MCP server (RFC 8707)"
  XAA_IDJAG_MAX_LIFETIME_S=300   # the IdP sets its own; ID-JAGs are short-lived (minutes)
}

# xaa_gateway_apply: ai-gateway's Cross App Access (xaa/): how it reaches
# Ledgerline's token endpoint (its Keycloak's Service, or a static backend for
# an AS outside the lab), and who vouches, per session (XAA_VOUCHER): the IdP
# that signed the session in when it vouches for its own sign-ins, else
# S&V's broker. One backend and IdP leg per voucher (voucher.yaml); the
# caller's route names the voucher and ai-gateway's own route picks its
# backend (ledgerline.yaml).
xaa_gateway_apply() {
  local dir=$1 ep keep n vouchers rules="" providers="" lifetime="0" scopes="" kind
  ep=$(xaa_endpoint "$LEDGERLINE_AS_TOKEN_URL")
  keep=" $(echo "$ep" | jq -r .backend.name) "
  export XAA_AS_REF XAA_AS_HOST XAA_AS_PATH XAA_RESOURCE="https://mcp.$LEDGERLINE_DOMAIN/mcp" XAA_AS_CLIENT_AUTH
  XAA_AS_REF=$(echo "$ep" | jq -c .ref) XAA_AS_HOST=$(echo "$ep" | jq -r .host) XAA_AS_PATH=$(echo "$ep" | jq -r .path)
  # S&V at Ledgerline's AS: its key, or a client secret where the AS takes no keys
  if [ -n "$LEDGERLINE_AS_CLIENT_SECRET" ]; then
    XAA_AS_CLIENT_AUTH="{clientId: \"$SV_CLIENT_AT_LEDGERLINE\", method: ClientSecretBasic, secretRef: {name: xaa-as-client-secret, key: clientSecret}}"
  else
    XAA_AS_CLIENT_AUTH="{clientId: \"$SV_CLIENT_AT_LEDGERLINE\", method: PrivateKeyJwt, privateKeyJwt: {alg: RS256, kid: $SV_XAA_CLIENT_KID, assertionAudience: \"$LEDGERLINE_AS_ISSUER\", signingKeyRef: {name: xaa-client-key, key: signingKey}}}"
  fi
  if [ -n "$XAA_VOUCHER_IDPS" ]; then
    K create secret generic xaa-idp-client-key -n agentgateway-system --from-file=signingKey="$LAB_STATE/keys/sv-broker-client.key" \
      --dry-run=client -o yaml | K apply -f - >/dev/null
  fi
  # the IdPs that vouch, then the broker for every other session
  vouchers="$(echo "$XAA_VOUCHER_IDPS" | tr ',' ' ') broker"
  for n in $vouchers; do
    xaa_voucher_env "$n"
    [ -z "$XAA_V_ENDPOINT" ] || keep="$keep$XAA_V_ENDPOINT "
    apply_tmpl "$dir/xaa/voucher.yaml" || die "XAA: the backend and IdP leg for $n"
    rules="$rules{matches: [{path: {type: PathPrefix, value: /xaa-vouched/ledgerline}$([ "$n" = broker ] || echo ", headers: [{name: x-xaa-voucher, value: $n}]")}], backendRefs: [{group: $AGW_BACKEND_GROUP, kind: $AGW_BACKEND_KIND, name: xaa-ledgerline-$n}]}, "
    providers="$providers{issuer: \"$XAA_IDP_ISSUER\", audiences: [\"$LEDGERLINE_AS_ISSUER\"], validation: {requiredClaims: [aud, exp, sub]}, jwks: {remote: $XAA_IDP_JWKS}}, "
    lifetime="(jwt.iss == \"$XAA_IDP_ISSUER\" ? $XAA_IDJAG_MAX_LIFETIME_S : $lifetime)"
    scopes="$scopes$(echo "$XAA_IDP_SCOPE_LIST" | jq -r '.[]') "
  done
  export XAA_VOUCHED_RULES="[${rules%, }]" XAA_AS_PROVIDERS="[${providers%, }]" XAA_IDJAG_LIFETIME_CEL="$lifetime" \
    XAA_SCOPE_LIST; XAA_SCOPE_LIST=$(echo "$scopes" | tr ' ' '\n' | { grep -v '^$' || true; } | sort -u | jq -R . | jq -sc .)
  apply_tmpl "$dir/xaa/ledgerline.yaml" || die "XAA: the routes and their checks"
  # vouchers no longer named, and earlier labs' single backend and IdP leg
  for kind in "$AGW_BACKEND_KIND" httproute "$AGW_POLICY_KIND"; do
    for n in $(K get "$kind" -n agentgateway-system -l lab.solo.io/xaa-voucher -o jsonpath='{range .items[*]}{.metadata.labels.lab\.solo\.io/xaa-voucher}{"\n"}{end}' | sort -u); do
      case " $vouchers " in *" $n "*) ;; *) K delete "$kind" -n agentgateway-system -l "lab.solo.io/xaa-voucher=$n" >/dev/null ;; esac
    done
  done
  K delete "$AGW_BACKEND_KIND" xaa-ledgerline -n agentgateway-system --ignore-not-found >/dev/null
  K delete httproute,"$AGW_POLICY_KIND" xaa-idp -n agentgateway-system --ignore-not-found >/dev/null
  # earlier labs: a lane that listed Ledgerline's tools without a user
  K delete httproute xaa-ledgerline-discovery -n agentgateway-system --ignore-not-found >/dev/null
  K delete "$AGW_POLICY_KIND" xaa-ledgerline-discovery -n agentgateway-system --ignore-not-found >/dev/null
  K delete "$AGW_BACKEND_KIND" xaa-ledgerline-catalog -n agentgateway-system --ignore-not-found >/dev/null
  # endpoints no longer used
  for n in $(K get "$AGW_BACKEND_KIND" -n agentgateway-system -l lab.solo.io/xaa-endpoint -o name); do
    case "$keep" in *" ${n##*/} "*) ;; *) K delete -n agentgateway-system "$n" >/dev/null ;; esac
  done
  [ -n "$XAA_VOUCHER_IDPS" ] || K delete secret xaa-idp-client-key -n agentgateway-system --ignore-not-found >/dev/null
}

# jwks_of <cert>: the public half of a lab key, as a JWKS with its RFC 7638 kid
jwks_of() {
  openssl x509 -in "$1" -noout -modulus | cut -d= -f2 | python3 -c '
import base64, hashlib, json, sys
n = base64.urlsafe_b64encode(bytes.fromhex(sys.stdin.read().strip())).rstrip(b"=").decode()
jwk = {"e": "AQAB", "kty": "RSA", "n": n}
kid = base64.urlsafe_b64encode(hashlib.sha256(json.dumps(jwk, separators=(",", ":"), sort_keys=True).encode()).digest()).rstrip(b"=").decode()
print(json.dumps({"keys": [{**jwk, "kid": kid, "use": "sig", "alg": "RS256"}]}, indent=2))'
}
# kc_jwks <key> <alg>: a lab key (.lab/keys, made if missing) as Keycloak
# publishes it in a realm's JWKS: kid is the SHA-256 of its public key info
kc_jwks() {
  local kid
  realm_signing_key "$1"
  kid=$(openssl x509 -in "$LAB_STATE/keys/$1.crt" -pubkey -noout | openssl pkey -pubin -outform DER \
    | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d '=')
  jwks_of "$LAB_STATE/keys/$1.crt" | jq --arg kid "$kid" --arg alg "$2" '.keys[0] |= (.kid = $kid | .alg = $alg)'
}
# sv_upstream_client_jwks: S&V's client at an upstream IdP: the broker's key
# (PS256, as S&V's Keycloak publishes it)
sv_upstream_client_jwks() { kc_jwks sv-broker-client PS256; }
# sv_upstream_client_es256_jwks: the broker's ES256 key, for an upstream that
# takes no PS256 client assertions (NAME_CLIENT_ALG=ES256: Okta); kid as
# Keycloak makes it (SHA-256 of the public key info)
sv_upstream_client_es256_jwks() {
  ec_signing_key sv-broker-client-es256
  openssl pkey -pubin -in "$LAB_STATE/keys/sv-broker-client-es256.pub" -outform DER | python3 -c '
import base64, hashlib, json, sys
der = sys.stdin.buffer.read()
pt = der[-65:]                       # uncompressed point: 04 || x || y
b = lambda x: base64.urlsafe_b64encode(x).rstrip(b"=").decode()
kid = b(hashlib.sha256(der).digest())
print(json.dumps({"keys": [{"kty": "EC", "crv": "P-256", "x": b(pt[1:33]), "y": b(pt[33:]), "kid": kid, "use": "sig", "alg": "ES256"}]}, indent=2))'
}

# broker_realm <realm.json>: S&V's broker. The ID-JAGs it issues name, where
# Ledgerline's AS expects them, the tenant there (aud_tenant) and Ledgerline's
# MCP server by its URL (resource, RFC 8707): the AS's token is for that server
broker_realm() {
  local res=""
  case "${LEDGERLINE_AS_AUDIENCE:-}" in https://*) res=$LEDGERLINE_AS_AUDIENCE ;; esac
  jq --arg t "${LEDGERLINE_AS_TENANT:-}" --arg r "$res" '
    def claim($n; $v): {name: "\($n) at Ledgerline", protocol: "openid-connect", protocolMapper: "oidc-hardcoded-claim-mapper",
      config: {"claim.name": $n, "claim.value": $v, "jsonType.label": "String", "access.token.claim": "true",
        "id.token.claim": "false", "userinfo.token.claim": "false", "introspection.token.claim": "false"}};
    (.clientScopes[] | select(.name == "xaa-ledgerline") | .protocolMappers) +=
      ([if $t != "" then claim("aud_tenant"; $t) else empty end] + [if $r != "" then claim("resource"; $r) else empty end])' "$1"
}

# workforce_realm <realm.json>: S&V's workforce IdP, with S&V's client keys
workforce_realm() {
  jq --arg jwks "$(sv_upstream_client_jwks | jq -c .)" \
    '(.clients[] | select(.clientId == "sterling-vance-broker") | .attributes["jwks.string"]) = $jwks' "$1"
}

# contingency_realm <realm.json>: S&V's contingency IdP, with the broker's key
contingency_realm() {
  jq --arg jwks "$(sv_upstream_client_jwks | jq -c .)" \
    '(.clients[] | select(.clientId == "sterling-vance-broker") | .attributes["jwks.string"]) = $jwks' "$1"
}

# xaa_client_jwks: S&V's client key at Ledgerline's AS
xaa_client_jwks() { realm_signing_key sv-xaa-client; jwks_of "$LAB_STATE/keys/sv-xaa-client.crt"; }

# ledgerline_realm <realm.json>: Ledgerline's realm, trusting S&V's broker for
# sign-in and for ID-JAGs, for S&V's domain only, and naming S&V's client
# there SV_CLIENT_AT_LEDGERLINE; its token for that client lives no longer
# than the ID-JAG it was given (MCP_TOKEN_LIFETIME)
ledgerline_realm() {
  jq --arg domain "$SV_DOMAIN" --arg cid "$SV_CLIENT_AT_LEDGERLINE" --arg life "$MCP_TOKEN_LIFETIME_S" '
    (.identityProviders[] | select(.alias == "sterling-vance") | .config.claimFilterValue) = (".*@" + ($domain | gsub("\\."; "\\.")))
    | (.clients[] | select(.clientId == "sterling-vance-kagent") | .attributes."access.token.lifespan") = $life
    | (.clients[] | select(.clientId == "sterling-vance-kagent") | .clientId) = $cid' "$1"
}

# ledgerline_research: filters ledgerline/research.yaml for an AS outside the
# lab: the MCP server and its gateway accept tokens from it, for the audience
# it names Ledgerline's server by (LEDGERLINE_NAME_AUDIENCE); and from the
# other one, when LEDGERLINE_ALSO_ISSUER names one
ledgerline_research() {
  local f='.'
  if ras_external; then
    f='
    (select(.kind == "MCPServer") | .spec.deployment.env) |= (
      .RESEARCH_ISSUER = strenv(LEDGERLINE_AS_ISSUER) | .RESEARCH_JWKS_URL = strenv(LEDGERLINE_AS_JWKS_URI)
      | .RESEARCH_AUDIENCE = strenv(LEDGERLINE_AS_AUDIENCE))
    | (select(.metadata.name == "research-callers") | .spec.traffic.jwtAuthentication.providers[0]) |= (
      .issuer = strenv(LEDGERLINE_AS_ISSUER) | .audiences = [strenv(LEDGERLINE_AS_AUDIENCE)]
      | .jwks.remote = {"url": strenv(LEDGERLINE_AS_JWKS_URI), "cacheDuration": "5m"})'
  fi
  if [ -n "$LEDGERLINE_ALSO_ISSUER" ]; then
    f="$f"'
    | (select(.kind == "MCPServer") | .spec.deployment.env) |= (
      .RESEARCH_ALSO_ISSUER = strenv(LEDGERLINE_ALSO_ISSUER) | .RESEARCH_ALSO_JWKS_URL = strenv(LEDGERLINE_ALSO_JWKS_URI)
      | .RESEARCH_ALSO_AUDIENCE = strenv(LEDGERLINE_ALSO_AUDIENCE) | .RESEARCH_ALSO_CLIENTS = strenv(LEDGERLINE_ALSO_CLIENTS))
    | (select(.metadata.name == "research-callers") | .spec.traffic.jwtAuthentication.providers) += [{
      "issuer": strenv(LEDGERLINE_ALSO_ISSUER), "audiences": [strenv(LEDGERLINE_ALSO_AUDIENCE)],
      "jwks": {"remote": {"url": strenv(LEDGERLINE_ALSO_JWKS_URI), "cacheDuration": "5m"}}}]'
  fi
  # the policy server asked before each tool call (LEDGERLINE_TOOL_CHECK): a
  # request-phase guardrail, ahead of the rules above, that fails closed. It is
  # sent the tool's name and arguments, the verified token's claims, and only
  # the request headers named (LEDGERLINE_TOOL_CHECK_HEADERS): without that
  # list it would get them all, the caller's token among them. The token
  # itself goes to it only when asked for (LEDGERLINE_TOOL_CHECK_TOKEN=on).
  if [ -n "$LEDGERLINE_TOOL_CHECK" ]; then
    # with LEDGERLINE_TRACE, the gateway's name for the call as well
    local headers md; headers=$(jq -nc 'reduce $ARGS.positional[] as $h ([]; if index($h) then . else . + [$h] end)' --args $LEDGERLINE_TOOL_CHECK_HEADERS \
      ${LEDGERLINE_TRACE:+audit-execution-authority audit-trace-id})
    [ "$headers" != '[]' ] || die "LEDGERLINE_TOOL_CHECK_HEADERS: at least one header (traceparent)"
    case "$LEDGERLINE_TOOL_CHECK_TOKEN" in on|off) ;; *) die "LEDGERLINE_TOOL_CHECK_TOKEN: on or off" ;; esac
    md=$(jq -nc --arg t "$LEDGERLINE_TOOL_CHECK_TOKEN" '{claims: "jwt"}
      + (if $t == "on" then {token: "request.headers[\"authorization\"].split(\" \")[1]"} else {} end)')
    f="$f"'
    | (select(.metadata.name == "research-tools") | .spec.backend.mcp.guardrails) = {"processors": [{
      "remote": {"backendRef": '"$LEDGERLINE_TOOL_CHECK_REF"',
                 "failureMode": "FailClosed", "metadata": '"$md"', "allowedRequestHeaders": '"$headers"'},
      "methods": {"tools/call": "Request"}}]}'
  fi
  # evidence of each tool call carried out (LEDGERLINE_TRACE): the gateway
  # loads the trace-producer plugin from its image, and the route runs it
  # after the caller's token is verified. The signing key and the client's
  # secret reach the plugin as the gateway's environment, from a Secret.
  # With LEDGERLINE_TRACE_DECISION_PRODUCER, the record names the policy
  # server's decision as its parent: that producer (a CEL string) and the
  # decision's record ID.
  if [ -n "$LEDGERLINE_TRACE" ]; then
    local cfg; cfg=$(jq -nc --arg p "$LEDGERLINE_TRACE_PRODUCER" --arg e "$LEDGERLINE_TRACE_POINT" \
      --arg w "$LEDGERLINE_TRACE_WORKLOAD" --arg u "$LEDGERLINE_TRACE" --arg t "$LEDGERLINE_TRACE_TOKEN_URL" \
      --arg c "$LEDGERLINE_TRACE_CLIENT_ID" --arg dp "$LEDGERLINE_TRACE_DECISION_PRODUCER" \
      --arg dr "$LEDGERLINE_TRACE_DECISION_RECORD" '{
        producerId: $p, enforcementPointId: $e, signingKey: {env: "TRACE_SIGNING_KEY"}, workloadId: $w,
        collector: {url: $u, tokenUrl: $t, clientId: $c, clientSecret: {env: "TRACE_CLIENT_SECRET"}}}
        + (if $dp != "" then {authorizedBy: {producerId: ($dp | tojson), recordId: $dr}} else {} end)')
    f="$f"'
    | (select(.metadata.name == "research-callers") | .spec.traffic.entPlugin) = {
      "name": "trace-producer", "order": "Late", "config": '"$cfg"'}
    | (select(.metadata.name == "mcp-gateway" and (.kind | test("Parameters$"))) | .spec) |= (
      .plugins = [{"name": "trace-producer", "image": strenv(LEDGERLINE_TRACE_PLUGIN)}]
      | .env = [
        {"name": "TRACE_SIGNING_KEY", "valueFrom": {"secretKeyRef": {"name": "trace-producer", "key": "signingKey"}}},
        {"name": "TRACE_CLIENT_SECRET", "valueFrom": {"secretKeyRef": {"name": "trace-producer", "key": "clientSecret"}}}])'
  fi
  # the gateway from another image than the chart's (LEDGERLINE_GATEWAY_IMAGE):
  # on its own Deployment only. The parameters' image would also name the
  # images of the extensions every gateway of the class shares
  if [ -n "$LEDGERLINE_GATEWAY_IMAGE" ]; then
    [[ $LEDGERLINE_GATEWAY_IMAGE =~ ^(.+)/([^/:]+):([^/:]+)$ ]] || die "LEDGERLINE_GATEWAY_IMAGE: <registry>/<repository>:<tag>"
    f="$f"'
    | (select(.metadata.name == "mcp-gateway" and (.kind | test("Parameters$"))) | .spec.deployment.spec.template.spec.containers) = [
      {"name": "agentgateway", "image": "'"$LEDGERLINE_GATEWAY_IMAGE"'"}]'
  fi
  if [ "$f" = . ]; then cat; else yq "$f"; fi
}

# ledgerline_egress_hosts: internet hosts Ledgerline's own services reach: its
# AS's keys when that AS is outside the lab (the MCP server verifies its
# tokens). The lab's own hosts are reached through the edge.
ledgerline_egress_hosts() {
  { if ras_external; then echo "$LEDGERLINE_AS_JWKS_URI"; fi
    if [ -n "$LEDGERLINE_ALSO_JWKS_URI" ]; then echo "$LEDGERLINE_ALSO_JWKS_URI"; fi
  } | sed -E 's#^https://([^/:]+).*#\1#' | sort -u
}

# ledgerline_egress: one ServiceEntry per host, bound to Ledgerline's egress
# waypoint (ledgerline/egress.yaml); stale ones removed
ledgerline_egress() {
  local h hosts; hosts=$(ledgerline_egress_hosts)
  for h in $hosts; do
    K apply -f - >/dev/null <<YAML
apiVersion: networking.istio.io/v1
kind: ServiceEntry
metadata:
  name: $(echo "$h" | tr '.' '-')
  namespace: ledgerline-egress
  labels: {istio.io/use-waypoint: egress-waypoint, lab.solo.io/egress: ledgerline}
spec:
  hosts: [$h]
  exportTo: [., ledgerline, ledgerline-identity, agentgateway-system]
  location: MESH_EXTERNAL
  resolution: DNS
  ports: [{name: tls, number: 443, protocol: TLS}]
YAML
  done
  K get serviceentry -n ledgerline-egress -l lab.solo.io/egress=ledgerline -o json \
    | jq -r --arg keep " $(echo $hosts) " '.items[] | select(.spec.hosts[0] as $h | $keep | contains(" " + $h + " ") | not) | .metadata.name' \
    | while read -r se; do K delete serviceentry "$se" -n ledgerline-egress >/dev/null; done
}

# prefer_tier <tier>: make <tier> S&V's active IdP: the tiers ahead of it in
# the chain are drained (their links kept) and it returns once the
# IdentityContinuity reports <tier> active (IDC_SWITCH_TIMEOUT seconds, 90).
# restore_tiers undoes exactly that, and runs when the calling script exits
# however it exits, so the chain is never left drained. Scripted sign-ins go
# through S&V's own IdP.
_IDP_DRAINED="" _IDP_BEFORE=""
prefer_tier() {
  local cur patch gen t=${IDC_SWITCH_TIMEOUT:-90} s
  cur=$(K get idc sterling-vance -n sv-identity -o json) || die "no IdentityContinuity sterling-vance (make layer-47)"
  echo "$cur" | jq -e --arg t "$1" '.spec.tiers | any(.name == $t)' >/dev/null || die "$1 is not in S&V's chain (ENTERPRISE_IDP)"
  # the tiers ahead of <tier> not drained already: these are the ones put back
  _IDP_DRAINED=$(echo "$cur" | jq -r --arg t "$1" '([.spec.tiers[].name] | index($t)) as $i
    | [.spec.tiers[:$i][] | select(.drain != true) | .name] | join(" ")')
  _IDP_BEFORE=$(echo "$cur" | jq -r '.status.active // empty')
  gen=$(echo "$cur" | jq -r '.metadata.generation')
  if [ -n "$_IDP_DRAINED" ]; then
    on_exit restore_tiers
    patch=$(echo "$cur" | jq -c --arg d " $_IDP_DRAINED " '[.spec.tiers | to_entries[] | select(.value.name as $n | $d | contains(" \($n) "))
      | {op: "test", path: "/spec/tiers/\(.key)/name", value: .value.name}, {op: "add", path: "/spec/tiers/\(.key)/drain", value: true}]')
    gen=$(K patch idc sterling-vance -n sv-identity --type json -p "$patch" -o jsonpath='{.metadata.generation}') \
      || die "draining $_IDP_DRAINED failed"
  fi
  s=$(date +%s)
  until idc_settled "$gen" "$1"; do
    [ $(( $(date +%s) - s )) -lt "$t" ] \
      || die "S&V did not switch to $1 in ${t}s: $(K get idc sterling-vance -n sv-identity -o json | jq -r --arg t "$1" '.status.tiers[]? | select(.name == $t) | "\(.reason // "") \(.message // "")"')"
    sleep 1
  done
  [ -z "$_IDP_DRAINED" ] || step "S&V's active IdP: $1 for these checks ($_IDP_DRAINED drained until restored)"
}
# idc_settled <generation> <idp>: the controller has acted on that spec
# generation (a status read before then may predate a drain or a restore)
# and <idp> is active.
idc_settled() {
  K get idc sterling-vance -n sv-identity -o json \
    | jq -e --argjson g "$1" --arg t "$2" '(.status.observedGeneration // 0) >= $g and .status.active == $t' >/dev/null
}
# restore_tiers [wait]: put back the tiers prefer_tier drained, by name (the
# rest of the spec, changed meanwhile or not, is left alone). With wait, until
# S&V's active IdP is the one from before (a warning if it isn't in time).
restore_tiers() {
  local cur patch gen s t=${IDC_SWITCH_TIMEOUT:-90}
  [ -n "$_IDP_DRAINED" ] || return 0
  # the API server may be briefly unavailable (a restart, a lost lease):
  # keep trying for a minute rather than leave the chain drained
  s=$(date +%s)
  until cur=$(K get idc sterling-vance -n sv-identity -o json 2>/dev/null) \
    && patch=$(echo "$cur" | jq -c --arg d " $_IDP_DRAINED " '[.spec.tiers | to_entries[] | select((.value.name as $n | $d | contains(" \($n) ")) and .value.drain == true)
         | {op: "test", path: "/spec/tiers/\(.key)/name", value: .value.name}, {op: "remove", path: "/spec/tiers/\(.key)/drain"}]') \
    && gen=$(echo "$cur" | jq -r '.metadata.generation') \
    && { [ "$patch" = "[]" ] || gen=$(K patch idc sterling-vance -n sv-identity --type json -p "$patch" -o jsonpath='{.metadata.generation}' 2>/dev/null); }; do
    [ $(( $(date +%s) - s )) -lt 60 ] || { warn "could not put back $_IDP_DRAINED: kubectl -n sv-identity edit idc sterling-vance, remove their drain"; return 1; }
    sleep 2
  done
  _IDP_DRAINED=""
  [ "${1:-}" = wait ] && [ -n "$_IDP_BEFORE" ] || return 0
  s=$(date +%s)
  until idc_settled "$gen" "$_IDP_BEFORE"; do
    [ $(( $(date +%s) - s )) -lt "$t" ] || { warn "S&V's active IdP is not back on $_IDP_BEFORE after ${t}s"; return 0; }
    sleep 1
  done
}

# a malformed ENTERPRISE_IDP stops whatever sources this, before it changes anything
idp_names >/dev/null
