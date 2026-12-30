{{- define "zcash-stack.zinderPaired" -}}
{{- if and .Values.zinder.enabled (eq .Values.zinder.mode "singlePodStatefulSet") .Values.zebra.enabled .Values.zebra.rpc.enableCookieAuth (not .Values.zinder.node.rpcUrl) -}}
true
{{- end -}}
{{- end -}}

{{- define "zcash-stack.zinderPreset" -}}
{{- $preset := .Values.zinder.preset | default "wallet" -}}
{{- if not (or (eq $preset "light-wallet") (eq $preset "wallet") (eq $preset "explorer")) -}}
{{- fail (printf "zinder.preset must be light-wallet, wallet, or explorer, got %q" $preset) -}}
{{- end -}}
{{- $preset -}}
{{- end -}}

{{- define "zcash-stack.zinderPorts" -}}
{{- $preset := include "zcash-stack.zinderPreset" . -}}
{{- $readers := eq .Values.zinder.mode "readersDeployment" -}}
{{- if and $readers (eq $preset "explorer") -}}
- name: explorer-grpc
  port: 9068
  env: ZINDER_EXPLORER_QUERY__LISTEN_ADDR
- name: ops
  port: 9108
  env: ZINDER_OPS__LISTEN_ADDR
{{- else if $readers -}}
- name: compat-grpc
  port: 9067
  env: ZINDER_LIGHTWALLETD__LISTEN_ADDR
- name: query-grpc
  port: 9102
  env: ZINDER_QUERY__LISTEN_ADDR
- name: ops
  port: 9108
  env: ZINDER_OPS__LISTEN_ADDR
{{- else -}}
- name: compat-grpc
  port: 9067
  env: ZINDER_LIGHTWALLETD__LISTEN_ADDR
{{- if or (eq $preset "wallet") (eq $preset "explorer") }}
- name: query-grpc
  port: 9102
  env: ZINDER_QUERY__LISTEN_ADDR
{{- end }}
{{- if eq $preset "explorer" }}
- name: explorer-grpc
  port: 9068
  env: ZINDER_EXPLORER_QUERY__LISTEN_ADDR
- name: cipherscan-http
  port: 9070
  env: ZINDER_CIPHERSCAN__LISTEN_ADDR
{{- end }}
- name: ops
  port: 9108
  env: ZINDER_OPS__LISTEN_ADDR
{{- end -}}
{{- end -}}

{{- define "zcash-stack.zinderNodeAuthEnv" -}}
{{- $zinder := .ctx.Values.zinder -}}
{{- $credentials := .ctx.Values.rpc.credentials -}}
{{- $staticAuth := eq (include "zcash-stack.zebraStaticAuthEnabled" .ctx) "true" -}}
{{- $hasCredPair := and $credentials.rpcUser $credentials.rpcPassword -}}
{{- $hasPartialCreds := and (not $credentials.existingSecret) (or $credentials.rpcUser $credentials.rpcPassword) (not $hasCredPair) -}}
{{- $hasBasicAuth := or $staticAuth $credentials.existingSecret $hasCredPair -}}
{{- if and $zinder.enabled .nodeUrl (not .paired) (not $zinder.node.cookieSecret.name) -}}
{{- if $hasPartialCreds -}}
{{- fail "zinder basic auth requires rpc.credentials.existingSecret or both rpc.credentials.rpcUser and rpc.credentials.rpcPassword" -}}
{{- end -}}
{{- if $hasBasicAuth -}}
{{- include "zcash-stack.validateRpcCredentialChars" $credentials -}}
- name: ZINDER_NODE__AUTH__METHOD
  value: basic
- name: ZINDER_NODE__AUTH__USERNAME
  valueFrom:
    secretKeyRef:
      name: {{ include "zcash-stack.rpcSecretName" .ctx | trim | quote }}
      key: {{ $credentials.usernameKey | quote }}
- name: ZINDER_NODE__AUTH__PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ include "zcash-stack.rpcSecretName" .ctx | trim | quote }}
      key: {{ $credentials.passwordKey | quote }}
{{- end -}}
{{- else if or .paired $zinder.node.cookieSecret.name -}}
- name: ZINDER_NODE__AUTH__METHOD
  value: cookie
