{{/* Shared template helpers for the zcash-stack chart. */}}

{{/*
zcash-stack.testnet - "true"/"false" for the release's network. lightwalletd, zaino and
explorer derive the backend RPC port from this. zebra wins when enabled so existing
releases render unchanged; a zakura-only release falls back to zakura.testnet.
Usage:
  {{ if eq (include "zcash-stack.testnet" .) "true" }}18232{{ else }}8232{{ end }}
*/}}
{{- define "zcash-stack.testnet" -}}
{{- if .Values.zebra.enabled -}}
{{ .Values.zebra.testnet }}
{{- else if .Values.zakura.enabled -}}
{{ .Values.zakura.testnet }}
{{- else -}}
{{ .Values.zebra.testnet }}
{{- end -}}
{{- end -}}

{{/*
zcash-stack.podSecurityContext - pod securityContext that sets volume ownership
via fsGroup (OnRootMismatch) instead of a root chown init container.
Usage:
  {{- include "zcash-stack.podSecurityContext" (dict "uid" 2001 "global" .Values.global) | nindent 6 }}
*/}}
{{- define "zcash-stack.podSecurityContext" -}}
{{- if and .global.fsGroup.enabled (not .restricted) }}
securityContext:
  fsGroup: {{ .uid }}
  fsGroupChangePolicy: OnRootMismatch
{{- else if or .global.fsGroup.enabled .restricted }}
securityContext:
  {{- if .global.fsGroup.enabled }}
  fsGroup: {{ .uid }}
  fsGroupChangePolicy: OnRootMismatch
  {{- end }}
  {{- if .restricted }}
  runAsNonRoot: true
  seccompProfile:
    type: RuntimeDefault
  {{- end }}
{{- end }}
{{- end -}}

{{/*
zcash-stack.podSecurityRestricted - "true" when global.podSecurity.restricted is set.
*/}}
{{- define "zcash-stack.podSecurityRestricted" -}}
{{- if dig "podSecurity" "restricted" false .Values.global -}}
true
{{- end -}}
{{- end -}}

{{/*
zcash-stack.restrictedContainerSecurity - Restricted PSS container fields.
Emits nothing unless .restricted is true. Callers add runAsUser when the image is root.
*/}}
{{- define "zcash-stack.restrictedContainerSecurity" -}}
{{- if .restricted -}}
runAsNonRoot: true
allowPrivilegeEscalation: false
capabilities:
  drop:
    - ALL
seccompProfile:
  type: RuntimeDefault
{{- end }}
{{- end -}}

{{/*
zcash-stack.zebraStaticAuthEnabled - "true" when Zebra is on and static RPC auth is requested.
*/}}
{{- define "zcash-stack.zebraStaticAuthEnabled" -}}
{{- if and .Values.zebra.enabled (dig "staticAuth" "enabled" false .Values.zebra.rpc) -}}
true
{{- end -}}
{{- end -}}

{{/*
zcash-stack.validateRpcCredentialChars - fail closed on characters that break HTTP Basic
auth or differ between Zebra's password file reader and env-based clients.
*/}}
{{- define "zcash-stack.validateRpcCredentialChars" -}}
{{- if not .existingSecret -}}
{{- if regexMatch "[:\\r\\n]" (toString .rpcUser) -}}
{{- fail "rpc.credentials.rpcUser must not contain colons or line endings" -}}
{{- end -}}
{{- if regexMatch "[\\r\\n]" (toString .rpcPassword) -}}
{{- fail "rpc.credentials.rpcPassword must not contain line endings (Zebra trims CR/LF from rpc_password_file while env-based clients such as Zinder send raw bytes)" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
zcash-stack.isValidIpv4 - returns "true" when the input is a strict dotted-quad IPv4
address with octets 0..255 and no leading zeros.
*/}}
{{- define "zcash-stack.isValidIpv4" -}}
{{- $octets := splitList "." . -}}
{{- if eq (len $octets) 4 -}}
{{- $ok := true -}}
{{- range $octets -}}
{{- if not (regexMatch "^(0|[1-9][0-9]{0,2})$" .) -}}
{{- $ok = false -}}
{{- else if gt (int .) 255 -}}
{{- $ok = false -}}
{{- end -}}
{{- end -}}
{{- if $ok -}}true{{- end -}}
{{- end -}}
{{- end -}}

