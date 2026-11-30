#!/usr/bin/env bash
set -euo pipefail

E2E_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIND_NODE_IMAGE="${E2E_KIND_NODE_IMAGE:-kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
ENVOY_GATEWAY_VERSION="${E2E_ENVOY_GATEWAY_VERSION:-v1.10.0}"
network=regtest
context=
namespace=
edge=
keep=false
scenarios=()
overrides=()

fail() { printf 'E2E preparation failed: %s\n' "$*" >&2; exit 2; }

while (($#)); do
  case "$1" in
    --network|--context|--namespace|--edge|--values)
      (($# >= 2)) && [[ -n "$2" && "$2" != -* ]] || fail "$1 requires an argument"
      case "$1" in
        --network) network="$2" ;;
        --context) context="$2" ;;
        --namespace) namespace="$2" ;;
        --edge) edge="$2" ;;
        --values)
          [[ -f "$2" ]] || fail "values file does not exist: $2"
          overrides+=("$(cd "$(dirname "$2")" && pwd)/$(basename "$2")")
          ;;
      esac
      shift 2 ;;
    --keep) keep=true; shift ;;
    -h|--help)
      printf 'Usage: %s [--network regtest|testnet|private|mainnet] [--context NAME [--namespace NAME]]\n       [--edge FILE] [--values FILE]... [--keep] [SCENARIO]...\n' "$0"
      exit 0 ;;
    --) shift; scenarios+=("$@"); break ;;
    -*) fail "unknown option: $1" ;;
    *) scenarios+=("$1"); shift ;;
  esac
done

case "$network" in
  regtest) startup_timeout=5m; default_scenario=gateway-lightwalletd ;;
  testnet) startup_timeout=75m; default_scenario=gateway-lightwalletd ;;
  private) startup_timeout=5m; default_scenario=private-network ;;
  mainnet) startup_timeout=5m; default_scenario=zebra-follows-tip ;;
  *) fail "unknown network: $network" ;;
esac
[[ -z "$namespace" || -n "$context" ]] || fail "--namespace requires --context"
[[ "$network" != mainnet || -n "$namespace" ]] ||
  fail "--network mainnet only observes an existing release; pass --context and --namespace"
export E2E_NETWORK="$network"
export E2E_KEEP="$keep"
export E2E_EXISTING_CONTEXT="$context"

if ((${#scenarios[@]} == 0)); then
  scenarios=("$default_scenario")
fi
dirs=()
needs_gateway=false
needs_grpcurl=false
for scenario in "${scenarios[@]}"; do
  [[ "$scenario" =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "invalid scenario name: $scenario"
  dir="$E2E_DIR/scenarios/$scenario"
  [[ -f "$dir/chainsaw-test.yaml" ]] || fail "unknown scenario: $scenario"
  case "$scenario" in
    zebra-follows-tip|lightwalletd-follows-zebra) ;;
    *) [[ -z "$namespace" ]] ||
      fail "--namespace observes an existing release and runs only zebra-follows-tip and lightwalletd-follows-zebra" ;;
  esac
  case "$scenario:$network" in
    zebra-follows-tip:testnet|zebra-follows-tip:mainnet|lightwalletd-follows-zebra:testnet|lightwalletd-follows-zebra:mainnet)
      [[ -n "$namespace" ]] || fail "$scenario observes an existing release; pass --context and --namespace" ;;
    zebra-follows-tip:*|lightwalletd-follows-zebra:*) fail "$scenario requires --network testnet or mainnet" ;;
    private-network:private) ;;
    private-network:*) fail "private-network requires --network private" ;;
    *:private) fail "--network private requires the private-network scenario" ;;
    seeder:testnet) fail "the seeder scenario does not use a network; omit --network" ;;
    gateway-lightwalletd:*) needs_gateway=true needs_grpcurl=true ;;
  esac
  [[ "$scenario" != lightwalletd-follows-zebra ]] || needs_grpcurl=true
  dirs+=("$dir")
done

if [[ -n "$edge" ]] && ! "$needs_gateway"; then
  fail "--edge requires the gateway-lightwalletd scenario"
fi

tools=(chainsaw helm kubectl jq)
if "$needs_grpcurl"; then
  tools+=(grpcurl)
fi
if [[ -n "$context" ]]; then
  [[ -z "$edge" ]] || fail "--edge installs a Gateway and requires a disposable cluster"
  if "$needs_gateway"; then
    (("${#overrides[@]}" > 0)) || fail "--context requires --values with the route attachment"
  fi
