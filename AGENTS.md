# Agent guide

Standing rules for coding agents in this repository. Each rule states the reason so you can judge edge cases.

## What this repository is

- It is the Zcash Foundation fork of the public [zecrocks/zcash-stack](https://github.com/zecrocks/zcash-stack) Helm chart, plus Docker Compose files (`docker/`), workshop docs (`docs/`), and example values (`examples/`).
- It is a generic, public chart. Cloud projects, clusters, credentials, environment values, OpenTofu, and GitOps belong to whoever deploys the chart, so do not add them here.
- This repository is public. Never commit or write in PRs: cloud project names or numbers, cluster names, internal hostnames, account or service-account identities, costs, budgets, private repository names, or links to private issues. Use `example.com` hosts and placeholder values instead.
- Upstream runs the zec.rocks lightwalletd fleet from this chart, so value names and defaults are a contract with real users.

## Fork model

- `zf` carries the Zcash Foundation commits on top of upstream `main`. Branch from `zf`, and open PRs with `gh pr create --base zf` (or pick `zf` in the web UI), because the default branch is `main`. Never open a PR against `main` or commit to it.
- `origin/main` can lag upstream. Run `git remote add upstream https://github.com/zecrocks/zcash-stack.git` once, then `git fetch upstream`, and diff or rebase against `upstream/main`. Diffing against `origin/main` shows upstream commits as ZF changes.
- The chart version is `<upstream version>-zf.<n>`, for example `0.4.11-zf.1`, so it never collides with an upstream release. It is a SemVer prerelease: it sorts below `0.4.11`, and Helm selects it only with an exact `--version` or `--devel`. Consumers must pin the exact version.
- Keep each commit one upstreamable unit: its values, templates, tests, and docs together. Keep generic changes and ZF-only changes in separate commits, so the generic ones can go upstream unchanged.
- Express ZF needs as values passed by the deployer. Do not add a wrapper chart or change a default only for ZF, because both block upstreaming.
- This repository is not a GitHub fork, so it cannot open PRs upstream. An upstream PR comes from a GitHub fork of zecrocks/zcash-stack, is based on `upstream/main`, carries one unit, and has no `-zf` version. Existing `zf` commits bundle several units and may need splitting first.

## Publishing

- No workflow publishes `-zf` versions today. `release.yaml` on `zf` triggers on pushes to `main`, but GitHub runs the copy of the workflow on the pushed branch, and `main`'s copy is upstream's chart-releaser.
- Bumping `Chart.yaml` on `zf` publishes nothing. Do not push to `main` to publish. Fast-forwarding `main` to upstream also starts upstream's chart-releaser job here.
- Publishing needs either a ZF-only commit that triggers `release.yaml` on `zf`, or a manual `helm package` and `helm push`. Ask before doing either.
- Keep `-zf` install coordinates out of upstreamable README text. The README's `oci://ghcr.io/zecrocks/charts` examples with `0.4.11-zf.1` name a coordinate upstream never publishes and need fixing in a ZF-only commit.

## Layout and where new things go

| Path | Holds |
|---|---|
| `charts/zcash-stack/values.yaml` | One top-level block per workload. Every block has `enabled`, `name`, `image` (`repository`, `tag`, `hash`), and `resources`. Most also have `service`, `probes`, and `persistentVolumeClaimRetentionPolicy`; `zinder` has no `probes` or `service`, and `zakura` has no retention policy. |
| `charts/zcash-stack/templates/<workload>-<kind>.yaml` | A workload's resources. Shared files: `gateway-routes.yaml` (all Gateway API routes), `poddisruptionbudget.yaml` (all PDBs), and `*-noderead-rbac.yaml` (several RBAC objects each). |
| `charts/zcash-stack/templates/_helpers.tpl`, `_zinder.tpl` | Shared `zcash-stack.*` helpers: `scheduling`, `pdb`, `topologySpread`, `pvcRetention`, `pvcDataSource`, `restoreInitContainer`, `podSecurityContext`, `imagePullSecrets`, and the Zinder helpers. |
| `charts/zcash-stack/tests/` | helm-unittest suites named `<area>_test.yaml`, with shared fixtures in `tests/values/`. |
| `charts/zcash-stack/e2e/` | `run.sh` prepares the cluster, `step.sh` holds client actions, `chainsaw.yaml` configures Chainsaw, `scenarios/<name>/` holds `values.yaml` and `chainsaw-test.yaml`, `networks/<name>.yaml` holds network values, `steps/<name>.yaml` holds step templates that scenarios share, and `edge/gateway.yaml` is the kind Gateway. |
| `charts/zcash-stack/examples/` | Files the chart README uses that ship in the package, such as the private Testnet example, its seeder example, and the genesis block. |
| `examples/` | Deployment values and StorageClasses for users to copy. |

- A new workload gets its own values block, `<workload>-*.yaml` templates, and an entry in `poddisruptionbudget.yaml` that calls `zcash-stack.pdb`. Reuse the helpers above, because a copied block drifts from the others.
- `.helmignore` excludes `tests/` and `e2e/` from the package. Put anything a user needs at install time in `charts/zcash-stack/examples/` or the README.
- Workload resources are named from `<workload>.name`, not the release name, so two releases cannot share a namespace. The exceptions are routes and Ingresses (`<release>-<name>`), the RPC credentials Secret (`<release>-node-rpc`), and ClusterRoles (`<namespace>-<name>-noderead`).
- Only `lightwalletd` is enabled by default, and its `init-rpc` waits forever for `rpcService: zebra`. Every values file and test sets `enabled` explicitly for each workload it wants.
- Zinder ports are defined in `zcash-stack.zinderPorts` and repeated as literals in `gateway-routes.yaml`. Change both together.
- Put each new scenario under `e2e/scenarios/` and select it by directory name. Default scenarios and startup budgets are set by network in `run.sh`. Add network values in `e2e/networks/`. Define a snapshot source, RPC port, cache path, or block progression only when the network needs one.
- `snapshot-clone` and `state-job` share `e2e/steps/state-job.yaml`. `state-job` is the only scenario that creates a cluster-scoped object on an existing cluster: one `VolumeSnapshotContent` per run, named and labeled with the run ID, with `deletionPolicy: Retain`. The template deletes it, and `run.sh` prints its cleanup command after an interrupt. Never import with `Delete`, because deleting the import would then delete the caller's snapshot. `snapshot-clone` installs the snapshot controller and the CSI hostpath driver only on its own kind cluster.
- `zebra-follows-tip` and `lightwalletd-follows-zebra` are read-only. They observe an existing release through `--context NAME --namespace NAME` and have no `values.yaml`. Keep install, cleanup, `apply`, delete, and scale operations out of them, because they run against long-lived releases. Give each of their asserts its own `timeout:`, because the Testnet startup budget is 75 minutes. Mainnet exists only for them and has no network values file.

## Which primitive to use

- **Helm guards.** Reject bad combinations at render time with `fail` or `required`, because a bad pod spec fails much later and less clearly.
- **Opt-in features.** A new value defaults to off and renders nothing, so existing users see no diff. Changing a default is a breaking change.
- **Raw config passthrough.** Prefer a string value such as `zebra.extraConfig` over a typed copy of an upstream config schema, because the copy goes stale and needs its own templating.
- **Images.** Pin every image with both `tag` and `hash`, so a retag cannot change what runs. The Zinder default (`hash: ""`) and `global.images.kubectl` are unpinned defects; pin them when you touch them, not copy them.
- **StatefulSet claims.** Kubernetes treats claim templates as immutable. Changing `storageClassName` or `dataSource`, or adding a claim, needs a recreated StatefulSet, so document that.
- **Gateway API v1.** New public exposure uses routes in `gateway-routes.yaml`. The legacy Ingress templates stay for existing users and get no new features.
- **Envoy Gateway settings.** Keep them under `envoyGateway` keys that render only when set, because their CRDs exist only with that controller.
- **Chainsaw.** It owns waits, assertions, namespaces, cleanup, and failure collection. Use Bash only in `run.sh` and `step.sh`, for preparation and client calls. Do not add another framework, such as `helm test` hooks, chart-testing, KUTTL, Bats, or a Go harness.
- **helm-unittest.** It runs as the standalone `untt` binary pinned in `mise.toml`, because a Helm plugin needs its own install step that mise does not pin.
- **mise.** `mise.toml` is the source of tool versions and task commands. Chart tests call `mise run unit` and `mise run e2e`. Add a tool there with an exact version.
- **Release workflow.** `release.yaml` is the one exception to mise: it installs Helm through `azure/setup-helm` and runs `helm lint` and `helm package` itself. Keep its Helm version equal to `mise.toml`.
- **GitHub Actions.** Pin actions by full commit SHA with an exact version comment (`# v7.0.1`, not `# v2`). Set the smallest `permissions` and use `persist-credentials: false`. On `jdx/mise-action`, keep `cache: false` so every run installs the pinned tools fresh, and pin mise itself with `version:`, because the action otherwise installs the latest mise. The chart test workflow runs on fork PRs, so it must not reference any secret or cloud credential.
- **OpenTofu.** Do not add it here. Cloud infrastructure belongs to the deployer.

## Kubernetes and GKE Autopilot facts

- Autopilot rejects `hostPort`. Inbound P2P on Autopilot works only with `zebra.p2pPublic.externalAddrFrom: loadBalancer`, which pins the Service and the advertised address to ordinal 0.
- Autopilot bills Pod requests and rounds requests below its minimum up, then bills the adjusted value. Keep the memory to CPU ratio between 1:1 and 6.5:1 and omit CPU limits so sync can burst. Zinder's default CPU limit of `8` breaks that rule, and the README's "every request is at least 250m/512Mi" claim is false.
- Autopilot blocks writes to `kube-system`. Never put chart objects there.
- The chart rejects a `computeClass` that differs from an explicit `cloud.google.com/compute-class` node selector. Equal values pass.
- Hyperdisk counts against the regional `HDB_TOTAL_GB` quota. A claim stuck `Pending` with `QUOTA_EXCEEDED` needs a quota increase, not a chart change.
- The example StorageClasses retain disks after their claims are deleted, except `zcash-hyperdisk-sandbox`. Disposable environments use `zcash-hyperdisk-sandbox` with `Delete` retention, or they leave billable disks behind.
- Zebra uses `podManagementPolicy: Parallel`. The headless Service publishes DNS only for Ready pods unless `zebra.headlessService.publishNotReadyAddresses` is true, and private peers cannot find each other without it.
- lightwalletd's `init-rpc` container waits for the Zebra Service, which lists only Ready pods. lightwalletd therefore starts only after Zebra reaches the tip, and an old snapshot delays it by the catch-up time.

## Dependency facts

**Zebra**

- Regtest keeps only localhost initial peers, so Regtest pods cannot peer. A multi-pod private network is a custom Testnet set through `zebra.extraConfig`. The private e2e tier loads `charts/zcash-stack/examples/zebra-private-testnet.yaml` and `charts/zcash-stack/examples/dns-seeder-private-testnet.yaml` directly. Its overlay in `e2e/networks/private.yaml` sets namespace-relative peer addresses for both and a smaller claim.
- Zebra's environment variables cannot set arrays such as `network_magic`. Set `[network.testnet_parameters]` through `zebra.extraConfig`.
- `extraConfig` is appended with `nindent`. After any change to `zebra-configmap.yaml`, parse the rendered `zebrad.toml` as TOML, because a whitespace slip silently joins two lines.
- `zebra.initialPeers` replaces Zebra's default DNS seeders. It does not add to them.
- A fresh custom Testnet is Ready with an empty chain. Submit `charts/zcash-stack/examples/testnet-genesis.hex` once, wait until `getblocktemplate` answers, and only then call `generate`. Zebra can still reject mining while the mempool activates. Retry that explicit rejection only, since a timed-out call might have mined blocks. `generate` works only with `disable_pow = true`.
- The e2e Regtest network sets `zebra.testnet: true` for the ports, `ZEBRA_NETWORK__NETWORK: Regtest`, `ZEBRA_HEALTH__MIN_CONNECTED_PEERS: "0"`, and `enforceOnTestnet: false`. Without the last two, a peerless node fails its health check and an idle chain never reports Ready.
- Zebra RPC has no authentication by default. Keep it on ClusterIP Services and never route it through a Gateway or LoadBalancer.
- The chart sets `command:` on Zebra, which bypasses the image entrypoint's `setpriv` privilege drop. Zebra runs as root unless `zebra.rpc.enableCookieAuth` is true, so any new command override or wrapper must set `runAsUser` explicitly.
- A Service named `zebra` gives every pod in its namespace `ZEBRA_*` service-link variables, and Zebra rejects them as unknown config. Set `enableServiceLinks: false` on any pod that runs `zebrad`, as the chart and the `state-job` template do.
- `ZEBRA_STATE__DEBUG_STOP_AT_HEIGHT` makes `zebrad` exit 0 when the finalized tip is at or above that height as the state opens. Zebra finalizes a block once 1,000 blocks follow it (`MAX_BLOCK_REORG_HEIGHT`), so `snapshot-clone` mines 1,010 blocks and stops at 10. Change both together.

**Zeeder**

- `/ready` requires servable peers in each zone. The seeder smoke scenario disables that probe and checks `/health` directly. The DNS checks use SOA and NS records and out-of-zone refusal, which work with an empty peer cache.
- The seeder fixture's zone, TTL, and nameserver are set in `e2e/scenarios/seeder/values.yaml`. Its queries are in `e2e/step.sh`, and its expected wire responses are in `e2e/scenarios/seeder/chainsaw-test.yaml`. Update both test locations if you change the fixture.
- `dnsSeeder.config` reaches Zeeder through `--config`, not `ZEEDER_CONFIG`, because the default `zfnd/dnsseeder:v1.8.0` image ignores that variable and starts without the file.
- `charts/zcash-stack/examples/dns-seeder-private-testnet.yaml` gives Zeeder a config file. Its `testnet_parameters` and `initial_testnet_peers` copy `zebra.extraConfig` and `zebra.initialPeers` in `charts/zcash-stack/examples/zebra-private-testnet.yaml`. `e2e/networks/private.yaml` replaces those peers through `ZEEDER__ZONES__TESTNET__INITIAL_TESTNET_PEERS`, and `seeder_peers` in `e2e/step.sh` repeats the zone and Zeeder's default TTL of 600. Change these copies together. Keep the example's Service on ClusterIP, because Zeeder serves a custom Testnet's private addresses and a LoadBalancer answers anyone who reaches it.
- Zeeder resolves its initial peers once at startup, retries a refused peer after about two minutes, and never learns a peer whose name did not resolve at startup. The scenario therefore installs the seeder with `replicas: 0` and scales it up after the Zebra pods listen.
- Once a custom Testnet has mined past its upgrade height, Zeeder and Zebra must use the same protocol version, or their handshakes fail. Bump the Zeeder image in `examples/dns-seeder-private-testnet.yaml` whenever the chart's Zebra image changes its protocol version.
- A custom zone takes its parameters, domain, and nameservers from the file alone, and Zeeder refuses to start if `dnsSeeder.zones` also enables that zone. Keep it disabled there.

**lightwalletd**

- Its RPCs answer from Zebra while its own block cache is still filling. A successful wallet call does not prove indexing, so use the `step.sh cache-holds` check for that. Its cache starts at height 0 in v0.6, so it holds height N once it has N + 1 entries.
- Zebra reports chain `main` on Mainnet and `test` on public Testnet, custom Testnets, and Regtest. lightwalletd copies that name and keeps its cache under `db/<chain>`. Compact blocks carry hashes in internal byte order, the reverse of Zebra's RPC hex.
- Keep the `OPTIONS /` 415 response and `/healthz`. An HAProxy edge in front of the chart health-checks both, as the comment in `values.yaml` records.

**Zinder**

- The default tag `v0.28.0` supports only `singlePodStatefulSet`. `readersDeployment` needs a PostgreSQL-capable image that released images do not provide. The guard in `zinder-workload.yaml` repeats the tag as a literal, so change it together with `zinder.image` in `values.yaml`, or the guard silently stops working.
- `singlePodStatefulSet` supports one replica, because each replica has its own store and rejects another replica's cursors. The chart enforces this.
- Pairing is implicit. `zcash-stack.zinderPaired` requires `zinder.enabled`, `mode: singlePodStatefulSet`, `zebra.enabled`, `zebra.rpc.enableCookieAuth`, and an empty `zinder.node.rpcUrl`. Changing any one moves Zinder between Zebra's pod and its own workload and changes the immutable claim templates, so read the helper first.

**Snapshot restore and ZF snapshots**

- Resolve the archive on every run from `https://snapshots.zfnd.org/<network>/snapshots.json`, using the entry with the `latest` role. Never pin an archive name, because old snapshots are pruned.
- ZF archives are Zstandard and rooted at `state/`. Use `compression: zstd`, `stripComponents: 0`, `resumable: true`, and the `sha256` from the index.
- `initSnapshot.sha256` is checked only with `resumable: true` and a non-empty value. The streaming and `gs://` paths never verify it, and nothing rejects a missing digest.
- A resumable restore needs space for the archive and the extracted state at the same time.
- The index's database major version must match the chart's Zebra image. A mismatch can make Zebra sync from genesis without an error.
- The completion marker records no archive identity. Changing `initSnapshot.url` on an existing claim does nothing, and an unmarked non-empty volume is adopted as complete. A new snapshot needs a fresh claim.
- `adoptExisting: false` wipes a non-empty volume. Never set it in tests or examples.
- The chart does not validate `initSnapshot.url` or `sha256`. `restoreInitContainer` pastes both into a script that runs as root, which is a pattern not to copy. Validate inputs as `e2e/run.sh` does, pass new script inputs as container env vars, and move these two to env vars when you touch the helper.

**Chainsaw 0.2.15**

- A `check:` block replaces the exit-code test. A check that expects success requires `($error): null`. A check that expects failure requires a non-null `$error` and the exact stderr.
- Scripts run in `sh` from the test file's directory, which is not on `PATH`. Call helpers as `exec ../../step.sh <action>` and keep Bash syntax inside `step.sh`.
- `KUBECONFIG` is a temporary file per operation, deleted when it ends. Scripts must not rely on the caller's context.
- A background process blocks the operation unless its output is redirected, and it outlives Chainsaw. Keep port-forwards inside `step.sh` with redirected output, a recorded PID, and a kill trap, as `grpc()` does.
- `chainsaw.yaml` sets `exec: 30s`. Give every Helm or long client operation its own `timeout:`. Chainsaw does not track Helm releases, so register the uninstall as step `cleanup`.
- Outputs are visible only within their step. `$stdout` keeps its trailing newline, so use `trim_space`. `env:` values must be strings, so wrap numbers in `to_string`.
- `podLogs` needs a `selector` or `name`, and the wait field is spelled `jsonPath`. The documented `podLogs: {}` and `jsonpath` both fail.
- An array in an assertion must match the filtered result's length exactly. Filter route parents by name, namespace, and `sectionName`.
- Native `delete` waits by name and misses a StatefulSet's same-name replacement. Use `kubectl delete --wait=false`, then assert a Ready pod with a new UID.
- Zero tests and all-skipped runs exit 0. Keep the `Passed tests` count check at the end of `run.sh`.
- Chainsaw reuses an existing namespace without applying the run label. Keep the `owned_namespace` check in `step.sh` before every install, label, and uninstall.
- `--namespace NAME` runs every test in that existing namespace, and Chainsaw neither labels nor deletes it. `run.sh` passes it only for the read-only scenarios.
- Chainsaw has no signal handling. `run.sh` owns the process group, the interrupt traps, and the cleanup command it prints.
- A step runs a template with `use: {template: ../../steps/NAME.yaml, with: {bindings: [...]}}`, and the path is relative to the test file. Template bindings resolve before `with`, so they are defaults that cannot read the inputs. A `with` value that resolves to null still replaces the default.
- Bindings resolve when their step starts, so `x_k8s_get($client, ...)` in a binding can read an object that an earlier step created.
- Chainsaw deletes what `create` and `apply` made only when the test ends. A template that must free objects before the next step deletes them at the end of its `try`.
- An expression error stops an `assert` at once instead of retrying it. Guard fields that can be missing, as in ``length(conditions[?...] || `[]`)``.
- An operation's `timeout:` is a literal and cannot be an expression.
- JMESPath has no array concatenation. Flatten a list of lists instead, as in `[[{...}], $env][]`.

**CSI snapshots and Jobs**

- `run.sh` pins the external-snapshotter and CSI hostpath driver releases. Keep `CSI_SNAPSHOTTER_VERSION` equal to the hostpath release's `csi-snapshotter` sidecar. The hostpath `deploy.sh` creates the `csi-hostpath-snapclass` VolumeSnapshotClass, and `run.sh` applies the release's `examples/csi-storageclass.yaml`.
- The hostpath driver snapshots a volume by copying its files, so stop the writer first. Only a cluster run with block storage can show that a snapshot of a running node opens.
- A VolumeSnapshot is namespaced. A clone from another namespace needs a pre-provisioned VolumeSnapshotContent with the source's handle, as `state-job.yaml` creates.
- A Job that passes `activeDeadlineSeconds` loses its pod and log, so `step.sh state-log` saves no log in that case.

**Envoy Gateway and kind**

- Overlapping certificate SANs across HTTPS listeners make Envoy drop HTTP/2, which breaks gRPC. `run.sh` issues one certificate per Secret for that reason.
- PROXY protocol on a Gateway breaks port-forwarded tests. Render a Gateway with it disabled before passing it to `--edge`.
- `kind load docker-image` can fail on a multi-architecture image index. To test a local image, import one platform inside the kind node with `ctr -n k8s.io images import --platform linux/amd64`.

**helm-unittest**

- It has no parametrized tests, so one test per workload for shared helpers is expected, not duplication to remove.

## How to test and what counts as evidence

```bash
mise trust && mise install
mise run lint                          # ShellCheck on the e2e scripts
mise run unit                          # helm-unittest suites, offline
mise run e2e                           # Gateway scenario, Regtest, fresh kind cluster
mise run e2e -- gateway-lightwalletd   # one scenario
mise run e2e -- --keep                 # keep the cluster to debug
mise run e2e -- --network testnet      # public Testnet from the ZF snapshot
mise run e2e -- --network private private-network
mise run e2e -- seeder                 # offline DNS protocol smoke check
mise run e2e -- snapshot-clone         # Jobs on clones of a CSI hostpath snapshot
mise run e2e -- --context NAME --namespace NS --network testnet zebra-follows-tip lightwalletd-follows-zebra
mise run e2e -- --context NAME --state-job FILE state-job
mise exec -- helm lint charts/zcash-stack
```

- Chart PRs run the unit tier and the Regtest, private network, seeder, and snapshot clone scenarios on standard GitHub runners. Testnet runs only by manual dispatch of **Chart tests** with `testnet`, in the ZcashFoundation repository, on the larger runner. That dispatch keeps the Testnet release and runs `zebra-follows-tip` against it. It skips `lightwalletd-follows-zebra`, because that release's lightwalletd is still building its cache from genesis.
- The kind tier needs Docker. Against a real cluster, use `--context NAME --values FILE`. `run.sh` refuses `--edge` there, so it never replaces a shared Gateway.
- After an interrupted `--context` run, delete only the namespaces, and after `state-job` the VolumeSnapshotContents, with the printed `zcash-stack-e2e/run=<id>` label. Never sweep `chainsaw-*` namespaces or `e2e` releases on a shared cluster, because other runs use the same names.
- Report evidence as the command, the revision, and the result. Name the tier that ran. A kind pass does not prove Autopilot admission, cloud storage, load balancers, or DNS.
- For an additive value, render the defaults before and after with `helm template` and confirm the output is byte-identical.
- Run `mise run lint` after changing `run.sh` or `step.sh`. It runs the pinned ShellCheck, and chart PRs run it too. Add a new script to that task.
- Never commit `e2e/reports/` or `e2e/.run.*`. They are per-run output and are ignored.

## What a test must prove

- Keep an assertion only if a one-line template change fails it without the same change in the test. Do not assert nonzero document counts, list lengths, or echoes of a value the test just set.
- Test every new `fail` or `required` guard with `failedTemplate` and its error text.
- Test that a new feature renders nothing under default values, with `hasDocuments: count: 0`.
- In e2e, assert identities, not only heights: block hashes, pod UIDs, and restart counts. Compare block ranges as ordered lists.
- A negative test pins the exact expected failure. The unknown-host check, for example, requires Envoy's gRPC `Unimplemented` with an empty message, not any client error.
- Break each new assertion once locally and watch it fail before you rely on it.
- Never grep a script's own log output, and never add a dry-run branch that exists only for a test.

## Avoid overengineering

- Do not add a value, mode, template, or workflow without a consumer other than a test.
- Keep one source per value. Where a copy is unavoidable, name both locations in this file.
- Scenarios are directories, networks are values files, and targets are `--context` arguments. Do not add a registry, a check library, target profiles, or a flag that no scenario needs.

## Commits and pull requests

- On `zf`, use Conventional Commits with the `chart` scope for chart changes (`feat(chart):`, `fix(chart):`, `test(chart):`, `docs(chart):`), so chart changes stand apart from docs and Compose changes. Upstream does not use Conventional Commits, so upstream PRs follow upstream's style.
- Mark a breaking change with `!` and a `BREAKING CHANGE:` footer that says what users must set.
- Put upgrade notes for an upstreamable unit in `charts/zcash-stack/MIGRATION.md`, which the README links before `helm upgrade`, or in a version-neutral README section. Keep `-zf` version text in ZF-only commits.
- Write the commit body as one short paragraph about the behavior users see, because merge commits keep every branch commit in history.
- Do not add `Co-authored-by` trailers or tool attribution lines.
- PRs merge into `zf` with a merge commit, so every branch commit must stand on its own.
- Update `values.yaml` comments and the chart README in the same commit as the value they describe.
