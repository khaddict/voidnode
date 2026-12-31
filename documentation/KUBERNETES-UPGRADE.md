# Talos & Kubernetes upgrades

Cluster:

* 1 control-plane: `kcontrol.khaddict.lab - 10.40.0.5`
* 2 workers:

  * `kworker01.khaddict.lab - 10.40.0.6`
  * `kworker02.khaddict.lab - 10.40.0.7`

All commands below run from `kcli.khaddict.lab`, which holds `talosconfig` & `kubeconfig`.

When running these through `salt kcli cmd.run` instead of an interactive SSH session, export `HOME=/root` first: `talosctl` reads `talosconfig` from `$HOME/.talos/config`, and a non-login shell leaves `$HOME` unset, which makes every `talosctl` command fail with `$HOME is not defined`.

There are two independent upgrades:

1. The **Talos OS** running on the nodes (`talosctl upgrade`)
2. The **Kubernetes version** running on top of it (`talosctl upgrade-k8s`)

If the target Kubernetes version requires a newer Talos release, upgrade **Talos first**, then Kubernetes.

Do not skip minor versions when upgrading either Talos or Kubernetes.

---

## Pre-flight checks

Check the current state of the cluster:

```bash
talosctl version --client
talosctl version --nodes 10.40.0.5
kubectl get nodes -o wide
```

Check Talos cluster health:

```bash
talosctl health \
  --nodes 10.40.0.5 \
  --control-plane-nodes 10.40.0.5 \
  --worker-nodes 10.40.0.6,10.40.0.7
```

`talosctl health` requires exactly one node as the command target. The full control-plane and worker lists are supplied separately.

Everything should report `OK` before starting an upgrade.

### Backup etcd

Before upgrading Talos or Kubernetes, take an etcd snapshot:

```bash
talosctl --nodes 10.40.0.5 \
  etcd snapshot ./etcd-before-upgrade.snapshot
ls -lh ./etcd-before-upgrade.snapshot
```

Keep the snapshot somewhere safe until the upgrade has been fully validated.

---

## Talos OS upgrade

### 1. Check current versions

Same commands as the pre-flight check above. The `talosctl` client can be newer than the Talos version currently running on the nodes.

`talosctl` on `kcli` is Salt-managed:

* state: `role/kcli/init.sls`
* version pin: `data/versions.yaml`
* updates tracked by Renovate

If needed, bump the Talos version in `data/versions.yaml`, then:

```bash
salt-call state.highstate
talosctl version --client
```

### 2. Installer image

Starting with Talos 1.14, `talosctl upgrade` defaults to an installer image from the **Talos Image Factory** instead of the old:

```text
ghcr.io/siderolabs/installer:v<VERSION>
```

Check the image selected by the current client with:

```bash
talosctl upgrade --help | grep -A2 -B2 image
```

Example with Talos 1.14:

```text
factory.talos.dev/metal-installer/<SCHEMATIC_ID>:v1.14.0
```

This cluster uses a custom Image Factory schematic, not the default `metal` image: schematic `613e1592b2da41ae5e265e8789429f22e121aab91cb4deb6bc3c0b6262961245`, which adds the `siderolabs/iscsi-tools` and `siderolabs/util-linux-tools` system extensions (required by Longhorn) on all 3 nodes.

Confirm the current schematic before upgrading:

```bash
talosctl get extensions -n 10.40.0.5,10.40.0.6,10.40.0.7
```

Every future `talosctl upgrade` must pass `--image` with that schematic ID and the target version, or it silently falls back to the vanilla `metal` image and the extensions are lost:

```bash
talosctl upgrade --nodes <ip> \
  --image factory.talos.dev/metal-installer/613e1592b2da41ae5e265e8789429f22e121aab91cb4deb6bc3c0b6262961245:v<TARGET_VERSION>
```

