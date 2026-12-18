# Instantané quotidien d'etcd (nœud OKD)

**Principe :** sur un cluster à un nœud, etcd porte tout l'état du cluster. Une coupure de courant qui l'abîme, alors que le serveur est intact, imposerait une réinstallation complète. Un instantané quotidien, gardé sur le nœud, ramène ce cas à une restauration d'environ un quart d'heure, suivie de la remise en route du cluster.

État : **en service** dans l'installation de référence (environ 180 Mo par instantané, de l'ordre d'une minute).

## Ce que couvre cette sauvegarde, et ce qu'elle ne couvre pas

- **Elle couvre** le cas « etcd abîmé, serveur intact ». La restauration annoncée par OKD prend au plus 15 min ; la remise en route complète du cluster a pris environ 48 min sur l'installation de référence, contre plusieurs heures pour une réinstallation.
- **Elle ne couvre pas** la perte du serveur : l'instantané reste sur le nœud. Dans ce cas, on réinstalle, puis on redéploie depuis les dépôts et la [sauvegarde chiffrée](../../sauvegarde/README.md) des données.
- L'instantané contient **tous les Secrets du cluster en clair**, et l'archive des pods statiques contient les clés privées du plan de contrôle. Il n'est **jamais copié hors du nœud** : dossier de root en 0700, fichiers en 0600.

## Variables

| Variable | Rôle | Exemple de forme |
|---|---|---|
| `${SOPHIA_VAR_DIR}` | répertoire de la plateforme sur `/var` du nœud ; les instantanés vont dans `etcd-sauvegarde/` | `/var/lib/sophia` |
| `${METRICS_DIR}` | répertoire du nœud où les scripts déposent leurs fichiers `.prom`, lu par l'[exporteur du nœud](../../monitoring/README.md) | `/var/lib/sophia/metrics` |

## Fichiers

