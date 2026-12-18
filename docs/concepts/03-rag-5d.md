# RAG 5D : Topologie de la Connaissance

Le **RAG 5D** définit la manière dont SophIA structure, stocke et retrouve l'information pour alimenter les modèles d'intelligence artificielle en contexte pertinent.

La plupart des systèmes RAG (Retrieval-Augmented Generation) reposent sur une seule dimension : la similarité vectorielle. Cette approche atteint ses limites dès lors que les connaissances deviennent complexes, interconnectées ou soumises à des règles de gouvernance strictes.

SophIA propose une topologie de la connaissance en cinq dimensions complémentaires.

---

## Les cinq dimensions

### 1. Dimension vectorielle (similarité sémantique)

La recherche par similarité sémantique constitue la couche de base. Les documents sont découpés en fragments, transformés en vecteurs d'embedding, puis indexés dans une base spécialisée.

Cette dimension permet de retrouver des informations par proximité de sens, indépendamment de la terminologie exacte employée par l'utilisateur. C'est le premier filtre de pertinence.

Technologies possibles : base vectorielle spécialisée (Qdrant, Weaviate, Milvus), ou module d'extension d'une base existante.

### 2. Dimension relationnelle (métadonnées et traçabilité)

Les données brutes ne suffisent pas. Chaque fragment de connaissance est accompagné de métadonnées structurées : source, date d'acquisition, auteur, niveau de confiance, permissions d'accès.

Ces métadonnées sont stockées dans une base relationnelle et servent à filtrer, ordonner et tracer les informations avant leur injection dans le contexte.

Cette dimension garantit la traçabilité et le respect des règles de gouvernance (RBAC, rétention, anonymisation).

Technologies possibles : base relationnelle standard (PostgreSQL, MariaDB).

### 3. Dimension versionnée (source de vérité certifiée)

Toute connaissance intégrée dans le système doit pouvoir être ramenée à une source vérifiable. Les documents validés, les décisions d'architecture et les spécifications sont versionnés dans un dépôt Git.

Cette dimension constitue l'ancrage factuel du système. En cas de doute sur une information retrouvée par voie vectorielle, le système peut remonter à la source certifiée.

Technologies possibles : Forgejo, Gitea, GitLab CE, GitHub.

### 4. Dimension structurelle (organisation conceptuelle)

Avant d'être indexée, la connaissance est organisée selon une structure conceptuelle qui reflète les relations logiques entre les sujets.

Cette organisation prend la forme de fiches de connaissance reliées entre elles : une fiche par entité, des faits datés et sourcés, des liens vers les autres fiches. Le découpage se fait par fiche, donc par concept et non par taille de fichier. Les fiches sont écrites au format ouvert OKF (un fichier Markdown, un en-tête YAML, des liens Markdown), sans dépendre d'un outil. Elles vivent dans la dimension versionnée ; leur en-tête alimente la dimension relationnelle, leurs liens la dimension graphe et leur texte la dimension vectorielle.

Le modèle propose une fiche ou sa nouvelle version ; des règles la contrôlent ; une personne désignée la valide.

Les fiches, leurs liens et le graphe se consultent dans le dashboard, en lecture, avec les droits de chaque personne. Aucune application n'est installée sur le poste, et aucune modification n'entre par la consultation : une correction passe par une nouvelle version, contrôlée et validée comme le reste.

Technologies possibles : fiches Markdown dans un dépôt Git, affichage web codé dans le dashboard ; à défaut, un générateur de site sur un dossier de Markdown (Quartz), une instance par public, faute de droits par personne.

### 5. Dimension graphe (interdépendances métier)

La dimension la plus sophistiquée modélise les relations métier entre les entités : un document cite une réglementation, une réglementation dépend d'une norme, une norme est émise par un organisme, etc.

Cette topologie en graphe permet au système de naviguer les interdépendances logiques et de détecter les impacts collatéraux d'une décision ou d'une modification.

Le graphe repose sur une liste finie de types de nœuds et de types de relations, versionnée et tenue par l'administrateur du foyer seul. Le modèle ne crée jamais de type : il ne peut proposer que des relations des types de la liste. Le graphe est d'abord alimenté sans modèle (registre des documents, en-têtes et liens des fiches, dates), puis par le modèle sur un corpus prioritaire.

Technologies possibles : base de graphe (Neo4j, ArangoDB), ou module de relation au-dessus d'une base existante.

### Correspondance avec les couches de stockage

