#!/usr/bin/env bash
set -euo pipefail

E2E_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVICE=cash.z.wallet.sdk.rpc.CompactTxStreamer
: "${NAMESPACE:?Chainsaw must supply the test namespace}"

endpoint="$E2E_WORK/$NAMESPACE.edge.json"
protoset="$E2E_WORK/$NAMESPACE.protoset"

owned_namespace() {
  local owner
  owner="$(kubectl --request-timeout=10s get namespace "$NAMESPACE" \
    -o jsonpath='{.metadata.labels.zcash-stack-e2e/run}')" || return
  if [[ "$owner" != "$E2E_RUN_ID" ]]; then
    printf 'Namespace %s is not owned by this run (expected zcash-stack-e2e/run=%s).\n' \
      "$NAMESPACE" "$E2E_RUN_ID" >&2
    return 1
  fi
}

install() {
  owned_namespace
  local values=(-f values.yaml -f "$E2E_DIR/networks/$E2E_NETWORK.yaml") attachment='{}' override
  if [[ -n "${E2E_EDGE:-}" ]]; then
    attachment="$(jq -c --arg ns "$NAMESPACE" '
      {gatewayApi: {hostnames: [$ns + "." + .domain], parentRefs: [del(.domain)]}}
    ' <<<"$E2E_EDGE")"
    values+=(-f -)
  fi
  [[ ! -s "$E2E_SNAPSHOT_VALUES" ]] || values+=(-f "$E2E_SNAPSHOT_VALUES")
  while IFS= read -r override; do
    [[ -z "$override" ]] || values+=(-f "$override")
  done <"$E2E_OVERRIDE_LIST"

  local parent labels
  parent="$(helm template e2e "$E2E_DIR/.." -n "$NAMESPACE" "${values[@]}" <<<"$attachment" |
    kubectl -n "$NAMESPACE" create --dry-run=client -f - -o json |
    jq -sce --arg ns "$NAMESPACE" --arg context "$E2E_EXISTING_CONTEXT" '
      [.[] | (.items // [.])[]] as $objects
      | if $context != "" then
          [$objects[] | select(.metadata.namespace != $ns) | .kind + "/" + .metadata.name]
          | if length > 0 then error("chart resources must fit inside the test namespace: " + join(", ")) else . end
        else [] end
      | [$objects[] | select(.kind == "GRPCRoute" and .metadata.name == "e2e-lightwalletd-grpc")][0].spec
      | .parentRefs[0] + {host: .hostnames[0]}
      | .namespace //= $ns
      | if .name and .sectionName and .host then {name, namespace, sectionName, host}
        else error("set the GRPCRoute hostname and Gateway parent name, namespace, and sectionName") end
    ')"

  kubectl --request-timeout=10s -n "$(jq -r .namespace <<<"$parent")" get gateway "$(jq -r .name <<<"$parent")" -o json |
    jq -ce --argjson parent "$parent" --arg ns "$NAMESPACE" '
      [.spec.listeners[] | select(.name == $parent.sectionName and .protocol == "HTTPS" and .tls.mode == "Terminate")]
      | if length == 1 then .[0] else error("expected one terminating HTTPS listener for the GRPCRoute parent") end
      | (.hostname // "" | ltrimstr("*.")) as $domain
      | if ((.hostname // "") | startswith("*.")) and ($parent.host | split(".")[1:] | join(".")) == $domain
        then . else error("GRPCRoute hostname must be covered by the selected wildcard listener") end
      | (.allowedRoutes.namespaces // {}) as $namespaces
      | $parent + {port, labels: (
          if $namespaces.from == "All" or (($namespaces.from // "Same") == "Same" and $parent.namespace == $ns) then {}
          elif $namespaces.from == "Selector" and ($namespaces.selector.matchExpressions // [] | length) == 0
            and ($namespaces.selector.matchLabels // {} | has("zcash-stack-e2e/run") | not)
          then ($namespaces.selector.matchLabels // {})
          else error("unsupported route namespace selector on listener " + .name) end)}
    ' >"$endpoint"
  mapfile -t labels < <(jq -r '.labels | to_entries[] | "\(.key)=\(.value)"' "$endpoint")
  if (("${#labels[@]}" > 0)); then
    owned_namespace
    kubectl --request-timeout=10s label namespace "$NAMESPACE" "${labels[@]}"
  fi
  owned_namespace
  exec helm install e2e "$E2E_DIR/.." -n "$NAMESPACE" "${values[@]}" <<<"$attachment"
}

grpc() (
  local authority=$1 method=$2 data=${3:-} namespace gateway port host service log pid local_port=
  IFS=$'\t' read -r namespace gateway port host < <(jq -r '[.namespace, .name, .port, .host] | @tsv' "$endpoint") || return
  if [[ "$authority" == unknown ]]; then
    authority="unrouted-$NAMESPACE.${host#*.}"
  else
    authority="$host"
  fi

  service="$(kubectl -n envoy-gateway-system get service \
    -l "gateway.envoyproxy.io/owning-gateway-name=$gateway,gateway.envoyproxy.io/owning-gateway-namespace=$namespace" \
    -o name)" || return
  if [[ -z "$service" || "$service" == *$'\n'* ]]; then
    printf 'Expected one Envoy Service for Gateway %s/%s.\n' "$namespace" "$gateway" >&2
    return 1
  fi

  log="$(mktemp "${E2E_OVERRIDE_LIST%/*}/forward.XXXXXXXX")" || return
  kubectl -n envoy-gateway-system port-forward --address 127.0.0.1 "$service" ":$port" >"$log" 2>&1 &
  pid=$!
  # The process and its output file belong to this one RPC call.
  # shellcheck disable=SC2064
  trap "kill $pid 2>/dev/null || true; wait $pid 2>/dev/null || true; rm -f $(printf '%q' "$log")" EXIT
  trap 'exit 143' TERM
  local deadline=$((SECONDS + 10))
  until [[ -n "$local_port" ]]; do
    if ! kill -0 "$pid" 2>/dev/null || ((SECONDS >= deadline)); then
      cat "$log" >&2
      return 1
    fi
    local_port="$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) -> .*/\1/p' "$log")"
    [[ -n "$local_port" ]] || sleep 0.2
  done

  local args=(-authority "$authority" -connect-timeout 5 -max-time 20)
  [[ -z "${E2E_CA_FILE:-}" ]] || args+=(-cacert "$E2E_CA_FILE")
  [[ -z "$data" ]] || args+=(-d "$data")
  local address="127.0.0.1:$local_port"
  # grpcurl 1.9.4 writes descriptors from describe, but not from a method invocation.
  if [[ "$1" == known && "$method" == GetLightdInfo ]]; then
    grpcurl "${args[@]}" -protoset-out "$protoset" "$address" describe "$SERVICE" >/dev/null || return
  fi
  [[ "$1" != unknown ]] || args+=(-protoset "$protoset")
  grpcurl "${args[@]}" "$address" "$SERVICE/$method"
)

rpc() {
  local method=$1 params=${2:-'[]'}
  kubectl -n "$NAMESPACE" --request-timeout=25s exec zebra-0 -c zebra -- curl -fsS -m 20 \
    -H 'content-type: application/json' \
    --data-binary "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}" \
    http://127.0.0.1:18232
}

retry() {
  local seconds=$1 result
  shift
  local deadline=$((SECONDS + seconds))
  until result="$("$@" 2>&1)"; do
    if ((SECONDS >= deadline)); then
      printf 'Timed out waiting for %s. Last response:\n%s\n' "$*" "$result" >&2
      return 1
    fi
    sleep 3
  done
  printf '%s\n' "$result"
}

height() {
  rpc getblockcount | jq -er '.result | numbers'
}

height_at_least() {
  local actual
  actual="$(height)" || return
  if ((actual < $1)); then
    printf 'Zebra height %s, waiting for %s.\n' "$actual" "$1" >&2
    return 1
  fi
}

persisted() {
  local file
  file="$(kubectl -n "$NAMESPACE" --request-timeout=20s exec zebra-0 -c zebra -- \
    find /var/cache/zebrad-cache/non_finalized_state -name "$1" -size +0)" || return
  [[ -n "$file" ]] || { printf 'Zebra has not persisted block %s.\n' "$1" >&2; return 1; }
}

cache_entries() {
  local bytes
  bytes="$(kubectl -n "$NAMESPACE" --request-timeout=15s exec lightwalletd-0 -c lightwalletd -- \
    sh -c 'wc -c </srv/lightwalletd/db_volume/db/test/lengths')" || return
  printf '%s\n' "$((bytes / 4))"
}

cache_at_least() {
  local entries
  entries="$(cache_entries)" || return
  printf 'lightwalletd cache: %s entries, expected at least %s.\n' "$entries" "$1"
  ((entries >= $1))
}

cache() {
  local baseline
  if [[ "$E2E_NETWORK" == regtest ]]; then
    retry 120 cache_at_least "$(($1 + 1))"
  else
    baseline="$(retry 30 cache_entries)"
    retry 120 cache_at_least "$((baseline + 1))"
  fi
}

advance() {
  local blocks=$1 regtest_baseline=$2 before end actual hash
  before="$(height)"
  end=$((before + blocks))
  if [[ "$E2E_NETWORK" == regtest ]]; then
    if ((before != regtest_baseline)); then
      printf 'Expected Regtest height %s before mining, found %s.\n' "$regtest_baseline" "$before" >&2
      return 1
    fi
    rpc generate "[$blocks]" | jq -e --argjson n "$blocks" '.result | arrays | length == $n' >/dev/null
    actual="$(height)"
    if ((actual != end)); then
      printf 'Zebra reached %s, expected %s after mining %s blocks.\n' "$actual" "$end" "$blocks" >&2
      return 1
    fi
  else
    retry 1200 height_at_least "$end" >/dev/null
  fi
  hash="$(rpc getblockhash "[$end]" | jq -er '.result | strings')"
  jq -n --argjson start "$((before + 1))" --argjson end "$end" --arg hash "$hash" \
    '{start: $start, end: $end, hash: $hash, heights: [range($start; $end + 1)]}'
}

latest_at_height() {
  local response
  response="$(grpc known GetLatestBlock)" || return
  jq -e --argjson end "$1" --arg network "$E2E_NETWORK" '
    (.height | tonumber) as $height
    | if $network == "regtest" then $height == $end else $height >= $end end
  ' <<<"$response" >/dev/null || {
    printf 'GetLatestBlock returned %s, waiting for height %s.\n' "$response" "$1" >&2
    return 1
  }
  printf '%s\n' "$response"
}

block_range() {
  local request
  request="$(jq -n --arg start "$1" --arg end "$2" '{start: {height: $start}, end: {height: $end}}')" || return
  grpc known GetBlockRange "$request" | jq -cs 'map(.height | tonumber)'
}

case "${1:-}" in
  install) install ;;
  uninstall)
    # Chainsaw skips its own deletion but still calls explicit cleanup scripts.
    if [[ "${E2E_KEEP:-false}" != true ]]; then
      owned_namespace
      exec helm uninstall e2e -n "$NAMESPACE" --ignore-not-found --wait --timeout 2m
    fi ;;
  edge) cat "$endpoint" ;;
  gateway)
    if [[ -s "$endpoint" ]]; then
      kubectl --request-timeout=10s -n "$(jq -r .namespace "$endpoint")" \
        get gateway "$(jq -r .name "$endpoint")" -o yaml
    fi ;;
  persisted)
    if [[ "$E2E_NETWORK" == regtest ]]; then retry 60 persisted "$2"; fi ;;
  cache) cache "$2" ;;
  info) retry 120 grpc known GetLightdInfo ;;
  unknown-host) grpc unknown GetLightdInfo ;;
  rpc) shift; rpc "$@" ;;
  advance) shift; advance "$@" ;;
  latest) retry 180 latest_at_height "$2" ;;
  range) retry 180 block_range "$2" "$3" ;;
  *) printf 'Unknown E2E helper action: %s\n' "${1:-<missing>}" >&2; exit 2 ;;
esac
