#!/bin/bash
# Instantané quotidien d'etcd sur le nœud, gardé sur le nœud (voir README.md). Gabarit : rendre ${SOPHIA_VAR_DIR}
# et ${METRICS_DIR} par envsubst avec leur liste explicite. Lancé par sophia-etcd-sauvegarde.timer.
#
# Lance le script d'OKD (/usr/local/bin/cluster-backup.sh, jamais --force) dans un dossier partiel, vérifie
# les deux fichiers (instantané et ressources des pods statiques), les passe en 0600, puis renomme le dossier :
# une génération n'existe que complète. Garde les GARDER plus récentes.
#
# Codes : 0 réussi · 1 échec (alerte) · 2 refusé : un opérateur du plan de contrôle se déploie, ou l'API ne
#         répond pas (après un démarrage) ; le refus se réessaie ESSAIS fois, toutes les ATTENTE secondes.
# L'instantané contient tous les Secrets du cluster en clair : dossier root en 0700, fichiers en 0600, jamais
# copié hors du nœud. Ce script n'affiche aucun contenu, seulement des noms et des tailles.
set -u
umask 077
BASE=${SOPHIA_VAR_DIR}/etcd-sauvegarde
METRIQUE=${METRICS_DIR}/etcd_sauvegarde.prom
SAUVEGARDE=${SAUVEGARDE:-/usr/local/bin/cluster-backup.sh}
GARDER=${GARDER:-7}
# Bornes : un lancement dure de l'ordre de la minute (177 Mo) ; 5 essais espacés de 10 min couvrent la remise en
# route après un démarrage (environ 48 min mesurées sur l'installation de référence). Pire cas : 5 × (300 + 10) + 4 × 600 = 3950 s, sous
# TimeoutStartSec=4200 de l'unité.
ESSAIS=${ESSAIS:-5}
ATTENTE=${ATTENTE:-600}
DELAI=${DELAI:-300}

log() { logger -t sophia-etcd-sauvegarde -p "daemon.$1" -- "$2"; echo "$2" >&2; }

# Générations complètes, de la plus ancienne à la plus récente (le nom est la date : ordre du glob).
generations() {
    local d
    for d in "$BASE"/20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]_[0-9][0-9][0-9][0-9][0-9][0-9]; do
        [ -d "$d" ] && printf '%s\n' "$d"
    done
}

# Métrique lue par l'exporteur du nœud (alertes de monitoring/41-etcd-sauvegarde.yaml). Écriture
# atomique ; une erreur est ignorée : la métrique ne change jamais le comportement de la sauvegarde.
metrique() {
    local derniere snap="" n
    derniere=$(generations | tail -1)
    n=$(generations | wc -l)
    [ -n "$derniere" ] && snap=$(find "$derniere" -maxdepth 1 -name 'snapshot_*.db' -print -quit)
    { mkdir -p "${METRIQUE%/*}" && {
        printf '# TYPE sophia_etcd_sauvegarde_code gauge\nsophia_etcd_sauvegarde_code %s\n' "$1"
        printf '# TYPE sophia_etcd_sauvegarde_horodatage_secondes gauge\nsophia_etcd_sauvegarde_horodatage_secondes %s\n' "$(date +%s)"
        printf '# TYPE sophia_etcd_sauvegarde_generations gauge\nsophia_etcd_sauvegarde_generations %s\n' "$n"
        if [ -n "$snap" ]; then
            printf '# TYPE sophia_etcd_sauvegarde_succes_horodatage_secondes gauge\nsophia_etcd_sauvegarde_succes_horodatage_secondes %s\n' "$(stat -c %Y "$snap")"
            printf '# TYPE sophia_etcd_sauvegarde_octets gauge\nsophia_etcd_sauvegarde_octets %s\n' "$(stat -c %s "$snap")"
        fi
      } > "$METRIQUE.tmp" && chmod 644 "$METRIQUE.tmp" && mv -f "$METRIQUE.tmp" "$METRIQUE"; } 2>/dev/null || true
}

# Une génération complète : exactement un instantané et une archive des pods statiques, non vides.
complet() {
    local s=("$1"/snapshot_*.db) t=("$1"/static_kuberesources_*.tar.gz)
    [ ${#s[@]} -eq 1 ] && [ -s "${s[0]}" ] && [ ${#t[@]} -eq 1 ] && [ -s "${t[0]}" ]
}

if ! { mkdir -p "$BASE" && chmod 700 "$BASE"; }; then
    log err "échec : impossible de préparer $BASE"
    metrique 1
    exit 1
fi
# Restes d'un arrêt brutal pendant une sauvegarde
for d in "$BASE"/*.partiel; do
    [ -d "$d" ] && rm -rf -- "$d"
done

essai=1
while :; do
    nom=$(date +%F_%H%M%S)
    partiel="$BASE/$nom.partiel"
    mkdir -m 700 "$partiel" || { log err "échec : impossible de créer $partiel"; metrique 1; exit 1; }
    sortie=$(timeout -k 10 "$DELAI" "$SAUVEGARDE" "$partiel" 2>&1)
    rc=$?
    printf '%s\n' "$sortie" >&2
    if [ $rc -eq 0 ] && complet "$partiel" && chmod 600 "$partiel"/* && mv -- "$partiel" "$BASE/$nom"; then
        mapfile -t gens < <(generations)
        for ((i = 0; i < ${#gens[@]} - GARDER; i++)); do
            rm -rf -- "${gens[i]}"
        done
        log info "instantané d'etcd enregistré dans $BASE/$nom ($(du -sh "$BASE/$nom" | cut -f1))"
        metrique 0
        exit 0
    fi
    rm -rf -- "$partiel"
    case "$sortie" in
        *"operator is progressing"*|*"Could not find the status of the"*) refus=1 ;;
        *) refus=0 ;;
    esac
    if [ $refus -eq 0 ]; then
        case $rc in
            0) log err "échec : cluster-backup.sh a réussi mais la sauvegarde est incomplète" ;;
            124|137) log err "échec : cluster-backup.sh a dépassé ${DELAI} s" ;;
            *) log err "échec : cluster-backup.sh a rendu le code $rc" ;;
        esac
        metrique 1
        exit 1
    fi
    if [ $essai -ge "$ESSAIS" ]; then
        log warning "refusé $ESSAIS fois (opérateur en cours de déploiement ou API injoignable) : aucun instantané aujourd'hui"
        metrique 2
        exit 2
    fi
    log notice "refusé (opérateur en cours de déploiement ou API injoignable), essai $essai sur $ESSAIS : nouvel essai dans ${ATTENTE} s"
    essai=$((essai + 1))
    sleep "$ATTENTE"
done
