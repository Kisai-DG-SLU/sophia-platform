# Daily etcd snapshot (OKD node)

**Principle:** on a single-node cluster, etcd holds the whole cluster state. A power cut that damages it, while the server is intact, would force a full reinstallation. A daily snapshot, kept on the node, reduces that case to a restore of about a quarter of an hour, followed by the cluster coming back up.

Status: **in service** in the reference installation (about 180 MB per snapshot, on the order of a minute).

## What this backup covers, and what it does not

- **It covers** the "etcd damaged, server intact" case. The restore announced by OKD takes at most 15 min; the full recovery of the cluster took about 48 min on the reference installation, against several hours for a reinstallation.
- **It does not cover** the loss of the server: the snapshot stays on the node. In that case, reinstall, then redeploy from the repositories and the data's [encrypted backup](../../sauvegarde/README.en.md).
- The snapshot contains **all the cluster's Secrets in clear text**, and the static pods archive contains the control plane's private keys. It is **never copied off the node**: root directory in 0700, files in 0600.

## Variables

| Variable | Role | Example form |
|---|---|---|
| `${SOPHIA_VAR_DIR}` | the platform's directory on the node's `/var`; snapshots go to `etcd-sauvegarde/` | `/var/lib/sophia` |
| `${METRICS_DIR}` | node directory where scripts drop their `.prom` files, read by the [node exporter](../../monitoring/README.en.md) | `/var/lib/sophia/metrics` |

## Files

| File | On the node | Role |
|---|---|---|
| `etcd-sauvegarde.sh` (template) | `/etc/sophia/etcd-sauvegarde.sh` | runs `cluster-backup.sh`, stores, rotates generations, writes the metric |
| `sophia-etcd-sauvegarde.service` | `/etc/systemd/system/` | oneshot, `TimeoutStartSec=4200`, low CPU and disk priority |
| `sophia-etcd-sauvegarde.timer` | `/etc/systemd/system/` | every day at 05:10, `Persistent=true` (node off at that time: run at the next boot) |
| [`../../monitoring/41-etcd-sauvegarde.yaml`](../../monitoring/41-etcd-sauvegarde.yaml) | cluster, namespace of the node exporter | alerts `SophiaEtcdSauvegardeEnEchec` and `SophiaEtcdSauvegardeEnRetard` |

## Script behaviour

1. It prepares `${SOPHIA_VAR_DIR}/etcd-sauvegarde` (root, 0700) and removes `*.partiel` directories left by an abrupt stop.
2. It runs `/usr/local/bin/cluster-backup.sh`, installed by the etcd operator, into a `<date>.partiel` directory, never with `--force`. The run is capped at 300 s.
3. **Success**: both files (`snapshot_<date>.db` and `static_kuberesources_<date>.tar.gz`) are present and non-empty. They go to 0600, then the directory is renamed `<date>`. A generation therefore only exists when complete. Only the 7 most recent are kept.
4. **Refusal**: `cluster-backup.sh` refuses while a control plane operator is rolling out or when the API does not answer, for instance right after a boot. The script then retries every 10 min, at most 5 times, then returns code 2.
5. **Failure**: for any other code, an incomplete backup or a timeout, it returns code 1, without retrying or rotating generations.

Worst case, retries included: 5 × (300 + 10) + 4 × 600 = 3,950 s, below the unit's timeout. The script only prints names and sizes, never any content.

Metric, in `${METRICS_DIR}/etcd_sauvegarde.prom`:

- `sophia_etcd_sauvegarde_code`: 0 success, 1 failure, 2 refused;
- `sophia_etcd_sauvegarde_horodatage_secondes`: time of the last run;
- `sophia_etcd_sauvegarde_generations`: number of generations kept;
- for the most recent: `sophia_etcd_sauvegarde_succes_horodatage_secondes` and `sophia_etcd_sauvegarde_octets`.

Alerts: **failure** when the last code has not been 0 for an hour; **late** when no snapshot has succeeded for 26 h, or the metric is missing (timer stopped, repeated failures). A backup only counts with an automatic check that alerts.

Log: `journalctl -u sophia-etcd-sauvegarde`, tag `sophia-etcd-sauvegarde`.

## Setup

