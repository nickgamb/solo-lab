# shellcheck shell=bash
# Shared helpers. Source from any script:  . "$(dirname "$0")/../scripts/lib.sh"
set -euo pipefail

LAB_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAB_STATE="$LAB_ROOT/.lab"          # gitignored: generated files, caches
mkdir -p "$LAB_STATE/cache"

# --- config layering ---------------------------------------------------------
# Highest first:
# 1. the caller's environment (the shell, `make llm LLM_PROVIDER=anthropic`)
# 2. .env               secrets + personal overrides (gitignored)
# 3. config/lab.env     lab shape
# 4. config/oss.env     OSS pins
# 5. config/enterprise.env  ENT_* pins, promoted per product whose
#                       <PRODUCT>_EDITION=enterprise
# .env and the caller are applied before the config files (lab.env derives
# names from them) and again after (so they override the pins too).
_lab_caller=$(export -p | grep -v -E '^declare -x (SHELLOPTS|BASHOPTS)=' || true)
set -a
[ -f "$LAB_ROOT/.env" ] && . "$LAB_ROOT/.env"
eval "$_lab_caller"
. "$LAB_ROOT/config/lab.env"
. "$LAB_ROOT/config/oss.env"
. "$LAB_ROOT/config/enterprise.env"
[ -f "$LAB_ROOT/.env" ] && . "$LAB_ROOT/.env"
eval "$_lab_caller"
set +a
unset _lab_caller

# Promote ENT_<P>_<X> over <P>_<X> for each product running enterprise.
for _p in ISTIO KGATEWAY AGW KAGENT AGENTREGISTRY; do
  _ed="${_p}_EDITION"
  if [ "${!_ed}" = enterprise ]; then
    while IFS='=' read -r _k _; do
      export "${_k#ENT_}=${!_k}"
    done < <(env | grep -E "^ENT_${_p}_" || true)
  fi
done
unset _p _ed _k

# What the lab's own HTTPS checks trust: the lab CA and the host's public
# roots, so they verify the edge whichever issues its certificates
# (LAB_CERT_ISSUER: the lab CA, or Let's Encrypt for public names).
LAB_TRUST="$LAB_STATE/trust.pem"
{
  [ -f "$LAB_CA_DIR/ca.crt" ] && cat "$LAB_CA_DIR/ca.crt"
  for _f in /etc/ssl/cert.pem /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt; do
    [ -f "$_f" ] && { cat "$_f"; break; }
  done
} > "$LAB_TRUST.tmp" 2>/dev/null && mv "$LAB_TRUST.tmp" "$LAB_TRUST"
unset _f
export LAB_TRUST

# Per-product license keys fall back to one shared key. Solo trial keys are
# often product-scoped (kagent-enterprise rejects an agentgateway key), so
# set the specific one when you have it.
export SOLO_ISTIO_LICENSE_KEY="${SOLO_ISTIO_LICENSE_KEY:-${SOLO_LICENSE_KEY:-}}"
export SOLO_KGATEWAY_LICENSE_KEY="${SOLO_KGATEWAY_LICENSE_KEY:-${SOLO_LICENSE_KEY:-}}"
export SOLO_AGW_LICENSE_KEY="${SOLO_AGW_LICENSE_KEY:-${SOLO_LICENSE_KEY:-}}"
export SOLO_KAGENT_LICENSE_KEY="${SOLO_KAGENT_LICENSE_KEY:-${SOLO_LICENSE_KEY:-}}"
export SOLO_AGENTREGISTRY_LICENSE_KEY="${SOLO_AGENTREGISTRY_LICENSE_KEY:-${SOLO_LICENSE_KEY:-}}"

export KCTX="kind-$LAB_NAME"

# IdPs vouching for their own sign-ins in Cross App Access (XAA_VOUCHER):
# agentgateway's control plane fetches their keys, through S&V's egress like
# every other caller of an upstream
if [ -n "${XAA_VOUCHER_IDPS:-}" ]; then
  XAA_EGRESS_EXPORT=", exportTo: [agentgateway-system]"
  XAA_EGRESS_CALLER="- cluster.local/ns/agentgateway-system/sa/$AGW_RELEASE   # agentgateway's control plane: the vouchers' keys (XAA_VOUCHER)"
else
  XAA_EGRESS_EXPORT="" XAA_EGRESS_CALLER="# no gateway: the broker vouches for everyone (XAA_VOUCHER)"
fi
export XAA_EGRESS_EXPORT XAA_EGRESS_CALLER

# Docker Desktop's credsStore can wedge helm's OCI pulls for minutes. Every
# chart we pull is public,
# so give helm an empty docker config. LAB_USE_DOCKER_CREDS=1 opts out.
# Scoped to helm only: the docker CLI needs the real config for its context.
HELM_DOCKER_CONFIG="$LAB_STATE/docker-anon"
mkdir -p "$HELM_DOCKER_CONFIG"; [ -f "$HELM_DOCKER_CONFIG/config.json" ] || echo '{}' > "$HELM_DOCKER_CONFIG/config.json"

# --- output ------------------------------------------------------------------
# Namespaced so scripts sourcing lib.sh can't clobber them.
if [ -t 1 ]; then _LB=$'\e[1m'; _LG=$'\e[32m'; _LY=$'\e[33m'; _LR=$'\e[31m'; _LC=$'\e[36m'; _LN=$'\e[0m'
else _LB='' _LG='' _LY='' _LR='' _LC='' _LN=''; fi
step() { printf '\n%s==> %s%s\n' "$_LB$_LC" "$*" "$_LN"; }
ok()   { printf '%s  ✓ %s%s\n' "$_LG" "$*" "$_LN"; }
warn() { printf '%s  ! %s%s\n' "$_LY" "$*" "$_LN" >&2; }
die()  { printf '%s  ✗ %s%s\n' "$_LR" "$*" "$_LN" >&2; exit 1; }

# --- host portability (macOS, Linux, WSL) ----------------------------------
# sha256 / sha1: coreutils where present, else shasum (macOS). Same output.
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
# shellcheck disable=SC2120  # callers pipe into it
sha1()   { if command -v sha1sum >/dev/null; then sha1sum "$@"; else shasum "$@"; fi; }
new_uuid() { python3 -c 'import uuid; print(uuid.uuid4())'; }
# docker_desktop: Docker Desktop (macOS, Windows/WSL, or Linux), whose engine
# runs in a VM, as opposed to Docker Engine on this host.
docker_desktop() { docker info --format '{{.OperatingSystem}}' 2>/dev/null | grep -q 'Docker Desktop'; }
# docker_engine: desktop | orbstack | colima | engine (Docker Engine on this
# Linux host) | unknown. On macOS every engine runs in a Linux VM.
docker_engine() {
  local os name; os=$(docker info --format '{{.OperatingSystem}}' 2>/dev/null || true)
  name=$(docker info --format '{{.Name}}' 2>/dev/null || true)
  case "$os" in
    *"Docker Desktop"*) echo desktop ;;
    *OrbStack*) echo orbstack ;;
    *) if [ "$name" = colima ] || [ "$(docker context show 2>/dev/null || true)" = colima ]; then echo colima
       elif [ "$(uname -s)" = Linux ]; then echo engine
       else echo unknown; fi ;;
  esac
}
# docker_vm: the engine runs in a VM (its kernel settings are the VM's, and the
# host is host.docker.internal), not on this host
docker_vm() { case "$(docker_engine)" in desktop|orbstack|colima) return 0 ;; esac; return 1; }

# --- kube / helm ------------------------------------------------------------
K() { kubectl --context "$KCTX" "$@"; }
H() {
  if [ "${LAB_USE_DOCKER_CREDS:-0}" = 1 ]; then helm --kube-context "$KCTX" "$@"
  else DOCKER_CONFIG="$HELM_DOCKER_CONFIG" helm --kube-context "$KCTX" "$@"; fi
}

# helm_unstick <release> <namespace>: a release left pending by an
# interrupted helm (another operation is in progress, it says, forever): a
# first install is uninstalled, an upgrade or rollback rolled back.
helm_unstick() {
  local st; st=$(H status "$1" -n "$2" -o json 2>/dev/null | jq -r '.info.status // empty' || true)
  case "$st" in
    pending-install)
      warn "helm $1 is stuck in pending-install: uninstalling it to install again"
      H uninstall "$1" -n "$2" --wait >>"$LAB_STATE/helm-$1.log" 2>&1 || die "helm uninstall $1 failed (log: .lab/helm-$1.log)" ;;
    pending-upgrade|pending-rollback)
      warn "helm $1 is stuck in $st: rolling back to its last release"
      H rollback "$1" -n "$2" --wait >>"$LAB_STATE/helm-$1.log" 2>&1 || die "helm rollback $1 failed (log: .lab/helm-$1.log)" ;;
  esac
}

