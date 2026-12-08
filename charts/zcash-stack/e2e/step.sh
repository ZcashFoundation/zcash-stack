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
  local mode=$1 values=() attachment='{}' override objects
  if [[ "$E2E_NETWORK" == private ]]; then
    values+=(-f "$E2E_DIR/../examples/zebra-private-testnet.yaml"
      -f "$E2E_DIR/../examples/dns-seeder-private-testnet.yaml")
  fi
  values+=(-f values.yaml -f "$E2E_DIR/networks/$E2E_NETWORK.yaml")
  if [[ "$mode" == gateway && -n "${E2E_EDGE:-}" ]]; then
    attachment="$(jq -c --arg ns "$NAMESPACE" '
      {gatewayApi: {hostnames: [$ns + "." + .domain], parentRefs: [del(.domain)]}}
    ' <<<"$E2E_EDGE")"
    values+=(-f -)
  fi
  [[ ! -s "$E2E_SNAPSHOT_VALUES" ]] || values+=(-f "$E2E_SNAPSHOT_VALUES")
  while IFS= read -r override; do
    [[ -z "$override" ]] || values+=(-f "$override")
  done <"$E2E_OVERRIDE_LIST"

  if [[ "$mode" == gateway || -n "$E2E_EXISTING_CONTEXT" ]]; then
    objects="$(helm template e2e "$E2E_DIR/.." -n "$NAMESPACE" "${values[@]}" <<<"$attachment" |
      kubectl -n "$NAMESPACE" create --dry-run=client -f - -o json |
      jq -sc '[.[] | (.items // [.])[]]')"
  fi
  if [[ -n "$E2E_EXISTING_CONTEXT" ]]; then
    jq -e --arg ns "$NAMESPACE" '
      [.[] | select(.metadata.namespace != $ns) | .kind + "/" + .metadata.name]
      | if length > 0 then error("chart resources must fit inside the test namespace: " + join(", ")) else true end
    ' <<<"$objects" >/dev/null
  fi
  if [[ "$mode" == gateway ]]; then
    attach_gateway "$objects"
  fi
  owned_namespace
  exec helm install e2e "$E2E_DIR/.." -n "$NAMESPACE" "${values[@]}" <<<"$attachment"
}

attach_gateway() {
  local parent labels
  parent="$(jq -ce --arg ns "$NAMESPACE" '
    [.[] | select(.kind == "GRPCRoute" and .metadata.name == "e2e-lightwalletd-grpc")][0].spec
    | .parentRefs[0] + {host: .hostnames[0]}
    | .namespace //= $ns
    | if .name and .sectionName and .host then {name, namespace, sectionName, host}
      else error("set the GRPCRoute hostname and Gateway parent name, namespace, and sectionName") end
  ' <<<"$1")"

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
}