Les cinq dimensions sont aussi les cinq couches de stockage du [périmètre fonctionnel](../functional-scope.md#les-cinq-couches-de-stockage-rag-5d), qui les numérote dans un autre ordre :

| Dimension | Couche de stockage | Rôle |
|---|---|---|
| vectorielle | 3. base vectorielle | proximité sémantique ; index reconstructible |
| relationnelle | 2. base relationnelle | faits horodatés, références des fichiers, droits, métadonnées ; source |
| versionnée | 1. dépôt Git | source de vérité versionnée ; source |
| structurelle | 5. consultation | fiches, liens et graphe vus par une personne, en lecture, dans le dashboard ; fiches écrites dans le dépôt Git |
| graphe | 4. base graphe | relations complexes ou transverses ; vue reconstructible |

---

## Fonctionnement intégré

Les cinq dimensions ne fonctionnent pas en silo. L'orchestrateur interroge simultanément les couches pertinentes en fonction de la requête :

1. La dimension vectorielle identifie les fragments sémantiquement proches.
2. La dimension relationnelle filtre selon les droits et les métadonnées.
3. La dimension versionnée certifie les sources.
4. La dimension structurelle fournit le contexte conceptuel élargi.
5. La dimension graphe révèle les interdépendances.

Le résultat est assemblé en un contexte unique, enrichi et validé, avant d'être transmis au modèle.

---

## Position dans l'architecture

Le RAG 5D s'appuie sur plusieurs composants :

- le service mémoire (`sophia-memory`), seul rédacteur : la base vectorielle pour la dimension 1, un registre PostgreSQL des documents et des versions pour la dimension 2, avec les originaux dans un seau S3 versionné
- la forge Git (`sophia-git`) pour la dimension 3 : un dépôt par niveau de confidentialité, un commit par version validée
- le même service pour la dimension structurelle (fiches de connaissance dans la forge, lues par le dashboard avec les droits de la personne) et pour la dimension graphe (base graphe dont le service est le seul client et pose les droits)

Le Tribunal Sémantique valide les informations avant leur entrée dans le système. Le Sas Paranoïaque alimente le pipeline en données brutes.

---

## État dans l'installation de référence

| Brique | État |
|---|---|
| Embedding (bge-m3, 1 024 dimensions, CPU), par l'alias `sophia-embedder` du routeur | en service |
| Collection vectorielle et son schéma : 18 étiquettes en français (propriétaire, type, projet, confidentialité, provenance, validation…), 17 index de métadonnées, `source` non indexée ; script idempotent, sans suppression | en service, vide |
| **Service mémoire** ([recette](../../deploy/okd/memory/memoire/README.md)) : identité prouvée (jeton OIDC, puis jeton de compte de service pour les agents) ; filtre de droits posé par le service, jamais par l'appelant ; originaux et textes dans un seau S3 versionné (`attente/` effaçable, `valide/` protégé même contre le service), registre des documents et des versions dans PostgreSQL, textes validés dans la forge (un dépôt par niveau, un commit par version validée), base vectorielle réduite à un index reconstructible ; une nouvelle version attend, la précédente reste cherchable ; validation par une seule personne désignée (l'administrateur du foyer), documents personnels et intimes des autres réduits à l'auteur, au niveau, à la date et au poids ; extraction des fichiers dans un pod sans secret ni réseau ; audit en base par un rôle qui ne peut qu'ajouter | **en service** ; page « Mémoire » du dashboard déployée, contrôle de bout en bout en cours ; façade MCP des agents à venir |
| Fiches de connaissance (format OKF) et leur consultation dans le dashboard | prévues |
| Base graphe | image figée, à 0 réplique en attendant |
| Ingestion | suspendue, à reconstruire (son image ne se reconstruisait pas) |
| Stockage objet S3 pour les fichiers sources | en service ([`deploy/okd/storage/`](../../deploy/okd/storage/)) ; la mémoire y a son identité et son seau versionné, sans purge |
| Refus par défaut dans la zone mémoire | en service, avec la clé de la base vectorielle ([sécurité](../security.md)) |

Recette : [`deploy/okd/memory/`](../../deploy/okd/memory/).

---

## Objectif

Le RAG 5D transforme la mémoire du système en un ensemble de données certifiées, contextuellement riches et gouvernables. L'objectif est de réduire les hallucinations en donnant au modèle non pas un corpus brut, mais une connaissance structurée, filtrée et vérifiable.