{{/*
zcash-stack.zebraIndexerGrpcPort - validate zebra.rpc.indexerListenAddr strictly as a
numeric SocketAddr (matching Rust std::net::SocketAddr), reject collisions with Zebra's
JSON-RPC port, and return the decimal port only for non-loopback addresses.
*/}}
{{- define "zcash-stack.zebraIndexerGrpcPort" -}}
{{- with .Values.zebra.rpc.indexerListenAddr -}}
{{- $addr := toString . -}}
{{- $host := "" -}}
{{- $portStr := "" -}}
{{- $isLoopback := false -}}
{{- if hasPrefix "[" $addr -}}
{{- if not (regexMatch "^\\[[0-9A-Fa-f:.]+\\]:[0-9]+$" $addr) -}}
{{- fail (printf "zebra.rpc.indexerListenAddr must be a numeric SocketAddr host:port (for example \"0.0.0.0:8155\" or \"[::]:8155\"), got %q" $addr) -}}
{{- end -}}
{{- $parts := splitList "]:" (trimPrefix "[" $addr) -}}
{{- $host = index $parts 0 -}}
{{- $portStr = index $parts 1 -}}
{{- if or (contains ":::" $host) (gt (len (splitList "::" $host)) 2) (and (hasPrefix ":" $host) (not (hasPrefix "::" $host))) (and (hasSuffix ":" $host) (not (hasSuffix "::" $host))) -}}
{{- fail (printf "zebra.rpc.indexerListenAddr must be a valid IPv6 SocketAddr (for example \"[::]:8155\"), got %q" $addr) -}}
{{- end -}}
{{- $hasCompression := contains "::" $host -}}
{{- $halves := splitList "::" $host -}}
{{- $leftGroups := list -}}
{{- $rightGroups := list -}}
{{- if index $halves 0 -}}
{{- $leftGroups = splitList ":" (index $halves 0) -}}
{{- end -}}
{{- if and $hasCompression (index $halves 1) -}}
{{- $rightGroups = splitList ":" (index $halves 1) -}}
{{- end -}}
{{- $prefixGroups := list -}}
{{- $lastGroup := "" -}}
{{- $hasIpv4Tail := false -}}
{{- if $hasCompression -}}
{{- $prefixGroups = $leftGroups -}}
{{- if gt (len $rightGroups) 0 -}}
{{- $lastIdx := sub (len $rightGroups) 1 -}}
{{- $lastGroup = index $rightGroups $lastIdx -}}
{{- range $i, $g := $rightGroups -}}
{{- if lt $i $lastIdx -}}
{{- $prefixGroups = append $prefixGroups $g -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- else -}}
{{- $lastIdx := sub (len $leftGroups) 1 -}}
{{- $lastGroup = index $leftGroups $lastIdx -}}
{{- range $i, $g := $leftGroups -}}
{{- if lt $i $lastIdx -}}
{{- $prefixGroups = append $prefixGroups $g -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- range $prefixGroups -}}
{{- if not (regexMatch "^[0-9A-Fa-f]{1,4}$" .) -}}
{{- fail (printf "zebra.rpc.indexerListenAddr must be a valid IPv6 SocketAddr, got %q" $addr) -}}
{{- end -}}
{{- end -}}
{{- $groupCount := len $prefixGroups -}}
{{- if $lastGroup -}}
{{- if contains "." $lastGroup -}}
{{- if not (eq (include "zcash-stack.isValidIpv4" $lastGroup) "true") -}}
{{- fail (printf "zebra.rpc.indexerListenAddr must be a valid IPv6 SocketAddr, got %q" $addr) -}}
{{- end -}}
{{- $hasIpv4Tail = true -}}
{{- $groupCount = add $groupCount 2 -}}
{{- else -}}
{{- if not (regexMatch "^[0-9A-Fa-f]{1,4}$" $lastGroup) -}}
{{- fail (printf "zebra.rpc.indexerListenAddr must be a valid IPv6 SocketAddr, got %q" $addr) -}}
{{- end -}}
{{- $groupCount = add $groupCount 1 -}}
{{- end -}}
{{- end -}}
{{- if or (and $hasCompression (ge $groupCount 8)) (and (not $hasCompression) (ne $groupCount 8)) -}}
{{- fail (printf "zebra.rpc.indexerListenAddr must be a valid IPv6 SocketAddr, got %q" $addr) -}}
{{- end -}}
{{- $allPrefixZero := true -}}
{{- range $prefixGroups -}}
{{- if not (regexMatch "^0+$" .) -}}
{{- $allPrefixZero = false -}}
{{- end -}}
{{- end -}}
{{- if and $allPrefixZero (or (and $hasIpv4Tail (eq $lastGroup "0.0.0.1")) (and (not $hasIpv4Tail) $lastGroup (regexMatch "^0*1$" $lastGroup))) -}}
{{- $isLoopback = true -}}
{{- end -}}
{{- else -}}
{{- if not (regexMatch "^([0-9]{1,3}\\.){3}[0-9]{1,3}:[0-9]+$" $addr) -}}
{{- fail (printf "zebra.rpc.indexerListenAddr must be a numeric SocketAddr host:port (for example \"0.0.0.0:8155\" or \"[::]:8155\"), got %q" $addr) -}}
{{- end -}}
{{- $parts := splitList ":" $addr -}}
{{- $host = index $parts 0 -}}
{{- $portStr = index $parts 1 -}}
{{- if not (eq (include "zcash-stack.isValidIpv4" $host) "true") -}}
{{- fail (printf "zebra.rpc.indexerListenAddr must be a valid IPv4 SocketAddr (for example \"0.0.0.0:8155\"), got %q" $addr) -}}
{{- end -}}
{{- $isLoopback = eq (index (splitList "." $host) 0) "127" -}}
{{- end -}}
{{- if or (hasPrefix "0" $portStr) (gt (len $portStr) 5) -}}
{{- fail (printf "zebra.rpc.indexerListenAddr port must be between 1 and 65535, got %q" $addr) -}}
{{- end -}}
{{- $port := int $portStr -}}
{{- if or (lt $port 1) (gt $port 65535) -}}
{{- fail (printf "zebra.rpc.indexerListenAddr port must be between 1 and 65535, got %q" $addr) -}}
{{- end -}}
{{- $rpcPort := ternary 18232 8232 $.Values.zebra.testnet -}}
{{- if eq $port $rpcPort -}}
{{- fail (printf "zebra.rpc.indexerListenAddr port %d collides with Zebra's JSON-RPC port %d" $port $rpcPort) -}}
{{- end -}}
{{- if not $isLoopback -}}
{{- printf "%d" $port -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
zcash-stack.validateZebraRpcAuth - fail closed on static-auth conflicts.
Static auth reuses rpc.credentials and cannot be combined with cookie auth or a
paired Zinder (that mode only exists to share the cookie file).
*/}}
{{- define "zcash-stack.validateZebraRpcAuth" -}}
{{- $credentials := .Values.rpc.credentials -}}
{{- $staticAuth := eq (include "zcash-stack.zebraStaticAuthEnabled" .) "true" -}}
{{- if $staticAuth -}}
{{- if .Values.zebra.rpc.enableCookieAuth -}}
{{- fail "zebra.rpc.staticAuth.enabled and zebra.rpc.enableCookieAuth cannot both be true" -}}
{{- end -}}
{{- if not (or $credentials.existingSecret (and $credentials.rpcUser $credentials.rpcPassword)) -}}
{{- fail "zebra.rpc.staticAuth.enabled requires rpc.credentials.existingSecret or both rpc.credentials.rpcUser and rpc.credentials.rpcPassword" -}}
{{- end -}}
{{- include "zcash-stack.validateRpcCredentialChars" $credentials -}}
{{- if and .Values.zinder.enabled (eq .Values.zinder.mode "singlePodStatefulSet") (not .Values.zinder.node.rpcUrl) -}}
{{- fail "paired Zinder only shares Zebra's cookie; set zinder.node.rpcUrl or disable zebra.rpc.staticAuth.enabled" -}}
{{- end -}}
{{- else -}}
{{- $hasAnyRpcCreds := or $credentials.existingSecret $credentials.rpcUser $credentials.rpcPassword -}}
{{- $paired := eq (include "zcash-stack.zinderPaired" .) "true" -}}
{{- if and .Values.zinder.enabled .Values.zebra.enabled (not $paired) (not .Values.zinder.node.cookieSecret.name) $hasAnyRpcCreds -}}
{{- $url := .Values.zinder.node.rpcUrl | default "" | toString | trim -}}
{{- $targetsChartZebra := false -}}
{{- if not $url -}}
{{- $targetsChartZebra = eq .Values.zinder.mode "singlePodStatefulSet" -}}
{{- else -}}
{{- $withoutScheme := regexReplaceAll "^[a-zA-Z][a-zA-Z0-9+.-]*://" $url "" -}}
{{- $authority := index (splitList "/" $withoutScheme) 0 -}}
{{- $authority = index (splitList "?" $authority) 0 -}}
{{- $authority = index (splitList "#" $authority) 0 -}}
{{- if contains "@" $authority -}}
{{- $atParts := splitList "@" $authority -}}
{{- $authority = index $atParts (sub (len $atParts) 1) -}}
{{- end -}}
{{- $rpcHost := "" -}}
{{- if hasPrefix "[" $authority -}}
{{- $rpcHost = index (splitList "]" (trimPrefix "[" $authority)) 0 -}}
{{- else -}}
{{- $rpcHost = index (splitList ":" $authority) 0 -}}
{{- end -}}
{{- $rpcHost = lower (trimSuffix "." $rpcHost) -}}
{{- $zebraName := lower (toString .Values.zebra.name) -}}
{{- $targetsChartZebra = or (eq $rpcHost $zebraName) (hasPrefix (printf "%s." $zebraName) $rpcHost) -}}
{{- end -}}
{{- if $targetsChartZebra -}}
{{- fail (printf "rpc.credentials is configured for Zinder targeting chart-managed Zebra (%s) without zebra.rpc.staticAuth.enabled; set zebra.rpc.staticAuth.enabled: true alongside zinder.node.rpcUrl (with zebra.rpc.enableCookieAuth: false)" .Values.zebra.name) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
zcash-stack.restoreInitContainer - idempotent, resumable snapshot-restore init
container (markers: .snapshot-complete / .snapshot-inprogress). A non-empty unmarked
volume is adopted (never wiped) unless adoptExisting is false, which wipes and
restores instead. Downloader by URL scheme: gs:// via gsutil on the cloud-sdk image,
http(s):// via wget on alpine. URL, SHA-256, and strip components are container
env (SNAPSHOT_URL, SNAPSHOT_SHA256, SNAPSHOT_STRIP), not shell literals. A non-empty
sha256 must be 64 hex characters. A non-empty url must be https://, http://, or gs://.
Optional: compression "zstd" (https only, adds zstd via apk), stripComponents (default 1;
zakura's tar is rooted at state/ so it passes 0), resumable (aria2c to a scratch file on
the volume instead of streaming, so a dropped connection resumes instead of restarting;
needs room for the archive AND the extracted data), sha256 (verified when resumable).
Usage:
  {{- include "zcash-stack.restoreInitContainer" (dict
        "url" .Values.zebra.initSnapshot.url
        "uid" "2001"
        "claimName" (printf "%s-data" .Values.zebra.name)
        "doChown" (not .Values.global.fsGroup.enabled)
        "adoptExisting" .Values.zebra.initSnapshot.adoptExisting
        "global" .Values.global) | nindent 6 }}
*/}}
{{- define "zcash-stack.restoreInitContainer" -}}
{{- $url := "" -}}
{{- if not (kindIs "invalid" .url) }}{{- $url = .url | toString }}{{- end -}}
{{- $sha := "" -}}
{{- if not (kindIs "invalid" .sha256) }}{{- $sha = .sha256 | toString }}{{- end -}}
{{- if and $sha (not (regexMatch "^[0-9a-fA-F]{64}$" $sha)) -}}
{{- fail (printf "initSnapshot.sha256 must be 64 hexadecimal characters, got %q" $sha) -}}
{{- end -}}
{{- if and $url (not (or (hasPrefix "https://" $url) (hasPrefix "http://" $url) (hasPrefix "gs://" $url))) -}}
{{- fail (printf "initSnapshot.url must use https://, http://, or gs://, got %q" $url) -}}
{{- end -}}
{{- $isGcs := hasPrefix "gs://" $url -}}
{{- $zstd := eq (toString .compression) "zstd" -}}
{{- if and $zstd $isGcs }}{{ fail "initSnapshot: compression zstd is only supported for http(s) URLs (the cloud-sdk image has no zstd)" }}{{ end -}}
{{- $strip := 1 -}}
{{- if not (kindIs "invalid" .stripComponents) }}{{- $strip = .stripComponents }}{{- end -}}
{{- $resumable := eq (toString .resumable) "true" -}}
{{- if and $resumable $isGcs }}{{ fail "initSnapshot: resumable is only supported for http(s) URLs" }}{{ end -}}
{{- /* Wiping an adopted dataset means unlinking files the previous image wrote as
       root, which the data uid can't do under fsGroup, so wipe as root and chown back. */}}
{{- $asRoot := or .doChown (eq (toString .adoptExisting) "false") }}
{{- /* zstd/aria2 need apk, which needs root. Kept separate from $asRoot so it doesn't also
       trigger a pointless chown -R over a few hundred GiB of restored state. */}}
{{- if and .restricted (or $asRoot $zstd $resumable) -}}
{{- fail "global.podSecurity.restricted cannot run restore-snapshot as root (incompatible with doChown, adoptExisting=false, compression zstd, or resumable)" -}}
{{- end -}}
- name: restore-snapshot
  {{- if $isGcs }}
  image: {{ .global.images.cloudSdk.repository }}:{{ .global.images.cloudSdk.tag }}@sha256:{{ .global.images.cloudSdk.hash }}
  {{- else }}
  image: alpine:{{ .global.images.alpine.tag }}@sha256:{{ .global.images.alpine.hash }}
  {{- end }}
  securityContext:
    {{- if or $asRoot $zstd $resumable }}
    runAsUser: 0
    {{- else }}
    runAsUser: {{ .uid }}
    runAsNonRoot: true
    {{- if .restricted }}
    allowPrivilegeEscalation: false
    capabilities:
      drop:
        - ALL
    seccompProfile:
      type: RuntimeDefault
    {{- end }}
    {{- end }}
  env:
    - name: SNAPSHOT_URL
      value: {{ $url | quote }}
    - name: SNAPSHOT_SHA256
      value: {{ $sha | quote }}
    - name: SNAPSHOT_STRIP
      value: {{ $strip | quote }}
    {{- if $isGcs }}
    # gsutil writes state under $HOME; the data uid has no home, so point it at /tmp.
    - name: HOME
      value: /tmp
  command: ["/bin/bash", "-c"]
    {{- else }}
  command: ["/bin/sh", "-c"]
    {{- end }}
  args:
    - |
      set -eu
      set -o pipefail
      DATA_DIR=/data
      : "$SNAPSHOT_URL" "$SNAPSHOT_SHA256" "$SNAPSHOT_STRIP"
      DO_CHOWN="{{ $asRoot }}"
      UID_OWNER="{{ .uid }}"
      COMPLETE="$DATA_DIR/.snapshot-complete"
      INPROGRESS="$DATA_DIR/.snapshot-inprogress"
      {{- if $resumable }}
      DL_DIR="$DATA_DIR/.snapshot-dl"
      DL_FILE="$DL_DIR/snapshot.dat"
      {{- end }}
      {{- if $resumable }}
      is_empty() { [ -z "$(ls -A "$DATA_DIR" 2>/dev/null | grep -vE '^(lost\+found|\.snapshot-dl)$' || true)" ]; }
      {{- else }}
      is_empty() { [ -z "$(ls -A "$DATA_DIR" 2>/dev/null | grep -v '^lost+found$' || true)" ]; }
      {{- end }}
      restore() {
        echo "Restoring snapshot from $SNAPSHOT_URL ...";
        {{- if $resumable }}
        apk add --no-cache aria2 {{ if $zstd }}zstd{{ end }};
        {{- else if $zstd }}
        apk add --no-cache zstd;
        {{- end }}
        {{- /* The partial download lives under $DATA_DIR, so it must survive the wipe
               or every retry would start from zero, which is the bug this fixes. */}}
        find "$DATA_DIR" -mindepth 1 -maxdepth 1 ! -name 'lost+found' {{ if $resumable }}! -name '.snapshot-dl' {{ end }}-exec rm -rf {} + ;
        : > "$INPROGRESS";
        {{- if $resumable }}
        mkdir -p "$DL_DIR";
        # -c resumes an interrupted transfer across container restarts; aria2 also
        # retries individual segments, which plain wget streaming cannot do.
        aria2c -c -x8 -s8 -j1 --max-tries=0 --retry-wait=10 --file-allocation=none \
          --summary-interval=60 --console-log-level=warn \
          {{ if $sha }}--checksum=sha-256="$SNAPSHOT_SHA256" {{ end }}-d "$DL_DIR" -o snapshot.dat "$SNAPSHOT_URL";
        {{- if $zstd }}
        zstd -dc "$DL_FILE" | tar --strip-components="$SNAPSHOT_STRIP" -xf - -C "$DATA_DIR";
        {{- else }}
        tar --strip-components="$SNAPSHOT_STRIP" -xf "$DL_FILE" -C "$DATA_DIR";
        {{- end }}
        rm -rf "$DL_DIR";
        {{- else if $isGcs }}
        gsutil -q -o "GSUtil:state_dir=/tmp/gsutil" cp "$SNAPSHOT_URL" - | tar --strip-components="$SNAPSHOT_STRIP" -xf - -C "$DATA_DIR";
        {{- else if $zstd }}
        wget -qO- "$SNAPSHOT_URL" | zstd -dc | tar --strip-components="$SNAPSHOT_STRIP" -xf - -C "$DATA_DIR";
        {{- else }}
        wget -qO- "$SNAPSHOT_URL" | tar --strip-components="$SNAPSHOT_STRIP" -xf - -C "$DATA_DIR";
        {{- end }}
        rm -f "$INPROGRESS";
        : > "$COMPLETE";
        echo "Snapshot restore complete.";
      }
      if [ -f "$COMPLETE" ]; then
        echo "Complete marker present. Skipping restore.";
      elif [ -f "$INPROGRESS" ]; then
        echo "Interrupted restore detected. Wiping and re-restoring.";
        restore;
      elif is_empty; then
        echo "Volume empty. Restoring.";
        restore;
      else
        {{- if (eq (toString .adoptExisting) "false") }}
        echo "Non-empty volume without markers: wiping and restoring (adoptExisting=false).";
        restore;
        {{- else }}
        echo "Non-empty volume without markers: adopting existing dataset as complete.";
        : > "$COMPLETE";
        {{- end }}
      fi
      if [ "$DO_CHOWN" = "true" ]; then
        echo "chown -R $UID_OWNER $DATA_DIR";
        chown -R "$UID_OWNER" "$DATA_DIR";
      fi
  volumeMounts:
    - name: {{ .claimName }}
      mountPath: /data
{{- end -}}