- name: ZINDER_NODE__AUTH__PATH
  value: /var/run/auth/.cookie
{{- end -}}
{{- end -}}

{{- define "zcash-stack.zinderSegmentStoreEnv" -}}
{{- $seg := .Values.zinder.segmentStore | default dict -}}
{{- $backend := required "zinder.segmentStore.backend is required in readersDeployment mode" $seg.backend -}}
{{- if not (or (eq $backend "s3") (eq $backend "http")) -}}
{{- fail (printf "zinder.segmentStore.backend must be s3 or http, got %q" $backend) -}}
{{- end -}}
- name: ZINDER_STORAGE__SEGMENT_STORE__BACKEND
  value: {{ $backend | quote }}
{{- if eq $backend "http" }}
- name: ZINDER_STORAGE__SEGMENT_STORE__PUBLIC_BASE_URL
  value: {{ required "zinder.segmentStore.publicBaseUrl is required when zinder.segmentStore.backend is http" $seg.publicBaseUrl | quote }}
{{- with $seg.prefix }}
- name: ZINDER_STORAGE__SEGMENT_STORE__PREFIX
  value: {{ . | quote }}
{{- end }}
{{- else if eq $backend "s3" }}
- name: ZINDER_STORAGE__SEGMENT_STORE__ENDPOINT
  value: {{ required "zinder.segmentStore.endpoint is required when zinder.segmentStore.backend is s3" $seg.endpoint | quote }}
- name: ZINDER_STORAGE__SEGMENT_STORE__BUCKET
  value: {{ required "zinder.segmentStore.bucket is required when zinder.segmentStore.backend is s3" $seg.bucket | quote }}
{{- with $seg.region }}
- name: ZINDER_STORAGE__SEGMENT_STORE__REGION
  value: {{ . | quote }}
{{- end }}
{{- with $seg.prefix }}
- name: ZINDER_STORAGE__SEGMENT_STORE__PREFIX
  value: {{ . | quote }}
{{- end }}
{{- with $seg.addressingStyle }}
- name: ZINDER_STORAGE__SEGMENT_STORE__ADDRESSING_STYLE
  value: {{ . | quote }}
{{- end }}
- name: ZINDER_STORAGE__SEGMENT_STORE__ACCESS_KEY_ID
  valueFrom:
    secretKeyRef:
      name: {{ required "zinder.segmentStore.existingSecret is required when zinder.segmentStore.backend is s3" $seg.existingSecret | quote }}
      key: {{ required "zinder.segmentStore.accessKeyIdKey is required when zinder.segmentStore.backend is s3" $seg.accessKeyIdKey | quote }}
- name: ZINDER_STORAGE__SEGMENT_STORE__SECRET_ACCESS_KEY
  valueFrom:
    secretKeyRef:
      name: {{ $seg.existingSecret | quote }}
      key: {{ required "zinder.segmentStore.secretAccessKeyKey is required when zinder.segmentStore.backend is s3" $seg.secretAccessKeyKey | quote }}
{{- end -}}
{{- end -}}

