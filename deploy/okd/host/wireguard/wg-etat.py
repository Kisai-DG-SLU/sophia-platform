#!/usr/bin/python3
"""L'état de wg0 en métrique, lue par l'exporteur du nœud (../../monitoring/), alertes de
monitoring/42-vpn-etat.yaml : l'alerte du VPN marche comme le reste de la supervision.
Gabarit : rendre ${SOPHIA_VAR_DIR} par envsubst avec sa liste explicite (README, section 5).

Le nœud n'a pas wireguard-tools (wg0 est géré par NetworkManager) : l'état des pairs est lu directement au noyau,
par la famille netlink générique « wireguard » (WG_CMD_GET_DEVICE, la requête de « wg show »). Bibliothèque standard
seulement (le python3 du système du nœud). Lancé chaque minute par sophia-wg-etat.timer.

Écrit dans la métrique, sans aucune clé :
  sophia_wg_interface_up                  1 si wg0 existe et porte IFF_UP, sinon 0
  sophia_wg_lecture_ok                    1 si l'état des pairs a pu être lu au noyau
  sophia_wg_pairs                         nombre de pairs configurés
  sophia_wg_pairs_actifs                  pairs dont la dernière poignée de main date de moins de 180 s
  sophia_wg_derniere_poignee_secondes     heure de la poignée de main la plus récente, tous pairs confondus (0 : jamais)
  sophia_wg_etat_horodatage_secondes      heure de la mesure
La réponse du noyau contient aussi la clé privée de wg0 et les clés prépartagées : elles ne sont ni lues, ni gardées,
ni écrites ; seuls la clé publique (pour compter les pairs, en mémoire) et l'heure de poignée de main sont extraites.
Codes : 0 lu · 1 lecture impossible (interface absente ou netlink en échec), métrique écrite quand même.
"""
import os
import socket
import struct
import sys
import time

IFACE = os.environ.get("WG_IFACE", "wg0")
SYS_NET = os.environ.get("SYS_NET", "/sys/class/net")
METRIQUE = os.environ.get("METRIQUE", "${SOPHIA_VAR_DIR}/metrics/wg_etat.prom")
ACTIF = 180  # REJECT_AFTER_TIME de WireGuard : au-delà, la session d'un pair n'est plus utilisable

NETLINK_GENERIC = 16
GENL_ID_CTRL = 0x10
CTRL_CMD_GETFAMILY = 3
CTRL_ATTR_FAMILY_ID = 1
CTRL_ATTR_FAMILY_NAME = 2
NLM_F_REQUEST, NLM_F_ACK, NLM_F_DUMP = 0x1, 0x4, 0x300
NLMSG_ERROR, NLMSG_DONE = 2, 3
WG_CMD_GET_DEVICE = 0
WGDEVICE_A_IFNAME = 2
WGDEVICE_A_PEERS = 8
WGPEER_A_PUBLIC_KEY = 1
WGPEER_A_LAST_HANDSHAKE_TIME = 6
TYPE = 0x3FFF  # sans NLA_F_NESTED ni NLA_F_NET_BYTEORDER


def attributs(tampon: bytes):
    """Attributs netlink (type, contenu) d'un tampon, alignés sur 4 octets."""
    i = 0
    while i + 4 <= len(tampon):
        longueur, genre = struct.unpack_from("HH", tampon, i)
        if longueur < 4:
            break
        yield genre & TYPE, tampon[i + 4:i + longueur]
        i += (longueur + 3) & ~3


def attribut(genre: int, contenu: bytes) -> bytes:
    a = struct.pack("HH", 4 + len(contenu), genre) + contenu
    return a + b"\0" * (-len(a) % 4)


def message(famille: int, drapeaux: int, commande: int, contenu: bytes, seq: int) -> bytes:
    corps = struct.pack("BBH", commande, 1, 0) + contenu
    return struct.pack("IHHII", 16 + len(corps), famille, drapeaux, seq, 0) + corps


