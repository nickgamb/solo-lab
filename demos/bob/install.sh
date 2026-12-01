#!/usr/bin/env bash
# Story 1 (Bob): Bob's agent, his workspace (kmcp) behind S&V's front door
# (the ai-gateway, which mints the workspace its own tokens), and Ledgerline
# Research via Cross App Access (ID-JAG). Needs the platform (make platform). Idempotent.
. "$(dirname "$0")/../../scripts/lib.sh"
D="$(cd "$(dirname "$0")" && pwd)"
need_cluster
# Ledgerline's authorization server (RESOURCE_AS), which redeems the ID-JAGs
# S&V's broker vouches with: scripts/idp.sh
. "$LAB_ROOT/scripts/idp.sh"
ras_env; xaa_env; tool_check_env; trace_env

step "Images (local registry)"
# tagged by a hash of their source (lab_build)
BOB_WORKSPACE_IMAGE=$(lab_build sv/bob-workspace "$D/mcp/bob-workspace"); export BOB_WORKSPACE_IMAGE
LEDGERLINE_RESEARCH_IMAGE=$(lab_build ledgerline/research-mcp "$D/ledgerline/mcp"); export LEDGERLINE_RESEARCH_IMAGE
IDTOKEN_EXCHANGE_IMAGE=$(lab_build lab/idtoken-exchange "$LAB_ROOT/apps/idtoken-exchange"); export IDTOKEN_EXCHANGE_IMAGE
MCP_GUARD_IMAGE=$(lab_build lab/mcp-guard "$LAB_ROOT/apps/mcp-guard"); export MCP_GUARD_IMAGE
RELATIONSHIP_GUARD_IMAGE=$(lab_build lab/relationship-guard "$LAB_ROOT/apps/relationship-guard"); export RELATIONSHIP_GUARD_IMAGE
ok "$BOB_WORKSPACE_IMAGE  $LEDGERLINE_RESEARCH_IMAGE"
ok "$IDTOKEN_EXCHANGE_IMAGE"
ok "$MCP_GUARD_IMAGE  $RELATIONSHIP_GUARD_IMAGE"
TOOLBOX_IMAGE=$(lab_build lab/toolbox "$LAB_ROOT/tools/toolbox")
ok "$TOOLBOX_IMAGE   (probe pods for the checks)"

step "Ledgerline Research (its own IdP, MCP server, Istio waypoint)"
# S&V registered its public key with Ledgerline (private_key_jwt); Ledgerline
# signs in to S&V's broker with its own key (its SSO client there)
realm_signing_key ledgerline-sso-client
secret_apply ledgerline-identity kc-secrets \
  KC_BOOTSTRAP_ADMIN_USERNAME=admin KC_BOOTSTRAP_ADMIN_PASSWORD="$(lab_secret LL_KC_ADMIN_PASSWORD)" \
  SV_XAA_CLIENT_CERT="$SV_XAA_CLIENT_CERT" SV_XAA_CLIENT_KID="$SV_XAA_CLIENT_KID" \
  LL_SSO_CLIENT_KEY="$(pem_body "$LAB_STATE/keys/ledgerline-sso-client.key")" \
  LL_SSO_CLIENT_CERT="$(pem_body "$LAB_STATE/keys/ledgerline-sso-client.crt")"
# its Keycloak trusts S&V's broker, for S&V's domain only
mkdir -p "$LAB_STATE/realm"
ledgerline_realm "$D/ledgerline/realm-ledgerline.json" >"$LAB_STATE/realm/realm-ledgerline.json"
deploy_keycloak ledgerline-identity "$LEDGERLINE_DOMAIN" https-ledgerline "$LAB_STATE/realm/realm-ledgerline.json" identity-assertion-jwt
# the policy server Ledgerline's gateway asks before each tool call
# (LEDGERLINE_TOOL_CHECK): the lab's own (example, apps/embargo-guard), or one
# outside the lab
if [ "$LEDGERLINE_TOOL_CHECK" = example ]; then
  EMBARGO_GUARD_IMAGE=$(lab_build ledgerline/embargo-guard "$LAB_ROOT/apps/embargo-guard"); export EMBARGO_GUARD_IMAGE
  apply_tmpl "$D/ledgerline/embargo-guard.yaml"
  rollout ledgerline deploy/embargo-guard