{{- define "zcash-stack.zinderInitSnapshotContainer" -}}
{{- $zinder := .ctx.Values.zinder -}}
{{- $init := $zinder.initSnapshot | default dict -}}
{{- if $init.enabled -}}
{{- if eq $zinder.mode "readersDeployment" -}}
{{- fail "zinder.initSnapshot is only supported in singlePodStatefulSet mode" -}}
{{- end -}}
{{- if .paired -}}
{{- fail "zinder.initSnapshot requires a running validator node; set zinder.node.rpcUrl in singlePodStatefulSet mode" -}}
{{- end -}}
{{- $avail := $init.availabilityUrl | default "" -}}
{{- $src := $init.source | default "" -}}
{{- if and $avail $src -}}
{{- fail "zinder.initSnapshot.availabilityUrl and zinder.initSnapshot.source are mutually exclusive" -}}
{{- end -}}
{{- if and (not $avail) (not $src) -}}
{{- fail "zinder.initSnapshot requires either availabilityUrl or source" -}}
{{- end -}}
{{- $keys := $init.publicKeys | default list -}}
{{- if eq (len $keys) 0 -}}
{{- fail "zinder.initSnapshot.publicKeys requires at least one 64-character hex Ed25519 public key" -}}
{{- end -}}
{{- range $keys -}}
{{- if not (regexMatch "^[0-9a-fA-F]{64}$" (toString .)) -}}
{{- fail (printf "zinder.initSnapshot.publicKeys entries must be 64 hexadecimal characters, got %q" (toString .)) -}}
{{- end -}}
{{- end -}}
{{- $hasMinRev := not (kindIs "invalid" $init.minRevision) -}}
{{- if and $hasMinRev $src -}}
{{- fail "zinder.initSnapshot.minRevision is only supported with zinder.initSnapshot.availabilityUrl" -}}
{{- end -}}
{{- $testnet := eq (include "zcash-stack.testnet" .ctx) "true" -}}
{{- $port := ternary 18232 8232 $testnet -}}
{{- $nodeUrl := $zinder.node.rpcUrl | default (printf "http://%s:%d" .ctx.Values.zebra.name $port) -}}
- name: bootstrap-snapshot
  image: {{ $zinder.image.repository }}:{{ $zinder.image.tag }}{{ with $zinder.image.hash }}@sha256:{{ . }}{{ end }}
  imagePullPolicy: {{ $zinder.image.pullPolicy }}
  args:
    - snapshot
    - bootstrap-from-snapshot
    {{- if $avail }}
    - --availability-url
    - {{ $avail | quote }}
    {{- else }}
    - --source
    - {{ $src | quote }}
    {{- end }}
    {{- range $keys }}
    - --public-key
    - {{ toString . | quote }}
    {{- end }}
    {{- if $hasMinRev }}
    - --min-revision
    - {{ $init.minRevision | toString | quote }}
    {{- end }}
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    capabilities:
      drop: [ALL]
    seccompProfile:
      type: RuntimeDefault
  env:
    - name: ZINDER_NETWORK__NAME
      value: {{ $zinder.network | default (ternary "zcash-testnet" "zcash-mainnet" $testnet) | quote }}
    - name: ZINDER_STORAGE__DATA_DIR
      value: /var/lib/zinder
    - name: ZINDER_NODE__JSON_RPC_ADDR
      value: {{ $nodeUrl | quote }}
    {{- with (include "zcash-stack.zinderNodeAuthEnv" (dict "ctx" .ctx "nodeUrl" $nodeUrl "paired" false)) }}
    {{- . | nindent 4 }}
    {{- end }}
  resources:
    {{- toYaml $zinder.resources | nindent 4 }}
  volumeMounts:
    - name: {{ .claimName }}
      mountPath: /var/lib/zinder
    - name: zinder-tmp
      mountPath: /tmp
    {{- if $zinder.node.cookieSecret.name }}
    - name: node-cookie
      mountPath: /var/run/auth
      readOnly: true
    {{- end }}
{{- end -}}
{{- end -}}