else
  tools+=(docker kind)
  if "$needs_gateway"; then
    tools+=(openssl)
    edge="${edge:-$E2E_DIR/edge/gateway.yaml}"
    [[ -f "$edge" ]] || fail "Gateway manifest does not exist: $edge"
  fi
fi
[[ "$network" != testnet || -n "$namespace" ]] || tools+=(curl)
for tool in "${tools[@]}"; do
  command -v "$tool" >/dev/null || fail "missing required tool: $tool"
done

umask 077
work="$(mktemp -d "$E2E_DIR/.run.XXXXXXXX")"
export E2E_RUN_ID="${work##*.}" E2E_WORK="$work"
cluster=
chainsaw_pid=

cleanup() {
  local result=$1 i
  if [[ -n "$chainsaw_pid" ]]; then
    kill -TERM -- "-$chainsaw_pid" 2>/dev/null || true
    for ((i = 0; i < 20; i++)); do
      kill -0 -- "-$chainsaw_pid" 2>/dev/null || break
      sleep 0.1
    done
    kill -KILL -- "-$chainsaw_pid" 2>/dev/null || true
    wait "$chainsaw_pid" 2>/dev/null || true
  fi
  if [[ -n "$cluster" ]]; then
    if "$keep"; then
      rm -rf "$work/operations"
      printf 'Kept kind cluster %s (KUBECONFIG=%s/kubeconfig).\n' "$cluster" "$work"
      exit "$result"
    fi
    kind delete cluster --name "$cluster" --kubeconfig "$work/kubeconfig" || result=1
  fi
  rm -rf "$work"
  exit "$result"
}

interrupt() {
  # Chainsaw creates and labels namespaces only when it is not given one.
  if [[ -n "$context" && -z "$namespace" && -n "$chainsaw_pid" ]]; then
    printf 'Clean up this run on context %s with:\n  kubectl --context %q delete namespace -l %q\n' \
      "$context" "$context" "zcash-stack-e2e/run=$E2E_RUN_ID" >&2
  fi
  exit "$1"
}
trap 'cleanup "$?"' EXIT
trap 'interrupt 130' INT
trap 'interrupt 143' TERM

export E2E_OVERRIDE_LIST="$work/overrides"
printf '%s\n' "${overrides[@]}" >"$E2E_OVERRIDE_LIST"
export E2E_SNAPSHOT_VALUES="$work/snapshot.json"

if [[ "$network" == testnet && -z "$namespace" ]]; then
  snapshot="$(
    curl --fail --silent --show-error --max-time 30 https://snapshots.zfnd.org/testnet/snapshots.json |
      jq -ce '
        map(select(.roles | index("latest"))) | first
        | select(.network == "testnet" and .compression == "zstd")
        | select(.url | test("^https://snapshots\\.zfnd\\.org/testnet/[A-Za-z0-9./_-]+\\.tar\\.zst$"))
        | select(.sha256 | test("^[0-9a-f]{64}$"))
      '
  )" || fail "could not resolve a Zstandard Testnet snapshot and SHA-256 from the ZF index"
  jq -r '"Testnet snapshot: height \(.height), DB major \(.db_major), \(.size_bytes) bytes, \(.url)"' <<<"$snapshot"
  jq '{zebra: {initSnapshot: {url, sha256}}}' <<<"$snapshot" >"$E2E_SNAPSHOT_VALUES"
fi