{{/*
zcash-stack.setPermissionsInitContainer - root chown fallback when
global.fsGroup.enabled is false and no snapshot restore is configured.
Usage:
  {{- include "zcash-stack.setPermissionsInitContainer" (dict
        "uid" "2001" "claimName" "zebra-data" "global" .Values.global) | nindent 6 }}
*/}}
{{- define "zcash-stack.setPermissionsInitContainer" -}}
{{- if .restricted }}
{{- fail "global.podSecurity.restricted cannot run set-permissions as root; enable global.fsGroup or disable restricted mode" }}
{{- end }}
- name: set-permissions
  image: busybox:{{ .global.images.busybox.tag }}@sha256:{{ .global.images.busybox.hash }}
  securityContext:
    runAsUser: 0
  command: ["/bin/sh", "-c"]
  args:
    - chown -R {{ .uid }} /data
  volumeMounts:
    - name: {{ .claimName }}
      mountPath: /data
{{- end -}}

{{/*
zcash-stack.ingress - standard networking.k8s.io/v1 Ingress for a service:
multiple hosts to one backend, parameterizable class/annotations, gRPC, and TLS via
cert-manager (set tls.clusterIssuer) or a bring-your-own Secret (set tls.secretName).
tls.hosts narrows the cert to a subset of hosts, for names that route here but are
ACMEd elsewhere (e.g. an edge proxy owns the public name). Default: all hosts.
gRPC on Traefik emits a native IngressRoute (h2c) + Certificate instead.
Usage:
  {{- include "zcash-stack.ingress" (dict
        "ctx" $
        "svc" .Values.lightwalletd.ingress
        "name" (printf "%s-%s" .Release.Name .Values.lightwalletd.name)
        "serviceName" .Values.lightwalletd.name
        "servicePort" .Values.lightwalletd.service.port) }}
*/}}
{{- define "zcash-stack.ingress" -}}
{{- $ctx := .ctx -}}
{{- $svc := .svc -}}
{{- $hosts := $svc.hosts | default (list) -}}
{{- if and $svc.enabled $hosts -}}
{{- $path := $svc.path | default "/" -}}
{{- $pathType := $svc.pathType | default "Prefix" -}}
{{- $tls := $svc.tls | default dict -}}
{{- $autoSecret := printf "%s-tls" .name -}}
{{- $secretName := $tls.secretName | default $autoSecret -}}
{{- $certManager := and $tls.enabled $tls.clusterIssuer (not $tls.secretName) -}}
{{- $isGrpc := eq ($svc.backendProtocol | default "HTTP") "GRPC" -}}
{{- $isTraefik := eq (toString ($svc.className | default "")) "traefik" -}}
{{- if and $isGrpc $isTraefik -}}
{{/* Traefik's k8s Ingress ignores serversscheme, so a standard Ingress can't speak
     h2c to gRPC (HTTP 500); use a native IngressRoute (h2c) + explicit Certificate. */}}
{{- if $certManager }}
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: {{ .name }}
  labels:
    app.kubernetes.io/name: {{ .serviceName }}
    app.kubernetes.io/managed-by: {{ $ctx.Release.Service }}
