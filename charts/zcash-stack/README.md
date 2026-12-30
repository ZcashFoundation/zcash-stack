[![Artifact Hub](https://img.shields.io/endpoint?url=https://artifacthub.io/badge/repository/zcash)](https://artifacthub.io/packages/search?repo=zcash)

# Zcash Stack Helm Chart

Deploys Zcash infrastructure on Kubernetes, including Zebra and Zakura validator nodes,
lightwalletd, Zaino, Zinder, and an optional block explorer and Tor hidden service.

The chart uses ClusterIP Services by default. For public endpoints, attach Gateway API v1
routes to your cluster's Gateway. Existing installations can keep their Ingress settings.

The zec.rocks lightwalletd servers all run from this chart, load balanced with HAProxy
on Fly.io; see the [zecrocks repo](https://github.com/zecrocks/zecrocks) for that side.
Funded by [Zcash Community Grants](https://zcashcommunitygrants.org/).

> Upgrading from a 0.0.x release? The values structure changed in 0.1.0 (standard
> Ingress + cert-manager replaced the custom Traefik setup). Read
> [MIGRATION.md](./MIGRATION.md) before running `helm upgrade`.

## Prerequisites

Install a StorageClass for persistent workloads. If you expose public endpoints, follow
the Gateway API or legacy Ingress setup and point DNS at the resulting address.

### Gateway API

Install the Gateway API v1 CRDs and a compatible controller. Create a Gateway with an HTTPS
listener, a TLS certificate covering your route hostnames, and permission for Routes in the
release namespace. Point DNS at its published address. The chart creates the Routes.

```yaml
gatewayApi:
  enabled: true
  parentRefs:
    - name: zcash
      namespace: gateway-system
      sectionName: https
  grpc:
    lightwalletd:
      enabled: true
      hostnames: [wallet.example.com]
      envoyGateway:
        requestTimeout: 0s
```

Each route needs both its own `enabled` flag and its backend workload enabled. Set
`parentRefs` and `hostnames` on a route to override the common values. Give catch-all
routes distinct hostnames on a shared listener. Some controllers reject an HTTPRoute and
a GRPCRoute whose hostnames overlap.

| Route values | Backend |
|---|---|
| `gatewayApi.grpc.lightwalletd`, `gatewayApi.grpc.zaino` | Wallet gRPC at the configured Service port |
| `gatewayApi.grpc.zinder` | Lightwalletd-compatible gRPC on 9067 |
| `gatewayApi.grpc.zinderQuery` | Native wallet query gRPC on 9102 |
| `gatewayApi.grpc.zinderExplorer` | Explorer gRPC on 9068 |
| `gatewayApi.http.explorer`, `gatewayApi.http.webzjs` | Web UI at the configured Service port |
| `gatewayApi.http.zinder` | Cipherscan HTTP on 9070 |

The WebZjs route sends the configured path prefixes to the gRPC-Web proxy when
`grpcweb.enabled` is true. The gRPC Services advertise plaintext HTTP/2 with
`kubernetes.io/h2c`. On Envoy Gateway v1.10, set a gRPC route's
`envoyGateway.requestTimeout: "0s"` to disable the default request timeout for long
streams. This setting creates a BackendTrafficPolicy and requires Envoy Gateway's CRD.
[Gateway API GRPCRoute](https://gateway-api.sigs.k8s.io/reference/api-types/grpcroute/)
and the [Envoy Gateway gRPC timeout guide](https://gateway.envoyproxy.io/v1.10/tasks/traffic/grpc-timeouts/)
describe listener and timeout behavior.

### Legacy Ingress

Set `<workload>.ingress.enabled: true` to use the existing Ingress templates.
The chart emits a standard `networking.k8s.io/v1` Ingress and defaults to the `nginx`
class. ingress-nginx handles gRPC (lightwalletd/zaino) consistently across all three
platforms. `ingress.className` and `ingress.annotations` are configurable if you prefer
another controller.

```bash
helm upgrade --install ingress-nginx ingress-nginx \
  --repo https://kubernetes.github.io/ingress-nginx \
  --namespace ingress-nginx --create-namespace
```

- k3s bundles Traefik. Either install k3s with `--disable traefik` (so ingress-nginx
  owns 80/443), or keep Traefik and set `ingress.className: traefik` (gRPC annotations
  differ between controllers).
- On GKE the install above provisions an external L4 LoadBalancer in front of nginx.
  The GKE-native `gce` ingress class does not support the `backend-protocol: GRPC`
  annotation, so lightwalletd/zaino need ingress-nginx, not the default GCE ingress.

#### Automatic TLS with cert-manager and a ClusterIssuer

```bash
helm upgrade --install cert-manager cert-manager \
  --repo https://charts.jetstack.io \
  --namespace cert-manager --create-namespace \
  --set crds.enabled=true \
  --set global.leaderElection.namespace=cert-manager   # required on GKE Autopilot

# Edit the email, then apply (test against Let's Encrypt staging first):
kubectl apply -f examples/cluster-issuer.yaml
```

On GKE Autopilot, set `global.leaderElection.namespace` to a normal namespace as shown.
Autopilot blocks writes to `kube-system`, where cert-manager puts its leader-election
leases by default; without the flag the cainjector never becomes leader, the webhook CA
is never injected, and `ClusterIssuer` creation fails with an x509 "unknown authority"
error. The flag is harmless on k3s and GKE Standard.

The chart references the issuer by name via `<service>.ingress.tls.clusterIssuer`
(default `letsencrypt-prod`). A ClusterIssuer is cluster-scoped, so it's a prerequisite
rather than part of the chart.

To bring your own certificate instead, skip cert-manager and set
`<service>.ingress.tls.secretName` to a pre-created `kubernetes.io/tls` Secret. The chart
references it directly and emits no cert-manager annotation.

### StorageClass

`storageClassName` is set per workload (default empty = cluster default class). Zebra and
Zcashd are IOPS-heavy during the initial sync, so on GKE point them at a provisioned-IOPS
class:

| Platform | zebra (chain) | lightwalletd / zaino (cache) |
|---|---|---|
| k3s on NVMe | `local-path` (k3s default; NVMe already gives high IOPS) | `local-path` |
| GKE Standard / Autopilot | `zcash-hyperdisk-sync` for initial sync, `zcash-hyperdisk-steady` for new steady-state volumes, or PD-SSD on N2 | `premium-rwo` (SSD) or `standard-rwo` |

```bash
# GKE only: create the provisioned-IOPS class once.
kubectl apply -f examples/storageclasses/gke-hyperdisk-sync.yaml
```

The sync class provisions 12,000 IOPS and 400 MiB/s. The steady class provisions
3,000 IOPS and 200 MiB/s. Both retain disks. A StorageClass sets performance at provisioning
time. To tune an existing disk, use your CSI driver's supported modification workflow.
The [GKE Hyperdisk guide](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/persistent-volumes/hyperdisk)
lists supported machine series and volume settings.

For Zebra, Zaino, lightwalletd, Zinder StatefulSets, and zecd, you can set retention
and clone a CSI snapshot by name.

```yaml
zebra:
  storageClassName: zcash-hyperdisk-steady
  persistentVolumeClaimRetentionPolicy:
    whenDeleted: Retain
    whenScaled: Retain
  volumes:
    data:
      dataSource:
        apiGroup: snapshot.storage.k8s.io
        kind: VolumeSnapshot
        name: zebra-checkpoint
```

Kubernetes retains claims by default. Explicit retention requires a cluster that supports
the StatefulSet PVC retention field, stable since Kubernetes 1.32. To delete disks on
sandbox teardown or scale-down, use `Delete` for the appropriate StatefulSet events
together with the `zcash-hyperdisk-sandbox` StorageClass, whose reclaim policy deletes the
disk when Kubernetes deletes its PVC.

Use a ready VolumeSnapshot in the same namespace and a compatible CSI StorageClass.
Set the claim size at least as large as the snapshot restore size. The data source applies
when Kubernetes creates a claim. Kubernetes treats the claim template as immutable, so
use a new StatefulSet or recreate it with a planned volume migration. Disable archive
restore when cloning a CSI snapshot.

GKE disk quota: new projects default to `SSD_TOTAL_GB = 500` and `HDB_TOTAL_GB = 500` per
region, which is too small for chain nodes (each wants ~300-500 GB of fast disk). On
Autopilot the managed node boot disks also draw from `SSD_TOTAL_GB` (pd-ssd and
pd-balanced both count), so prefer Hyperdisk for the chain state: it has a separate
`HDB_TOTAL_GB` counter. Raise `HDB_TOTAL_GB` for your region (e.g. ~1500 for two 500Gi
zebra replicas) under IAM & Admin > Quotas (Service = Compute Engine API). If you skip
this, PVCs get stuck `Pending` with `CreateVolume ... QUOTA_EXCEEDED`.

#### DNS for legacy Ingress

Point an A/AAAA record for each `ingress.hosts` entry at the ingress controller's external
IP:

```bash
kubectl get svc -n ingress-nginx ingress-nginx-controller
```

No DNS yet? Bootstrap TLS with [sslip.io](https://sslip.io), a wildcard-DNS service that
resolves an embedded IP to a hostname: `203-0-113-7.sslip.io` -> `203.0.113.7` (the
dotted form `203.0.113.7.sslip.io` works too). Since the name already resolves to the
node, cert-manager's HTTP-01 challenge validates right away and Let's Encrypt issues a
trusted cert with no DNS record to wait on. List it alongside your branded host so one
cert covers both, and the vanity name takes over once its A record points here:

```yaml
lightwalletd:
  ingress:
    enabled: true
    hosts:
      - na-jfk.metal.zec.rocks     # branded (primary)
      - 203-0-113-7.sslip.io       # always-resolvable bootstrap/fallback
```

Best for new/test/ephemeral nodes. For a permanent endpoint keep the branded host primary,
since cert renewal (~every 60 days) would otherwise depend on sslip.io staying reachable.
Full example: [`examples/sslip-bootstrap.yaml`](../../examples/sslip-bootstrap.yaml).

## Usage

Copy a values file from [examples](../../examples) and adapt its Gateway or Ingress,
DNS, and storage settings. Install chart 0.4.11-zf.1 from the publishing repository owner's
GHCR namespace.

```bash
helm upgrade --install zcash oci://ghcr.io/zecrocks/charts/zcash-stack \
  --version 0.4.11-zf.1 -f examples/gke-zebra-mainnet.yaml
```

For a local checkout, substitute `./charts/zcash-stack` for the OCI reference and
omit `--version`. Log in with `helm registry login ghcr.io` if the OCI package is private.

To verify build provenance, pull the archive and check the publishing repository's
GitHub attestation.

```bash
helm pull oci://ghcr.io/zecrocks/charts/zcash-stack --version 0.4.11-zf.1
gh attestation verify zcash-stack-0.4.11-zf.1.tgz --repo zecrocks/zcash-stack
```

### Upgrading to 0.4.11-zf.1

If you currently use the default lightwalletd or Zaino Ingress, explicitly set
`lightwalletd.ingress.enabled: true` or `zaino.ingress.enabled: true` before upgrading.
Values files that already set these flags keep their existing routes. If you move to
Gateway API, confirm that the new route is accepted and serving before switching DNS
and removing the legacy Ingress.

Legacy `rpc.credentials.rpcUser` and `rpc.credentials.rpcPassword` values still work.
The chart stores them in a Secret. Use an existing Secret to keep credentials out of
Helm values and release history. If you previously stored a real password in Helm
values or a ConfigMap, rotate it when moving to an external Secret. The chart now
generates the explorer's Phoenix session key when no override is supplied. Users with
sessions signed by the former chart default will need to sign in again. If your GitOps
controller renders Helm charts offline, set `explorer.secretKeyBaseSecret.name` to a
pre-provisioned Secret to keep the signing key stable.

### Node RPC credentials

When your backend requires basic authentication, create a Secret in the release namespace
or configure External Secrets Operator to create it. Reference its name and keys.

```yaml
rpc:
  credentials:
    existingSecret: node-rpc
    usernameKey: rpc-user
    passwordKey: rpc-password
```

Lightwalletd and the explorer use the individual Secret keys. If you already store
a complete lightwalletd `zcash.conf` in a Secret, set `existingSecretKey` to its key.
The chart mounts that file read-only. Keep the config's `rpcbind` and `rpcport`
consistent with `lightwalletd.rpcService` and the selected network, because the startup
check uses those values. If the explorer is also enabled, give it the individual
username and password keys in the same Secret. Restart consumers after a credential
rotation so they pick up new values. Zebra's chart default has cookie auth disabled,
so it needs no basic-auth credential.

Zebra 7.3.0 can instead use fixed HTTP Basic credentials. Set `zebra.rpc.staticAuth.enabled: true`
and point `rpc.credentials` at an existing Secret, or set `rpcUser` and `rpcPassword` so the
chart creates one. Store Secret values without trailing newlines (`printf '%s'`): Zebra trims
trailing CR/LF from `rpc_password_file`, while env-based clients such as Zinder and lightwalletd
send the exact Secret bytes. The chart mounts the password file read-only and sets `ZEBRA_RPC__RPC_PASSWORD_FILE`.
Do not set `ZEBRA_RPC__RPC_PASSWORD`; Zebra rejects that variable. Static auth and
`zebra.rpc.enableCookieAuth` cannot both be true. Use static HTTP Basic auth
(`zebra.rpc.staticAuth.enabled: true` and `rpc.credentials`) for Zinder with Zebra.

### Zinder

Set `zinder.enabled: true` to run Zinder `v1.0.0-beta.3` (pinned by digest). Upgrading from
Zinder `0.x` to `1.0` requires building a fresh store. The default preset is now `wallet`,
so deployments needing Explorer or Cipherscan ports (`9068` and `9070`) should set
`zinder.preset: explorer`. The chart emits only the listener environment variables, Service
ports, and Gateway API routes active for the selected mode and preset:

| `zinder.mode` | `zinder.preset` | Exposed ports |
|---|---|---|
| `singlePodStatefulSet` | `light-wallet` | `compat-grpc` (9067), `ops` (9108) |
| `singlePodStatefulSet` | `wallet` | `compat-grpc` (9067), `query-grpc` (9102), `ops` (9108) |
| `singlePodStatefulSet` | `explorer` | `compat-grpc` (9067), `query-grpc` (9102), `explorer-grpc` (9068), `cipherscan-http` (9070), `ops` (9108) |
| `readersDeployment` | `light-wallet`, `wallet` | `compat-grpc` (9067), `query-grpc` (9102), `ops` (9108) |
| `readersDeployment` | `explorer` | `explorer-grpc` (9068), `ops` (9108) |

The recommended way to run Zebra and Zinder together is separate StatefulSets with HTTP
Basic authentication (`zebra.rpc.staticAuth.enabled: true` and `rpc.credentials`). Point
`rpc.credentials.existingSecret` at a pre-created Secret holding `rpc-user` and `rpc-password`
keys without trailing newlines, or set both `rpc.credentials.rpcUser` and
`rpc.credentials.rpcPassword` so the chart creates the Secret. Set `zinder.node.rpcUrl` to
`http://zebra:8232` (or `http://<zebra.name>:18232` on Testnet). To enable Zebra indexer gRPC
streaming, set `zebra.rpc.indexerListenAddr: "0.0.0.0:8155"` and
`zinder.node.indexerGrpcUrl: http://zebra:8155`; the chart adds the `indexer-grpc` port to
the `zebra` Service automatically whenever `indexerListenAddr` binds off loopback. Keep
`zebra.service.type: ClusterIP` when exposing `indexer-grpc` off loopback so a `LoadBalancer`
Service does not publish Zebra's indexer gRPC port externally. Separate
StatefulSets also let you scale and restart Zebra and Zinder independently, and support
`zinder.initSnapshot`.

```yaml
rpc:
  credentials:
    existingSecret: zcash-rpc-credentials

zebra:
  enabled: true
  replicas: 1
  rpc:
    staticAuth:
      enabled: true
    indexerListenAddr: "0.0.0.0:8155"

zinder:
  enabled: true
  mode: singlePodStatefulSet
  preset: wallet
  node:
    rpcUrl: http://zebra:8232
    indexerGrpcUrl: http://zebra:8155
```

To use a separate external validator with HTTP Basic auth, omit `zebra.enabled`, set
`zinder.node.rpcUrl`, and configure `rpc.credentials` the same way. For a standalone
`singlePodStatefulSet` deployment with an empty data volume, `zinder.initSnapshot.enabled: true`
runs `zinder snapshot bootstrap-from-snapshot` in a restricted UID 10001 init container using
either `availabilityUrl` (with optional `minRevision`) or `source`, plus `publicKeys`. Disable
`zinder.initSnapshot.enabled` and upgrade after initial bootstrap completes: the
`v1.0.0-beta.3` image is distroless (no shell), and `bootstrap-from-snapshot` refuses
non-empty canonical stores, so leaving it enabled causes future pod restarts or evictions to
fail in the init container.

`readersDeployment` runs stateless PostgreSQL readers with `serve --readers-only --preset <preset>`
and `ZINDER_STORAGE__ENGINE=postgres`. Supply an already-running writer, a Secret holding
the read-only DSN (`zinder.postgres.existingSecret` and `zinder.postgres.existingSecretKey`),
and a settled-segment store (`zinder.segmentStore.backend`: `s3` or `http`; local `fs` is
rejected because the container runs with `readOnlyRootFilesystem: true` and no shared
segment volume). `wallet` and `light-wallet` readers also require `zinder.node.rpcUrl`;
when `rpc.credentials` is configured, the chart wires HTTP Basic auth to the reader pods too.
Only `explorer` readers can omit `zinder.node.rpcUrl`.

```yaml
rpc:
  credentials:
    existingSecret: zcash-rpc-credentials

zinder:
  enabled: true
  mode: readersDeployment
  preset: wallet
  replicas: 2
  node:
    rpcUrl: http://zebra:8232
  postgres:
    existingSecret: zinder-postgres
    existingSecretKey: url
  segmentStore:
    backend: s3
    endpoint: https://r2.example.com
    bucket: zinder-segments
    existingSecret: zinder-s3
```

For an external cookie-only validator such as Zakura, set `zinder.node.rpcUrl` and
`zinder.node.cookieSecret.name`, keeping the current cookie in its `.cookie` key (or override
`zinder.node.cookieSecret.key`). For Zebra, use HTTP Basic authentication
(`zebra.rpc.staticAuth.enabled: true` with `rpc.credentials`, such as `zcash-rpc-credentials`)
instead of cookie authentication.

For TLS on chart deployments, use the chart's Envoy Gateway API route (`gatewayApi.grpc.zinder`)
or an L7 load balancer: this chart exposes no values for Zinder TLS environment variables or
certificate mounts and renders a `ClusterIP` Service on port `9067` with
`appProtocol: kubernetes.io/h2c`. The chart's Gateway route sets no load-balancing policy, so
for multi-replica `readersDeployment` deployments, operators must add connection affinity via
source-address hashing (for example, Envoy `ring_hash`) or connection-level L4 balancing so
wallet connections stay on one reader; per-client fairness behind a proxy also requires
`ZINDER_LIGHTWALLETD__TRUST_PROXY_CLIENT_ADDRESS=true` (also not exposed by the chart) with a
proxy that overwrites `x-zinder-client-address`. Direct Zinder TLS
(`ZINDER_LIGHTWALLETD__TLS__CERT_PATH` or `ZINDER_LIGHTWALLETD__TLS__CERT_PEM`, and
`ZINDER_LIGHTWALLETD__TLS__KEY_PATH` or `ZINDER_LIGHTWALLETD__TLS__KEY_PEM`, forwarding port
`443 -> 9067`) avoids an HTTP/2 proxy hop and gives per-connection fairness for a single-host
deployment outside this chart (VM or Docker Compose) or via a post-render patch with a
user-managed `443 -> 9067` Service. Separately from TLS, `ZINDER_LIGHTWALLETD__PUBLIC_STATUS=true`
optionally exposes `GET /status` on the gRPC listener.

Turnkey Zinder examples:

| Example | Purpose |
|---|---|
| [`examples/zinder-zebra.yaml`](../../examples/zinder-zebra.yaml) | Separate Zebra 8.0.1 and Zinder v1.0.0-beta.3 StatefulSets using HTTP Basic auth and indexer gRPC |
| [`examples/gke-autopilot-zinder.yaml`](../../examples/gke-autopilot-zinder.yaml) | GKE Autopilot separate StatefulSets using HTTP Basic auth, `zcash-hyperdisk-sync`, and Envoy Gateway gRPC routes |
| [`examples/zinder-standalone.yaml`](../../examples/zinder-standalone.yaml) | Standalone Zinder connecting to an existing validator node using HTTP Basic auth |

See the
[Zinder storage and deployment ADR](https://github.com/ZcashFoundation/zinder/blob/main/docs/adrs/0004-storage-and-deployment-topologies.md)
for runtime availability and the validator RPC dependencies of node-backed methods.

### Private container registries

Create a docker-registry secret in the release namespace and list it under
`global.imagePullSecrets` (applied to every workload; each service also has its own
`imagePullSecrets` that merges with the global list). Also point each
`<service>.image.repository` at your registry.

```bash
kubectl create secret docker-registry regcred \
  --docker-server=registry.example.com \
  --docker-username=USER --docker-password=PASS \
  --namespace=<release-namespace>
```

```yaml
global:
  imagePullSecrets:
    - regcred
zebra:
  image:
    repository: registry.example.com/zfnd/zebra
```

## Recommended instance sizes

Steady-state usage is modest (zebra ~0.1 vCPU / 1.6 GiB, lightwalletd ~0.15 vCPU /
165 MiB), but the initial sync is CPU/IOPS/memory heavy. The full stack (one chain node +
lightwalletd) requests ~1.5 vCPU / 4.5 GiB.

Disk sizing (mainnet, 2026-06): zebra chain state ~260 GiB and growing, lightwalletd cache
~17 GiB. The chart defaults to 500 GiB for chain nodes (zebra) and 40 GiB for
lightwalletd/zaino. All recommended StorageClasses allow online expansion, so you can
start smaller. A full single-node stack wants ~600 GiB of disk.

| Platform | Full stack on one node | Split (chain node / frontends) |
|---|---|---|
| k3s on NVMe (primary) | 8 vCPU / 32 GiB / ~1 TB NVMe, `local-path` | chain: 8c / 32 GiB / 1 TB NVMe; frontends: 4c / 16 GiB |
| GKE Standard | `n4-standard-8` + 500 GiB Hyperdisk Balanced, or `n2-standard-8` + 500 GiB PD-SSD | Separate chain and frontend pools with selectors and tolerations |
| GKE Autopilot | Set requests and select a Hyperdisk-capable machine family, for example `computeClass: Performance` with `cloud.google.com/machine-family: c3`. | Split workloads with requests and node selectors |

The default requests/limits (per workload in `values.yaml`) are GKE-Autopilot compliant:
every request is at least 250m CPU / 512Mi, the memory:CPU ratio stays within 1:1 to
6.5:1, and CPU limits are omitted so sync can burst.

Set a workload's `nodeSelector` and `tolerations` to place its pods. For example,
`nodeSelector.node.kubernetes.io/instance-type` can select a GKE Standard node pool.
The optional `computeClass` value sets the Autopilot
`cloud.google.com/compute-class` node selector. Zebra's `additionalEnv` accepts a map
of environment variable names to values.

## High availability & zero-downtime deployments

- Probes everywhere. Every workload has readiness/liveness probes, and the slow chain
  nodes have generous startup probes so liveness doesn't kill them during a multi-hour
  sync. Readiness gates Service/Ingress membership, so traffic only reaches pods that can
  serve.
- Rolling updates + PodDisruptionBudgets. StatefulSets use `RollingUpdate`; a PDB
  (`minAvailable: 1`) renders automatically only when `replicas > 1` (a PDB on a single
  replica would block node drains).
- Spread across nodes and zones. Each workload sets `topologySpreadConstraints`
  (`<svc>.topologySpread`) over `kubernetes.io/hostname` and
  `topology.kubernetes.io/zone`. The default `ScheduleAnyway` is best-effort, so a
  single-node k3s box still schedules every replica; on a regional GKE cluster the same
  constraints place replicas in different zones. Set `whenUnsatisfiable: DoNotSchedule`
  for strict spreading on multi-node clusters (otherwise the scheduler only softly prefers
  spreading, and Autopilot bin-packs, so co-location is possible).
- lightwalletd / zaino scale horizontally. They're thin caches in front of the chain RPC;
  each replica gets its own cache PVC. Set `replicas: 2` for zero-downtime rolling updates:
  the ingress load-balances gRPC across ready pods and the PDB keeps one available.
- Chain nodes (zebra) are not for load-scaling. Each replica is a full node with its
  own large PVC and its own sync. Run 1 (or 2 for redundancy, at the cost of a second full
  sync) and scale lightwalletd/zaino in front instead.

```bash
# zero-downtime rollout (with replicas: 2)
kubectl rollout restart statefulset/lightwalletd
kubectl rollout status  statefulset/lightwalletd
```

## Resumable snapshot restore

Set `<chain>.initSnapshot.enabled: true` to bootstrap chain state from a published snapshot
instead of a full P2P sync. The restore is idempotent and safe to interrupt, which matters
on GKE where nodes may scale up/down before a sync gets going:

- It writes an in-progress marker before any data and only marks the restore complete after
  extraction succeeds.
- With `resumable: true`, an interrupted HTTPS download continues from the partial archive.
- Existing unmarked data is adopted by default. Set `adoptExisting: false` only to replace it.

Use the SHA-256 published with the archive so the init container verifies it before
extraction. Leave enough capacity for both the archive and the extracted files. The
chart passes the URL, checksum, and strip count into the init container as environment
variables. A non-empty checksum must be 64 hexadecimal characters, and a non-empty URL
must start with `https://`, `http://`, or `gs://`.

```yaml
zebra:
  initSnapshot:
    enabled: true
    url: https://snapshots.example.com/zebra-mainnet.tar
    resumable: true
    sha256: "<publisher-provided 64-character SHA-256>"
```

Replace the example URL and checksum before applying. With resume disabled, HTTPS
downloads stream directly into the extractor. `gs://` downloads use gsutil streaming
and do not support resume. To start fresh, provision a new empty claim.

## Restricted Pod Security

Set `global.podSecurity.restricted: true` to render Restricted Pod Security Standard
fields on Zebra and lightwalletd, including their `detect-public-ip`, `init-rpc`, and
`restore-snapshot` containers. Zebra then runs as UID/GID 10001 even when cookie auth
is off. The pod sets `runAsNonRoot` and the runtime-default seccomp profile, and each
container drops all capabilities.

This mode cannot chown a volume as root. Leave `global.fsGroup.enabled` on, and do not
combine it with a snapshot restore that wipes an existing volume (`adoptExisting: false`),
uses `compression: zstd`, or sets `resumable: true`. Those options need a root init
container, and the chart fails the render instead of emitting `runAsUser: 0`.

## Private Zebra test network

Use a custom Testnet for a private chain shared by several pods. Zebra Regtest
keeps only localhost peers, so Regtest nodes in separate pods cannot peer with
each other. The [three-node example](examples/zebra-private-testnet.yaml) uses a
distinct network magic, in-cluster peers, and proof of work disabled.

From the repository root, install the example into a namespace with a default
StorageClass. If you change the namespace or cluster DNS domain, update the
peer names in the example.

```bash
helm upgrade --install zcash-stack charts/zcash-stack \
  --namespace zcash-private --create-namespace \
  -f charts/zcash-stack/examples/zebra-private-testnet.yaml \
  --wait --timeout 5m
```

`zebra.headlessService.publishNotReadyAddresses` lets the pods resolve each
other before their startup probes pass. `zebra.extraConfig` appends TOML tables
to `zebrad.toml`. Include a table header for each table you add and avoid
redefining tables already emitted by the chart.

On fresh volumes, submit the [Testnet genesis block](examples/testnet-genesis.hex)
to one pod. Zebra 7.1.0 expects custom Testnets to download genesis from a peer.
The included block comes from Zebra's v7.1.0 Testnet test vectors.

```bash
printf '{"jsonrpc":"2.0","id":1,"method":"submitblock","params":["%s"]}\n' \
  "$(cat charts/zcash-stack/examples/testnet-genesis.hex)" | \
  kubectl -n zcash-private exec -i zebra-0 -c zebra -- \
  curl -fsS -H 'Content-Type: application/json' \
  --data-binary @- http://127.0.0.1:18232/
```

A `null` result means Zebra accepted genesis. The other pods download it from
their peers. Wait for `getblocktemplate` to return a template before calling
`generate`. Zebra can take a few seconds to activate its mempool after receiving
genesis. Run `generate` on one pod to mine to the example's `mining.miner_address`.

```bash
kubectl -n zcash-private exec zebra-0 -c zebra -- \
  curl -fsS -H 'Content-Type: application/json' \
  --data-binary '{"jsonrpc":"2.0","id":1,"method":"generate","params":[10]}' \
  http://127.0.0.1:18232/
```

## Contributing inbound P2P (zebra)

By default nodes only make outbound peer connections. To accept inbound P2P and contribute
as a reachable full node, enable `zebra.p2pPublic`: it exposes the P2P port via `hostPort`
and advertises the node's public address (`ZEBRA_NETWORK__EXTERNAL_ADDR`). RPC/metrics stay
pod-internal.

```yaml
zebra:
  p2pPublic:
    enabled: true
    externalAddrFrom: hostIP   # or: nodeExternalIP, loadBalancer
```

- `hostIP` advertises the pod's node IP (`status.hostIP`). Correct on bare-metal / k3s
  where the node's IP is publicly reachable.
- `nodeExternalIP` runs an init container that reads the node's `ExternalIP` from the
  Kubernetes API (for cloud VKE like Vultr, where `status.hostIP` is a private VPC address).
  It adds a small get-nodes `ClusterRole`/`ServiceAccount` and a `kubectl` init container.
- `loadBalancer` accepts inbound peers through a `type: LoadBalancer` Service pinned to a
  reserved static IP (`zebra.p2pPublic.externalIP`). This is the way to do inbound P2P on
  GKE Autopilot, where `hostPort` is blocked. With multiple replicas, the Service and
  advertised address are pinned to ordinal 0. Other replicas still make outbound connections.

`hostPort` means one zebra replica per node, and the node firewall must allow the P2P port
(8233 mainnet / 18233 testnet).

## TLS termination & gRPC

For lightwalletd/zaino (gRPC), TLS terminates at the ingress and plaintext HTTP/2 (h2c)
flows to the pod inside the cluster (lightwalletd keeps `--no-tls-very-insecure`).
ingress-nginx routes by the HTTP/2 `:authority` (Host) header, so several vanity domains
can all point at one lightwalletd via `ingress.hosts`. Keep `pathType: Prefix` / `path: /`;
gRPC method paths require it.

On Traefik (e.g. k3s), Traefik v2's Kubernetes Ingress provider ignores the h2c
backend-scheme annotation, so a plain Ingress returns HTTP 500 on gRPC. Set
`ingress.className: traefik` + `ingress.backendProtocol: GRPC` and the chart emits a native
Traefik `IngressRoute` (`scheme: h2c`) plus a cert-manager `Certificate` for the same hosts.

If a cert-manager HTTP-01 challenge fails on first issuance because of the HTTPS redirect,
validate with `letsencrypt-staging` first, or temporarily set `ingress.tls.sslRedirect:
"false"` until the cert is issued.

## Tor hidden service

The chart can deploy a Tor hidden service that exposes Zaino or Lightwalletd gRPC over an
`.onion` address. Useful when the cluster has no public IP or domain (common for
self-hosted k3s).

```yaml
tor:
  enabled: true
  targetService: zaino        # 'zaino' or 'lightwalletd'
  hiddenServicePort: 443
```

```bash
kubectl exec -it tor-0 -- cat /var/lib/tor/hidden_service/hostname
```

Test with [zecping](https://github.com/zecrocks/zecping) while Tor runs locally:

```bash
./zecping -socks localhost:9150 -addr <your-onion-address>.onion:443
```

Tor keeps its own root chown/chmod init container because its hidden-service directory must
be mode 0700, which `fsGroup` can't set, so it's excluded from `global.fsGroup`.

## Network upgrades

Around a network upgrade (e.g. NU6), nodes may transiently ban peers still on older
versions and stall; zebra logs `chain updates have stalled, state height has not increased
for N minutes` with repeated "banned peer" warnings. Zebra's banlist is in-memory only, so
restarting zebrad clears every ban and re-peers cleanly. Chain data is reused, so there's
no re-sync:

```bash
kubectl delete pod zebra-0
```

### DNS seeder Service

Set `dnsSeeder.service.type: ClusterIP` to expose the DNS seeder within the
cluster. The Service omits `externalTrafficPolicy` in this mode. By default,
the Service is a LoadBalancer with both UDP and TCP on port 53.

### DNS seeder pod annotations

Set `dnsSeeder.podAnnotations` to add annotations to the seeder pods. Quote
every value, because Kubernetes annotation values are strings:

```yaml
dnsSeeder:
  podAnnotations:
    cluster-autoscaler.kubernetes.io/safe-to-evict: "false"
```

This annotation stops the cluster autoscaler from removing the seeder's node
during scale-down. Other evictions, such as `kubectl drain`, ignore it. To keep
the seeder serving through those, run two or more replicas, which adds a
PodDisruptionBudget.

Changing the annotations restarts the seeder pods. The chart sets
`checksum/config` from `dnsSeeder.config` and rejects that key in
`dnsSeeder.podAnnotations`.

### DNS seeder config file

Set `dnsSeeder.config` to the contents of a Zeeder TOML config file. The chart
mounts the file and passes it to Zeeder with `--config`. The chart's `ZEEDER__*`
environment variables, from `dnsSeeder.zones`, `dnsSeeder.env`, and the other
seeder values, override settings in the file.

A custom Testnet zone, such as a zone for a [private test network](#private-zebra-test-network),
can only come from the file. It needs Zeeder 1.9.0 or later, such as the
`zfnd/zeeder:1.9.0` image. The chart's default image is older and rejects the
custom Testnet fields. To serve one:

- Set `dnsSeeder.zones.testnet.enabled: false`. Zeeder refuses to start when the
  zone's domain or nameservers come from the environment and its
  `testnet_parameters` come from the file.
- Define `[zones.testnet]` in the file with the zone's `domain` and
  `nameserver`, the network's peers in `initial_testnet_peers`, and a
  `[zones.testnet.testnet_parameters]` table. Copy the parameters from
  `zebra.extraConfig`, and list each peer on port 18233.
- Set `dnsSeeder.service.type: ClusterIP` when the network's peers have private
  addresses. Zeeder serves private addresses for a custom Testnet, and the
  default LoadBalancer Service answers anyone who reaches its external address,
  whether or not the zone's domain is delegated.

The [seeder example](examples/dns-seeder-private-testnet.yaml) serves a zone for
the [three-node private example](#private-zebra-test-network) on a ClusterIP
Service. Zeeder resolves its peers only when it starts, so add it to the release
after the Zebra pods are running:

```bash
helm upgrade zcash-stack charts/zcash-stack --namespace zcash-private \
  -f charts/zcash-stack/examples/zebra-private-testnet.yaml \
  -f charts/zcash-stack/examples/dns-seeder-private-testnet.yaml
```

Zeeder's
[operations guide](https://github.com/ZcashFoundation/zeeder/blob/main/docs/operations.md#custom-testnet)
lists the zone rules. It also describes the risk of a custom Testnet domain
that is publicly delegated, which would publish those private addresses.

## Chart tests

Run these commands from the repository root. Install [mise](https://mise.jdx.dev/),
Docker for kind runs, OpenSSL for the Gateway scenario, curl for public
Testnet, and git and curl for the snapshot clone scenario. Install the pinned
tools once.

```bash
mise trust
mise install
```

```bash
mise run unit                               # Helm template assertions
mise run e2e                                # Gateway scenario on a fresh Regtest kind cluster
mise run e2e -- gateway-lightwalletd         # one scenario
mise run e2e -- --keep                       # retain the cluster and scenario resources
mise run e2e -- --network testnet            # restore and sync public Testnet
mise run e2e -- --network private private-network
mise run e2e -- seeder                      # Zeeder HTTP and DNS smoke check
mise run e2e -- snapshot-clone              # Jobs on clones of a CSI snapshot
mise run e2e -- --context NAME --namespace NAMESPACE --network testnet zebra-follows-tip
mise run e2e -- --context NAME --state-job FILE state-job
```

You can run `charts/zcash-stack/e2e/run.sh` with the same arguments when the tools
in [mise.toml](../../mise.toml) are on your `PATH`. Each run prints its JUnit report
path under `charts/zcash-stack/e2e/reports/`. On failure, Chainsaw prints the step,
namespace events, pod details and logs, and Gateway status for the Gateway scenario. With
`--keep`, the runner prints the kind cluster name and kubeconfig path. Use those
to delete the cluster with `kind delete cluster --name NAME --kubeconfig PATH`
when you finish debugging.

### Gateways and existing clusters

The `gateway-lightwalletd` scenario installs Envoy Gateway on kind. Use
`--edge FILE` to supply a rendered Gateway manifest. The runner
issues test certificates for its HTTPS hostnames and attaches the route to
the single terminating wildcard HTTPS listener. The route hostname is
`<namespace>.<wildcard-domain>`. The suite supports namespace selectors that
use `matchLabels` and applies those labels to its own test namespace.

For example, render the Gateway from your own platform chart with PROXY protocol
disabled for local port-forwarding.

```bash
edge="$(mktemp)"
mise exec -- helm template edge ./path/to/gateway-chart \
  --show-only templates/gateway.yaml --set gateway.proxyProtocol=false > "$edge"
mise run e2e -- --edge "$edge"
rm "$edge"
```

Pass `--context NAME --values FILE` to use a cluster with Envoy Gateway already
installed. Set `gatewayApi.parentRefs` and `gatewayApi.hostnames` to select the
installed wildcard HTTPS listener and an unused hostname it covers. Include the Gateway
name, namespace, and listener `sectionName` in the parent reference. Set
`E2E_CA_FILE` to a PEM file for a private CA. Use a default StorageClass or
choose one in your values. The client forwards an ephemeral local port to the
Envoy Service. The suite needs permission to manage the run's namespaces and
chart resources, read the Gateway and Envoy Deployment and Service, and forward
the port in `envoy-gateway-system`. The runner accepts `--edge` only on kind.

Values apply in this order: private Testnet and seeder examples (when selected),
scenario, network, kind Gateway defaults, resolved snapshot, and your `--values`
files in command-line order. If you interrupt an existing-context run, copy the
printed `kubectl --context … delete namespace
-l zcash-stack-e2e/run=…` command to remove its namespaces and releases.

### Existing releases

The `zebra-follows-tip` and `lightwalletd-follows-zebra` scenarios observe a
release that already runs on public Testnet or Mainnet. Pass the release's
context and namespace, and the network it follows.

```bash
mise run e2e -- --context NAME --namespace NAMESPACE --network testnet \
  zebra-follows-tip lightwalletd-follows-zebra
mise run e2e -- --context NAME --namespace NAMESPACE --network mainnet zebra-follows-tip
```

These scenarios install, change, and delete nothing. The runner does not label
or delete the namespace you pass. They expect the chart's default names: the
`zebra-0` and `lightwalletd-0` pods, and the `lightwalletd` Service on port 9067.
They check these points:

- Zebra reports the network's chain, within 10 blocks of its estimated tip.
- Zebra has at least three connected peers.
- A new block arrives within 20 minutes, and Zebra keeps the block it reported
  as its tip before.
- The Zebra pod is the same pod, with no new restarts.
- lightwalletd reports Zebra as its backend, on the same chain.
- lightwalletd's own cache holds the new block, and lightwalletd serves it with
  Zebra's block hash. A lightwalletd that is still building its cache fails this
  check.

`--namespace` requires `--context` and runs only these two scenarios. The
runner accepts `--network mainnet` only with `--namespace`, because the suite
never installs a Mainnet node. Each scenario can wait up to 20 minutes for Zebra
to reach its estimated tip, and up to 20 more for a new block.

The suite does not need cluster-admin. Scenarios that install the chart need
these permissions:

- Create, label, and delete namespaces.
- In those namespaces, manage the chart's StatefulSets, Services, ConfigMaps,
  Secrets (including Helm's release Secrets), PodDisruptionBudgets, and
  GRPCRoutes.
- Create, read, and delete pods, scale StatefulSets, read PersistentVolumeClaims
  and events, and use `pods/exec` and `pods/log`.

The read-only scenarios need these permissions in the release's namespace:

- Read the namespace, pods, Services, and events.
- Use `pods/exec`, `pods/portforward`, and `pods/log`.

### Jobs on cloned state

The opt-in `stateJob` template (`templates/state-job.yaml`) renders a
PersistentVolumeClaim cloned from a ready `VolumeSnapshot` in the same
namespace alongside a `batch/v1` Job. It can be rendered or installed directly
with Helm and `kubectl` without Chainsaw (set `stateJob.enabled: true`,
`stateJob.snapshot`, `stateJob.size`, `stateJob.storageClass`, and
`stateJob.image`), or exercised through the `state-job` Chainsaw scenario:

```bash
helm template state-job charts/zcash-stack \
  --namespace zebra-tests \
  --show-only templates/state-job.yaml \
  -f state-job-values.yaml \
  --set stateJob.enabled=true \
  --set stateJob.snapshot=zebra-tip \
  --set stateJob.size=800Gi \
  --set stateJob.storageClass=standard-rwo \
  --set stateJob.image=registry.example.com/zebra-tests@sha256:<64 hex digits> \
  | kubectl -n zebra-tests create -f -
```

When using the Chainsaw runner against a cross-namespace snapshot
(`NAMESPACE/NAME`), the `state-job` scenario imports the snapshot handle with
`deletionPolicy: Retain` and invokes the same `stateJob` chart template:

```bash
mise run e2e -- --context NAME --state-job rpc-get-block.yaml state-job
```

The input file runs Zebra's `stateful::rpc::rpc_get_block_from_cached_state`
test on a snapshot of a synced Mainnet node using Zebra's `tests` image:

```yaml
stateJob:
  snapshot: zebra-mainnet/zebra-tip   # NAMESPACE/NAME of a ready VolumeSnapshot
  storageClass: standard-rwo          # provisions with the snapshot's CSI driver
  image: registry.example.com/zebra-tests@sha256:<64 hex digits>
  env:
    - {name: ZEBRA_NETWORK__NETWORK, value: Mainnet}
    - {name: NEXTEST_PROFILE, value: ci-stateful}
    - {name: NEXTEST_FILTER, value: "test(=stateful::rpc::rpc_get_block_from_cached_state)"}
    - {name: RUST_LOG, value: info}
    - {name: RUST_BACKTRACE, value: "1"}
    - {name: RUST_LIB_BACKTRACE, value: "1"}
  resources:
    requests: {cpu: "4", memory: 16Gi, ephemeral-storage: 10Gi}
    limits: {memory: 16Gi}
  deadlineSeconds: 9000
```

`snapshot`, `storageClass`, `image`, `env`, and `deadlineSeconds` are required.
`args` and `resources` are optional. Without `args`, the image's default
command runs. `deadlineSeconds` is the Job's `activeDeadlineSeconds`. Keep it
under 4 hours, which is how long the runner waits for the Job. The example's
9,000 seconds cover the test's 120-minute nextest limit, the image pull, and
the entrypoint's ownership change. Do not set `FEATURES` for the `tests` image,
because a value other than the image's makes cargo rebuild the tests.

The runner does these steps:

1. It checks that `env` does not set `ZEBRA_STATE__CACHE_DIR`, that the
   snapshot is ready to use, that the StorageClass provisions with the
   snapshot's CSI driver, and that the StorageClass deletes volumes when their
   claims are deleted. A class that retains volumes would leave a full-size
   disk behind after every run.
2. It imports the snapshot into the run's namespace through a cluster-scoped
   VolumeSnapshotContent named `zcash-stack-e2e-<run>-state-job`, labeled
   `zcash-stack-e2e/run=<run>`, with `deletionPolicy: Retain`.
3. It restores a claim of the snapshot's restore size and runs the Job with
   the claim mounted at `/home/zebra/.cache/zebra`. It sets
   `ZEBRA_STATE__CACHE_DIR` to that path, so Zebra opens the cloned state
   rather than another directory. The container runs as root with no
   `fsGroup`, so the Zebra image's entrypoint changes the state's owner and
   drops to its own user, as it does under Docker.
4. When the Job completes or fails, the runner saves the pod log to
   `charts/zcash-stack/e2e/reports/<run>-state-job.log` and passes only if the
   Job succeeded. A Job that passes its deadline loses its pod, so that run
   has no log.
5. It deletes the Job, the claim, and the import. Because the import retains
   the snapshot, deleting it never deletes the source.

If you interrupt the run, delete its namespaces and then its imports with the
two printed commands. The second is
`kubectl --context … delete volumesnapshotcontent -l zcash-stack-e2e/run=…`.

The cluster needs a snapshot-capable CSI driver with a VolumeSnapshotClass,
and nodes that can pull the image. Besides the namespace permissions above,
the suite needs these permissions:

- Read VolumeSnapshots in the source namespace, and read StorageClasses.
- Create, read, and delete VolumeSnapshotContents.
- In the run's namespace, create, read, and delete VolumeSnapshots,
  PersistentVolumeClaims, and Jobs, and read pods and `pods/log`.

To prepare a Zebra source snapshot:

1. Install the chart with Zebra on a snapshot-capable StorageClass, and
   restore its state as [Resumable snapshot restore](#resumable-snapshot-restore)
   describes. Leave room for the archive and the extracted state. A Mainnet
   restore takes more than an hour.
2. Snapshot the claim once the node is synced:

   ```yaml
   apiVersion: snapshot.storage.k8s.io/v1
   kind: VolumeSnapshot
   metadata:
     name: zebra-tip
     namespace: zebra-mainnet
   spec:
     volumeSnapshotClassName: <class for the claim's CSI driver>
     source:
       persistentVolumeClaimName: zebra-data-zebra-0
   ```

3. Build the test image from a Zebra checkout with
   `docker build --target tests -f docker/Dockerfile .`, and push it to a
   registry your nodes can pull from.

Every later run clones the snapshot in minutes. Zebra commits each block in
one RocksDB write batch with its write-ahead log on, so a crash-consistent
snapshot of a running node opens at a consistent block. Most cloud block
storage snapshots are crash-consistent. A driver that copies files, such as
the CSI hostpath driver, is not, so stop Zebra before you snapshot its claim
with one. The snapshot's database major version must match the test image's
Zebra, or be the major just before it when that Zebra upgrades the previous
major in place. Zebra keeps each major version in its own directory, so it
starts an empty database on any other snapshot, and the test fails.

### Test tiers

- **Unit** checks Helm rendering offline.
- **Regtest** deploys Zebra and lightwalletd, exercises the TLS Gateway, mines a
  private chain, and checks that lightwalletd follows the chain across a Zebra
  restart. Chart pull requests run this tier and the unit tests on standard
  GitHub runners.
- **Testnet** runs the Gateway scenario with public Testnet peers. The runner
  resolves the entry with the `latest` role from the
  [Zcash Foundation Testnet snapshot index](https://snapshots.zfnd.org/testnet/snapshots.json).
  The chart downloads the Zstandard archive, verifies the SHA-256 from the
  index, and extracts its `state/` tree into Zebra's cache directory. Archive
  names and digests change as snapshots are refreshed and old ones are pruned,
  so the suite resolves the index on every run. The checksum verifies download
  integrity under the same publisher trust as the archive. Compare the printed
  database major version with the chart's Zebra image if startup stalls. A
  version mismatch can force a sync from genesis. Leave disk space for the
  archive, the extracted Zebra state, and lightwalletd's index. On GitHub,
  dispatch **Chart tests** with `testnet` in the Zcash Foundation repository to
  use the larger runner. That workflow keeps the Testnet release and then runs
  the read-only [`zebra-follows-tip`](#existing-releases) scenario against it.
  It skips `lightwalletd-follows-zebra`, because the new lightwalletd is still
  building its cache from genesis.
- **Private Testnet** uses the [three-node example](examples/zebra-private-testnet.yaml).
  Chainsaw checks that each node reports both siblings as peers, that all three share genesis
  and the mined tip, and agree on a new block after one node is replaced. The
  replacement keeps the same volume claim and loads the previous tip from disk.
  The scenario then starts the [seeder example](examples/dns-seeder-private-testnet.yaml)
  with namespace-relative peers. It checks that Zeeder reports three servable
  peers, and that its A answers over UDP and TCP list exactly the three Zebra
  pod addresses. This scenario skips Gateway and lightwalletd.
- **Seeder** checks Zeeder's `/health` endpoint and a ClusterIP Service from a
  client pod. It checks authoritative SOA and NS records and an out-of-zone
  `REFUSED` response over both UDP and TCP. The scenario disables the
  peer-based readiness probe so it works with an empty peer cache.
- **Snapshot clone** runs the [`state-job`](#jobs-on-cloned-state) steps on
  kind. The runner installs the Kubernetes snapshot controller and the CSI
  hostpath driver. The scenario mines 1,010 Regtest blocks, which makes Zebra
  finalize height 10, stops Zebra, and snapshots its claim. It then runs a Job
  on a clone of that snapshot twice. Each Job starts `zebrad` with
  `ZEBRA_STATE__DEBUG_STOP_AT_HEIGHT=10`, and Zebra exits 0 only when the
  state it opens already holds height 10. On an empty volume, Zebra holds only
  genesis and waits for peers, so the Job reaches its deadline and fails. The
  second Job passes only if deleting the first Job's import kept the source
  snapshot. The hostpath driver copies files, so this tier checks the Job,
  claim, and import mechanics, not snapshots of a running node. Chart pull
  requests run this tier.

lightwalletd builds its own block cache from genesis in the background. Its RPCs
can serve chain data from Zebra while the cache fills. The suite checks for
entries through the mined tip on Regtest and for bounded indexing progress on
Testnet.

### Add a scenario

Create a directory under
[`e2e/scenarios/`](e2e/scenarios/) with `values.yaml` for what to deploy and
`chainsaw-test.yaml` for what to check. Use
[`gateway-lightwalletd`](e2e/scenarios/gateway-lightwalletd/chainsaw-test.yaml)
as an example for Helm installation and cleanup, Kubernetes assertions, and
client calls. Select a scenario by passing its directory name to
`mise run e2e --`. Add network settings in `e2e/networks/` and set the default
scenario and startup budget in `e2e/run.sh`. Networks can reuse the existing
Zebra RPC and block-progression helpers in `e2e/step.sh`. Steps that several
scenarios share are Chainsaw step templates in `e2e/steps/`, such as
[`state-job.yaml`](e2e/steps/state-job.yaml).

## Kubernetes cheat sheet

```bash
kubectl get all                                 # what's running
kubectl logs -f statefulset/lightwalletd        # watch logs
kubectl logs -f statefulset/zebra
kubectl exec statefulset/zebra -ti -- bash      # shell into a pod
kubectl rollout restart statefulset/lightwalletd
kubectl get svc -n ingress-nginx                # external LoadBalancer IP
kubectl get certificate                         # cert-manager TLS status
```