prepare_edge() {
  helm install eg oci://docker.io/envoyproxy/gateway-helm --version "$ENVOY_GATEWAY_VERSION" \
    --namespace envoy-gateway-system --create-namespace --wait --timeout 5m
  local gateways listeners names index=0
  gateways="$(kubectl create --dry-run=client -f "$edge" -o json | jq -sc '
    [.[] | (.items // [.])[] | select(.kind == "Gateway")
      | .metadata as $gateway | .spec.listeners[]
      | select(.protocol == "HTTPS" and .tls.mode == "Terminate")
      | . + {gateway: $gateway.name, namespace: ($gateway.namespace // "default")}]
  ')"
  E2E_EDGE="$(jq -ce '
    map(select((.hostname // "") | startswith("*.")))
    | if length == 1 then .[0] else error("expected exactly one wildcard HTTPS listener") end
    | {name: .gateway, namespace, sectionName: .name, domain: (.hostname | ltrimstr("*."))}
  ' <<<"$gateways")"
  export E2E_EDGE
  listeners="$(jq -ce '
    [.[] | .namespace as $ns | .hostname as $host | .tls.certificateRefs[]
      | select((.kind // "Secret") == "Secret" and (.group // "") == "")
      | {host: $host, namespace: (.namespace // $ns), name}]
    | select(length > 0 and all(.[]; .host != null))
  ' <<<"$gateways")" || fail "Gateway needs HTTPS hostnames and TLS Secret references"
  kubectl apply -f "$edge"
  export E2E_CA_FILE="$work/tls.crt"
  # Envoy disables HTTP/2 by default when HTTPS listeners' certificate SANs overlap.
  while IFS=$'\t' read -r namespace name names; do
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=zcash-stack-e2e-$((++index))" \
      -addext "subjectAltName=$names" -keyout "$work/tls.key" -out "$work/listener.crt" 2>"$work/openssl.log" || {
      cat "$work/openssl.log" >&2
      fail "could not create the Gateway certificate for $namespace/$name"
    }
    cat "$work/listener.crt" >>"$E2E_CA_FILE"
    kubectl -n "$namespace" create secret tls "$name" --cert="$work/listener.crt" --key="$work/tls.key"
  done < <(jq -r 'group_by([.namespace, .name])[] |
    [.[0].namespace, .[0].name, (map("DNS:" + .host) | unique | join(","))] | @tsv' <<<"$listeners")
  rm "$work/tls.key" "$work/listener.crt" "$work/openssl.log"
}

unset E2E_EDGE
if [[ -n "$context" ]]; then
  if [[ -n "${E2E_CA_FILE:-}" ]]; then
    [[ -f "$E2E_CA_FILE" ]] || fail "CA file does not exist: $E2E_CA_FILE"
    E2E_CA_FILE="$(cd "$(dirname "$E2E_CA_FILE")" && pwd)/$(basename "$E2E_CA_FILE")"
    export E2E_CA_FILE
  fi
  kubectl --context "$context" config view --minify --flatten --raw >"$work/kubeconfig" ||
    fail "could not load context $context"
  export KUBECONFIG="$work/kubeconfig"
  kubectl --request-timeout=10s get --raw=/version >/dev/null || fail "could not reach context $context"
  if [[ -n "$namespace" ]]; then
    kubectl --request-timeout=10s get namespace "$namespace" >/dev/null ||
      fail "namespace $namespace does not exist on context $context"
  fi
else
  export KUBECONFIG="$work/kubeconfig"
  name="${E2E_CLUSTER_PREFIX:-zcash-stack-e2e}-${E2E_RUN_ID,,}"
  existing="$(kind get clusters)"
  grep -Fxq "$name" <<<"$existing" && fail "kind cluster already exists: $name"
  cluster="$name"
  kind create cluster --name "$cluster" --image "$KIND_NODE_IMAGE" --kubeconfig "$KUBECONFIG" --wait 180s ||
    fail "could not create kind cluster $cluster"
  if "$needs_gateway"; then
    prepare_edge
  fi
fi

report_dir="$E2E_DIR/reports"
mkdir -p "$report_dir" "$work/operations"
chainsaw_args=(--config "$E2E_DIR/chainsaw.yaml" --no-color --assert-timeout "$startup_timeout"
  --report-path "$report_dir" --report-name "$E2E_RUN_ID" --set-string "runId=$E2E_RUN_ID")
if "$keep"; then
  chainsaw_args+=(--skip-delete)
fi
# Chainsaw runs in an existing namespace without labeling or deleting it.
[[ -z "$namespace" ]] || chainsaw_args+=(--namespace "$namespace")
printf 'JUnit report: %s/%s.xml\n' "$report_dir" "$E2E_RUN_ID"

# Isolate the job so an interrupt can stop Chainsaw and all its operation children.
set -m
(TMPDIR="$work/operations" chainsaw test "${chainsaw_args[@]}" "${dirs[@]}" | tee "$work/chainsaw.log") &
chainsaw_pid=$!
set +m
wait "$chainsaw_pid" || exit "$?"
chainsaw_pid=
grep -Eq '^- Passed +tests [1-9][0-9]*$' "$work/chainsaw.log" || fail "Chainsaw passed no tests"