spec:
  secretName: {{ $secretName | quote }}
  dnsNames:
  {{- range ($tls.hosts | default $hosts) }}
    - {{ . | quote }}
  {{- end }}
  issuerRef:
    name: {{ $tls.clusterIssuer | quote }}
    kind: ClusterIssuer
---
{{- end }}
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata:
  name: {{ .name }}
  labels:
    app.kubernetes.io/name: {{ .serviceName }}
    app.kubernetes.io/managed-by: {{ $ctx.Release.Service }}
spec:
  entryPoints:
    - {{ $svc.traefikEntryPoint | default "websecure" }}
  routes:
    - kind: Rule
      match: {{ range $i, $h := $hosts }}{{ if $i }} || {{ end }}Host(`{{ $h }}`){{ end }}
      services:
        - name: {{ $.serviceName }}
          port: {{ $.servicePort }}
          scheme: h2c
  {{- if $tls.enabled }}
  tls:
    secretName: {{ $secretName | quote }}
  {{- end }}
{{- else -}}
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: {{ .name }}
  labels:
    app.kubernetes.io/name: {{ .serviceName }}
    app.kubernetes.io/managed-by: {{ $ctx.Release.Service }}
  annotations:
    {{- if eq ($svc.backendProtocol | default "HTTP") "GRPC" }}
    nginx.ingress.kubernetes.io/backend-protocol: "GRPC"
    {{- end }}
    {{- if hasKey $tls "sslRedirect" }}
    nginx.ingress.kubernetes.io/ssl-redirect: {{ $tls.sslRedirect | quote }}
    {{- end }}
    {{- if $certManager }}
    cert-manager.io/cluster-issuer: {{ $tls.clusterIssuer | quote }}
    {{- end }}
    {{- with $svc.annotations }}
    {{- toYaml . | nindent 4 }}
    {{- end }}