grpc() (
  local authority=$1 method=$2 data=${3:-} namespace gateway port host forward_namespace service log pid local_port=
  local args=(-connect-timeout 5 -max-time 20)
  if [[ -s "$endpoint" ]]; then
    IFS=$'\t' read -r namespace gateway port host < <(jq -r '[.namespace, .name, .port, .host] | @tsv' "$endpoint") || return
    if [[ "$authority" == unknown ]]; then
      authority="unrouted-$NAMESPACE.${host#*.}"
    else
      authority="$host"
    fi
    forward_namespace=envoy-gateway-system
    service="$(kubectl -n "$forward_namespace" get service \
      -l "gateway.envoyproxy.io/owning-gateway-name=$gateway,gateway.envoyproxy.io/owning-gateway-namespace=$namespace" \
      -o name)" || return
    if [[ -z "$service" || "$service" == *$'\n'* ]]; then
      printf 'Expected one Envoy Service for Gateway %s/%s.\n' "$namespace" "$gateway" >&2
      return 1
    fi
    args+=(-authority "$authority")
    [[ -z "${E2E_CA_FILE:-}" ]] || args+=(-cacert "$E2E_CA_FILE")
  else
    # No route was attached, so call lightwalletd's plaintext Service directly.
    forward_namespace=$NAMESPACE service=service/lightwalletd port=9067
    args+=(-plaintext)
  fi

  log="$(mktemp "${E2E_OVERRIDE_LIST%/*}/forward.XXXXXXXX")" || return
  kubectl -n "$forward_namespace" port-forward --address 127.0.0.1 "$service" ":$port" >"$log" 2>&1 &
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
  local method=$1 params=${2:-'[]'} pod=${3:-zebra-0} port=18232
  [[ "$E2E_NETWORK" != mainnet ]] || port=8232
  # Auth credentials always go to curl via `-K -` on stdin so they never appear in argv or exec audit logs.
  local -a curl_args=(
    -fsS -m 20
    -H 'content-type: application/json'
    --data-binary "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$method\",\"params\":$params}"
    "http://127.0.0.1:$port"
  )
  if [[ -n "${RPCUSER:-}" && -n "${RPCPASSWORD:-}" ]]; then
    local esc_user esc_pass
    esc_user=${RPCUSER//\\/\\\\}
    esc_user=${esc_user//\"/\\\"}
    esc_pass=${RPCPASSWORD//\\/\\\\}
    esc_pass=${esc_pass//\"/\\\"}
    printf 'user = "%s:%s"\n' "$esc_user" "$esc_pass" | \
      kubectl -n "$NAMESPACE" --request-timeout=25s exec -i "$pod" -c zebra -- \
      curl -K - "${curl_args[@]}"
    return
  fi
  # shellcheck disable=SC2016 # The pod's shell expands the static/cookie paths and arguments.
  kubectl -n "$NAMESPACE" --request-timeout=25s exec "$pod" -c zebra -- sh -c '
    cookie=/var/run/auth/.cookie
    if [ -n "${ZEBRA_RPC__RPC_USER:-}" ] && [ -n "${ZEBRA_RPC__RPC_PASSWORD_FILE:-}" ] && [ -r "$ZEBRA_RPC__RPC_PASSWORD_FILE" ]; then
      pw="$(tr -d "\r\n" < "$ZEBRA_RPC__RPC_PASSWORD_FILE")"
      printf "user = \"%s:%s\"\n" \
        "$(printf "%s" "$ZEBRA_RPC__RPC_USER" | sed "s/\\\\/\\\\\\\\/g; s/\"/\\\\\"/g")" \
        "$(printf "%s" "$pw" | sed "s/\\\\/\\\\\\\\/g; s/\"/\\\\\"/g")" | curl -K - "$@"
    elif [ -e "$cookie" ]; then
      printf "user = \"%s\"\n" "$(cat "$cookie")" | curl -K - "$@"
    else
      curl "$@"
    fi' rpc "${curl_args[@]}"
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

private_mesh() {
  local pods pod peers siblings
  pods="$(kubectl -n "$NAMESPACE" --request-timeout=10s get pods -l app=zebra -o json)" || return
  for pod in zebra-0 zebra-1 zebra-2; do
    siblings="$(jq -c --arg pod "$pod" '
      [.items[] | select(.metadata.name != $pod) | .status.podIP | strings] | unique
    ' <<<"$pods")" || return
    peers="$(rpc getpeerinfo '[]' "$pod")" || return
    # getpeerinfo lists recently live peers, so it can still report a replaced pod's
    # old IP, and a current IP whose link has stalled. Shared tips prove propagation.
    jq -e --arg pod "$pod" --argjson siblings "$siblings" '
      [.result[] | select(.connection_state == "connected") | .addr | sub(":[0-9]+$"; "")] | unique as $connected
      | if ($siblings | length) == 2 and all($siblings[]; . as $ip | $connected | index($ip) != null)
        then true else error("\($pod) connected to \($connected), expected both siblings \($siblings)") end
    ' <<<"$peers" >/dev/null || return
  done
}

private_tip() {
  local height=$1 hash=$2 pod
  for pod in zebra-0 zebra-1 zebra-2; do
    rpc getblockchaininfo '[]' "$pod" | jq -e --arg pod "$pod" --argjson height "$height" --arg hash "$hash" '
      if .result.blocks == $height and .result.bestblockhash == $hash then true
      else error("\($pod) expected tip \($height) \($hash), got \(.result // .error)") end
    ' >/dev/null || return
  done
}

private_cache_tip() {
  local height=$1 hash=$2
  kubectl -n "$NAMESPACE" --request-timeout=10s logs zebra-0 -c zebra |
    grep -F "loaded Zebra state cache chain_tip=Some((block::Hash(\"$hash\"), Height($height)))"
}

block_template() {
  rpc getblocktemplate | jq -e '.result.height | numbers'
}

submit_genesis() {
  local hex
  hex="$(tr -d '\r\n' <"$E2E_DIR/../examples/testnet-genesis.hex")"
  rpc submitblock "[\"$hex\"]"
}

private_generate() {
  local blocks=$1 response deadline=$((SECONDS + 90))
  # getblocktemplate can answer before generate's mempool check succeeds.
  while true; do
    response="$(rpc generate "[$blocks]")"
    if ! jq -e '.error.message // "" | contains("mempool is not active")' <<<"$response" >/dev/null ||
      ((SECONDS >= deadline)); then
      printf '%s\n' "$response"
      return
    fi
    sleep 3
  done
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

# The chain name that Zebra and lightwalletd report. Regtest and custom Testnets report test.
chain_name() {
  if [[ "$E2E_NETWORK" == mainnet ]]; then echo main; else echo test; fi
}

cache_entries() {
  local bytes
  bytes="$(kubectl -n "$NAMESPACE" --request-timeout=15s exec lightwalletd-0 -c lightwalletd -- \
    sh -c "wc -c </srv/lightwalletd/db_volume/db/$(chain_name)/lengths")" || return
  printf '%s\n' "$((bytes / 4))"
}

cache_at_least() {
  local entries
  entries="$(cache_entries)" || return
  printf 'lightwalletd cache: %s entries, expected at least %s.\n' "$entries" "$1"
  ((entries >= $1))
}

# lightwalletd's cache starts at height 0 and stays contiguous, so it holds a height
# once it has one more entry than that height.
cache_holds() {
  retry 120 cache_at_least "$(($1 + 1))"
}

# A freshly installed lightwalletd ingests public Testnet from genesis one block at a
# time, so the Testnet tier only checks that the count grows.
cache() {
  local baseline
  if [[ "$E2E_NETWORK" == regtest ]]; then
    cache_holds "$1"
  else
    baseline="$(retry 30 cache_entries)" || return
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
  jq -nc --argjson start "$((before + 1))" --argjson end "$end" --arg hash "$hash" \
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

# Compact blocks carry the hash in internal byte order, and Zebra's RPC shows it reversed.
lightwalletd_hash() {
  local height=$1 block hash expected
  block="$(grpc known GetBlock "{\"height\": \"$height\"}")" || return
  hash="$(jq -er --argjson height "$height" 'select((.height | tonumber) == $height) | .hash' <<<"$block" |
    base64 -d | od -An -v -tx1 -w1 | tac | tr -d ' \n')" || return
  expected="$(rpc getblockhash "[$height]" | jq -er '.result | strings')" || return
  if [[ "$hash" != "$expected" ]]; then
    printf 'lightwalletd block %s has hash %s, Zebra has %s.\n' "$height" "$hash" "$expected" >&2
    return 1
  fi
  printf '%s\n' "$hash"
}

zebra_chain() {
  rpc getblockchaininfo | jq -e --arg chain "$(chain_name)" '
    if .result.chain == $chain then true else error("Zebra reports chain \(.result.chain), expected \($chain)") end
  ' >/dev/null
}

zebra_tip() {
  rpc getblockchaininfo | jq -ec '.result | {chain, blocks, bestblockhash, estimatedheight}
    | if .estimatedheight - .blocks < 10 then .
      else error("Zebra is at height \(.blocks), more than 10 blocks below its estimated tip \(.estimatedheight)") end'
}

connected_peers() {
  rpc getpeerinfo | jq -e --argjson min "$1" '
    [.result[] | select(.connection_state == "connected")] | length
    | if . >= $min then true else error("Zebra has \(.) connected peers, expected at least \($min)") end
  ' >/dev/null
}

seeder_client() {
  kubectl -n "$NAMESPACE" --request-timeout=15s exec dns-client -c client -- "$@"
}

seeder_health() {
  seeder_client curl -fsS -m 5 -o /dev/null -w '%{http_code}\n' \
    "http://dns-seeder-0.dns-seeder-headless.$NAMESPACE.svc:8080/health"
}

seeder_dig() {
  seeder_client dig "@dns-seeder.$NAMESPACE.svc" -p 53 +time=3 +tries=2 +norecurse \
    +noall +comments +answer "$@" |
    awk '
      /^;; ->>HEADER<<-/ { split($6, code, ","); status = code[1] }
      /^;; flags:/ {
        authority = ""
        for (i = 3; i <= NF; i++) if ($i ~ /^aa;?$/ && status == "NOERROR") authority = " aa"
        print status authority
      }
      /^[^;[:space:]]/ { $1 = $1; print }
    '
}

seeder_dns() {
  local transport=(+notcp +ignore)
  if [[ "$1" == tcp ]]; then
    transport=(+tcp)
  fi
  seeder_dig "${transport[@]}" seed.example.com. SOA
  seeder_dig "${transport[@]}" seed.example.com. NS
  seeder_dig "${transport[@]}" outside.example.com. SOA
}

seeder_ready() {
  seeder_client curl -sS -m 5 "http://dns-seeder-0.dns-seeder-headless.$NAMESPACE.svc:8080/ready"
}

# Zeeder answers in random order, so compare sorted records with the pods' addresses.
seeder_peers() {
  local transport=(+notcp +ignore) expected answer
  [[ "$1" != tcp ]] || transport=(+tcp)
  expected="$(kubectl -n "$NAMESPACE" --request-timeout=10s get pods -l app=zebra -o json | jq -er '
    [.items[].status.podIP | strings] | sort
    | if length == 3 then "NOERROR aa", (.[] | "seed.example.com. 600 IN A \(.)")
      else error("expected three Zebra pod addresses, got \(.)") end')" || return
  answer="$(seeder_dig "${transport[@]}" seed.example.com. A |
    { IFS= read -r status; printf '%s\n' "$status"; LC_ALL=C sort; })" || return
  if [[ "$answer" != "$expected" ]]; then
    printf 'Zeeder answered:\n%s\nExpected the Zebra pod addresses:\n%s\n' "$answer" "$expected" >&2
    return 1
  fi
  printf '%s\n' "$answer"
}

# Renders and creates the stateJob PersistentVolumeClaim and Job from the chart template.
state_job_apply() {
  local name=$1 values_json=$2 files=()
  [[ -z "${E2E_STATE_JOB:-}" ]] || files+=(-f "$E2E_STATE_JOB")
  jq 'del(.. | select(. == null))
    | del(.stateJob.resources[] | select(. == {}))
    | del(.stateJob.resources | select(. == {}))' <<<"$values_json" |
    helm template "$name" "$E2E_DIR/.." \
      --namespace "$NAMESPACE" \
      --show-only templates/state-job.yaml \
      "${files[@]}" -f - |
    kubectl -n "$NAMESPACE" create -f -
}

# Prints what the state-job template needs to import a ready VolumeSnapshot into the test
# namespace. Reads the snapshot, its content, and the clone's StorageClass, and changes nothing.
snapshot_source() {
  local source=$1 storage_class=$2 snapshot content class
  [[ "$source" =~ ^[a-z0-9.-]+/[a-z0-9.-]+$ ]] || {
    printf 'Expected the source snapshot as NAMESPACE/NAME, got %s.\n' "$source" >&2
    return 1
  }
  snapshot="$(kubectl --request-timeout=10s -n "${source%/*}" get volumesnapshot "${source#*/}" -o json)" || return
  content="$(jq -er --arg source "$source" '
    if .status.readyToUse == true and (.status.boundVolumeSnapshotContentName | type) == "string"
      and (.status.restoreSize | type) == "string"
    then .status.boundVolumeSnapshotContentName
    else error("VolumeSnapshot \($source) is not ready to use: \(.status // {})") end
  ' <<<"$snapshot")" || return
  class="$(kubectl --request-timeout=10s get storageclass "$storage_class" -o json)" || return
  kubectl --request-timeout=10s get volumesnapshotcontent "$content" -o json |
    jq -ec --argjson snapshot "$snapshot" --argjson class "$class" '
      (.status.snapshotHandle // .spec.source.snapshotHandle) as $handle
      | if ($handle | type) != "string" then error("VolumeSnapshotContent \(.metadata.name) has no snapshot handle")
        elif $class.provisioner != .spec.driver then
          error("StorageClass \($class.metadata.name) provisions with \($class.provisioner), but the snapshot belongs to \(.spec.driver)")
        # A retained clone would leave a full-size volume behind after every run.
        elif ($class.reclaimPolicy // "Delete") != "Delete" then
          error("StorageClass \($class.metadata.name) retains volumes; use one with reclaimPolicy Delete")
        else {
          driver: .spec.driver,
          snapshotHandle: $handle,
          restoreSize: $snapshot.status.restoreSize,
          sourceVolumeMode: .spec.sourceVolumeMode,
          volumeSnapshotClassName: .spec.volumeSnapshotClassName
        } end
    '
}

# Saves the Job's log as evidence next to the JUnit report and prints its end.
state_log() {
  local log="$E2E_DIR/reports/$E2E_RUN_ID-$1.log"
  if kubectl -n "$NAMESPACE" --request-timeout=10s get job "$1" -o json | jq -e '
    .status.conditions // [] | any(.type == "Failed" and .status == "True" and .reason == "DeadlineExceeded")
  ' >/dev/null; then
    printf 'Job %s passed its deadline, so the Job controller deleted its pod and log.\n' "$1"
    return
  fi
  kubectl -n "$NAMESPACE" --request-timeout=60s logs "job/$1" >"$log" || return
  printf 'Saved the Job log to %s. Its last lines:\n' "$log"
  tail -n 20 "$log"
}

case "${1:-}" in
  install) install gateway ;;
  install-direct) install direct ;;
  seeder-health) retry 180 seeder_health ;;
  seeder-dns) seeder_dns "$2" ;;
  seeder-ready) seeder_ready ;;
  seeder-peers) retry 180 seeder_peers "$2" ;;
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
    if [[ "$E2E_NETWORK" != testnet ]]; then retry 60 persisted "$2"; fi ;;
  private-mesh) retry 180 private_mesh ;;
  private-tip) retry 90 private_tip "$2" "$3" ;;
  private-cache-tip) private_cache_tip "$2" "$3" ;;
  block-template) retry 90 block_template ;;
  submit-genesis) submit_genesis ;;
  private-generate) private_generate "$2" ;;
  cache) cache "$2" ;;
  cache-holds) cache_holds "$2" ;;
  # A wrong chain fails at once. A public chain can pause between blocks, so wait for the tip.
  chain) zebra_chain && retry 1200 zebra_tip ;;
  peers) retry 120 connected_peers "$2" ;;
  lightwalletd-hash) retry 60 lightwalletd_hash "$2" ;;
  info) retry 120 grpc known GetLightdInfo ;;
  unknown-host) grpc unknown GetLightdInfo ;;
  rpc) shift; rpc "$@" ;;
  advance) shift; advance "$@" ;;
  latest) retry 180 latest_at_height "$2" ;;
  range) retry 180 block_range "$2" "$3" ;;
  state-job-apply) state_job_apply "$2" "$3" ;;
  snapshot-source) snapshot_source "$2" "$3" ;;
  state-log) state_log "$2" ;;
  *) printf 'Unknown E2E helper action: %s\n' "${1:-<missing>}" >&2; exit 2 ;;
esac
