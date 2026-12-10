# In-cluster testing

A Kubernetes Job that runs a subset of the Rancher backend e2e tests from `tests/` inside a cluster, given only a **cluster name**. It finds the Rancher URL itself.

Nothing in `tests/`, `shepherd/`, `rancher/` or the analysis directories was modified. The selection comes from [`../test-analysis/test-run-requirements.json`](../test-analysis/test-run-requirements.json).

> **Status: not run end to end.** This machine has no Docker, Go or Kubernetes cluster. I checked the selection logic, the shell script's syntax and dry-run, and checked that the manifests parse as YAML. I did **not** build the image, compile the tests or run a Job. The token-minting step (below) is based on reading Rancher's token code, not on running it. Treat the first run as a trial.

## Which tests

**63 test files (541 test functions, 63 suites) in 30 packages** need nothing but `rancher.host`, `rancher.clusterName` and an admin token. They load no other config key, read no environment variables, and need no external binary, service or cloud account.

The full list, with each file's suites, run tier and the Rancher versions it applies to, is in [`eligible-tests.md`](eligible-tests.md) (machine-readable: [`eligible-tests.json`](eligible-tests.json)).

| Area | Files | Test functions |
|---|---|---|
| `auth/tokens` (v3, ext and TTL tokens) | 8 | 116 |
| `auth/users`, `auth/useractivity`, `auth/kubeapiauth`, `auth/kubeconfigs` | 5 | 71 |
| `projects` | 7 | 68 |
| `rbac/aggregatedclusterroles` | 5 | 78 |
| `rbac/globalrolesv2`, `rbac/globalroles`, `rbac/grb` | 7 | 66 |
| `rbac/workloads`, `rbac/clusterandprojectroles`, `rbac/crtb`, `rbac/psa`, `rbac/secrets`, `rbac/configmaps`, `rbac/certificates`, `rbac/ingress`, `rbac/snapshotrbac` | 19 | 103 |
| `steve/*` (counts, vai, watch, namespace formatter) | 6 | 13 |
| `schemas`, `configmaps`, `publicapi`, `serviceaccounts`, `shell`, `nodeannotations` | 6 | 26 |

Two P0/P1 files were left out: `cli/cli_test.go` (needs the `rancher` CLI binary) and `v2prov/encryption_key_rotation_test.go` (rotates keys on an RKE2/K3s cluster).

### Tiers

Some of these tests change global settings or feature flags, and a few can restart Rancher. The runner only runs the tiers you choose, and the default is the safest one.

| Tier | Files | Test functions | What it does |
|---|---|---|---|
| `isolated` (default) | 38 | 255 | Creates and deletes its own users, projects and namespaces |
| `settings` | 23 | 255 | Also changes a Rancher setting or toggles a feature flag, then restores it |
| `disruptive` | 2 | 31 | May restart Rancher or workloads; don't use on a shared server |

Tiers come from static detection, so a test could do more than its tier says.

### Version-dependent

Most files carry `!2.x` build tags. The runner reads the Rancher version from `/rancherversion` and passes the matching `2.x` tag, so on any one server only part of the list runs. For example, on 2.14 the default tier runs 34 suites in 21 packages and skips 4 for version. The test sources are compiled when the Job starts for this reason.

## What the Job needs

| Input | Source |
|---|---|
| Rancher URL | Found by the Job: the in-cluster Rancher Service first, then the `server-url` setting (see below). `RANCHER_URL` overrides discovery, and the token-secret manifest (any cluster) needs it set |
| Cluster name | `CLUSTER_NAME` env var in the Job manifest (`local` is allowed, but `projects/project_scoped_secrets_cross_cluster` needs a downstream cluster) |
| Admin token | Created by the Job itself (`TOKEN_MODE=mint`), or read from a Secret (`TOKEN_MODE=secret`) |

### Rancher URL discovery

Used when `RANCHER_URL` is not set, and only in the Rancher local cluster. In order:

1. **In-cluster Service.** The Job looks for a Service labelled `app=rancher` that exposes port 443 (assumed to be how the Rancher chart labels it; not verified), and then tries `rancher.cattle-system.svc`. A candidate is used only if `https://<candidate>/rancherversion` answers.
2. **`server-url` setting.** `kubectl get setting.management.cattle.io server-url -o jsonpath='{.value}'`.

The log says which one was used. Set `URL_SOURCE=internal` or `external` to allow only one of them. If nothing works, the Job stops and asks for `RANCHER_URL`.

Notes:
- Rancher serves its own certificate on the in-cluster address, so the hostname won't match. That is fine with `INSECURE=true` (the default) and would fail with `INSECURE=false`.
- Some tests check URLs that Rancher puts in its own output (kubeconfigs and similar). Those use the `server-url` setting, not the address the test connected to. I haven't checked whether any selected test compares the two.
- The Job's ClusterRole now also lets it list Services in all namespaces, which the discovery needs.

The tests still need a bearer token, because the test framework has no other way to authenticate. The manifest removes the need to supply one.

### Token modes