def reponses(s, seq: int, depot: bool):
    """Contenus (après les en-têtes netlink et genl) des réponses à la requête seq."""
    while True:
        donnees = s.recv(1 << 20)
        i = 0
        while i + 16 <= len(donnees):
            longueur, genre, _, sq, _ = struct.unpack_from("IHHII", donnees, i)
            if longueur < 16:
                return
            m = donnees[i:i + longueur]
            i += (longueur + 3) & ~3
            if sq != seq:
                continue
            if genre == NLMSG_ERROR:
                err = struct.unpack_from("i", m, 16)[0]
                if err:
                    raise OSError(-err, os.strerror(-err))
                return
            if genre == NLMSG_DONE:
                return
            yield m[20:]
            if not depot:
                return


def famille_wireguard(s) -> int:
    s.send(message(GENL_ID_CTRL, NLM_F_REQUEST, CTRL_CMD_GETFAMILY, attribut(CTRL_ATTR_FAMILY_NAME, b"wireguard\0"), 1))
    for contenu in reponses(s, 1, False):
        for genre, valeur in attributs(contenu):
            if genre == CTRL_ATTR_FAMILY_ID:
                return struct.unpack_from("H", valeur)[0]
    raise OSError("famille netlink wireguard introuvable")


def poignees(contenus) -> dict:
    """Clé publique → heure de la dernière poignée de main (0 : jamais), depuis les messages de WG_CMD_GET_DEVICE.
    Un pair aux nombreuses adresses autorisées revient dans le message suivant, sans son heure : il n'est compté
    qu'une fois, avec l'heure de sa première apparition."""
    pairs: dict = {}
    for contenu in contenus:
        for genre, valeur in attributs(contenu):
            if genre != WGDEVICE_A_PEERS:
                continue
            for _, pair in attributs(valeur):
                cle, heure = None, None
                for g, v in attributs(pair):
                    if g == WGPEER_A_PUBLIC_KEY:
                        cle = bytes(v)
                    elif g == WGPEER_A_LAST_HANDSHAKE_TIME and len(v) >= 16:
                        heure = struct.unpack_from("qq", v)[0]
                if cle is None:
                    continue
                if heure is not None or cle not in pairs:
                    pairs[cle] = heure if heure is not None else pairs.get(cle, 0)
    return pairs


def lire_pairs(iface: str) -> dict:
    with socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, NETLINK_GENERIC) as s:
        s.settimeout(5)
        fam = famille_wireguard(s)
        s.send(message(fam, NLM_F_REQUEST | NLM_F_ACK | NLM_F_DUMP, WG_CMD_GET_DEVICE,
                       attribut(WGDEVICE_A_IFNAME, iface.encode() + b"\0"), 2))
        return poignees(reponses(s, 2, True))


def interface_up(iface: str) -> int:
    try:
        with open(os.path.join(SYS_NET, iface, "flags")) as f:
            return int(f.read().strip(), 16) & 0x1
    except (OSError, ValueError):
        return 0


def ecrire(valeurs: dict) -> None:
    lignes = []
    for nom, valeur in valeurs.items():
        lignes += [f"# TYPE {nom} gauge", f"{nom} {valeur}"]
    try:
        os.makedirs(os.path.dirname(METRIQUE), exist_ok=True)
        with open(METRIQUE + ".tmp", "w") as f:
            f.write("\n".join(lignes) + "\n")
        os.chmod(METRIQUE + ".tmp", 0o644)
        os.replace(METRIQUE + ".tmp", METRIQUE)
    except OSError as e:
        print(f"métrique non écrite : {e}", file=sys.stderr)


def main() -> int:
    maintenant = int(time.time())
    up = interface_up(IFACE)
    try:
        pairs = lire_pairs(IFACE)
        ok = 1
    except OSError as e:
        print(f"état de {IFACE} illisible : {e}", file=sys.stderr)
        pairs, ok = {}, 0
    heures = list(pairs.values())
    ecrire({
        "sophia_wg_interface_up": up,
        "sophia_wg_lecture_ok": ok,
        "sophia_wg_pairs": len(heures),
        "sophia_wg_pairs_actifs": sum(1 for h in heures if h and maintenant - h < ACTIF),
        "sophia_wg_derniere_poignee_secondes": max(heures, default=0),
        "sophia_wg_etat_horodatage_secondes": maintenant,
    })
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
