{{- define "zcash-stack.zinderPaired" -}}
{{- if and .Values.zinder.enabled (eq .Values.zinder.mode "singlePodStatefulSet") .Values.zebra.enabled .Values.zebra.rpc.enableCookieAuth (not .Values.zinder.node.rpcUrl) -}}
true
{{- end -}}
{{- end -}}

{{- define "zcash-stack.zinderPorts" -}}
- name: compat-grpc
  port: 9067
  env: ZINDER_COMPAT__LISTEN_ADDR
- name: query-grpc
  port: 9102
  env: ZINDER_QUERY__LISTEN_ADDR
- name: explorer-grpc
  port: 9068
  env: ZINDER_EXPLORER__LISTEN_ADDR
- name: cipherscan-http
  port: 9070
  env: ZINDER_CIPHERSCAN__LISTEN_ADDR
- name: ops
  port: 9108
  env: ZINDER_OPS__LISTEN_ADDR
{{- end -}}

{{- define "zcash-stack.zinderContainer" -}}
{{- include "zcash-stack.validateZebraRpcAuth" .ctx -}}
{{- $zinder := .ctx.Values.zinder -}}
{{- $staticAuth := eq (include "zcash-stack.zebraStaticAuthEnabled" .ctx) "true" -}}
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
    - --topology
    - postgres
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
    - name: ZINDER_DEPLOYMENT__PROFILE
      value: explorer
    - name: ZINDER_NETWORK__NAME
      value: {{ $zinder.network | default (ternary "zcash-testnet" "zcash-mainnet" $testnet) | quote }}
    - name: ZINDER_SECURITY__ALLOW_PUBLIC_BIND
      value: "true"
    {{- range (include "zcash-stack.zinderPorts" . | fromYamlArray) }}
    - name: {{ .env }}
      value: {{ printf "[::]:%d" (int .port) | quote }}
    {{- end }}
    {{- with $nodeUrl }}
    - name: ZINDER_NODE__JSON_RPC_ADDR
      value: {{ . | quote }}
    {{- end }}
    {{- if and $staticAuth $nodeUrl (not .paired) (not $zinder.node.cookieSecret.name) }}
    - name: ZINDER_NODE__AUTH__METHOD
      value: basic
    - name: ZINDER_NODE__AUTH__USERNAME
      valueFrom:
        secretKeyRef:
          name: {{ include "zcash-stack.rpcSecretName" .ctx | trim | quote }}
          key: {{ .ctx.Values.rpc.credentials.usernameKey | quote }}
    - name: ZINDER_NODE__AUTH__PASSWORD
      valueFrom:
        secretKeyRef:
          name: {{ include "zcash-stack.rpcSecretName" .ctx | trim | quote }}
          key: {{ .ctx.Values.rpc.credentials.passwordKey | quote }}
    {{- else if or .paired $zinder.node.cookieSecret.name }}
    - name: ZINDER_NODE__AUTH__METHOD
      value: cookie
    - name: ZINDER_NODE__AUTH__PATH
      value: /var/run/auth/.cookie
    {{- end }}
    {{- if $readers }}
    - name: ZINDER_POSTGRES__URL
      valueFrom:
        secretKeyRef:
          name: {{ required "zinder.postgres.existingSecret is required in readersDeployment mode" $zinder.postgres.existingSecret | quote }}
          key: {{ required "zinder.postgres.existingSecretKey is required in readersDeployment mode" $zinder.postgres.existingSecretKey | quote }}
    {{- else }}
    - name: ZINDER_STORAGE__DATA_DIR
      value: /var/lib/zinder
    {{- end }}
  ports:
    {{- range (include "zcash-stack.zinderPorts" . | fromYamlArray) }}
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