spec:
  {{- with $svc.className }}
  ingressClassName: {{ . }}
  {{- end }}
  {{- if $tls.enabled }}
  tls:
    - hosts:
      {{- range ($tls.hosts | default $hosts) }}
        - {{ . | quote }}
      {{- end }}
      secretName: {{ $secretName | quote }}
  {{- end }}
  rules:
  {{- range $hosts }}
    - host: {{ . | quote }}
      http:
        paths:
          - path: {{ $path }}
            pathType: {{ $pathType }}
            backend:
              service:
                name: {{ $.serviceName }}
                port:
                  number: {{ $.servicePort }}
  {{- end }}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
zcash-stack.pdb - PodDisruptionBudget, rendered only when replicas > 1 (a
minAvailable:1 PDB on a single replica would block every node drain).
Usage:
  {{- include "zcash-stack.pdb" (dict
        "replicas" .Values.lightwalletd.replicas
        "name" .Values.lightwalletd.name
        "minAvailable" .Values.lightwalletd.pdb.minAvailable) }}
*/}}
{{- define "zcash-stack.pdb" -}}
{{- if gt (int .replicas) 1 -}}
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ .name }}-pdb
  labels:
    app: {{ .name }}
spec:
  minAvailable: {{ .minAvailable | default 1 }}
  selector:
    matchLabels:
      app: {{ .name }}
{{- end -}}
{{- end -}}