# helm_up <release> <chart> <version> <namespace> [helm args...]
# upgrade --install with --wait; retries once (OCI registries flake).
helm_up() {
  local rel=$1 chart=$2 ver=$3 ns=$4; shift 4
  local args=(upgrade --install "$rel" "$chart" --namespace "$ns" --create-namespace --wait --timeout "${HELM_TIMEOUT:-10m}")
  [ -n "$ver" ] && args+=(--version "$ver")
  : >"$LAB_STATE/helm-$rel.log"
  helm_unstick "$rel" "$ns"
  if ! H "${args[@]}" "$@" >>"$LAB_STATE/helm-$rel.log" 2>&1; then
    warn "helm $rel failed once, retrying (log: .lab/helm-$rel.log)"
    sleep 5
    helm_unstick "$rel" "$ns"
    H "${args[@]}" "$@" >>"$LAB_STATE/helm-$rel.log" 2>&1 || { tail -20 "$LAB_STATE/helm-$rel.log" >&2; die "helm $rel failed"; }
  fi
  ok "$rel ${ver:-} ($ns)"
}

# ensure_ns <name> [ambient]  — namespaces we create are labelled into the
# mesh up front; ones helm makes with --create-namespace are not.
ensure_ns() {
  K create namespace "$1" --dry-run=client -o yaml | K apply -f - >/dev/null
  [ "${2:-}" = ambient ] && K label namespace "$1" istio.io/dataplane-mode=ambient --overwrite >/dev/null
  return 0
}

# render <file>: substitute only ${UPPER_CASE} vars that appear in the file,
# so CEL, shell and $foo in manifests pass through untouched.
render() {
  local vars; vars=$(grep -oE '\$\{[A-Z][A-Z0-9_]*\}' "$1" | sort -u | tr '\n' ' ' || true)
  envsubst "$vars" < "$1"
}
apply_tmpl() { local f; for f in "$@"; do render "$f" | K apply -f - >/dev/null; done; }
# apply_kustomize <dir>: a kustomization, with the lab registry port and image
# tags filled in (kustomize itself doesn't substitute variables)
apply_kustomize() { K kustomize "$1" | envsubst '${LAB_REGISTRY_PORT} ${SUBSTRATE_LAB_TAG} ${KAGENT_LAB_TAG}' | K apply -f - >/dev/null; }

rollout() {  # rollout <ns> <kind/name>...
  local ns=$1; shift; local r
  for r in "$@"; do K rollout status "$r" -n "$ns" --timeout="${ROLLOUT_TIMEOUT:-300s}" >/dev/null; done
}

# wait_for <description> <tries> <sleep> <command...>
wait_for() {
  local what=$1 tries=$2 pause=$3; shift 3; local i
  for ((i = 1; i <= tries; i++)); do "$@" >/dev/null 2>&1 && return 0; sleep "$pause"; done
  die "timed out waiting for $what"
}

# Values layering: sets global VALS=(-f a.yaml -f b.yaml ...) from
#   <dir>/<name>.yaml and <dir>/<name>-<edition>.yaml, each rendered through
#   envsubst into .lab/values/. (bash 3.2: no mapfile, no namerefs.)
# Rendered values can hold secrets (license keys, passwords): owner-only files.
values_for() {  # values_for <dir> <name> <edition>
  local dir=$1 name=$2 ed=$3 f out um
  VALS=()
  um=$(umask); umask 077
  mkdir -p "$LAB_STATE/values"; chmod 700 "$LAB_STATE/values"
  for f in "$dir/$name.yaml" "$dir/$name-$ed.yaml"; do
    [ -f "$f" ] || continue
    out="$LAB_STATE/values/$(basename "$dir")-$(basename "$f")"
    rm -f "$out"   # a file from before keeps its mode when overwritten
    render "$f" > "$out" || { umask "$um"; die "rendering $f failed"; }
    VALS+=(-f "$out")
  done
  umask "$um"
}

# in_registry <repo:tag>: is the image in the lab registry?
in_registry() {
  curl -sfI -o /dev/null "http://localhost:$LAB_REGISTRY_PORT/v2/${1%:*}/manifests/${1##*:}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
}

# src_files <dir>: the files `docker build <dir>` sends, NUL-separated, sorted,
# relative to <dir>: what git tracks or would track (never what it ignores),
# less <dir>/.dockerignore's patterns. Outside a git checkout, every file.
src_files() {
  ( cd "$1" && if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      git ls-files -z --cached --others --exclude-standard -- .
    else find . -type f -print0; fi ) | python3 -c '
import os, re, sys
ctx = sys.argv[1]
def rx(p):  # a .dockerignore pattern: path.Match per segment, ** any depth
    out, i = "", 0
    while i < len(p):
        c = p[i]
        if p.startswith("**", i):
            i += 2
            if p.startswith("/", i): i += 1; out += "(?:.*/)?"
            else: out += ".*"
            continue
        if c == "*": out += "[^/]*"
        elif c == "?": out += "[^/]"
        elif c == "[":
            j = p.find("]", i)
            if j < 0: out += re.escape(c)
            else: out += "[" + p[i + 1:j].replace("\\", "\\\\") + "]"; i = j
        elif c == "\\" and i + 1 < len(p): i += 1; out += re.escape(p[i])
        else: out += re.escape(c)
        i += 1
    return re.compile("^" + out + "(?:/.*)?$")   # a match on a directory takes its contents
rules = []
try:
    for line in open(os.path.join(ctx, ".dockerignore")):
        line = line.strip()
        if not line or line.startswith("#"): continue
        neg = line.startswith("!")
        pat = os.path.normpath(line[1:] if neg else line).lstrip("/")
        rules.append((neg, rx(pat)))
except FileNotFoundError:
    pass
keep = set()
for f in sys.stdin.buffer.read().split(b"\0"):
    if not f: continue
    p = os.path.normpath(f.decode("utf-8", "surrogateescape"))
    if not os.path.isfile(os.path.join(ctx, p)) or os.path.basename(p) == ".DS_Store": continue
    out = False
    for neg, r in rules:
        if r.match(p): out = not neg
    if not out: keep.add(p)
sys.stdout.buffer.write(b"".join(k.encode("utf-8", "surrogateescape") + b"\0" for k in sorted(keep)))
' "$1"
}

# src_hash <dir> [file...]: 12 hex chars over a build context's files (names
# and contents, as src_files lists them) and any files outside it (a
# Dockerfile kept elsewhere). The tag of an image built from <dir>.
src_hash() {
  local d=$1 f; shift
  { src_files "$d" | (cd "$d" && xargs -0 openssl dgst -sha1)
    for f in "$@"; do cat "$f"; done; } | sha1 | cut -c1-12
}

# lab_build <repo> <context> [dockerfile]: an image tagged by a hash of its
# build context (and Dockerfile), built and pushed to the lab registry unless
# it's already there. Prints the image. A changed source is a new tag, so a
# rollout; an unchanged one is never rebuilt.
lab_build() {
  local df=${3:-$2/Dockerfile} tag img
  tag=$(src_hash "$2" "$df") || die "hashing $2 failed"
  img="localhost:$LAB_REGISTRY_PORT/$1:$tag"
  if ! in_registry "$1:$tag"; then
    docker build -q -t "$img" -f "$df" "$2" >/dev/null && docker push -q "$img" >/dev/null || die "building $img failed"
  fi
  echo "$img"
}

# lab_image <repo:tag> <build.sh>: build a patched image (tools/*) into the lab
# registry unless it's already there. The registry outlives clusters. A
# failed build fails the caller.
lab_image() {
  in_registry "$1" && return 0
  step "Building $1 ($2)"
  bash "$LAB_ROOT/$2" || die "$2 failed: $1 is not in the lab registry"
  in_registry "$1" || die "$2 finished without pushing $1"
}

# agentshield_on: layer 92 installs Agentshield (AGENTSHIELD, default on)
agentshield_on() { [ "${AGENTSHIELD:-on}" != off ]; }

# agentshield_image: Agentshield at AGENTSHIELD_COMMIT with the lab's patches
# (tools/agentshield), tagged by both, so a changed patch is a new image
agentshield_image() {
  echo "lab/agentshield:${AGENTSHIELD_COMMIT:0:12}-lab.$(src_hash "$LAB_ROOT/tools/agentshield")"
}