If a node ever needs a different set of system extensions, generate a new schematic on the [Image Factory](https://factory.talos.dev) first and update the schematic ID above.

### 3. Upgrade each node, one at a time

`talosctl upgrade` drains the node's Kubernetes workloads automatically before rebooting it (`--drain` defaults to `true`), then waits for the node to return and uncordons it.

No manual:

```text
kubectl cordon
kubectl drain
kubectl uncordon
```

is normally required.

Upgrade the workers first, then the single control-plane last.

This keeps the Kubernetes API available while the workers are upgraded; the brief API outage caused by rebooting the only control-plane happens at the end.

#### Worker 1

```bash
talosctl upgrade --nodes 10.40.0.6 \
  --image factory.talos.dev/metal-installer/613e1592b2da41ae5e265e8789429f22e121aab91cb4deb6bc3c0b6262961245:v<TARGET_VERSION>
```

Wait for:

```text
post check passed
node uncordoned
```

Verify:

```bash
talosctl version --nodes 10.40.0.6
kubectl get node kworker01 -o wide
```

The node should be `Ready` and report the new Talos version.

#### Worker 2

```bash
talosctl upgrade --nodes 10.40.0.7 \
  --image factory.talos.dev/metal-installer/613e1592b2da41ae5e265e8789429f22e121aab91cb4deb6bc3c0b6262961245:v<TARGET_VERSION>
```

Verify:

```bash
talosctl version --nodes 10.40.0.7
kubectl get node kworker02 -o wide
```

#### Control-plane

Make sure both workers are `Ready` first:

```bash
kubectl get nodes -o wide
```

Then upgrade the control-plane:

```bash
talosctl upgrade --nodes 10.40.0.5 \
  --image factory.talos.dev/metal-installer/613e1592b2da41ae5e265e8789429f22e121aab91cb4deb6bc3c0b6262961245:v<TARGET_VERSION>
```

Because this cluster has a single control-plane node, expect a brief Kubernetes API outage while it reboots.

Verify:

```bash
talosctl version --nodes 10.40.0.5
kubectl get nodes -o wide
```

### 4. Verify Talos upgrade

Check all Talos versions:

```bash
talosctl version \
  --nodes 10.40.0.5,10.40.0.6,10.40.0.7
```

Check Kubernetes nodes:

```bash
kubectl get nodes -o wide
```

Then run a full health check:

```bash
talosctl health \
  --nodes 10.40.0.5 \
  --control-plane-nodes 10.40.0.5 \
  --worker-nodes 10.40.0.6,10.40.0.7
```

Do not start the Kubernetes upgrade until the cluster is fully healthy again.

---

## Kubernetes version upgrade

### 1. Check current versions

```bash
talosctl version --client
kubectl version
kubectl get nodes -o wide
```

### 2. Make sure Talos and talosctl support the target version

`talosctl upgrade-k8s` refuses Kubernetes versions it does not know about.

The supported upgrade paths are part of the `talosctl` client version. If the target Kubernetes release is newer than the installed client, `upgrade-k8s` may fail with:

```text
unsupported upgrade path
```

even for a normal one-minor-version upgrade.

Check the component versions supported by the relevant Talos release before upgrading, in the "Component Updates" section of the [Talos release notes](https://github.com/siderolabs/talos/releases).

`talosctl` on `kcli` is Salt-managed:

* state: `role/kcli/init.sls`
* version pin: `data/versions.yaml`
* updates tracked by Renovate

If necessary, bump `data/versions.yaml`, then:

```bash
salt-call state.highstate
talosctl version --client
```

The Talos version installed on **every node** must also support the target Kubernetes version.

### 3. Dry-run

Kubernetes upgrades must be performed one minor version at a time.

Before applying the upgrade, run:

```bash
talosctl upgrade-k8s \
  --nodes 10.40.0.5 \
  --to <TARGET_VERSION> \
  --dry-run
```

The dry-run:

* discovers the control-plane and worker nodes
* verifies Talos/Kubernetes compatibility on every node
* checks for removed Kubernetes component flags
* checks for removed Kubernetes API resource versions
* shows which control-plane components will be updated
* shows the kubelet updates for every node
* shows changes to Talos-managed bootstrap manifests

Review the output before proceeding.

This cluster runs `cluster.network.cni.name: none` and Cilium's kube-proxy-replacement. Talos only skips the `kube-proxy` bootstrap manifest when `cluster.proxy.disabled: true` is set in the control-plane machine config. `cni.name: none` alone is not enough: without the flag, the dry-run proposes creating a `kube-proxy` DaemonSet that conflicts with Cilium.

Check it before running the upgrade:

```bash
talosctl get machineconfig -n 10.40.0.5 -o yaml | grep -A2 'proxy:'
```

It must show `disabled: true`. If not, set it with a patch (applied without reboot):

```bash
printf 'cluster:\n  proxy:\n    disabled: true\n' > /tmp/disable-kube-proxy.yaml
talosctl patch mc -n 10.40.0.5 --patch @/tmp/disable-kube-proxy.yaml
```

Then only changes to CoreDNS and the stale flannel/kube-proxy RBAC objects (pruned) can be expected here.

### 4. Run the upgrade

If the dry-run is clean:

```bash
talosctl upgrade-k8s \
  --nodes 10.40.0.5 \
  --to <TARGET_VERSION>
```

Only one control-plane node needs to be specified.

A single command handles the complete cluster.

It updates, in order:

* `kube-apiserver`
* `kube-controller-manager`
* `kube-scheduler`
* `kube-proxy` (skipped here: `cluster.proxy.disabled` is `true`, Cilium replaces kube-proxy)
* `kubelet` on the control-plane
* `kubelet` on each worker
* Talos-managed Kubernetes bootstrap manifests

During control-plane component updates, expect repeated messages such as:

```text
waiting, config version mismatch: got "N", expected "N+1"
```

or:

```text
pod is not ready, waiting
```

This is normal polling while Talos patches the machine configuration, regenerates the static pod and waits for the new component to become ready.

Investigate only if the command stops making progress for an abnormal amount of time.

The upgrade completes with:

```text
waiting for kubernetes objects to be fully reconciled
done
```

### 5. Verify Kubernetes upgrade

Check node versions:

```bash
kubectl get nodes -o wide
```

All nodes should be `Ready` and report the target Kubernetes version.

Check for pods which are not `Running` or `Completed`:

```bash
kubectl get pods -A | grep -vE 'Running|Completed'
```

If only the table header is returned, there are no obvious unhealthy pods.

Check ArgoCD and make sure applications return to `Synced` / `Healthy`:

```bash
kubectl get applications -n argocd -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status
```

Every row should show `Synced` and `Healthy`. Some applications may briefly report `Progressing` while kubelet restarts cause pods to roll.

Finally, run the Talos health check:

```bash
talosctl health \
  --nodes 10.40.0.5 \
  --control-plane-nodes 10.40.0.5 \
  --worker-nodes 10.40.0.6,10.40.0.7
```

Everything should report `OK`.

---

## Validated upgrade example

Validated on this cluster:

```text
Before:
  Talos:      1.14.7
  Kubernetes: 1.37.3

After:
  Talos:      1.15.0
  Kubernetes: 1.38.0
```

Sequence used:

```text
1. Check cluster health
2. Snapshot etcd
3. Upgrade kworker01 to Talos 1.15.0
4. Verify kworker01
5. Upgrade kworker02 to Talos 1.15.0
6. Verify kworker02
7. Upgrade kcontrol to Talos 1.15.0
8. Verify full Talos cluster health
9. Run Kubernetes 1.38.0 dry-run
10. Upgrade Kubernetes 1.37.3 -> 1.38.0
11. Verify nodes and pods
12. Verify full Talos cluster health
```

Final validated state:

```text
kcontrol    Talos 1.15.0    Kubernetes 1.38.0    Ready
kworker01   Talos 1.15.0    Kubernetes 1.38.0    Ready
kworker02   Talos 1.15.0    Kubernetes 1.38.0    Ready
```