- **`mint` (default).** The Job's ServiceAccount creates a `management.cattle.io/v3` Token for the `admin` user straight through the Kubernetes API. It uses a plaintext key, which Rancher accepts for tokens without the `token-hashed` annotation (`pkg/auth/tokens/token_util.go`, `VerifyToken`). The token lives for `TOKEN_TTL_SECONDS` (default 4 hours) and the script deletes it on exit. It works only when the Job runs in the **Rancher local cluster**, because the Token objects live there.
- **`secret`.** Use this anywhere else, or if you don't want to grant token-creation rights. Create the token yourself and put it in a Secret.

`mint` mode creates a ClusterRole that can **create and delete Rancher tokens and list users**. Anyone who can run a pod with that ServiceAccount can become Rancher admin. Remove it (`kubectl delete -f`) after use.

## Run it

```bash
# 1. Build and push the image (from the workspace folder)
./in-cluster-testing/build-image.sh registry.example.com/rancher-in-cluster-tests:dev --push

# 2. Edit the two values marked EDIT in manifests/rancher-in-cluster-tests.yaml:
#    the image and CLUSTER_NAME. Then apply it in the Rancher local cluster.
kubectl apply -f in-cluster-testing/manifests/rancher-in-cluster-tests.yaml

# 3. Watch it
kubectl -n rancher-tests logs -f job/rancher-tests

# 4. Collect results (JUnit XML and JSON, one file pair per package)
kubectl -n rancher-tests cp <pod>:/results ./results   # while the pod still exists

# 5. Remove it (this also removes the token-minting RBAC)
kubectl delete -f in-cluster-testing/manifests/rancher-in-cluster-tests.yaml
```

To use your own token instead (any cluster, no extra RBAC), use `manifests/rancher-in-cluster-tests-token-secret.yaml`. Its header lists the commands, including creating the Secret.

Optional env vars on the Job container (most are commented out in the manifest):

| Variable | Purpose |
|---|---|
| `TEST_TIERS=isolated,settings` | Run more tiers (default `isolated`) |
| `TEST_FILTER=rbac/workloads` | Run only matching `<package> <suite>` entries |
| `URL_SOURCE=internal` | Use only the in-cluster Service (or `external` for only `server-url`; default `auto`) |
| `DRY_RUN=true` | Print what would run and exit (no Rancher connection) |
| `INSECURE=false` | Verify Rancher's certificate |
| `RANCHER_MINOR=2.14` | Override version detection (for example for head builds) |
| `TEST_TIMEOUT`, `TOKEN_TTL_SECONDS`, `ADMIN_USER_ID` | Per-package timeout, minted token lifetime, and which Rancher user to mint for |

The pod runs as UID 10001 with no extra capabilities. Results are in an `emptyDir`, so copy them out before the pod is removed, or collect the logs. The Job is deleted 24 hours after it finishes (`ttlSecondsAfterFinished`).

## Files

| Path | Contents |
|---|---|
| [`eligible-tests.md`](eligible-tests.md) / [`.json`](eligible-tests.json) | The selected tests and the excluded P0/P1 files |
| [`manifests/rancher-in-cluster-tests.yaml`](manifests/rancher-in-cluster-tests.yaml) | Namespace, ServiceAccount, ClusterRole and binding (token minting) and the Job |
| [`manifests/rancher-in-cluster-tests-token-secret.yaml`](manifests/rancher-in-cluster-tests-token-secret.yaml) | The same Job using a token from a Secret; no ClusterRole |
| [`image/Dockerfile`](image/Dockerfile) | Go toolchain, `kubectl`, `jq`, `gotestsum`, the `tests/` sources and warmed module and build caches |
| [`image/entrypoint.sh`](image/entrypoint.sh) | Detects the version, gets a token, writes `CATTLE_TEST_CONFIG`, checks the token and cluster, runs each package with `gotestsum` |
| [`image/manifest.tsv`](image/manifest.tsv) | Package, suite, tier, profile and applicable versions, read by the entrypoint |
| [`build-image.sh`](build-image.sh) | Builds the image without touching `tests/` |
| [`scripts/generate_manifest.py`](scripts/generate_manifest.py) | Regenerates the manifest and the list from the analysis data |

Regenerate after the tests or the analysis change (from the workspace folder):

```bash
python3 in-cluster-testing/scripts/generate_manifest.py . in-cluster-testing
```

## Known limits

- **Selection is static.** It is only as good as the analysis. A test could still read a value the regexes missed, and the first run will show that.
- **Tests that skip or are blocked** (`Skip("Blocked by issue ...")`, ACE and k3s/RKE2 checks) are reported as skipped, not failed. Notes in `eligible-tests.md` flag them.
- **Cleanup depends on the tests.** The framework deletes what each test creates (`cleanup: true`), but a killed or timed-out Job can leave users, projects or settings behind. Tokens minted by the Job also expire after the TTL.
- **Image size and build time.** The image holds a Go toolchain and the cached `tests` dependencies, so it is large. Compiling at start-up costs a few minutes per run.
- **Mint mode is unproven.** If Rancher's webhook or a newer release rejects a hand-made Token object, use `secret` mode.
- **Airgapped use.** The image build needs the network. At runtime `GOPROXY=off` stops the tests fetching modules, but they still need to reach Rancher at the given URL.