{{/*
zcash-stack.topologySpread - spread replicas across nodes and zones. Defaults to
ScheduleAnyway so single-node clusters still schedule; DoNotSchedule for strict.
Usage:
  {{- include "zcash-stack.topologySpread" (dict
        "cfg" .Values.lightwalletd.topologySpread "name" .Values.lightwalletd.name) | nindent 6 }}
*/}}
{{- define "zcash-stack.topologySpread" -}}
{{- if .cfg.enabled }}
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: {{ .cfg.whenUnsatisfiable | default "ScheduleAnyway" }}
    labelSelector:
      matchLabels:
        app: {{ .name }}
  - maxSkew: 1
    topologyKey: topology.kubernetes.io/zone
    whenUnsatisfiable: {{ .cfg.whenUnsatisfiable | default "ScheduleAnyway" }}
    labelSelector:
      matchLabels:
        app: {{ .name }}
{{- end }}
{{- end -}}

{{/*
zcash-stack.imagePullSecrets - render imagePullSecrets from the merged list of
secret names (global + optional per-workload). The secrets must already exist in
the namespace. Renders nothing when the list is empty.
Usage:
  {{- include "zcash-stack.imagePullSecrets" (concat (.Values.global.imagePullSecrets | default list) (.Values.zebra.imagePullSecrets | default list)) | nindent 6 }}
*/}}
{{- define "zcash-stack.imagePullSecrets" -}}
{{- $names := list -}}
{{- range (.Values.global.imagePullSecrets | default list) }}
  {{- if kindIs "string" . }}{{- $names = append $names . -}}{{- else }}{{- $names = append $names .name -}}{{- end }}
{{- end -}}
{{- if and .Values.imageCredentials .Values.imageCredentials.enabled }}{{- $names = append $names .Values.imageCredentials.name -}}{{- end -}}
{{- with $names }}
imagePullSecrets:
{{- range . }}
  - name: {{ . }}
{{- end }}
{{- end }}
{{- end -}}