# agentshield_src: that source, fetched and patched once into .lab/cache: the
# image's build context and the Helm chart. Prints the directory.
agentshield_src() {
  local d t
  d="$LAB_STATE/cache/agentshield-${AGENTSHIELD_COMMIT:0:12}-$(src_hash "$LAB_ROOT/tools/agentshield")"
  if [ ! -d "$d" ]; then
    t="$d.tmp"; rm -rf "$t"; mkdir -p "$t"
    { git -C "$t" init -q && git -C "$t" fetch -q --depth 1 https://github.com/agentshield-dev/agentshield "$AGENTSHIELD_COMMIT" \
        && git -C "$t" -c advice.detachedHead=false checkout -q FETCH_HEAD; } || { rm -rf "$t"; die "fetching Agentshield $AGENTSHIELD_COMMIT failed"; }
    [ "$(git -C "$t" rev-parse HEAD)" = "$AGENTSHIELD_COMMIT" ] || { rm -rf "$t"; die "Agentshield checkout is not $AGENTSHIELD_COMMIT"; }
    git -C "$t" -c user.name=lab -c user.email=lab@solo.lab am -q "$LAB_ROOT"/tools/agentshield/patches/*.patch \
      || { rm -rf "$t"; die "the Agentshield patches (tools/agentshield/patches) don't apply"; }
    mv "$t" "$d"
  fi
  echo "$d"
}

# kc_idjag_image: S&V's patched Keycloak (tools/keycloak-idjag), tagged by its
# version and a hash of its sources, so a changed patch is a new image
kc_idjag_image() {
  echo "lab/keycloak-idjag:${KEYCLOAK_VERSION}-pr49998-$(src_hash "$LAB_ROOT/tools/keycloak-idjag")"
}

# build_src <name>: an empty scratch directory for a tools/*/build.sh checkout,
# <name> under LAB_BUILD_SRC (default .lab/cache). Prints it. Anything not
# under .lab is refused: it is removed first.
build_src() {
  local parent=${LAB_BUILD_SRC:-$LAB_STATE/cache} d state
  d=$(python3 -c 'import os, sys; print(os.path.realpath(os.path.join(sys.argv[1], sys.argv[2])))' "$parent" "$1")
  state=$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$LAB_STATE")
  case "$d" in "$state"/?*) ;; *) die "LAB_BUILD_SRC=$parent: $d is not under $LAB_STATE, refusing to remove it" ;; esac
  rm -rf "$d"; mkdir -p "$d"
  echo "$d"
}