else
  K delete deploy,svc,pdb,sa,httproute embargo-guard -n ledgerline --ignore-not-found >/dev/null 2>&1
  K delete "$AGW_POLICY_KIND" embargo-guard-timeout embargo-guard-route -n ledgerline --ignore-not-found >/dev/null 2>&1
fi
if [[ $LEDGERLINE_TOOL_CHECK == https://* ]]; then apply_tmpl "$D/ledgerline/tool-check.yaml"
else K delete "$AGW_POLICY_KIND","$AGW_BACKEND_KIND",networkpolicy tool-check -n ledgerline --ignore-not-found >/dev/null 2>&1; fi
# evidence of each tool call carried out (LEDGERLINE_TRACE): the gateway's
# signing key and its client secret at the collector, and its way out to both
if [ -n "$LEDGERLINE_TRACE" ]; then
  secret_apply ledgerline trace-producer clientSecret="$LEDGERLINE_TRACE_CLIENT_SECRET" \
    signingKey="$(cat "$LAB_STATE/keys/ledgerline-trace-producer.key")"
  apply_tmpl "$D/ledgerline/trace.yaml"
else
  K delete networkpolicy trace-collector -n ledgerline --ignore-not-found >/dev/null 2>&1
fi
render "$D/ledgerline/research.yaml" | ledgerline_research | K apply -f - >/dev/null
if [ -n "$LEDGERLINE_TRACE" ]; then rollout ledgerline deploy/mcp-gateway
else K delete secret trace-producer -n ledgerline --ignore-not-found >/dev/null 2>&1; fi
apply_tmpl "$D/ledgerline/identity.yaml" "$D/ledgerline/egress.yaml"
deny_internet ledgerline ledgerline-identity
ledgerline_egress
K delete networkpolicy research-to-as -n ledgerline --ignore-not-found >/dev/null   # earlier labs
# earlier labs: an Istio waypoint in front of Ledgerline's MCP server
K delete gateway waypoint -n ledgerline --ignore-not-found >/dev/null
K delete requestauthentication ledgerline-tokens -n ledgerline --ignore-not-found >/dev/null
K delete authorizationpolicy research-access pods-only-from-waypoint -n ledgerline --ignore-not-found >/dev/null
ok "https://mcp.$LEDGERLINE_DOMAIN  authorization server: ${RESOURCE_AS} ($LEDGERLINE_AS_ISSUER)"
[ -z "$LEDGERLINE_TRACE" ] || ok "Ledgerline's gateway signs evidence of each tool call as $LEDGERLINE_TRACE_PRODUCER, for ${LEDGERLINE_TRACE#https://}; its key: $LEDGERLINE_TRACE_JWK"
[ -z "$LEDGERLINE_TOOL_CHECK" ] || ok "Ledgerline's gateway asks $LEDGERLINE_TOOL_CHECK_HOST:$LEDGERLINE_TOOL_CHECK_PORT before each tool call (${LEDGERLINE_TOOL_CHECK_TIMEOUT} to answer, else refused)"

# Ledgerline onboards S&V's people (link_ledgerline_bob, scripts/lib.sh)
link_ledgerline_bob

step "Sterling & Vance: workspace, front door, agent, Cross App Access"
# S&V's key for Ledgerline, kept with its egress gateway
xaa_secrets
K delete secret ledgerline-client -n agentgateway-system --ignore-not-found >/dev/null   # earlier labs: a shared secret
MCP_EXCHANGE_WORKSPACE=$(mcp_exchange bob-workspace); export MCP_EXCHANGE_WORKSPACE
# the front door's authorization server for AI clients (scripts/idp.sh)
MCP_CLIENT_AUTH_BOB_WORKSPACE=$(mcp_client_auth bob-workspace) MCP_CLIENT_AUTH_LEDGERLINE=$(mcp_client_auth ledgerline)
export MCP_CLIENT_AUTH_BOB_WORKSPACE MCP_CLIENT_AUTH_LEDGERLINE
# the relationship guard's key to S&V's OpenFGA (layer 48)
secret_apply agentgateway-system openfga-guard token="$(lab_secret SV_OPENFGA_KEY)"
apply_tmpl "$D"/manifests/*.yaml
# earlier labs: the tools sat behind a waypoint of their own in sv-mcp
K label namespace sv-mcp istio.io/use-waypoint- >/dev/null 2>&1 || true
K delete authorizationpolicy pods-only-from-waypoint -n sv-mcp --ignore-not-found >/dev/null
K delete "$AGW_POLICY_KIND" -n sv-mcp --ignore-not-found >/dev/null \
  bob-workspace-caller bob-workspace-tools bob-workspace-discovery bob-workspace-discovery-tools \
  mcp-guard-timeout mcp-guard-route access-log
K delete httproute bob-workspace bob-workspace-discovery mcp-guard -n sv-mcp --ignore-not-found >/dev/null
K delete "$AGW_BACKEND_KIND" bob-workspace bob-workspace-discovery -n sv-mcp --ignore-not-found >/dev/null
K delete gateway mcp-waypoint -n sv-mcp --ignore-not-found >/dev/null
K delete "$AGW_PARAMS_KIND" mcp-waypoint -n sv-mcp --ignore-not-found >/dev/null
K delete deploy,service,serviceaccount mcp-guard -n sv-mcp --ignore-not-found >/dev/null
# Cross App Access on ai-gateway: S&V's broker vouches for Bob
xaa_gateway_apply "$D/manifests"
# the front door's MCP resources, registered with agentgateway's OAuth issuer
# (Enterprise): AI clients sign in through it (manifests/issuer/)
mcp_issuer_resources "$D/manifests" bob-workspace ledgerline
# earlier labs: the token requests went through xaa-relay
K delete deploy,service,serviceaccount -n agentgateway-system xaa-relay --ignore-not-found >/dev/null
K delete authorizationpolicy xaa-relay-callers -n agentgateway-system --ignore-not-found >/dev/null
K delete networkpolicy no-internet-xaa-relay -n agentgateway-system --ignore-not-found >/dev/null
# earlier labs: an upstream IdP vouched for its own sessions (a backend, legs
# and a client credential per IdP)
K delete "$AGW_BACKEND_KIND,httproute,$AGW_POLICY_KIND" -n agentgateway-system -l lab.solo.io/xaa-idp --ignore-not-found >/dev/null
K delete "$AGW_POLICY_KIND" xaa-vouching-idp -n agentgateway-system --ignore-not-found >/dev/null
K delete secret -n agentgateway-system -l lab.solo.io/xaa-op --ignore-not-found >/dev/null
K delete secret egress-client-key op-gluu op-keycloak -n agentgateway-system --ignore-not-found >/dev/null
K delete role,rolebinding idtoken-exchange-continuity -n sv-identity --ignore-not-found >/dev/null
# Bob's agent is a SandboxAgent; an Agent of the same name (older labs) must go first.
K delete agent bob-assistant -n sv-agents --ignore-not-found --wait >/dev/null
# with story 2 installed, its overlay (story 1's agent and one more tool):
# re-running this install never takes that tool away
if K get remotemcpserver alice-vault-via-u4a -n sv-agents >/dev/null 2>&1; then
  apply_kustomize "$LAB_ROOT/demos/bob-to-alice/agent"
else
  apply_kustomize "$D/agent"
fi
K delete secret llm-via-gateway -n sv-agents --ignore-not-found >/dev/null   # earlier labs: a placeholder model key
rollout sv-mcp deploy/bob-workspace
rollout agentgateway-system deploy/mcp-guard deploy/relationship-guard deploy/idtoken-exchange
wait_for "bob-assistant Ready" 60 5 K wait sandboxagent/bob-assistant -n sv-agents --for=condition=Ready --timeout=2s
apply_kustomize "$D/desk"
for a in meeting-prep market-brief compliance-check; do
  wait_for "$a Ready" 60 5 K wait "sandboxagent/$a" -n sv-agents --for=condition=Ready --timeout=2s
done
ok "advisor desk (sv-agents/sa/advisor-desk): meeting-prep, market-brief, compliance-check"
ok "sign in at https://kagent.$SV_DOMAIN as bob / $(password_hint bob) (and make totp at S&V's own Keycloak), chat with sv-agents/bob-assistant"