{{- define "zcash-stack.scheduling" -}}
{{- $selector := deepCopy (.nodeSelector | default dict) -}}
{{- with .computeClass -}}
{{- if and (hasKey $selector "cloud.google.com/compute-class") (ne (get $selector "cloud.google.com/compute-class") .) -}}
{{- fail "computeClass conflicts with nodeSelector.cloud.google.com/compute-class" -}}
{{- end -}}
{{- $_ := set $selector "cloud.google.com/compute-class" . -}}
{{- end -}}
{{- with $selector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end -}}

{{- define "zcash-stack.pvcRetention" -}}
{{- with . }}
persistentVolumeClaimRetentionPolicy:
  whenDeleted: {{ .whenDeleted | default "Retain" }}
  whenScaled: {{ .whenScaled | default "Retain" }}
{{- end }}
{{- end -}}

{{- define "zcash-stack.pvcDataSource" -}}
{{- $initSnapshot := .initSnapshot | default dict -}}
{{- with .volumes.data.dataSource -}}
{{- if $initSnapshot.enabled -}}
{{- fail "volumes.data.dataSource and initSnapshot.enabled cannot be used together" -}}
{{- end }}
dataSource:
  apiGroup: {{ ternary .apiGroup "snapshot.storage.k8s.io" (hasKey . "apiGroup") | quote }}
  kind: {{ .kind | default "VolumeSnapshot" }}
  name: {{ required "volumes.data.dataSource.name is required" .name | quote }}
{{- end }}
{{- end -}}

{{- define "zcash-stack.rpcCredentialEnv" -}}
{{- $overrides := .overrides | default dict -}}
{{- if not (hasKey $overrides .userEnv) }}
- name: {{ .userEnv }}
  {{- if .secret }}
  valueFrom:
    secretKeyRef:
      name: {{ .secret | quote }}
      key: {{ .credentials.usernameKey | quote }}
  {{- else }}
  value: "unused"
  {{- end }}
{{- end }}
{{- if not (hasKey $overrides .passwordEnv) }}
- name: {{ .passwordEnv }}
  {{- if .secret }}
  valueFrom:
    secretKeyRef:
      name: {{ .secret | quote }}
      key: {{ .credentials.passwordKey | quote }}
  {{- else }}
  value: "unused"
  {{- end }}
{{- end }}
{{- end -}}

{{- define "zcash-stack.rpcSecretName" -}}
{{- with .Values.rpc.credentials -}}
{{- if .existingSecret -}}
{{ .existingSecret }}
{{- else if or .rpcUser .rpcPassword -}}
{{ printf "%s-node-rpc" $.Release.Name }}
{{- end -}}
{{- end -}}
{{- end -}}