# fetch <url> <file> [check...]: download atomically. curl fails on an HTTP
# error; <check> (a command, given the downloaded file as its last argument)
# must pass before the file takes <file>'s place. A partial or bad download
# never lands.
fetch() {
  local url=$1 dst=$2 tmp; shift 2
  tmp=$(mktemp "$dst.XXXXXX")
  if ! curl -fsSL --retry 3 --connect-timeout 15 -o "$tmp" "$url"; then rm -f "$tmp"; die "download failed: $url"; fi
  [ -s "$tmp" ] || { rm -f "$tmp"; die "empty download: $url"; }
  if [ $# -gt 0 ] && ! "$@" "$tmp"; then rm -f "$tmp"; die "download did not verify: $url"; fi
  mv -f "$tmp" "$dst"
}

# deny_internet <ns>...: the namespace's pods reach the cluster and nothing
# else. Open: pods, Services, the addresses Istio gives external ServiceEntries
# (so a call to an upstream IdP still leaves through S&V's egress gateway), and
# the API server. Everything else, the internet included, is dropped. The ways
# out of the lab are the gateways built for it (ai-gateway, the egress waypoint),
# whose namespaces are not passed here.
deny_internet() {
  local ns
  for ns in "$@"; do _no_internet "$ns" no-internet '{}'; done
}
# deny_internet_pods <ns> <app>...: the same, for the pods labelled app=<app>
# only, in a namespace whose other pods do reach the internet (a gateway)
deny_internet_pods() {
  local ns=$1 app; shift
  for app in "$@"; do _no_internet "$ns" "no-internet-$app" "{matchLabels: {app: $app}}"; done
}
# refresh_no_internet: render every no-internet policy in the cluster again,
# keeping each one's pod selector (a cluster set up before the API server was
# reached on the kind network's subnet, or after the nodes' addresses changed)
refresh_no_internet() {
  local ns name sel
  K get networkpolicy -A -o json | jq -r '.items[] | select(.metadata.name | test("^no-internet(-|$)"))
    | [.metadata.namespace, .metadata.name, (.spec.podSelector | tojson)] | @tsv' |
  while IFS=$'\t' read -r ns name sel; do _no_internet "$ns" "$name" "$sel"; echo "$ns/$name"; done
}
# nodes_settled: every node Ready
nodes_settled() {
  [ "$(K get nodes -o json 2>/dev/null | jq '[.items[] | select(any(.status.conditions[]; .type == "Ready" and .status == "True") | not)] | length')" = 0 ]
}
# settle_nodes: heal's other steps look at pods, so it starts once the nodes
# are back: every node Ready, with the pod network and kube-proxy running on
# each (right after the nodes restart the API server answers while containers
# are still coming back)
settle_nodes() {
  local d
  wait_for "every node Ready" 60 5 nodes_settled
  for d in kindnet kube-proxy; do
    K get daemonset -n kube-system "$d" >/dev/null 2>&1 || continue
    rollout kube-system "daemonset/$d" || die "kube-system/$d is not running on every node"
  done
}
# in_range <address> <range>: an IPv4 address inside a CIDR range
_ip_num() { local a b c d; IFS=. read -r a b c d <<<"$1"; echo $(( (a << 24) | (b << 16) | (c << 8) | d )); }
in_range() {
  local bits=${2#*/} mask
  mask=$(( (0xffffffff << (32 - bits)) & 0xffffffff ))
  [ $(( $(_ip_num "$1") & mask )) -eq $(( $(_ip_num "${2%/*}") & mask )) ]
}
# kindnet_range <node>: the pod range kindnet hands out on a node now
kindnet_range() {
  docker exec "$1" cat /etc/cni/net.d/10-kindnet.conflist 2>/dev/null \
    | jq -r '[.plugins[] | (.ipam.ranges // [])[][] | .subnet] | first // empty' 2>/dev/null
}
_kindnet_has() { [ "$(kindnet_range "$1")" = "$2" ]; }
# repair_pod_ranges: Docker hands the node containers their addresses again
# when it restarts them. kindnet finds its node by the address its pod had
# before, so on a node that came back on another node's address it hands out
# that node's pod range, and pods there get addresses nothing routes to (the
# mesh's node agents can't reach istiod, pods stay Unknown). Where a node's
# range is not the one the cluster gave it: kindnet restarts and reads the
# nodes again, the node's leftover route to its own range goes, and the pods
# holding an address outside it get a new sandbox from the kubelet.
repair_pod_ranges() {
  local n want all off="" id ip moved=0
  K get daemonset -n kube-system kindnet >/dev/null 2>&1 || return 0
  for n in $(K get nodes -o jsonpath='{.items[*].metadata.name}'); do
    want=$(K get node "$n" -o jsonpath='{.spec.podCIDR}')
    _kindnet_has "$n" "$want" || { [ -z "$(kindnet_range "$n")" ] && continue; off="$off $n"; }
  done
  [ -n "$off" ] || return 0
  all=$(K -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' | awk '/podSubnet/{print $2}')
  K rollout restart daemonset/kindnet -n kube-system >/dev/null && rollout kube-system daemonset/kindnet || die "kindnet did not restart"
  for n in $(K get nodes -o jsonpath='{.items[*].metadata.name}'); do
    want=$(K get node "$n" -o jsonpath='{.spec.podCIDR}')
    wait_for "kindnet handing out $want on $n" 30 3 _kindnet_has "$n" "$want"
    docker exec "$n" sh -c "ip route show exact $want | grep -q ' via ' && ip route del $want; true"
    while read -r id ip; do
      [ -n "$ip" ] && [ "${ip#*:}" = "$ip" ] || continue
      in_range "$ip" "$all" && ! in_range "$ip" "$want" || continue
      docker exec "$n" crictl stopp "$id" >/dev/null 2>&1 && moved=$((moved + 1))
    done < <(docker exec "$n" sh -c 'for id in $(crictl pods -q --state ready); do
        echo "$id $(crictl inspectp --output go-template --template "{{.status.network.ip}}" "$id" 2>/dev/null)"; done')
  done
  ok "pod ranges repaired on$off: $moved pods given an address in their node's range"
}
# reenroll_mesh: after the nodes restart, istio-cni can fail to add a pod to
# ztunnel while the pod's loopback is still coming up ("got ack error ...
# AddrNotAvailable"); the pod then has no HBONE listener and every STRICT
# peer resets it. The CNI agent doesn't retry: once ztunnel is back on every
# node the agents that came back with their node restart (their containers
# restarted in place), and they add every pod again.
reenroll_mesh() {
  local p again=""
  K get daemonset -n istio-system istio-cni-node >/dev/null 2>&1 || return 0
  [ "$(K get pods -n istio-system -l k8s-app=istio-cni-node -o json | jq '[.items[] | select(any(.status.containerStatuses[]?; .restartCount > 0))] | length')" = 0 ] || again=1
  for p in $(K get pods -n istio-system -l k8s-app=istio-cni-node -o name); do
    [ -z "$again" ] || break
    K logs -n istio-system "$p" 2>/dev/null | grep -q 'add-workload: got ack error' && again=1
  done
  [ -n "$again" ] || return 0
  rollout istio-system daemonset/ztunnel || die "ztunnel is not running on every node"
  K rollout restart daemonset/istio-cni-node -n istio-system >/dev/null
  rollout istio-system daemonset/istio-cni-node || die "istio-cni did not restart"
  ok "istio-cni restarted: every pod added to ztunnel again"
}
# valkey_settled: every member sees the cluster ok with no member failing, and
# every replica follows its master
valkey_settled() {
  local i
  for i in $(seq 0 $(( $(K get statefulset -n ate-system valkey-cluster -o jsonpath='{.spec.replicas}') - 1 ))); do
    K exec -n ate-system "valkey-cluster-$i" -- valkey-cli cluster info 2>/dev/null | grep -q '^cluster_state:ok' || return 1
    ! K exec -n ate-system "valkey-cluster-$i" -- valkey-cli cluster nodes 2>/dev/null | grep -q 'fail' || return 1
    ! K exec -n ate-system "valkey-cluster-$i" -- valkey-cli info replication 2>/dev/null | grep -q '^master_link_status:down' || return 1
  done
}
# valkey_running: every member's container is up and has an address
valkey_running() {
  [ "$(K get pods -n ate-system -l "$(K get statefulset -n ate-system valkey-cluster -o json | jq -r '.spec.selector.matchLabels | to_entries | map(.key + "=" + .value) | join(",")')" -o json \
    | jq --argjson want "$(K get statefulset -n ate-system valkey-cluster -o jsonpath='{.spec.replicas}')" \
      '[.items[] | select((.status.podIP // "") != "" and (.metadata.deletionTimestamp == null) and any(.status.containerStatuses[]?; .name == "valkey" and .state.running != null))] | length == $want')" = true ]
}
# rejoin_valkey: Agent Substrate's valkey cluster keeps its peers' pod
# addresses; pods that come back with new ones leave it in cluster_state:fail,
# or leave a replica following its master's old address (it then serves what
# it held before the restart). Introduce every member at its address now
# (slots and data stay).
rejoin_valkey() {
  local i ip ips=""
  K get statefulset -n ate-system valkey-cluster >/dev/null 2>&1 || return 0
  wait_for "valkey's pods running" 60 5 valkey_running
  valkey_settled && return 0
  for i in $(seq 0 $(( $(K get statefulset -n ate-system valkey-cluster -o jsonpath='{.spec.replicas}') - 1 ))); do
    ips="$ips $(K get pod -n ate-system "valkey-cluster-$i" -o jsonpath='{.status.podIP}')"
  done
  for i in $(seq 0 $(( $(echo $ips | wc -w) - 1 ))); do
    for ip in $ips; do K exec -n ate-system "valkey-cluster-$i" -- valkey-cli cluster meet "$ip" 6379 >/dev/null; done
  done
  wait_for "valkey's members settled" 30 3 valkey_settled
}
# restore_broker_groups: S&V's broker starts from its realm file, without the
# profile's groups (the directory sync creates them). The IdPs' group mappers
# map nothing until they exist, and tokens carry no groups.
restore_broker_groups() {
  local g
  K get identitycontinuity sterling-vance -n sv-identity >/dev/null 2>&1 || return 0
  rollout sv-identity deployment/keycloak || die "S&V's broker is not running"
  for g in $(K get identitycontinuity sterling-vance -n sv-identity -o json | jq -r '.spec.profile.groups[]?'); do
    kc_admin sv-identity SV_KC_ADMIN_PASSWORD sterling-vance POST /groups -H content-type:application/json \
      --data "$(jq -nc --arg n "$g" '{name: $n}')" -o /dev/null -w '%{http_code}' | grep -qE '^(201|409)$' \
      || die "group $g at S&V's broker"
  done
}
# link_ledgerline_bob: Ledgerline onboards S&V's people: its Bob is S&V's Bob,
# by the broker account the directory sync made for him from S&V's primary
# IdP (the subject of the ID-JAGs S&V's broker vouches with). Ledgerline's
# Keycloak keeps only its realm file across a restart, so heal links him again.
link_ledgerline_bob() {
  local bid lid code
  K get deploy keycloak -n ledgerline-identity >/dev/null 2>&1 || return 0
  rollout ledgerline-identity deployment/keycloak || die "Ledgerline's Keycloak is not running"
  bid=$(kc_admin sv-identity SV_KC_ADMIN_PASSWORD sterling-vance GET "/users?exact=true&briefRepresentation=true&email=bob%40$SV_MAIL_DOMAIN" | jq -r '.[0].id // empty')
  lid=$(kc_admin ledgerline-identity LL_KC_ADMIN_PASSWORD ledgerline GET "/users?exact=true&briefRepresentation=true&email=bob%40$SV_MAIL_DOMAIN" | jq -r '.[0].id // empty')
  if [ -n "$bid" ] && [ -n "$lid" ]; then
    kc_admin ledgerline-identity LL_KC_ADMIN_PASSWORD ledgerline DELETE "/users/$lid/federated-identity/sterling-vance" -o /dev/null
    code=$(kc_admin ledgerline-identity LL_KC_ADMIN_PASSWORD ledgerline POST "/users/$lid/federated-identity/sterling-vance" \
      -H 'content-type: application/json' -o /dev/null -w '%{http_code}' \
      --data "$(jq -nc --arg u "$bid" --arg n "bob@$SV_MAIL_DOMAIN" '{identityProvider: "sterling-vance", userId: $u, userName: $n}')")
    [ "$code" = 204 ] || die "linking Ledgerline's Bob to S&V's broker account: HTTP $code"
    ok "Ledgerline's Bob linked to S&V's broker account for bob@$SV_MAIL_DOMAIN"
  else
    warn "no S&V broker account for bob@$SV_MAIL_DOMAIN yet (the directory sync makes it from S&V's primary IdP): Ledgerline can't link him"
  fi
}
# restart_workers: Substrate's worker pods register their address once, when
# they start. A pod whose containers came back in place (the nodes restarted)
# has a new address under its old registration, and actors routed to it hang:
# its Deployment rolls, and the new pods register again.
restart_workers() {
  local d
  for d in $(K get pods -A -l ate.dev/worker-pool -o json | jq -r '.items[]
      | select(any(.status.containerStatuses[]?; .restartCount > 0))
      | .metadata as $m | $m.namespace + "/" + ($m.ownerReferences[0].name | sub("-" + $m.labels["pod-template-hash"] + "$"; ""))' 2>/dev/null | sort -u); do
    K rollout restart -n "${d%/*}" deployment "${d#*/}" >/dev/null && K rollout status -n "${d%/*}" deployment "${d#*/}" --timeout=180s >/dev/null \
      && ok "worker pool ${d#*/} registered again"
  done
}
# forget_gone_workers: Substrate keeps one registration for each worker pod
# (worker:<namespace>:<pool>:<pod> in its valkey) and drops it when the pod is
# deleted. A pod deleted while the nodes were restarting stays registered, and
# an actor placed on it fails ("worker pod not found"): the registrations of
# pods that are gone are removed, and the API server reads them again.
workers_leaving() { K get pods -A -l ate.dev/worker-pool -o json | jq -e 'any(.items[]; .metadata.deletionTimestamp != null)' >/dev/null; }
forget_gone_workers() {
  local live i key ns pod gone=0 n
  K get statefulset -n ate-system valkey-cluster >/dev/null 2>&1 || return 0
  # a pool just restarted still has its old pods shutting down: they are
  # listed until they end, and a registration left behind gets new chats
  # that never start. Wait for them to go; one still shutting down after
  # that is not counted as live either.
  for ((n = 0; n < 36; n++)); do workers_leaving || break; sleep 5; done
  live=$(K get pods -A -l ate.dev/worker-pool -o json | jq -r '.items[] | select(.metadata.deletionTimestamp == null) | .metadata.namespace + ":" + .metadata.name') || return 1
  for i in $(seq 0 $(( $(K get statefulset -n ate-system valkey-cluster -o jsonpath='{.spec.replicas}') - 1 ))); do
    for key in $(K exec -n ate-system "valkey-cluster-$i" -- valkey-cli --scan --pattern 'worker:*' 2>/dev/null); do
      IFS=: read -r _ ns _ pod <<<"$key"
      grep -qxF "$ns:$pod" <<<"$live" && continue
      # -c: a replica sends the delete to the key's master; 1 = it was there
      [ "$(K exec -n ate-system "valkey-cluster-$i" -- valkey-cli -c del "$key" 2>/dev/null)" = 1 ] && gone=$((gone + 1))
    done
  done
  [ "$gone" -gt 0 ] || return 0
  K rollout restart -n ate-system deployment/ate-api-server-deployment >/dev/null && rollout ate-system deployment/ate-api-server-deployment
  ok "$gone worker registrations of pods that are gone removed"
}
# wake_postgres: a CloudNativePG replica that restarted with its primary can
# wait for a position in the log the primary has not reached (nothing has
# written since), and never accepts connections. The primary of a cluster with
# an instance missing writes one record and checkpoints: the replica passes
# that position and comes up.
_postgres_ready() { K get clusters.postgresql.cnpg.io -n "$1" "$2" -o json | jq -e '(.status.readyInstances // 0) >= (.spec.instances // 1)'; }
wake_postgres() {
  local c ns name primary wrote
  K get crd clusters.postgresql.cnpg.io >/dev/null 2>&1 || return 0
  for c in $(K get clusters.postgresql.cnpg.io -A -o json | jq -r '.items[]
      | select((.status.readyInstances // 0) < (.spec.instances // 1))
      | .metadata.namespace + "/" + .metadata.name + "/" + (.status.currentPrimary // "")'); do
    IFS=/ read -r ns name primary <<<"$c"
    [ -n "$primary" ] || { warn "postgres $ns/$name has no primary yet"; continue; }
    wrote=""
    for _ in $(seq 1 36); do
      _postgres_ready "$ns" "$name" >/dev/null 2>&1 && break
      [ -n "$wrote" ] || ! K exec -n "$ns" "$primary" -c postgres -- psql -qAt \
        -c "select pg_logical_emit_message(true, 'lab', 'heal')" -c checkpoint >/dev/null 2>&1 || wrote=1
      sleep 5
    done
    if _postgres_ready "$ns" "$name" >/dev/null 2>&1; then ok "postgres $ns/$name: every instance ready again"
    else warn "postgres $ns/$name still has an instance missing (kubectl get pods -n $ns)"; fi
  done
}
# restart_stuck: a pod that crashed while what it needs was still coming back
# waits out a growing back-off (five minutes at most) before it tries again.
# Pods waiting in it are deleted, and their controllers start them now (a
# Job's pods are its own to retry).
restart_stuck() {
  local ns pod n=0
  while read -r ns pod; do
    [ -n "$pod" ] || continue
    K delete pod -n "$ns" "$pod" --wait=false >/dev/null 2>&1 && n=$((n + 1))
  done < <(K get pods -A -o json | jq -r '.items[]
      | select((.metadata.ownerReferences // []) | length > 0)
      | select(any(.metadata.ownerReferences[]; .kind == "Job") | not)
      | select(any(.status.containerStatuses[]?, .status.initContainerStatuses[]?;
          .state.waiting.reason == "CrashLoopBackOff" or (.restartCount > 0 and (.state.terminated.exitCode // 0) != 0)))
      | .metadata.namespace + " " + .metadata.name')
  [ "$n" -eq 0 ] || ok "$n pods waiting in a restart back-off started again"
}
# unready_pods: pods of long-running workloads that are not Ready (a Job's
# pods finish, or are its own to retry)
unready_pods() {
  K get pods -A -o json | jq -r '.items[]
    | select(.metadata.deletionTimestamp == null and .status.phase != "Succeeded")
    | select(any(.metadata.ownerReferences[]?; .kind == "Job") | not)
    | select(any(.status.conditions[]?; .type == "Ready" and .status == "True") | not)
    | .metadata.namespace + "/" + .metadata.name'
}
_all_ready() { [ -z "$(unready_pods)" ]; }
# report_ready: heal ends when every pod is Ready, or names the ones that are
# not after five minutes
report_ready() {
  local i
  for i in $(seq 1 60); do _all_ready && { ok "every pod is Ready"; return 0; }; sleep 5; done
  warn "not Ready yet: $(unready_pods | tr '\n' ' ')"
}
_no_internet() {  # _no_internet <ns> <policy name> <podSelector>
  local pods svcs api nodes cfg
  cfg=$(K -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}')
  pods=$(echo "$cfg" | awk '/podSubnet/{print $2}')
  svcs=$(echo "$cfg" | awk '/serviceSubnet/{print $2}')
  api=$(K get endpointslice -n default -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[0].endpoints[0].addresses[0]}')
  [ -n "$api" ] || die "no API server address (endpointslice default/kubernetes)"
  # The API server is reached on the kind network's subnet, not only the
  # address it has now: Docker hands the node containers their addresses
  # again when it restarts them (Docker Desktop restarting, an instance
  # stopped and started), and the control plane can come back on another one.
  nodes=$(docker network inspect kind --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2>/dev/null | tr ' ' '\n' | grep -m1 '\.' || true)
  api="{ipBlock: {cidr: $api/32}}"
  if [ -n "$nodes" ]; then api="$api, {ipBlock: {cidr: $nodes}}"; fi
  K apply -f - >/dev/null <<YAML
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: $2, namespace: $1}
spec:
  podSelector: $3
  policyTypes: [Egress]
  egress:
  - to:
    - ipBlock: {cidr: ${pods:-10.244.0.0/16}}
    - ipBlock: {cidr: ${svcs:-10.96.0.0/16}}
    - ipBlock: {cidr: 240.240.0.0/16}      # Istio's ServiceEntry addresses (egress waypoint)
  - to: [$api]
    ports: [{port: 6443, protocol: TCP}]
YAML
}

need_cluster() { K get --raw /readyz >/dev/null 2>&1 || die "cluster $KCTX is not reachable — run: make cluster"; }

# lab_hosts: every hostname the lab publishes, <name>.<party domain>, as the
# manifests, config and scripts name them (a hosts file, the preflight check)
lab_hosts() {
  local re='[a-z0-9-]+\.\$\{?[A-Z_]+_DOMAIN\}?'
  { git -C "$LAB_ROOT" grep -ohE "$re" -- '*.yaml' '*.json' '*.env' '*.sh' 2>/dev/null \
      || grep -rhoE --include='*.yaml' --include='*.json' --include='*.env' --include='*.sh' "$re" \
           "$LAB_ROOT/config" "$LAB_ROOT/platform" "$LAB_ROOT/demos" "$LAB_ROOT/scripts"
  } | grep -v PARTY_DOMAIN | envsubst | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# ollama_host_url: Ollama as this host reaches it. OLLAMA_URL is how the
# cluster reaches it; host.docker.internal or the kind gateway is this host.
ollama_host_url() {
  local u=${OLLAMA_URL:-http://localhost:11434} h port
  h=${u#*://}; h=${h%%/*}; port=${h##*:}; [ "$port" = "$h" ] && port=11434
  case "${h%%:*}" in
    host.docker.internal|host.lima.internal|host.orb.internal) echo "http://localhost:$port"; return ;;
  esac
  if docker network inspect kind --format '{{range .IPAM.Config}}{{.Gateway}} {{end}}' 2>/dev/null | tr ' ' '\n' | grep -qxF "${h%%:*}"; then
    echo "http://localhost:$port"
  else
    echo "${u%/}"
  fi
}

# llm_ready: the LLM the lab is pointed at (make llm) answers with its model.
# Prints why not and fails. Lists models only: no tokens spent.
llm_ready() {
  local p m
  p=$(K get ns agentgateway-system -o jsonpath='{.metadata.annotations.lab\.solo\.io/llm-provider}' 2>/dev/null || true)
  m=$(K get ns agentgateway-system -o jsonpath='{.metadata.annotations.lab\.solo\.io/llm-model}' 2>/dev/null || true)
  case "$p" in
    ollama)
      curl -sf -m 5 "$(ollama_host_url)/api/tags" | jq -e --arg m "$m" '.models[] | select(.name == $m)' >/dev/null 2>&1 \
        || { echo "ollama at $(ollama_host_url) is not answering with model $m"; return 1; } ;;
    openai)
      [ -n "${OPENAI_API_KEY:-}" ] || { echo "no OPENAI_API_KEY"; return 1; }
      curl -sf -m 10 -o /dev/null https://api.openai.com/v1/models -H @- <<<"authorization: Bearer $OPENAI_API_KEY" \
        || { echo "api.openai.com is not answering for this key"; return 1; } ;;
    anthropic)
      [ -n "${ANTHROPIC_API_KEY:-}" ] || { echo "no ANTHROPIC_API_KEY"; return 1; }
      curl -sf -m 10 -o /dev/null https://api.anthropic.com/v1/models -H 'anthropic-version: 2023-06-01' -H @- <<<"x-api-key: $ANTHROPIC_API_KEY" \
        || { echo "api.anthropic.com is not answering for this key"; return 1; } ;;
    bedrock)
      K get secret llm-bedrock -n agentgateway-system >/dev/null 2>&1 || { echo "no Bedrock credential (make llm)"; return 1; } ;;
    *) echo "no LLM configured (make llm)"; return 1 ;;
  esac
}

# lab_secret <NAME>: a random secret generated once and kept in .lab/secrets.env
# (gitignored), so reinstalls and restarts agree on client secrets.
lab_secret() {
  local f="$LAB_STATE/secrets.env" v
  touch "$f"; chmod 600 "$f"
  v=$(grep -E "^$1=" "$f" | cut -d= -f2- || true)
  if [ -z "$v" ]; then v=$(openssl rand -hex 24); echo "$1=$v" >> "$f"; fi
  printf '%s' "$v"
}
# lab_secret_get <NAME>: an existing .lab/secrets.env value, for a $(...) or a
# pipe; never generated (its layer does that), never printed to a terminal
lab_secret_get() {
  local v
  [ -t 1 ] && die "lab_secret_get $1: not printing a secret to a terminal"
  v=$(grep -E "^$1=" "$LAB_STATE/secrets.env" 2>/dev/null | head -1 | cut -d= -f2- || true)
  [ -n "$v" ] || die "no $1 in .lab/secrets.env: install its layer first"
  printf '%s' "$v"
}
# password_hint <user>: <user>'s password for a sign-in hint, when it is the
# documented default; else where it is set (a lab others can reach)
password_hint() {
  local n; n="LAB_PASSWORD_$(echo "$1" | tr '[:lower:]' '[:upper:]')"
  if [ "${!n:-}" = "$1-demo" ]; then printf '%s' "$1-demo"; else printf '%s in .env' "$n"; fi
}

# secret_apply <ns> <name> <key>=<value>...: a generic Secret, created or
# updated. The values go to kubectl as files in a private temp dir (umask
# 077), never on a command line, where any process list would show them.
secret_apply() {
  local ns=$1 name=$2 kv k d um args=(); shift 2
  um=$(umask); umask 077
  d=$(mktemp -d)
  for kv in "$@"; do
    k=${kv%%=*}
    printf '%s' "${kv#*=}" >"$d/$k"
    args+=(--from-file="$k=$d/$k")
  done
  umask "$um"
  if ! K create secret generic "$name" -n "$ns" ${args[@]+"${args[@]}"} --dry-run=client -o yaml | K apply -f - >/dev/null; then
    rm -rf "$d"; die "secret $ns/$name: apply failed"
  fi
  rm -rf "$d"
}

# realm_signing_key <name>: a stable RS256 key + cert for a realm, generated
# once into .lab/keys. Keycloak's dev store is ephemeral; without a fixed key
# every IdP restart rotates the signing key and breaks every JWKS cache.
realm_signing_key() {
  local d="$LAB_STATE/keys"; mkdir -p "$d"; chmod 700 "$d"
  if [ ! -s "$d/$1.key" ]; then
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$1" \
      -keyout "$d/$1.key" -out "$d/$1.crt" >/dev/null 2>&1
    chmod 600 "$d/$1.key"
  fi
}
pem_body() { grep -v -- '-----' "$1" | tr -d '\n'; }
# ec_signing_key <name>: a lab EC P-256 key (PKCS#8) in .lab/keys, made if
# missing, with its public half (X.509 SubjectPublicKeyInfo) beside it
ec_signing_key() {
  local d="$LAB_STATE/keys"; mkdir -p "$d"; chmod 700 "$d"
  if [ ! -s "$d/$1.key" ]; then
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$d/$1.key" >/dev/null 2>&1
    chmod 600 "$d/$1.key"
  fi
  [ -s "$d/$1.pub" ] || openssl pkey -in "$d/$1.key" -pubout -out "$d/$1.pub" >/dev/null 2>&1
}
# ed25519_signing_key <name>: a lab Ed25519 key (PKCS#8) in .lab/keys, made if
# missing
ed25519_signing_key() {
  local d="$LAB_STATE/keys"; mkdir -p "$d"; chmod 700 "$d"
  if [ ! -s "$d/$1.key" ]; then
    openssl genpkey -algorithm ed25519 -out "$d/$1.key" >/dev/null 2>&1 || die "making $d/$1.key failed (openssl with Ed25519)"
    chmod 600 "$d/$1.key"
  fi
}

# deploy_keycloak <ns> <domain> <listener> <realm.json> [features]
# One Keycloak per party; see platform/45-identity/keycloak.yaml. The realm
# signing key comes from kc-realm-key (stable across restarts). Published at
# https://idp.<domain>, or KC_HOST.<domain>.
deploy_keycloak() {
  local ns=$1 domain=$2 listener=$3 realm=$4 features=${5:-token-exchange-standard}
  export KC_IMAGE="${KC_IMAGE:-quay.io/keycloak/keycloak:$KEYCLOAK_VERSION}"
  local rname; rname=$(basename "$realm" .json | sed 's/^realm-//')
  realm_signing_key "$rname"
  secret_apply "$ns" kc-realm-key \
    KC_REALM_RSA_KEY="$(pem_body "$LAB_STATE/keys/$rname.key")" \
    KC_REALM_RSA_CERT="$(pem_body "$LAB_STATE/keys/$rname.crt")"
  export PARTY_NS=$ns PARTY_DOMAIN=$domain PARTY_LISTENER=$listener KC_FEATURES=$features PARTY_HOST=${KC_HOST:-idp}
  # the edge outwaits Keycloak's own wait on another server (keycloak.yaml)
  export KC_EDGE_TIMEOUT; KC_EDGE_TIMEOUT="$(( (KC_OUTBOUND_TIMEOUT_MS + 999) / 1000 + 10 ))s"
  export KC_REALM_CM; KC_REALM_CM="realm-$(basename "$realm" .json | sed 's/^realm-//')"
  export KC_REALM; KC_REALM=$(jq -r .realm "$realm")
  export KC_REALM_SHA; KC_REALM_SHA=$(sha256 "$realm" | cut -c1-16)
  export KC_KEY_SHA; KC_KEY_SHA=$(sha256 "$LAB_STATE/keys/$rname.crt" | cut -c1-16)
  K create configmap "$KC_REALM_CM" -n "$ns" --from-file="$(basename "$realm")=$realm" \
    --dry-run=client -o yaml | K apply -f - >/dev/null
  apply_tmpl "$LAB_ROOT/platform/45-identity/keycloak.yaml"
  K rollout status deploy/keycloak -n "$ns" --timeout=300s >/dev/null
}

# on_exit <command>: run <command> when the (sub)shell that registered it
# exits. Commands stack (the last registered runs first), so helpers and
# scripts never replace each other's cleanup the way a second `trap ... EXIT`
# would. A $(...) subshell inherits the list, so each entry carries the shell
# that registered it and only that shell runs it.
# ($(exec sh -c 'echo $PPID') is this shell's pid: bash 3.2, macOS's, has no BASHPID.)
# Ctrl-C and kill run them too (as an exit with the signal's status).
_LAB_ON_EXIT=()
on_exit() {
  _LAB_ON_EXIT+=("$(exec sh -c 'echo $PPID') $1")
  trap _lab_on_exit EXIT; trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
}
_lab_on_exit() {
  local i e me; me=$(exec sh -c 'echo $PPID')
  for ((i = ${#_LAB_ON_EXIT[@]} - 1; i >= 0; i--)); do
    e=${_LAB_ON_EXIT[i]}
    if [ "${e%% *}" = "$me" ]; then eval "${e#* }" || true; fi
  done
  return 0
}

# free_port: an unused local TCP port (for port-forwards).
free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }

# port_forward <ns> <svc> <localport> <remoteport>: background port-forward on
# 127.0.0.1, torn down when the calling script exits.
port_forward() {
  # kubectl itself, not through K: a backgrounded shell function would be a
  # subshell holding the caller's stdout open (a $(...) or pipe never ends)
  kubectl --context "$KCTX" port-forward -n "$1" "svc/$2" "$3:$4" >/dev/null 2>&1 &
  local pid=$!; on_exit "kill $pid 2>/dev/null"
  wait_for "port-forward $1/$2" 20 0.5 curl -s -o /dev/null "http://127.0.0.1:$3/"
}

# need_password_grant: the scripted checks sign in with the password grant.
need_password_grant() {
  [ "$LAB_PASSWORD_GRANT" = true ] || die "these checks sign in with the password grant, which is off (LAB_PASSWORD_GRANT=$LAB_PASSWORD_GRANT in config/lab.env)"
}

# kc_token <ns> <realm> <client> <secret> <user> <pass>: a password grant for
# the scripted checks, over a localhost port-forward to the party's Keycloak
# (the issuer claim is still https://idp.<party>.lab). Prints the token
# response (access_token, id_token). The request body goes on stdin, so the
# client secret and password never sit on a command line.
kc_token() {
  need_password_grant
  local lp; lp=$(free_port)
  port_forward "$1" keycloak "$lp" 80
  _C=$3 _S=$4 _U=$5 _P=$6 jq -rn \
    '{grant_type: "password", client_id: $ENV._C, username: $ENV._U, password: $ENV._P, scope: "openid"}
     + (if $ENV._S == "" then {} else {client_secret: $ENV._S} end) | to_entries | map("\(.key)=\(.value | @uri)") | join("&")' \
    | curl -s "http://127.0.0.1:$lp/realms/$2/protocol/openid-connect/token" --data @-
}
# kc_admin <ns> <admin password secret> <realm> <method> <path> [curl args]: a
# party's Keycloak admin API as its bootstrap admin, over a localhost
# port-forward; the password and the token never sit on a command line. The
# token travels on stdin, so a request body goes in --data, never @-
kc_admin() {
  local ns=$1 sec=$2 realm=$3 m=$4 p=$5 lp t; shift 5
  lp=$(free_port); port_forward "$ns" keycloak "$lp" 80
  t=$(_P=$(lab_secret_get "$sec") jq -rn '{grant_type: "password", client_id: "admin-cli", username: "admin", password: $ENV._P}
      | to_entries | map("\(.key)=\(.value | @uri)") | join("&")' \
    | curl -s "http://127.0.0.1:$lp/realms/master/protocol/openid-connect/token" --data @- | jq -r '.access_token // empty')
  [ -n "$t" ] || { echo "kc_admin: no admin token at $ns" >&2; return 1; }
  with_bearer "$t" curl -s -X "$m" "http://127.0.0.1:$lp/admin/realms/$realm$p" "$@"
}
# user_token: kc_token's access token alone
user_token() { kc_token "$@" | jq -r '.access_token // empty'; }

# browser_signin <start url> <callback prefix> <user> <pass>: a browser
# sign-in from a script. Follows redirects from <start url> across the lab's
# IdPs, fills the login form of S&V's own IdPs (login.<sv domain> and
# login-dr.<sv domain>) once, and the one-time code their second factor asks
# for (totp_code), and prints the URL it lands on under <callback prefix>
# (the app's callback, with its code). A sign-in page anywhere else (an IdP on
# the internet, an unexpected step) stops it with an error naming the page.
browser_signin() {
  local url=$1 cb=$2 jar body hdr loc posted="" otp="" i action code
  jar=$(mktemp) body=$(mktemp); on_exit "rm -f $jar $body"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    case "$url" in "$cb"*) echo "$url"; return 0 ;; esac
    case "$url" in
      https://idp."$SV_DOMAIN"/*|https://login."$SV_DOMAIN"/*|https://login-dr."$SV_DOMAIN"/*|https://idp."$LEDGERLINE_DOMAIN"/*) ;;
      "$MCP_PUBLIC_URL"/oauth-issuer/*) ;;   # agentgateway's OAuth issuer (Enterprise)
      *) echo "browser_signin: sign-in continues at ${url%%\?*}, outside S&V's own IdP" >&2; return 1 ;;
    esac
    hdr=$(curl -s --cacert "$LAB_TRUST" -b "$jar" -c "$jar" -D - -o "$body" "$url")
    loc=$(echo "$hdr" | awk 'tolower($1)=="location:"{print $2}' | tr -d '\r')
    if [ -z "$loc" ] && [ -z "$posted" ] && grep -q 'id="kc-form-login"' "$body" && case "$url" in https://login."$SV_DOMAIN"/*|https://login-dr."$SV_DOMAIN"/*) true ;; *) false ;; esac; then
      action=$(grep -o 'id="kc-form-login"[^>]*action="[^"]*"' "$body" | sed 's/.*action="//; s/"$//; s/&amp;/\&/g')
      [ -n "$action" ] || action=$(grep -o 'action="[^"]*"' "$body" | head -1 | sed 's/action="//; s/"$//; s/&amp;/\&/g')
      hdr=$(_U=$3 _P=$4 jq -rn '{username: $ENV._U, password: $ENV._P, credentialId: ""} | to_entries | map("\(.key)=\(.value | @uri)") | join("&")' \
        | curl -s --cacert "$LAB_TRUST" -b "$jar" -c "$jar" -D - -o "$body" "$action" --data @-)
      loc=$(echo "$hdr" | awk 'tolower($1)=="location:"{print $2}' | tr -d '\r'); posted=1
    fi
    if [ -z "$loc" ] && [ -n "$posted" ] && [ -z "$otp" ] && grep -q 'id="kc-otp-login-form"' "$body"; then
      action=$(grep -o 'id="kc-otp-login-form"[^>]*action="[^"]*"' "$body" | sed 's/.*action="//; s/"$//; s/&amp;/\&/g')
      code=$(totp_code "$3") || return 1
      hdr=$(_O=$code jq -rn '{otp: $ENV._O} | to_entries | map("\(.key)=\(.value | @uri)") | join("&")' \
        | curl -s --cacert "$LAB_TRUST" -b "$jar" -c "$jar" -D - -o "$body" "$action" --data @-)
      loc=$(echo "$hdr" | awk 'tolower($1)=="location:"{print $2}' | tr -d '\r'); otp=1
    fi
    if [ -z "$loc" ]; then
      echo "browser_signin: stopped at ${url%%\?*}: $(echo "$hdr" | head -1 | tr -d '\r'), page: $(grep -o '<title>[^<]*' "$body" | head -1 | sed 's/<title>//') $(grep -o 'kc-feedback-text">[^<]*' "$body" | head -1 | sed 's/.*">//')" >&2
      return 1
    fi
    case "$loc" in /*) loc="$(echo "$url" | sed -E 's#^(https://[^/]+).*#\1#')$loc" ;; esac
    url=$loc
  done
  echo "browser_signin: too many redirects" >&2; return 1
}

# totp_code <user>: the current one-time code of <user>'s authenticator app at
# S&V's own Keycloak (its seed, SV_WORKFORCE_TOTP_<USER>, .lab/secrets.env).
# Keycloak takes a code once, so a second sign-in in the same 30-second window
# waits for the next one.
totp_code() {
  local seed f="$LAB_STATE/totp-last-$1" last now wait
  seed=$(lab_secret_get "SV_WORKFORCE_TOTP_$(echo "$1" | tr '[:lower:]' '[:upper:]')") || return 1
  now=$(date +%s); last=$(cat "$f" 2>/dev/null || echo 0)
  if [ $((now / 30)) -le "$last" ]; then
    wait=$(( (last + 1) * 30 - now )); sleep "$wait"; now=$((now + wait))
  fi
  (umask 077; echo $((now / 30)) >"$f")
  _K=$seed _T=$now python3 -c '
import hashlib, hmac, os, struct
h = hmac.new(os.environ["_K"].encode(), struct.pack(">Q", int(os.environ["_T"]) // 30), hashlib.sha1).digest()
o = h[-1] & 15
print("%06d" % ((struct.unpack(">I", h[o:o + 4])[0] & 0x7fffffff) % 1000000))'
}

# sso_token <user> <pass>: an S&V employee signs in to kagent as in the
# browser (the edge's SSO client, authorization code with PKCE) through the
# broker's active IdP, which must be one of S&V's own (keycloak, contingency).
# Prints the tokens.
sso_token() {
  local verifier challenge state cb code
  verifier=$(openssl rand -hex 32) state=$(openssl rand -hex 8)
  challenge=$(printf '%s' "$verifier" | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d '=')
  cb="https://kagent.$SV_DOMAIN/oauth2/redirect"
  cb=$(browser_signin "https://idp.$SV_DOMAIN/realms/sterling-vance/protocol/openid-connect/auth?client_id=kagent&response_type=code&scope=openid&redirect_uri=$(jq -rn --arg u "$cb" '$u|@uri')&state=$state&code_challenge=$challenge&code_challenge_method=S256" \
    "$cb" "$1" "$2") || return 1
  code=$(echo "$cb" | sed -nE 's/.*[?&]code=([^&]+).*/\1/p')
  [ -n "$code" ] || { echo "sso_token: no code in $cb" >&2; return 1; }
  _C=$code _V=$verifier _S=$(lab_secret_get SV_KAGENT_CLIENT_SECRET) _R="https://kagent.$SV_DOMAIN/oauth2/redirect" jq -rn \
    '{grant_type: "authorization_code", client_id: "kagent", client_secret: $ENV._S, code: $ENV._C, code_verifier: $ENV._V, redirect_uri: $ENV._R}
     | to_entries | map("\(.key)=\(.value | @uri)") | join("&")' \
    | curl -s --cacert "$LAB_TRUST" "https://idp.$SV_DOMAIN/realms/sterling-vance/protocol/openid-connect/token" --data @-
}

# pkce_token <client> <redirect URI> <user> <pass>: an S&V employee signs in
# with a public client (authorization code with PKCE) through the broker's
# active IdP, which must be one of S&V's own. Prints the tokens.
pkce_token() {
  local client=$1 redirect=$2 verifier challenge state cb code
  verifier=$(openssl rand -hex 32) state=$(openssl rand -hex 8)
  challenge=$(printf '%s' "$verifier" | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d '=')
  cb=$(browser_signin "https://idp.$SV_DOMAIN/realms/sterling-vance/protocol/openid-connect/auth?client_id=$client&response_type=code&scope=openid&redirect_uri=$(jq -rn --arg u "$redirect" '$u|@uri')&state=$state&code_challenge=$challenge&code_challenge_method=S256" \
    "$redirect" "$3" "$4") || return 1
  code=$(echo "$cb" | sed -nE 's/.*[?&]code=([^&]+).*/\1/p')
  [ -n "$code" ] || { echo "pkce_token: no code in $cb" >&2; return 1; }
  _C=$code _V=$verifier _R=$redirect _I=$client jq -rn \
    '{grant_type: "authorization_code", client_id: $ENV._I, code: $ENV._C, code_verifier: $ENV._V, redirect_uri: $ENV._R}
     | to_entries | map("\(.key)=\(.value | @uri)") | join("&")' \
    | curl -s --cacert "$LAB_TRUST" "https://idp.$SV_DOMAIN/realms/sterling-vance/protocol/openid-connect/token" --data @-
}
# ui_token <user> <pass>: the Solo UI's sign-in (its public client kagent-ui)
ui_token() { pkce_token kagent-ui "https://kagent.$SV_DOMAIN/callback" "$1" "$2"; }
# mcp_client_token <user> <pass>: an AI client's sign-in at S&V's front door
# (the client the gateway hands out, sv-mcp-client, on a loopback redirect)
mcp_client_token() { pkce_token sv-mcp-client "http://127.0.0.1:33418/callback" "$1" "$2"; }
# issuer_client_token <user> <pass> [resource path]: an AI client's sign-in
# through agentgateway's OAuth issuer (Enterprise), as any MCP client does it:
# the resource's metadata names the issuer; the client registers itself
# (dynamic registration, a loopback redirect), signs the user in through S&V's
# broker (PKCE), and redeems the code. Prints the token response.
issuer_client_token() {
  local res="$MCP_PUBLIC_URL/mcp/${3:-bob-workspace}" cb="http://127.0.0.1:6274/oauth/callback" meta cid verifier challenge state url code
  local C=(--cacert "$LAB_TRUST" -s --max-time 20)
  meta=$(curl "${C[@]}" "$(echo "$res" | sed -E 's#^(https://[^/]+)(.*)#\1/.well-known/oauth-authorization-server\2#')") || return 1
  cid=$(curl "${C[@]}" "$(echo "$meta" | jq -r .registration_endpoint)" -H 'content-type: application/json' \
    -d "$(jq -nc --arg r "$cb" '{redirect_uris: [$r], client_name: "lab check", token_endpoint_auth_method: "none"}')" | jq -r '.client_id // empty')
  [ -n "$cid" ] || { echo "issuer_client_token: no registration" >&2; return 1; }
  verifier=$(openssl rand -hex 32) state=$(openssl rand -hex 8)
  challenge=$(printf '%s' "$verifier" | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d '=')
  url=$(browser_signin "$(echo "$meta" | jq -r .authorization_endpoint)?response_type=code&client_id=$(jq -rn --arg v "$cid" '$v|@uri')&redirect_uri=$(jq -rn --arg v "$cb" '$v|@uri')&state=$state&code_challenge=$challenge&code_challenge_method=S256&resource=$(jq -rn --arg v "$res" '$v|@uri')&scope=openid" \
    "$cb" "$1" "$2") || return 1
  code=$(python3 -c 'import sys, urllib.parse as u; print(u.parse_qs(u.urlsplit(sys.argv[1]).query).get("code", [""])[0])' "$url")
  [ -n "$code" ] || { echo "issuer_client_token: no code in $url" >&2; return 1; }
  _C=$code _V=$verifier _I=$cid _R=$cb _S=$res jq -rn '{grant_type: "authorization_code", client_id: $ENV._I, code: $ENV._C, code_verifier: $ENV._V, redirect_uri: $ENV._R, resource: $ENV._S}
     | to_entries | map("\(.key)=\(.value | @uri)") | join("&")' \
    | curl "${C[@]}" "$(echo "$meta" | jq -r .token_endpoint)" --data @-
}

# a2a_send <access token> <json-rpc body>: one A2A turn with Bob's agent, sent
# as kagent's UI would (from a probe running as its service account,
# KAGENT_UI_NS/KAGENT_UI_SA, with Bob's access token). The token and body
# reach the pod on stdin.
a2a_send() {
  printf '%s\n%s\n' "$1" "$2" | K exec -i -n "$KAGENT_UI_NS" "probe-$KAGENT_UI_SA" -- sh -c \
    'read -r t; read -r b; curl -s -m 300 http://kagent-controller.kagent:8083/api/a2a-sandboxes/sv-agents/bob-assistant/ \
       -H "authorization: Bearer $t" -H "content-type: application/json" -d "$b"'
}
# a2a_ask <token> <body>: a2a_send, asked again while the agent's worker pool
# has no free worker (Agent Substrate: each conversation is an actor, and one
# that just finished holds its worker for a few seconds), as a person would
a2a_ask() {
  local r i
  for i in 1 2 3 4 5 6 7 8 9; do
    r=$(a2a_send "$1" "$2")
    echo "$r" | jq -e '.error.message // "" | test("no free workers")' >/dev/null 2>&1 || break
    sleep 10
  done
  printf '%s\n' "$r"
}
# with_bearer <token> curl <args...>: curl with "Authorization: Bearer <token>"
# read from stdin (-H @-), so the token isn't on curl's command line
with_bearer() { local t=$1; shift; "$@" -H @- <<<"authorization: Bearer $t"; }

# probe_exec <ns>/<pod> <mcp-probe args...>: run tools/mcp-probe.py in a probe
# pod. A --token value, and --header values for authorization and
# x-id-token, travel on stdin instead of the command line.
probe_exec() {
  local ns=${1%%/*} pod=probe out=() in=() h
  [[ $1 == */* ]] && pod=${1#*/}; shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --token) out+=(--token -); in+=("$2"); shift 2 ;;
      --header)
        h=${2%%=*}
        case "$(echo "$h" | tr A-Z a-z)" in
          authorization|x-id-token) out+=(--header "$h=-"); in+=("${2#*=}") ;;
          *) out+=(--header "$2") ;;
        esac; shift 2 ;;
      *) out+=("$1"); shift ;;
    esac
  done
  { [ ${#in[@]} -eq 0 ] || printf '%s\n' "${in[@]}"; } | K exec -i -n "$ns" "$pod" -- python3 /tmp/p.py ${out[@]+"${out[@]}"}
}

# install_cnpg: the CloudNativePG operator (cnpg-system), for the lab's
# Postgres clusters (S&V's OpenFGA, Alice's authorization server).
# Idempotent.
install_cnpg() {
  K create namespace cnpg-system --dry-run=client -o yaml | K apply -f - >/dev/null
  K label namespace cnpg-system istio.io/dataplane-mode=ambient lab.solo.io/party=platform --overwrite >/dev/null
  # mutual TLS mesh-wide (layer 80), but the API server calls the operator's
  # admission webhook from outside the mesh
  K apply -f - >/dev/null <<'YAML'
apiVersion: security.istio.io/v1
kind: PeerAuthentication
metadata: {name: webhook, namespace: cnpg-system}
spec:
  selector: {matchLabels: {app.kubernetes.io/name: cloudnative-pg}}
  mtls: {mode: STRICT}
  portLevelMtls: {"9443": {mode: PERMISSIVE}}
YAML
  helm_up cnpg cloudnative-pg "$CNPG_VERSION" cnpg-system --repo https://cloudnative-pg.github.io/charts
  deny_internet cnpg-system
}

# probe_pod <ns> [sa]: a toolbox pod with tools/mcp-probe.py, in <ns>. With no
# <sa> it is pod "probe" with its own ServiceAccount "probe" (so its own SPIFFE
# identity: some workload, nobody special). With <sa> it is pod "probe-<sa>"
# running as that existing ServiceAccount, to act as that workload (e.g. an
# agent's worker pool, or kagent's UI) in a check; it is deleted when the
# script exits, so nothing is left holding that identity.
probe_pod() {
  local ns=$1 sa=${2:-probe} pod=probe
  [ "$sa" = probe ] || { pod=probe-$sa; on_exit "K delete pod $pod -n $ns --wait=false >/dev/null 2>&1"; }
  # pod specs are immutable: replace a probe that predates the current spec
  # (its image, or this spec's revision), and never reuse one that is already
  # going away (an earlier run's cleanup)
  local img cur rev=2; img=$(lab_build lab/toolbox "$LAB_ROOT/tools/toolbox")
  cur=$(K get pod "$pod" -n "$ns" -o jsonpath='{.spec.containers[0].image}|{.metadata.annotations.lab\.solo\.io/probe-spec}|{.metadata.deletionTimestamp}' 2>/dev/null || true)
  if [ -n "$cur" ] && [ "$cur" != "$img|$rev|" ]; then
    K delete pod "$pod" -n "$ns" --now --ignore-not-found >/dev/null 2>&1 || true
    K wait --for=delete "pod/$pod" -n "$ns" --timeout=60s >/dev/null 2>&1 || true
  fi
  [ "$sa" = probe ] && K create serviceaccount probe -n "$ns" --dry-run=client -o yaml | K apply -f - >/dev/null
  K apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $pod, namespace: $ns, labels: {app: probe}, annotations: {lab.solo.io/probe-spec: "$rev"}}
spec:
  serviceAccountName: $sa
  securityContext: {runAsNonRoot: true, seccompProfile: {type: RuntimeDefault}}
  containers:
  - name: probe
    image: $img
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
    env: [{name: SSL_CERT_FILE, value: /etc/lab-ca/ca.crt}]     # trust-manager bundle, like real workloads
    volumeMounts: [{name: lab-ca, mountPath: /etc/lab-ca, readOnly: true}]
  volumes: [{name: lab-ca, configMap: {name: lab-ca-bundle}}]
YAML
  K wait --for=condition=Ready "pod/$pod" -n "$ns" --timeout=120s >/dev/null
  # as an argument, not stdin: `kubectl exec -i` sometimes delivers an empty stdin
  K exec -n "$ns" "$pod" -- sh -c 'echo "$1" | base64 -d > /tmp/p.py' _ "$(base64 < "$LAB_ROOT/tools/mcp-probe.py" | tr -d '\n')"
}
