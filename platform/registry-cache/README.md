# Public GHCR registry cache

The chart installs one persistent NGINX cache and one origin relay in
`namespace` (default `cache`). Install the Helm release in `platform-system`.
The namespace must already exist unless `createNamespace` is true. Inject the
single maintained relay source with `--set-file meterCode=platform/benchmark/meter.js`
or the foundation chart's generated Flux values Secret; Helm release values contain source code but
no keys or credentials.

The default cache target is 1,000,000,000,000 bytes, with a 1,024 GiB PVC and
720-hour inactivity. For the smaller demo use `nginx.maxSize: "20000000000"`
and `nginx.pvcSize: 32Gi`. Both production and benchmark use the foundation's
`arc-cache-premium-v2` StorageClass; a kind test must override
`nginx.storageClassName: standard`. NGINX eviction is asynchronous and the
configured size is a soft target: in-flight responses and filesystem overhead need free
headroom. Disk exhaustion may interrupt pulls. Inactivity applies to individual
cached HTTP objects, not an entire OCI graph. Evicting a digest object is safe:
the next miss obtains it again from the registry.

Digest-addressed blobs and manifests use the native disk cache. Concurrent
requests for the same object share a cache lock with a ten-minute timeout. The
absolute response lifetime is ten years; the normal retention limit is the
inactivity setting. NGINX may fetch the entire object on a cold HEAD. Tags
bypass it.
The outer listener serves hits directly, without token or origin requests. On
a miss, a loopback-only listener validates the public repository, obtains an
anonymous pull token, and proxies through `origin-meter`. The relay verifies
GHCR and allowed CDN redirects; NGINX has no direct GHCR/CDN path. Client
Authorization and cookies are never used. An object that was public when
cached remains readable until eviction even if upstream access later changes;
there is deliberately no authorization revalidation on a hit. Do not use this
cache for private GHCR repositories.

cert-manager creates server and role-separated client CAs, and short-lived
leaf keys in target-namespace Kubernetes Secrets. NGINX uses variable
certificate paths so new leaf certificates are read on new TLS connections;
the relay reloads its TLS files. Root CA rotation requires coordinated
reissuance and trust rollout; it is not automated by this demo. Secure access
to Secrets is required. `cache-tls` includes `ca.crt` and the configured service
IP SAN for the node-only containerd trust configuration.

For an isolated benchmark set `benchmark.enabled: true`, `createNamespace:
true`, a unique `namespace`, and empty `nginx.clusterIP`, `meter.originIP`, and
`meter.peerIP`. This creates a separate cache PVC and per-namespace credentials.
The frontend accepts only the peer-meter client CA; peer accepts only the
receiver certificate; the origin accepts only the receiver and cache client
certificates. Client identity is pinned to each leaf by the meter. Receiver
client credentials must remain private to the receiver. Production nodes use
no client certificate.

NetworkPolicies isolate cache-to-origin and peer-to-cache connections and
restrict origin egress to public IPv4 TCP/443 and DNS. Policy enforcement
requires an enforcing CNI. Production ingress is restricted to `nginx.nodeCIDR`
(default `10.100.0.0/22`) and BuildKit pods in `arc-buildkit`; keep the CIDR
aligned with the AKS node subnet. Kubernetes NetworkPolicy cannot restrict public
traffic by hostname; the relay's verified HTTPS host/redirect checks are also
required. Nodes may bypass pod network policies, so benchmark isolation relies
on its separate namespace and mutual TLS, not policy or source IP alone.

## Local checks

`bash tests/registry-cache/render.sh` checks chart contracts and loads the rendered
configuration with the pinned NGINX/njs image at UID 10001 (Docker and OpenSSL required).
The `live.sh`,
`abort.sh`, `concurrent.sh`, `policy.sh`, and `rotation.sh` tests require a dedicated kind
cluster with cert-manager, the relay source injected into the chart, and a
fresh test namespace. They require `KUBECONFIG` and `CACHE_TEST_NAMESPACE`;
`live.sh` and `rotation.sh` also require `REGISTRY_CACHE_TEST_DESTRUCTIVE=1`
because they modify the test deployment or certificate.
For `policy.sh`, install a separate chart instance with
`nginx.maxSize: 16m`, `nginx.inactive: 30s`, and namespace `cache-policy-*`.
The tests fetch public GHCR content; abort.sh and concurrent.sh download a
307 MB layer.