{{- define "zcash-stack.zinderContainer" -}}
{{- include "zcash-stack.validateZebraRpcAuth" .ctx -}}
{{- $zinder := .ctx.Values.zinder -}}
{{- $preset := include "zcash-stack.zinderPreset" .ctx -}}
{{- $ports := include "zcash-stack.zinderPorts" .ctx | fromYamlArray -}}
{{- $readers := eq $zinder.mode "readersDeployment" -}}
{{- $testnet := eq (include "zcash-stack.testnet" .ctx) "true" -}}
{{- $port := ternary 18232 8232 $testnet -}}
{{- $nodeUrl := $zinder.node.rpcUrl -}}
{{- if .paired -}}
{{- $nodeUrl = printf "http://127.0.0.1:%d" $port -}}
{{- else if not $readers -}}
{{- $nodeUrl = $nodeUrl | default (printf "http://%s:%d" .ctx.Values.zebra.name $port) -}}
{{- end -}}
- name: zinder
  image: {{ $zinder.image.repository }}:{{ $zinder.image.tag }}{{ with $zinder.image.hash }}@sha256:{{ . }}{{ end }}
  imagePullPolicy: {{ $zinder.image.pullPolicy }}
  args:
    - serve
    {{- if $readers }}
    - --readers-only
    - --preset
    - {{ $preset | quote }}
    {{- end }}
  securityContext:
    runAsNonRoot: true
    runAsUser: 10001
    runAsGroup: 10001
    allowPrivilegeEscalation: false
    readOnlyRootFilesystem: true
    capabilities:
      drop: [ALL]
    seccompProfile:
      type: RuntimeDefault
  env:
    - name: ZINDER_DEPLOYMENT__PRESET
      value: {{ $preset | quote }}
    - name: ZINDER_NETWORK__NAME
      value: {{ $zinder.network | default (ternary "zcash-testnet" "zcash-mainnet" $testnet) | quote }}
    - name: ZINDER_SECURITY__ALLOW_PUBLIC_BIND
      value: "true"
    {{- range $ports }}
    - name: {{ .env }}
      value: {{ printf "[::]:%d" (int .port) | quote }}
    {{- end }}
    {{- with $nodeUrl }}
    - name: ZINDER_NODE__JSON_RPC_ADDR
      value: {{ . | quote }}
    {{- end }}
    {{- if and (not $readers) $zinder.node.indexerGrpcUrl }}
    - name: ZINDER_NODE__INDEXER_GRPC_ADDR
      value: {{ $zinder.node.indexerGrpcUrl | quote }}
    {{- end }}
    {{- with (include "zcash-stack.zinderNodeAuthEnv" (dict "ctx" .ctx "nodeUrl" $nodeUrl "paired" .paired)) }}
    {{- . | nindent 4 }}
    {{- end }}
    {{- if $readers }}
    - name: ZINDER_STORAGE__ENGINE
      value: postgres
    - name: ZINDER_STORAGE__POSTGRES__READ_URL
      valueFrom:
        secretKeyRef:
          name: {{ required "zinder.postgres.existingSecret is required in readersDeployment mode" $zinder.postgres.existingSecret | quote }}
          key: {{ required "zinder.postgres.existingSecretKey is required in readersDeployment mode" $zinder.postgres.existingSecretKey | quote }}
    {{- include "zcash-stack.zinderSegmentStoreEnv" .ctx | nindent 4 }}
    {{- else }}
    - name: ZINDER_STORAGE__DATA_DIR
      value: /var/lib/zinder
    {{- end }}
  ports:
    {{- range $ports }}
    - name: {{ .name }}
      containerPort: {{ .port }}
    {{- end }}
  startupProbe:
    exec:
      command: ["/usr/local/bin/zinder", "healthcheck", "--addr", "127.0.0.1:9108"]
    periodSeconds: 5
    timeoutSeconds: 3
    failureThreshold: 12
  readinessProbe:
    exec:
      command: ["/usr/local/bin/zinder", "healthcheck", "--ready", "--addr", "127.0.0.1:9108"]
    periodSeconds: 15
    timeoutSeconds: 5
  livenessProbe:
    exec:
      command: ["/usr/local/bin/zinder", "healthcheck", "--addr", "127.0.0.1:9108"]
    periodSeconds: 30
    timeoutSeconds: 5
  resources:
    {{- toYaml $zinder.resources | nindent 4 }}
  volumeMounts:
    {{- if not $readers }}
    - name: {{ .claimName }}
      mountPath: /var/lib/zinder
    {{- end }}
    - name: zinder-tmp
      mountPath: /tmp
    {{- if or .paired $zinder.node.cookieSecret.name }}
    - name: node-cookie
      mountPath: /var/run/auth
      readOnly: true
    {{- end }}
{{- end -}}

{{- define "zcash-stack.zinderClaim" -}}
- metadata:
    name: {{ .name }}
  spec:
    accessModes: [ReadWriteOnce]
    resources:
      requests:
        storage: {{ .zinder.volumes.data.size }}
    {{- with .zinder.storageClassName }}
    storageClassName: {{ . | quote }}
    {{- end }}
    {{- include "zcash-stack.pvcDataSource" .zinder | nindent 4 }}
{{- end -}}
