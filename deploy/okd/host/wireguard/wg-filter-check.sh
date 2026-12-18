#!/bin/bash
# Vérifie que le ruleset COMPLET du nœud reste lisible par le nft embarqué dans
# OVN-Kubernetes (voir l'avertissement en tête de wg-filter.nft).
#
# Codes : 0 lisible · 1 illisible → table inet sophia_wg SUPPRIMÉE, alerte
#         (le cluster prime : le VPN reste ouvert, sans filtre, jamais coupé)
#         2 vérification impossible (pas de nft OVN joignable) → table conservée, avertissement
#
# Appelé par sophia-wg-filter.service (après chargement) et sophia-wg-filter-check.timer.
set -u
# Gabarit : le répertoire de la plateforme sur /var du nœud se rend par envsubst avant la copie (README, section 3).
# Bornes : au premier lancement après un démarrage, podman (avec son « system refresh ») a déjà dépassé les
# 120 s de l'unité, placée avant network-pre.target : le réseau du nœud a attendu environ 5 min. Chaque appel
# externe est donc borné, et un dépassement vaut « vérification impossible » (code 2, table conservée) : le
# minuteur refait la vérification par crictl 3 min après le démarrage. Pire cas : (DELAI_CRICTL + 1) +
# (DELAI_PODMAN + 4) = 50 s, sous TimeoutStartSec=60 de l'unité.
DELAI_CRICTL=${DELAI_CRICTL:-5}
DELAI_PODMAN=${DELAI_PODMAN:-40}
CACHE=${SOPHIA_VAR_DIR}/ovn-nft-image   # image OVN de la dernière vérification réussie
log() { logger -t sophia-wg-filter -p "daemon.$1" -- "$2"; echo "$2" >&2; }
# État exposé en métrique (lu par l'exporteur du nœud, ../../monitoring/, alertes du filtre). Écriture
# atomique ; toute erreur est ignorée : la métrique ne change jamais le comportement du garde-fou.
METRIQUE=${SOPHIA_VAR_DIR}/metrics/wg_filter.prom
metrique() {
    { mkdir -p "${METRIQUE%/*}" &&
      printf '# TYPE sophia_wg_filter_code gauge\nsophia_wg_filter_code %s\n# TYPE sophia_wg_filter_horodatage_secondes gauge\nsophia_wg_filter_horodatage_secondes %s\n' \
        "$1" "$(date +%s)" > "$METRIQUE.tmp" &&
      chmod 644 "$METRIQUE.tmp" && mv -f "$METRIQUE.tmp" "$METRIQUE"; } 2>/dev/null || true
}

# Lance « nft list ruleset » avec le nft d'OVN. Affiche le code de nft lui-même,
# ou « ? » si la vérification n'a pas pu avoir lieu.
ovn_list_rc() {
    local cid img out rc
    cid=$(timeout -k 1 "$DELAI_CRICTL" crictl ps --name '^ovn-controller$' -q 2>/dev/null | head -1)
    if [ -n "$cid" ]; then
        # 1. OVN tourne : son conteneur ovn-controller
        img=$(timeout -k 1 "$DELAI_CRICTL" crictl inspect -o go-template --template '{{.status.imageRef}}' "$cid" 2>/dev/null)
        out=$(timeout -k 1 "$DELAI_CRICTL" crictl exec "$cid" nft list ruleset 2>&1 >/dev/null); rc=$?
        if [ $rc -eq 0 ]; then
            [ -n "$img" ] && mkdir -p "${CACHE%/*}" && echo "$img" > "$CACHE"
            echo 0; return
        fi
        # crictl rend le code de la commande dans son message (« exit code 139 ») ; un dépassement
        # (124, 137) ne laisse aucun message : « ? », vérification impossible
        rc=$(echo "$out" | sed -n 's/.*exit code \([0-9]\+\).*/\1/p' | head -1)
        echo "${rc:-?}"; return
    fi
    # 2. Démarrage du nœud (CRI-O pas encore là) : même image, lancée par podman
    img=$(cat "$CACHE" 2>/dev/null)
    [ -n "$img" ] || { echo "?"; return; }
    timeout -k 4 "$DELAI_PODMAN" podman run --rm --pull=never --net=host --cap-add=NET_ADMIN --security-opt label=disable \
        --entrypoint nft "$img" list ruleset >/dev/null 2>&1; rc=$?
    case $rc in 124|137) echo "?délai" ;; 125|126|127) echo "?" ;; *) echo $rc ;; esac
}

rc=$(ovn_list_rc)
case $rc in
    0)  log info "ruleset lisible par le nft d'OVN-Kubernetes"; metrique 0; exit 0 ;;
    \?délai) log warning "vérification impossible : podman a dépassé ${DELAI_PODMAN} s (démarrage chargé) — table inet sophia_wg conservée, le minuteur refait la vérification par crictl"; metrique 2; exit 2 ;;
    \?) log warning "vérification impossible (OVN injoignable, pas d'image en cache) — table inet sophia_wg conservée"; metrique 2; exit 2 ;;
    *)  nft delete table inet sophia_wg 2>/dev/null
        log crit "ALERTE : ruleset illisible par le nft d'OVN (code $rc) — table inet sophia_wg SUPPRIMÉE pour protéger le cluster, VPN NON FILTRÉ (jamais coupé). Voir /etc/sophia/wg-filter.nft."
        metrique 1
        exit 1 ;;
esac
