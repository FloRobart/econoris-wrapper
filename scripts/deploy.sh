#!/usr/bin/env bash
# Starts Econoris, or updates it to the latest release of each repository.
# Safe to run again: it only recreates what changed and only applies pending migrations.

set -euo pipefail

project_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly project_directory

# shellcheck source=lib/env-file.sh
source "${project_directory}/scripts/lib/env-file.sh"


print_usage() {
    cat <<EOF
Utilisation : $(basename "$0") [-h]

À quoi sert ce script :
  Démarre Éconoris, ou le met à jour vers la dernière release de chaque dépôt.
  Tout est mis à jour d'un coup : Traefik, base, migrations, API, application web et vitrine.

  Dans l'ordre, il :
    1. recopie les valeurs du fichier .env dans env/, et s'arrête s'il manque quelque chose ;
    2. télécharge les images ;
    3. sauvegarde et chiffre la base, si elle tourne déjà ;
    4. démarre tout et applique les migrations manquantes ;
    5. recrée le conteneur de l'application web, et ceux de Traefik et de l'API si un de
       leurs fichiers privés a changé dans env/.

  On peut le relancer sans risque : seul ce qui a changé redémarre, en plus de
  l'application web, coupée un court instant à chaque lancement.

Ne pas l'utiliser :
  - Juste après un merge sur main : attendre la fin de la CI. Sinon, il prendrait le
    nouveau docker-compose.yml avec l'ancienne image.
  - Si la CI a échoué après un merge : main est alors en avance sur la dernière release.
  - Pour redémarrer un service ou regarder son état : il mettrait aussi tout à jour.
    Utiliser plutôt : docker compose -p econoris restart <service>
  - Si un seul dépôt doit être mis à jour : il prend la dernière release de tous.
  - Avant de restaurer une ancienne sauvegarde : il créerait des tables qui entreraient
    en conflit avec elle. Voir "Reprendre une ancienne sauvegarde" dans le README.
  - Sur un poste de travail, sans avoir défini COMPOSE_FILE : il se lancerait en mode
    production. Voir "Essayer en local" dans le README.

Il échoue si GitHub ou le registre Docker sont injoignables. Ce qui tourne n'est pas touché.

Options :
  -h    Affiche cette aide.
EOF
}


is_database_running() {
    [[ -n "$(docker compose ps --status running --quiet econoris-database)" ]]
}


# Whether one of the files that a service reads when it starts has changed since then. False when the
# service does not run: there is no Traefik in a local trial, nor with flower-garden.
is_outdated() {
    local service="$1"
    shift
    local files=("$@")
    local file
    local container_id
    local start_date
    local start_time

    container_id="$(docker compose ps --status running --quiet "${service}")"
    if [[ -z "${container_id}" ]]; then
        return 1
    fi

    start_date="$(docker inspect --format '{{.State.StartedAt}}' "${container_id}")"
    start_time="$(date --date "${start_date}" +%s)"

    # Not the date of the content (%Y): a file restored from a backup keeps an old one
    for file in "${files[@]}"; do
        if (( $(stat --format %Z "${file}") >= start_time )); then
            return 0
        fi
    done

    return 1
}


while getopts ":h" option; do
    case "${option}" in
        h)
            print_usage
            exit 0
            ;;
        *)
            echo "Option inconnue : -${OPTARG}. Voir : $(basename "$0") -h" >&2
            exit 1
            ;;
    esac
done

cd "${project_directory}"

"${project_directory}/scripts/sync-env.sh"

# Pull first, so a missing image stops the deployment before anything is touched
docker compose pull

# A first installation has nothing to back up yet
if is_database_running; then
    "${project_directory}/scripts/backup.sh"
fi

# Stops with an error if a migration fails or a service does not become healthy
docker compose up --detach --wait --remove-orphans

# Compose does not detect a change in a mounted file, and the running container would keep
# using the previous version. The one of the web application is recreated every time: it is
# stateless, so it costs nothing.
services_to_recreate=(econoris-app)

if is_outdated traefik "${PROXY_INSTANCE_ROUTES_FILE}"; then
    services_to_recreate+=(traefik)
fi

if is_outdated econoris-api "${API_PRIVATE_FILES[@]}"; then
    services_to_recreate+=(econoris-api)
fi

docker compose up --detach --wait --no-deps --force-recreate "${services_to_recreate[@]}"

docker compose ps --all
