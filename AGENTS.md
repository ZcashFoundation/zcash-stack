# Agent guide

Standing rules for coding agents in this repository. Keep PRs focused, small, and safe for a public open-source repository.

## Public boundary and fork model

- This repository is the public Zcash Foundation fork of [zecrocks/zcash-stack](https://github.com/zecrocks/zcash-stack).
- **Never commit or mention in PRs:** private GCP project IDs or numbers, cluster names, service accounts, internal hostnames, billing accounts, costs, or private repository details. Use `example.com` hosts and placeholder values.
- `zf` carries Zcash Foundation changes on top of upstream `main`. Branch from `zf` and open PRs with `gh pr create --base zf` (never against `main`).
- Keep chart versions as `<upstream>-zf.<n>` (SemVer prerelease, requiring explicit `--version` / `--devel`). Keep generic chart units in separate commits from ZF-only docs or version bumps so generic units can go upstream unchanged.
- Do not add a wrapper chart or change upstream defaults (`lightwalletd.enabled: true`, everything else opt-in). New features must render `0` documents under defaults.

## Layout and shared helpers

| Path | Holds |
|---|---|
| `charts/zcash-stack/values.yaml` | Top-level blocks per workload (`enabled`, `name`, `image`, `resources`, etc.) and opt-in `stateJob` |
| `charts/zcash-stack/templates/` | Workload manifests plus shared `gateway-routes.yaml`, `poddisruptionbudget.yaml`, `state-job.yaml`, and `*-noderead-rbac.yaml` |
| `charts/zcash-stack/templates/_helpers.tpl` | Shared `zcash-stack.*` helpers (`scheduling`, `pdb`, `topologySpread`, `pvcRetention`, `pvcDataSource`, `restoreInitContainer`, `podSecurityContext`, `imagePullSecrets`) |
| `charts/zcash-stack/tests/` | `helm-unittest` suites (`<area>_test.yaml`) and fixtures (`tests/values/`) |
| `charts/zcash-stack/e2e/` | Chainsaw E2E suite (`run.sh`, `step.sh`, `scenarios/`, `networks/`, `steps/state-job.yaml`) |

- Workload resource names come from `<workload>.name` (not release name), so two releases cannot share a namespace.
- Pin every container image by both `tag` and `hash`. Validate bad combinations early at template render time with `fail` or `required`.
- Leave `restoreInitContainer` untouched unless intentionally rolling StatefulSet pod templates.
- Do not add OpenTofu, cloud-specific IAM, or non-Chainsaw test frameworks (`helm test`, KUTTL, Bats, Go harnesses).

## Kubernetes, Autopilot, and workload invariants

- **GKE Autopilot:** `hostPort` is rejected; inbound Zebra P2P on Autopilot uses `zebra.p2pPublic.externalAddrFrom: loadBalancer` (ordinal 0). Keep memory:CPU requests within Autopilot bounds (1:1 to 6.5:1) and omit CPU limits where bursting helps. Never target `kube-system`.
- **Immutable StatefulSet PVCs:** Changing `storageClassName` or `dataSource` on a StatefulSet requires recreating the StatefulSet.
- **Zebra:**
  - Pods running `zebrad` MUST set `enableServiceLinks: false` so a `zebra` Service does not inject unknown `ZEBRA_*` config variables.
  - Multi-pod private networks must use a custom Testnet via `zebra.extraConfig` TOML (Regtest restricts peers to localhost), set `zebra.headlessService.publishNotReadyAddresses: true`, submit `examples/testnet-genesis.hex`, and wait for `getblocktemplate` before `generate`.
  - `ZEBRA_STATE__DEBUG_STOP_AT_HEIGHT` exits 0 when the finalized tip reaches that height (blocks finalize after `1,000` confirmations).
  - Zebra RPC has no built-in authentication by default; keep it on `ClusterIP`.
- **Zeeder:** `dnsSeeder.config` passes `--config`; Zeeder resolves `initialPeers` once at startup (install `replicas: 0` and scale up after Zebra listens in E2E) and rejects conflicting `dnsSeeder.zones` entries when a config file defines the zone.
- **lightwalletd:** RPCs pass through to Zebra while lightwalletd's own block cache (`db/<chain>`) fills serially; verify indexing via cache entries, not RPCs alone. Keep `OPTIONS /` (415) and `/healthz` working.
- **Zinder:** Default `v1.0.0-beta.3` requires a fresh store when upgrading from `0.x` and defaults to the `wallet` preset. Prefer HTTP Basic auth (`zebra.rpc.staticAuth.enabled: true` and `rpc.credentials`) with separate Zebra and Zinder StatefulSets (cookie-paired mode is an optional alternative). Supports both `singlePodStatefulSet` and PostgreSQL `readersDeployment` (with `zinder.segmentStore.backend` set to `s3` or `http`, and `zinder.node.rpcUrl` for `light-wallet` and `wallet` readers); `v0.28.0` is rejected in `readersDeployment`.
- **VolumeSnapshots & `stateJob`:** VolumeSnapshots are namespaced; cross-namespace clones must be imported via a `VolumeSnapshotContent` with `deletionPolicy: Retain` (never `Delete`, or teardown removes the source snapshot). `stateJob` renders a cloned PVC + `batch/v1` Job without Chainsaw (`ZEBRA_STATE__CACHE_DIR` is pinned to `stateJob.mountPath` and rejected in `stateJob.env`).

## Testing and verification

```bash
mise trust && mise install
mise run lint                          # shellcheck on e2e/run.sh and e2e/step.sh
mise run unit                          # offline helm-unittest suites (untt)
mise exec -- helm lint charts/zcash-stack
mise run e2e                           # gateway-lightwalletd on fresh kind cluster
mise run e2e -- snapshot-clone         # CSI hostpath snapshot + stateJob template on kind
mise run e2e -- --network private private-network
mise run e2e -- seeder
```

- Keep `mise.toml` as the single source of pinned CLI versions. Pin GitHub Actions by full commit SHA with exact version comment (`persist-credentials: false`, `cache: false` on `mise-action`, zero secrets on fork PR workflows).
- Every opt-in feature must include a unit test verifying `hasDocuments: count: 0` under default values, plus `failedTemplate` tests for every `fail` / `required` guard.
- Assert observable behavior (specific field values, pod UIDs, block hashes, cache heights), not nonzero document counts or list lengths. Never grep a script's own output.
- Verify default renders remain byte-identical (`helm template` diff) for additive changes.

## Commits and pull requests

- Use Conventional Commits with `chart` scope for chart changes (`feat(chart):`, `fix(chart):`, `test(chart):`, `docs(chart):`). Write a short body explaining user-visible behavior.
- Do NOT add `Co-authored-by` trailers or tool attribution lines to commits or PR descriptions.
