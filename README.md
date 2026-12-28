# Éconoris — Wrapper

Ce dépôt lance **tout l'écosystème Éconoris d'un coup** : reverse proxy Traefik, base de données, migrations, API, application web et site vitrine.

Il ne définit aucun service et ne contient aucune version. Chaque dépôt garde son `docker-compose.yml` de production à côté de son code, et le wrapper assemble toujours leur dernière release. Il n'y a donc rien à modifier ici quand un dépôt change.

# Table des matières

- [Éconoris — Wrapper](#éconoris--wrapper)
- [Table des matières](#table-des-matières)
- [Comment ça fonctionne](#comment-ça-fonctionne)
- [Réseaux](#réseaux)
- [Structure](#structure)
- [Configuration](#configuration)
  - [Les adresses de ce serveur](#les-adresses-de-ce-serveur)
  - [Les valeurs privées](#les-valeurs-privées)
- [Prérequis](#prérequis)
- [Mettre en service](#mettre-en-service)
  - [Reprendre une ancienne sauvegarde](#reprendre-une-ancienne-sauvegarde)
- [Mettre à jour](#mettre-à-jour)
  - [Une nouvelle release d'un dépôt](#une-nouvelle-release-dun-dépôt)
  - [Une release qui demande une nouvelle variable](#une-release-qui-demande-une-nouvelle-variable)
  - [Une modification de ce dépôt](#une-modification-de-ce-dépôt)
  - [Un changement de réglage ou de domaine](#un-changement-de-réglage-ou-de-domaine)
- [Revenir en arrière](#revenir-en-arrière)
- [Si GitHub est injoignable](#si-github-est-injoignable)
- [Sauvegarder et restaurer](#sauvegarder-et-restaurer)
  - [Sauvegarder depuis ta machine](#sauvegarder-depuis-ta-machine)
  - [Comment elles sont chiffrées](#comment-elles-sont-chiffrées)
  - [Créer la clé de sauvegarde](#créer-la-clé-de-sauvegarde)
  - [Restaurer](#restaurer)
  - [Sauvegarder et restaurer la configuration](#sauvegarder-et-restaurer-la-configuration)
- [Changer le mot de passe de la base](#changer-le-mot-de-passe-de-la-base)
- [Essayer en local](#essayer-en-local)
- [Ce qu'un dépôt doit respecter](#ce-quun-dépôt-doit-respecter)

# Comment ça fonctionne

```mermaid
flowchart LR
    merge["Merge sur main<br/>d'un dépôt"] --> release["La CI publie<br/>la release et l'image latest"]
    release --> deploy["Sur le serveur :<br/>deploy.sh"]
```

Le wrapper assemble trois sources :

| Quoi | D'où ça vient | Qui le gère |
|---|---|---|
| Comment lancer chaque service | Le `docker-compose.yml` de chaque dépôt, sur sa branche `main` | Chaque dépôt |
| Le programme | Les images Docker `latest` | La CI de chaque dépôt |
| Les adresses, réglages et secrets de cette machine | Le fichier `.env` et le dossier `env/`, jamais versionnés | Toi, sur le serveur |

- **Tout passe par `include`, une fonction native de Docker Compose.** `docker-compose.yml` pointe vers le fichier de chaque dépôt sur GitHub. Compose le télécharge et le met en cache lui-même.
- **`main` tient lieu de « dernière release »** : la CI publie une version à chaque merge sur `main`. Git n'a pas de référence vers « la dernière release », et Compose ne sait inclure que depuis une référence git.
- **Chaque dépôt lit son propre dossier dans `env/`**, comme s'il tournait seul. Les noms de variables ne peuvent donc pas entrer en conflit.
- **Un seul fichier se remplit à la main, `.env`.** Le reste de `env/` en est déduit : voir [Configuration](#configuration).
- **`docker-compose.override.yml` relie les dépôts** : il branche Traefik sur le réseau de chaque service exposé, donne à Traefik et à l'application web les fichiers propres à ce serveur, et garantit que les migrations et le rôle de l'API sont prêts avant son démarrage.
- **L'API n'utilise pas le propriétaire de la base.** Elle se connecte avec le rôle `econoris_api`, qui peut seulement lire et écrire les lignes des tables : une injection SQL ne pourrait ni modifier le schéma ni exécuter de code sur le serveur. Le service `econoris-api-role` d'`econoris-database` crée ce rôle et lui donne ses droits à chaque déploiement.

Au lancement de `deploy.sh`, dans l'ordre :

1. **Met à jour et vérifie la configuration.** Il recopie les valeurs de `.env` dans `env/`. Il s'arrête si un `.env` vient d'être créé, si une release demande une nouvelle variable ou si les sauvegardes ne peuvent pas être chiffrées. Aucun conteneur n'a encore été touché.
2. **Télécharge les images.**
3. **Sauvegarde et chiffre la base**, si elle tourne déjà.
4. **Démarre tout dans l'ordre** : la base, les migrations manquantes, le rôle de l'API, puis l'API. Traefik, l'application web et la vitrine démarrent en parallèle. Si une migration échoue, l'API n'est pas mise à jour et le script s'arrête en erreur.
5. **Recrée le conteneur web**, pour qu'il serve bien la configuration actuelle. Traefik et l'API ne le sont que si un de leurs fichiers privés a changé.

# Réseaux

Compose crée tous les réseaux au démarrage : il n'y a rien à préparer. Un service ne partage un réseau qu'avec ceux à qui il doit parler.

| Réseau | Accès à Internet | Qui le rejoint | À quoi il sert |
|---|---|---|---|
| `traefik-net` | Oui, IPv6 compris | Traefik | Ports 80 et 443, certificats Let's Encrypt |
| `econoris-api-net` | Non | Traefik, API | Requêtes vers l'API |
| `econoris-app-net` | Non | Traefik, application web | Requêtes vers l'application web |
| `econoris-vitrine-net` | Non | Traefik, vitrine | Requêtes vers la vitrine |
| `econoris-database-net` | Non | API, base, migrations, rôle de l'API | Accès à la base |
| `econoris-api-egress-net` | Oui | API | Appels à Floraccess |

Ce que cela garantit :

- **Les services exposés ne peuvent pas se joindre entre eux.** Seul Traefik les atteint, et chacun avec son propre réseau.
- **Seuls l'API, les migrations et le service qui crée le rôle de l'API atteignent la base.** Traefik ne la voit pas.
- **La base, l'application web et la vitrine n'ont aucun accès à Internet.** Une image compromise ne peut rien envoyer dehors.
- **Aucun conteneur n'a accès à l'API Docker.** Traefik lit ses routes dans le dossier `dynamic/` d'`econoris-proxy`.

# Structure

```
econoris-wrapper/
├── docker-compose.yml            ← liste des dépôts à assembler
├── docker-compose.override.yml   ← ce qui relie les dépôts (chargé automatiquement)
├── docker-compose.local.yml      ← essai local : ports sur 127.0.0.1
├── .env.example                  ← modèle de .env, avec les adresses d'econoris.fr
├── .env                          ← le seul fichier à remplir (jamais versionné)
├── env/                          ← configuration de cette machine (jamais versionnée)
│   ├── backup-recipients.txt     ← clé publique qui chiffre les sauvegardes
│   ├── proxy/
│   │   ├── .env
│   │   └── instance-routes.yml   ← routes propres à ce serveur
│   ├── database/
│   │   ├── .env
│   │   └── secrets/              ← mots de passe de la base et de l'API, connexion des migrations
│   ├── api/
│   │   ├── .env
│   │   └── secrets/              ← connexion à la base, clé VAPID
│   └── app/
│       ├── .env
│       └── api-sources.conf      ← adresses que l'application web peut appeler
├── backups/                      ← sauvegardes chiffrées de la base et de la configuration (jamais versionnées)
├── config/                       ← configuration de l'application web pour l'essai local
└── scripts/
    ├── deploy.sh                 ← vérifie, sauvegarde, puis démarre ou met à jour
    ├── backup.sh                 ← sauvegarde et chiffre la base dans backups/
    ├── backup-env.sh             ← sauvegarde et chiffre .env et env/ dans backups/
    ├── sync-env.sh               ← crée env/, y recopie les valeurs de .env et repère ce qui manque
    ├── rotate-database-password.sh ← change les mots de passe de la base et de l'API
    └── lib/                      ← fonctions partagées entre les scripts (env/, sauvegardes et SSH)
```

# Configuration

## Les adresses de ce serveur

Elles sont toutes dans `.env`, à la racine. L'exemple contient celles d'econoris.fr :

| Variable | À quoi elle sert |
|---|---|
| `APP_DOMAIN` | Domaine de l'application web |
| `API_DOMAIN` | Domaine de l'API |
| `AUTH_URL` | Adresse de ton FlorAccess, le serveur d'authentification |
| `LETSENCRYPT_EMAIL` | Adresse email donnée à Let's Encrypt pour les certificats HTTPS |

À chaque déploiement, `sync-env.sh` en déduit les valeurs suivantes. Il est donc inutile de les modifier dans `env/` : elles seraient remplacées.

| Fichier | Ce qui en est déduit |
|---|---|
| `env/proxy/.env` | `APP_DOMAIN`, `API_DOMAIN`, `LETSENCRYPT_EMAIL` |
| `env/api/.env` | `AUTH_APP_URL`, `CORS_ALLOWED_ORIGINS` |
| `env/app/.env` | `AUTH_URL`, `DATA_URL` |
| `env/app/api-sources.conf` | Les adresses que le navigateur accepte d'appeler depuis l'application |

Les autres réglages de `env/` ne sont jamais modifiés. ⚠️ **Sur ta propre instance, mettre ton adresse dans `VAPID_SUBJECT` de `env/api/.env`** : c'est elle que les services de notification des navigateurs contactent en cas de problème.

⚠️ **`env/app/.env` est servi à tous les visiteurs par nginx.** Ne jamais y mettre de secret.

Le site vitrine n'a aucun réglage : il est toujours lancé, et n'existe que pour `econoris.fr`. Sur une autre instance, il ne sert à rien mais ne gêne pas. Traefik signale seulement dans ses logs qu'il n'obtient pas de certificat pour `econoris.fr`.

## Les valeurs privées

Chacune a son propre fichier, que `sync-env.sh` crée s'il manque et ne remplace jamais :

| Fichier | Contenu |
|---|---|
| `env/database/secrets/db_password` et `api_db_password` | Mots de passe de la base et de l'API. Voir [Changer le mot de passe de la base](#changer-le-mot-de-passe-de-la-base) |
| `env/api/secrets/vapid_private_key` | Clé qui signe les notifications web |
| `env/proxy/instance-routes.yml` | Routes propres à ce serveur, comme une ancienne adresse à rediriger. Vide au départ. Voir le README d'`econoris-proxy` |

`migrations.env` et `db_uri`, dans les dossiers `secrets/`, sont déduits des mots de passe : ne pas les modifier.

⚠️ **Ne jamais modifier ni supprimer `env/api/secrets/vapid_private_key`.** Les navigateurs abonnés aux notifications ne reconnaissent que cette clé : avec une nouvelle clé, plus aucun ne recevrait de rappel, jusqu'à ce que chaque utilisateur les réactive. Un fichier vide désactive les notifications web, sans gêner le reste de l'API.

Les fichiers de `secrets/` sont lisibles par tous sur la machine, parce que chaque conteneur les lit avec son propre utilisateur : c'est le dossier, en `700`, qui les protège. Ne pas changer ces droits.

# Prérequis

- Docker 27 ou plus récent, avec Compose 2.20 ou plus récent, ainsi que `git`, `curl`, `openssl` et `age`.
- **Une paire de clés de sauvegarde**, créée sur ta machine et non sur le serveur. Voir [Créer la clé de sauvegarde](#créer-la-clé-de-sauvegarde).
- **Une session sur le registre des images durcies**, d'où vient l'image de la base :

    ```bash
    docker login dhi.io
    ```

- **Les ports 80 et 443 libres**, donc aucun ancien Traefik encore lancé, et **les domaines qui pointent vers le serveur**.
- **Ton propre FlorAccess**, le serveur d'authentification, à installer avec [`floraccess-wrapper`](https://github.com/FloRobart/floraccess-wrapper). Il ne fait pas partie de ce dépôt : sans lui, l'application s'affiche mais personne ne peut se connecter.
    - L'API l'appelle par son adresse publique, qui doit donc répondre depuis le serveur lui-même.
    - Il doit accepter les appels de l'application : ajouter `https://` suivi de `APP_DOMAIN` à son `CORS_ALLOWED_ORIGINS`.
- **Des dépôts conformes à [ces règles](#ce-quun-dépôt-doit-respecter), publiés sur `main`.**

# Mettre en service

1. Récupérer ce dépôt sur le serveur, puis se placer dans son dossier.

2. Créer la configuration. Les mots de passe de la base et de l'API sont générés, et les adresses publiques sont déjà remplies :

    ```bash
    ./scripts/sync-env.sh
    ```

3. Remplir à la main :

    - `LETSENCRYPT_EMAIL` dans `.env`, ainsi que les adresses si ce ne sont pas celles d'econoris.fr (voir [Configuration](#configuration)) ;
    - la clé publique de sauvegarde, seule sur sa ligne dans le fichier `env/backup-recipients.txt`.

4. **Uniquement pour reprendre les données d'une ancienne installation** : suivre [Reprendre une ancienne sauvegarde](#reprendre-une-ancienne-sauvegarde). À faire avant l'étape suivante.

5. Démarrer :

    ```bash
    ./scripts/deploy.sh
    ```

6. Vérifier que `econoris-migrate`, `econoris-api-role` et `traefik-certificates-init` sont `Exited (0)` et que les autres services sont `Up` :

    ```bash
    docker compose ps --all
    ```

7. Vérifier, avec une visite en IPv6, que le journal affiche la vraie adresse du visiteur et non une adresse `172.x` :

    ```bash
    docker compose logs traefik
    ```

## Reprendre une ancienne sauvegarde

Ne pas lancer `deploy.sh` avant la fin de ces étapes : il créerait les tables, et la sauvegarde entrerait en conflit avec elles.

Dans `env/database/.env`, `DB_USER` doit rester l'utilisateur de l'ancienne base (`postgres` par défaut). L'API n'est pas concernée : elle se connecte toujours avec son propre rôle, `econoris_api`.

1. Démarrer uniquement la base :

    ```bash
    docker compose up --detach --wait econoris-database
    ```

2. Restaurer la sauvegarde. Cette commande attend un dump SQL compressé en `gzip`, non chiffré. Pour une sauvegarde en `.age`, utiliser la commande de [Sauvegarder et restaurer](#sauvegarder-et-restaurer) :

    ```bash
    gunzip -c <sauvegarde>.sql.gz | docker compose exec -T econoris-database sh -c 'psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
    ```

3. Indiquer que la migration de départ est déjà appliquée, puisque les tables existent. Cette commande ne change rien si c'est déjà le cas :

    ```bash
    echo "CREATE TABLE IF NOT EXISTS schema_migrations (version VARCHAR(128) PRIMARY KEY); INSERT INTO schema_migrations (version) VALUES ('20261025120000') ON CONFLICT DO NOTHING;" | docker compose exec -T econoris-database sh -c 'psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
    ```

4. Reprendre à l'étape 5 de [Mettre en service](#mettre-en-service).

Tout scénario de reprise se répète d'abord en local, avec la vraie sauvegarde.

# Mettre à jour

## Une nouvelle release d'un dépôt

Attendre la fin de la CI du dépôt, puis lancer :

```bash
./scripts/deploy.sh
```

C'est tout, et il est inutile de faire un `git pull` : Compose récupère lui-même les nouveaux fichiers. La commande met à jour tous les dépôts d'un coup, et on peut la relancer autant de fois que nécessaire.

⚠️ À respecter :

- **Toujours passer par `deploy.sh`.** Un simple `docker compose up` prendrait le nouveau `docker-compose.yml` avec les anciennes images.
- **Attendre la fin de la CI après un merge sur `main`.** Le `docker-compose.yml` est disponible tout de suite, l'image seulement à la fin de la CI.
- **Tout ce qui arrive sur `main` part au prochain déploiement**, y compris si la CI a échoué après le merge : `main` est alors en avance sur la dernière release.

Si la base redémarre ou est recréée par une mise à jour, l'API rétablit seule sa connexion : il est inutile de la redémarrer.

## Une release qui demande une nouvelle variable

`deploy.sh` s'arrête avant de toucher à quoi que ce soit et affiche, par exemple :

```
Missing in env/api/.env: MA_NOUVELLE_VARIABLE (in the example: MA_NOUVELLE_VARIABLE=valeur)
```

Ajouter la variable dans le fichier indiqué, puis relancer `./scripts/deploy.sh`.

À l'inverse, le script signale sans s'arrêter une variable qui n'est plus dans l'exemple : elle ne sert sans doute plus, et sa ligne peut être supprimée.

## Une modification de ce dépôt

Si le wrapper lui-même change (un nouveau dépôt à assembler, un script corrigé) :

```bash
git pull
```

```bash
./scripts/deploy.sh
```

## Un changement de réglage ou de domaine

Modifier le fichier concerné, puis relancer `./scripts/deploy.sh` :

- **un domaine ou l'adresse de FlorAccess** : dans `.env`, et seulement là. Aucune image n'est à reconstruire. Faire d'abord pointer le nouveau domaine vers le serveur, et l'ajouter au `CORS_ALLOWED_ORIGINS` de FlorAccess si c'est celui de l'application ;
- **un autre réglage**, comme la limite de requêtes de l'API : dans `env/`.

L'application Android et l'extension gardent leur propre adresse de serveur, que chaque utilisateur change dans leurs réglages.

# Revenir en arrière

Pour revenir à une ancienne image, ajouter sa version dans `.env`, puis relancer `./scripts/deploy.sh` :

```bash
MIGRATIONS_VERSION=<version>
API_VERSION=<version>
APP_VERSION=<version>
VITRINE_VERSION=<version>
```

Seules les lignes utiles sont nécessaires. Supprimer la ligne pour revenir à la dernière release.

Trois limites :

- **Seule l'image revient en arrière**, pas son `docker-compose.yml` : pour celui-ci, il faut publier une nouvelle release du dépôt. L'ancienne image doit donc savoir lire la configuration actuelle. Ce n'est pas le cas de l'API jusqu'à la version 3.3.0, qui ne connaît pas `DB_URI_FILE`.
- **Les migrations ne reviennent pas en arrière.** Si la version annulée a modifié le schéma, il faut soit une migration corrective, soit restaurer la sauvegarde prise par `deploy.sh`.
- **L'image de l'ancienne version doit encore exister sur le registre.**

# Si GitHub est injoignable

`docker compose` lit les fichiers des dépôts sur GitHub. Sans GitHub, `up`, `pull` et donc `deploy.sh` échouent : aucun déploiement n'est possible.

Ce qui tourne n'est pas touché : les conteneurs continuent et redémarrent seuls, et `scripts/backup.sh` fonctionne. Les commandes `ps`, `logs`, `exec`, `restart`, `stop` et `start` marchent aussi, à condition de donner le nom du projet :

```bash
docker compose -p econoris ps
```

```bash
docker compose -p econoris logs econoris-api
```

```bash
docker compose -p econoris restart econoris-api
```

# Sauvegarder et restaurer

Sauvegarder (`deploy.sh` le fait déjà avant chaque mise à jour) :

```bash
./scripts/backup.sh
```

Les 30 dernières sauvegardes sont gardées dans `backups/` (`BACKUP_RETENTION_COUNT` pour changer ce nombre). Elles sont sur le même disque que la base : **il faut aussi les copier ailleurs** pour survivre à une panne du serveur. Comme elles sont chiffrées, l'endroit où tu les copies n'a pas besoin d'être de confiance.

## Sauvegarder depuis ta machine

`backup.sh` et `backup-env.sh` peuvent aussi se lancer **depuis ta machine**, à travers SSH : la sauvegarde est écrite directement chez toi, ce qui en fait aussi la copie hors du serveur. Il suffit d'avoir ce dépôt sur ta machine, sans `env/` ni `age`.

```bash
./scripts/backup.sh -p 2222 -o ~/sauvegardes/econoris floris@econoris.fr:/srv/econoris-wrapper
./scripts/backup-env.sh -p 2222 -o ~/sauvegardes/econoris floris@econoris.fr:/srv/econoris-wrapper
```

- **La source** est le dossier `econoris-wrapper` du serveur, écrit comme pour `scp` : `[utilisateur@]serveur:chemin`, avec un chemin absolu ou relatif au dossier personnel. Un chemin sans `serveur:` désigne un dossier de ta machine. Sans source, c'est le dossier du script, comme avant.
- **`-p`** donne le port SSH. Sans lui, c'est celui de `~/.ssh/config`, sinon 22.
- **`-o`** donne le dossier où écrire. Sans lui, c'est `backups/` à côté du script. Les 30 dernières sauvegardes de ce dossier sont gardées.
- **Le chiffrement a lieu sur le serveur**, avec sa clé publique : seule la version chiffrée passe par SSH. Le serveur a besoin de `age` et de `env/backup-recipients.txt`, comme pour `deploy.sh`.
- L'utilisateur SSH doit pouvoir lancer `docker` pour `backup.sh`, et lire `.env` et `env/` pour `backup-env.sh`.

`./scripts/backup.sh -h` détaille toutes les options.

Les sauvegardes ne contiennent pas les droits des tables : ils nomment le rôle de l'API, qui n'existe pas encore dans une base vide, et la restauration échouerait. `econoris-api-role` les redonne au déploiement qui suit la restauration.

## Comment elles sont chiffrées

Les sauvegardes sont chiffrées avec [age](https://age-encryption.org) dès leur création : le dump en clair n'est jamais écrit sur le disque. Le chiffrement utilise deux clés :

| Clé | Où elle se trouve | Ce qu'elle permet |
|---|---|---|
| Publique | `env/backup-recipients.txt` sur le serveur | Chiffrer |
| Privée | **Uniquement hors du serveur** | Déchiffrer |

Une personne qui prend le contrôle du serveur ou vole son disque ne peut donc pas lire les sauvegardes. Cela ne protège pas la base en service, dont les données restent lisibles sur le serveur.

Sans clé publique valide ou sans `age`, `backup.sh` et `deploy.sh` s'arrêtent : aucune sauvegarde n'est écrite en clair.

⚠️ **Sans la clé privée, les sauvegardes sont définitivement perdues.** Personne ne peut les récupérer. Il faut en garder une copie à deux endroits, par exemple un gestionnaire de mots de passe et une clé USB rangée en lieu sûr.

## Créer la clé de sauvegarde

Sur ta machine, jamais sur le serveur :

```bash
age-keygen -o econoris-backup.key
```

La commande affiche la clé publique, qui commence par `age1`. Elle va dans `env/backup-recipients.txt` sur le serveur.

Pour changer de clé, remplacer la ligne de ce fichier. Les anciennes sauvegardes restent lisibles uniquement avec l'ancienne clé privée : ne la supprimer qu'une fois ces sauvegardes supprimées. Le fichier accepte une clé par ligne : chaque clé listée peut alors déchiffrer seule les nouvelles sauvegardes.

## Restaurer

La restauration se lance **depuis ta machine**, où se trouve la clé privée : la sauvegarde est déchiffrée sur ta machine, et ni la clé ni le dump ne sont écrits sur le serveur. Le dump passe seulement par la connexion SSH.

1. Récupérer la sauvegarde, sauf si tu en as déjà une copie :

    ```bash
    scp <serveur>:<dossier du wrapper>/backups/<fichier>.sql.gz.age .
    ```

2. Sur le serveur, démarrer uniquement la base. Elle doit être **vide** :

    ```bash
    docker compose up --detach --wait econoris-database
    ```

3. Sur ta machine, restaurer :

    ```bash
    age --decrypt --identity econoris-backup.key <fichier>.sql.gz.age | ssh <serveur> 'cd <dossier du wrapper> && gunzip -c | docker compose exec -T econoris-database sh -c "psql -v ON_ERROR_STOP=1 -U \$POSTGRES_USER -d \$POSTGRES_DB"'
    ```

4. Sur le serveur, tout démarrer :

    ```bash
    ./scripts/deploy.sh
    ```

Il faut tester régulièrement cette restauration, en local : c'est la seule façon de vérifier que la clé privée conservée est la bonne.

## Sauvegarder et restaurer la configuration

`env/` contient **la seule copie** des mots de passe de la base et de l'API. Les sauvegardes de la base ne les contiennent pas : sans `env/`, une base restaurée ne serait plus accessible. Il faut le sauvegarder, avec `.env`, après l'installation et après chaque changement, en particulier après [un changement de mot de passe](#changer-le-mot-de-passe-de-la-base) :

```bash
./scripts/backup-env.sh
```

L'archive est écrite dans `backups/` sous le nom `econoris-env_<date>.tar.gz.age`, avec **la même clé publique** que les sauvegardes de la base : quiconque a la clé privée peut déjà lire toutes les données, auxquelles ces mots de passe donnent seulement accès. Les 30 dernières sont gardées (`BACKUP_RETENTION_COUNT`). Comme pour la base, **il faut la copier hors du serveur**, ou la faire [depuis ta machine](#sauvegarder-depuis-ta-machine) avec les mêmes options que `backup.sh`.

Pour la lire, sur ta machine :

```bash
mkdir env-restauré
age --decrypt --identity econoris-backup.key <fichier>.tar.gz.age | tar --extract --gzip --file - --directory env-restauré
```

Pour la remettre sur le serveur, depuis ta machine. Les fichiers déjà présents ne sont **pas remplacés** : `tar` les signale, et il faut les supprimer d'abord pour les reprendre de l'archive. ⚠️ Remettre `.env` avant de lancer un script : `sync-env.sh` en créerait un avec les adresses d'econoris.fr, et les recopierait dans `env/`.

```bash
age --decrypt --identity econoris-backup.key <fichier>.tar.gz.age | ssh <serveur> 'cd <dossier du wrapper> && tar --extract --gzip --file - --keep-old-files --preserve-permissions'
```

# Changer le mot de passe de la base

La base doit être démarrée. Le script change les deux mots de passe de la base, celui de son propriétaire et celui du rôle de l'API, dans PostgreSQL et dans `env/database/secrets/`. Il met aussi à jour `env/api/secrets/db_uri`, puis redémarre l'API, qui est coupée quelques secondes.

```bash
./scripts/rotate-database-password.sh
```

Pour choisir le mot de passe du propriétaire (lettres et chiffres uniquement). Il reste alors dans l'historique du terminal. Celui de l'API est toujours généré :

```bash
./scripts/rotate-database-password.sh <nouveau_mot_de_passe>
```

Pour afficher l'aide :

```bash
./scripts/rotate-database-password.sh -h
```

Les mots de passe ne sont jamais affichés : ils se lisent dans `env/database/secrets/db_password` (propriétaire) et `env/database/secrets/api_db_password` (API). Ne pas les modifier à la main dans ces fichiers : PostgreSQL garderait l'ancien mot de passe du propriétaire, et l'API, qui ne relit pas le sien sans redémarrer, perdrait l'accès à la base au déploiement suivant.

# Essayer en local

Lance la vraie stack de production, sans Traefik, sur `127.0.0.1`. Toutes les commandes du terminal doivent utiliser le fichier local :

```bash
export COMPOSE_FILE=docker-compose.yml:docker-compose.override.yml:docker-compose.local.yml
```

```bash
./scripts/sync-env.sh
```

Traefik ne démarre pas, mais Compose lit quand même son fichier : mettre n'importe quelle adresse dans `LETSENCRYPT_EMAIL` de `.env`. Les autres adresses de `.env` ne servent pas : `docker-compose.local.yml` les remplace par des adresses locales.

Les sauvegardes sont chiffrées aussi en local : `age` et une clé publique dans `env/backup-recipients.txt` sont nécessaires.

```bash
./scripts/deploy.sh
```

- Application web : <http://localhost:26003>
- API : <http://localhost:26002>
- Site vitrine : <http://localhost:26004>

La connexion demande un serveur d'authentification sur le port `26001` de la machine.

Si la stack a déjà été lancée sans le fichier local sur cette machine, lancer d'abord `docker compose down` sans `COMPOSE_FILE` : Traefik garderait sinon les réseaux que l'essai doit recréer.

Tout supprimer, données de l'essai comprises (⚠️ à ne jamais lancer en production) :

```bash
docker compose down --volumes
```

Pour développer, suivre plutôt le README du dépôt concerné.

# Ce qu'un dépôt doit respecter

Ces règles valent pour tout dépôt ajouté à un wrapper, y compris pour les prochains écosystèmes.

Dans son `docker-compose.yml` :

- **Version de l'image en variable** : `image: florobart/mon-projet:${MON_PROJET_VERSION:-latest}`. Elle sert à [revenir en arrière](#revenir-en-arrière). Cette variable ne doit pas figurer dans son `.env.example`, sinon la version resterait figée.
- **Aucun port publié et aucun label Traefik.** L'accès se fait par une route dans `dynamic/routes.yml` d'`econoris-proxy`.
- **Aucun domaine en dur** : une variable de son `.env`, que `sync-env.sh` remplit à partir du `.env` de la racine.
- **Chaque valeur privée dans son propre fichier.** Le `.env` ne contient que son chemin, dans une variable `…_FILE`.
- **Un `name` explicite sur chaque réseau.** Il reste ainsi le même quel que soit le projet qui lance le dépôt, ce qui permet à deux dépôts de partager un réseau même lancés séparément.
- **Des réseaux `internal: true`.** Un service qui doit sortir sur Internet rejoint en plus un réseau à lui seul : Traefik ne doit avoir qu'un seul réseau avec passerelle, sinon ses ports pourraient être publiés par le mauvais.
- **Des noms de secrets, réseaux et volumes propres au dépôt**, sauf un réseau volontairement partagé, déclaré à l'identique des deux côtés. Compose fusionne sans prévenir deux ressources de même nom.
- **Chemins relatifs limités au `.env` et à `secrets/`**, lus dans `env/<dépôt>/`. Un dépôt qui a besoin de ses propres fichiers, comme `dynamic/` dans `econoris-proxy`, n'a pas de `project_directory` mais un `env_file`.
- **Pas de `build:`** : uniquement des images publiées.
- **Pas de `depends_on` vers un autre dépôt** : le fichier doit rester valide seul. Ce lien va dans `docker-compose.override.yml`.

Dans le dépôt :

- Une branche **`main` qui correspond à la dernière release**, avec une image Docker `latest`. La CI le fait déjà.
- Un **`.env.example`** à jour, avec les valeurs publiques d'econoris.fr et sans aucune valeur privée : `sync-env.sh` s'en sert pour créer `env/` et repérer les nouvelles variables. Les commentaires restent sur leur propre ligne, car après une valeur vide, Compose les lirait comme la valeur. Les variables de développement y sont commentées.

Pour ajouter un dépôt :

1. Ajouter son `include` dans `docker-compose.yml`.
2. S'il a besoin d'un `.env` : ajouter son `project_directory` (`env/api` pour `econoris-api`), puis son nom dans `ENV_NAMES` et sa fonction `configure_…` dans `scripts/sync-env.sh`.
3. S'il est exposé : ajouter son réseau au service `traefik` dans `docker-compose.override.yml`, et sa route dans `dynamic/routes.yml` d'`econoris-proxy`.