| Fichier | Sur le nœud | Rôle |
|---|---|---|
| `etcd-sauvegarde.sh` (gabarit) | `/etc/sophia/etcd-sauvegarde.sh` | lance `cluster-backup.sh`, range, fait tourner les générations, écrit la métrique |
| `sophia-etcd-sauvegarde.service` | `/etc/systemd/system/` | oneshot, `TimeoutStartSec=4200`, priorité basse pour le processeur et les disques |
| `sophia-etcd-sauvegarde.timer` | `/etc/systemd/system/` | chaque jour à 05:10, `Persistent=true` (nœud éteint à l'heure : lancement au démarrage suivant) |
| [`../../monitoring/41-etcd-sauvegarde.yaml`](../../monitoring/41-etcd-sauvegarde.yaml) | cluster, namespace de l'exporteur du nœud | alertes `SophiaEtcdSauvegardeEnEchec` et `SophiaEtcdSauvegardeEnRetard` |

## Comportement du script

1. Il prépare `${SOPHIA_VAR_DIR}/etcd-sauvegarde` (root, 0700) et retire les dossiers `*.partiel` laissés par un arrêt brutal.
2. Il lance `/usr/local/bin/cluster-backup.sh`, posé par l'opérateur d'etcd, dans un dossier `<date>.partiel`, sans jamais `--force`. Le lancement est borné à 300 s.
3. **Réussite** : les deux fichiers (`snapshot_<date>.db` et `static_kuberesources_<date>.tar.gz`) sont présents et non vides. Ils passent en 0600, puis le dossier est renommé `<date>`. Une génération n'existe donc que complète. Seules les 7 plus récentes sont gardées.
4. **Refus** : `cluster-backup.sh` refuse quand un opérateur du plan de contrôle se déploie ou quand l'API ne répond pas, par exemple juste après un démarrage. Le script réessaie alors toutes les 10 min, 5 fois au plus, puis rend le code 2.
5. **Échec** : pour tout autre code, une sauvegarde incomplète ou un dépassement du délai, il rend le code 1, sans réessayer ni faire tourner les générations.

Pire cas, essais compris : 5 × (300 + 10) + 4 × 600 = 3 950 s, sous le délai de l'unité. Le script n'affiche que des noms et des tailles, jamais un contenu.

Métrique, dans `${METRICS_DIR}/etcd_sauvegarde.prom` :

- `sophia_etcd_sauvegarde_code` : 0 réussi, 1 échec, 2 refusé ;
- `sophia_etcd_sauvegarde_horodatage_secondes` : heure du dernier lancement ;
- `sophia_etcd_sauvegarde_generations` : nombre de générations gardées ;
- pour la plus récente : `sophia_etcd_sauvegarde_succes_horodatage_secondes` et `sophia_etcd_sauvegarde_octets`.

Alertes : **échec** quand le dernier code n'est pas 0 depuis une heure ; **retard** quand aucun instantané n'a réussi depuis 26 h, ou que la métrique manque (minuteur arrêté, échecs répétés). Une sauvegarde n'est acquise qu'avec un contrôle automatique qui alerte.

Journal : `journalctl -u sophia-etcd-sauvegarde`, étiquette `sophia-etcd-sauvegarde`.

## Mise en place

**Effet sur le service : aucun arrêt, aucun redémarrage.** Aucun droit nouveau dans le cluster ; seule la règle d'alerte est créée.

1. **Rendu du gabarit**, avec la liste explicite des variables (les `$` du code bash ne sont pas touchés) :

   ```bash
   envsubst '$SOPHIA_VAR_DIR $METRICS_DIR' < etcd-sauvegarde.sh > etcd-sauvegarde.rendu.sh
   grep -n '\${SOPHIA_VAR_DIR}\|\${METRICS_DIR}' etcd-sauvegarde.rendu.sh && echo "variable non rendue" || echo "rendu complet"
   ```

2. **Copie et installation sur le nœud** (le rendu et les deux unités, copiés dans le dossier personnel de `core`). Vérifier d'abord que rien n'existe et relever la place libre de `/var` :

   ```bash
   ls /etc/sophia; systemctl list-unit-files sophia-etcd-sauvegarde.service sophia-etcd-sauvegarde.timer --no-pager; df -h /var
   sudo install -m 755 etcd-sauvegarde.rendu.sh /etc/sophia/etcd-sauvegarde.sh
   sudo install -m 644 sophia-etcd-sauvegarde.service sophia-etcd-sauvegarde.timer /etc/systemd/system/
   sudo systemctl daemon-reload
   ```

3. **Premier lancement, à la main**, avant d'activer le minuteur :

   ```bash
   time sudo systemctl start sophia-etcd-sauvegarde.service
   systemctl show -p Result -p ExecMainStatus sophia-etcd-sauvegarde.service
   sudo journalctl -u sophia-etcd-sauvegarde -n 30 --no-pager
   ```

   Attendu : `Result=success`, `ExecMainStatus=0`, « snapshot db and kube resources are successfully saved » dans le journal, une génération datée en `drwx------` et la métrique `sophia_etcd_sauvegarde_code 0`. Avec 1 ou 2, s'arrêter et lire le journal.

4. **Alertes**, après le premier lancement (avant, la métrique manque et l'alerte de retard partirait) :

   ```bash
   oc diff -f ../../monitoring/41-etcd-sauvegarde.yaml
   oc apply -f ../../monitoring/41-etcd-sauvegarde.yaml --dry-run=server
   oc apply -f ../../monitoring/41-etcd-sauvegarde.yaml
   ```

5. **Minuteur** :

   ```bash
   sudo systemctl enable --now sophia-etcd-sauvegarde.timer
   systemctl list-timers sophia-etcd-sauvegarde.timer --no-pager
   ```

   Le lendemain, vérifier la génération de 05:10 et la métrique.

**Après une mise à jour d'OKD** : seules les générations faites depuis la mise à jour sont restaurables ; lancer une sauvegarde à la main (étape 3) juste après.

## Restaurer (dernier recours)

D'après la documentation d'OKD, « Restoring to a previous cluster state », cas du nœud unique :

- l'action est « destructive and destabilizing » : le cluster revient à l'heure de l'instantané ; ce qui a changé depuis se réapplique depuis les dépôts. Le contenu des volumes n'est pas dans l'instantané : il reste sur les volumes ;
- l'instantané doit venir de la même version d'OKD ;
- accès pendant la panne : SSH par le [VPN](../wireguard/README.md), qui ne dépend pas de l'API ; en dernier recours, la console de gestion à distance du serveur, depuis le réseau local.

Forme des commandes :

1. relever les générations : `sudo ls -l ${SOPHIA_VAR_DIR}/etcd-sauvegarde` ;
2. copier la génération choisie (ses deux fichiers) dans `/home/core/<date>` : `sudo cp -a ${SOPHIA_VAR_DIR}/etcd-sauvegarde/<date> /home/core/` ;
3. `sudo -E /usr/local/bin/cluster-restore.sh /home/core/<date>` ;
4. suivre la reprise par `oc adm wait-for-stable-cluster`, jusqu'à 15 min selon la documentation.

**Non éprouvée** : une vraie répétition demanderait un second cluster de même identité. À chaque sauvegarde, `cluster-backup.sh` vérifie lui-même l'intégrité de l'instantané.

## Retour arrière

Arrêter le minuteur, retirer les deux unités, le script et la règle d'alerte. Les instantanés déjà faits restent dans `${SOPHIA_VAR_DIR}/etcd-sauvegarde` ; leur suppression est un geste à part.

```bash
sudo systemctl disable --now sophia-etcd-sauvegarde.timer
sudo rm /etc/systemd/system/sophia-etcd-sauvegarde.service /etc/systemd/system/sophia-etcd-sauvegarde.timer /etc/sophia/etcd-sauvegarde.sh
sudo systemctl daemon-reload
oc delete -f ../../monitoring/41-etcd-sauvegarde.yaml
```