**Effect on the service: no stop, no restart.** No new right in the cluster; only the alert rule is created.

1. **Render the template**, with the explicit list of variables (the `$` of the bash code are left untouched):

   ```bash
   envsubst '$SOPHIA_VAR_DIR $METRICS_DIR' < etcd-sauvegarde.sh > etcd-sauvegarde.rendu.sh
   grep -n '\${SOPHIA_VAR_DIR}\|\${METRICS_DIR}' etcd-sauvegarde.rendu.sh && echo "unrendered variable" || echo "fully rendered"
   ```

2. **Copy and install on the node** (the rendered file and both units, copied into the `core` home directory). First check that nothing exists and note the free space of `/var`:

   ```bash
   ls /etc/sophia; systemctl list-unit-files sophia-etcd-sauvegarde.service sophia-etcd-sauvegarde.timer --no-pager; df -h /var
   sudo install -m 755 etcd-sauvegarde.rendu.sh /etc/sophia/etcd-sauvegarde.sh
   sudo install -m 644 sophia-etcd-sauvegarde.service sophia-etcd-sauvegarde.timer /etc/systemd/system/
   sudo systemctl daemon-reload
   ```

3. **First run, by hand**, before enabling the timer:

   ```bash
   time sudo systemctl start sophia-etcd-sauvegarde.service
   systemctl show -p Result -p ExecMainStatus sophia-etcd-sauvegarde.service
   sudo journalctl -u sophia-etcd-sauvegarde -n 30 --no-pager
   ```

   Expected: `Result=success`, `ExecMainStatus=0`, "snapshot db and kube resources are successfully saved" in the log, one dated generation in `drwx------` and the metric `sophia_etcd_sauvegarde_code 0`. With 1 or 2, stop and read the log.

4. **Alerts**, after the first run (before it, the metric is missing and the late alert would fire):

   ```bash
   oc diff -f ../../monitoring/41-etcd-sauvegarde.yaml
   oc apply -f ../../monitoring/41-etcd-sauvegarde.yaml --dry-run=server
   oc apply -f ../../monitoring/41-etcd-sauvegarde.yaml
   ```

5. **Timer**:

   ```bash
   sudo systemctl enable --now sophia-etcd-sauvegarde.timer
   systemctl list-timers sophia-etcd-sauvegarde.timer --no-pager
   ```

   The next day, check the 05:10 generation and the metric.

**After an OKD update**: only generations made since the update can be restored; run a backup by hand (step 3) right after.

## Restore (last resort)

Following the OKD documentation, "Restoring to a previous cluster state", single-node case:

- the action is "destructive and destabilizing": the cluster goes back to the snapshot's time; what changed since is reapplied from the repositories. Volume contents are not in the snapshot: they stay on the volumes;
- the snapshot must come from the same OKD version;
- access during the outage: SSH through the [VPN](../wireguard/README.en.md), which does not depend on the API; as a last resort, the server's remote management console, from the local network.

Shape of the commands:

1. list the generations: `sudo ls -l ${SOPHIA_VAR_DIR}/etcd-sauvegarde`;
2. copy the chosen generation (its two files) to `/home/core/<date>`: `sudo cp -a ${SOPHIA_VAR_DIR}/etcd-sauvegarde/<date> /home/core/`;
3. `sudo -E /usr/local/bin/cluster-restore.sh /home/core/<date>`;
4. follow the recovery with `oc adm wait-for-stable-cluster`, up to 15 min according to the documentation.

**Not rehearsed**: a real rehearsal would require a second cluster with the same identity. At each backup, `cluster-backup.sh` itself checks the snapshot's integrity.

## Rollback

Stop the timer, remove both units, the script and the alert rule. Snapshots already taken stay in `${SOPHIA_VAR_DIR}/etcd-sauvegarde`; deleting them is a separate action.

```bash
sudo systemctl disable --now sophia-etcd-sauvegarde.timer
sudo rm /etc/systemd/system/sophia-etcd-sauvegarde.service /etc/systemd/system/sophia-etcd-sauvegarde.timer /etc/sophia/etcd-sauvegarde.sh
sudo systemctl daemon-reload
oc delete -f ../../monitoring/41-etcd-sauvegarde.yaml
```
