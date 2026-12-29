#!/usr/bin/env bash
# Keeps the configuration of this server complete and coherent:
#   - .env, at the root, is created from .env.example. An existing one only receives the variables it
#     lacks: its other lines, such as the versions of the images, are never modified;
#   - each missing .env of env/ is created from the .env.example of the latest release of its repository;
#   - the values of the root .env are copied on each run into env/, where the repositories read them, and
#     the empty paths of the private files are filled in. The other values of env/ are never modified,
#     but a missing variable is reported;
#   - the missing private values are generated, also in an existing installation: password of the role of
#     the API, VAPID key (web push notifications);
#   - backups that could not be encrypted are reported.
#
# Exits with status 1 when something needs a look, so a deployment stops before it starts.

set -euo pipefail

readonly GITHUB_FILES_URL="https://raw.githubusercontent.com/FloRobart"

# Same branch as the includes of docker-compose.yml
readonly RELEASE_BRANCH="main"

# The repositories that read a .env: econoris-proxy reads env/proxy/.env, and so on
readonly ENV_NAMES=(proxy database api app)

# Lower case only: the API compares the address of the application, which browsers send in lower case
readonly DOMAIN_LABEL_PATTERN='[a-z0-9]([a-z0-9-]*[a-z0-9])?'
readonly DOMAIN_PATTERN="${DOMAIN_LABEL_PATTERN}(\.${DOMAIN_LABEL_PATTERN})+"

project_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly project_directory

# shellcheck source=lib/env-file.sh
source "${project_directory}/scripts/lib/env-file.sh"

temporary_directory="$(mktemp -d)"
readonly temporary_directory
trap 'rm -rf -- "${temporary_directory}"' EXIT

needs_review=false


#############################
# The .env at the root      #
#############################

sync_main_env_file() {
    local variable_name

    if [[ ! -f "${MAIN_ENV_FILE}" ]]; then
        install -m 600 "${MAIN_ENV_EXAMPLE_FILE}" "${MAIN_ENV_FILE}"
        echo "Created: ${MAIN_ENV_FILE}"
        needs_review=true
    fi

    while read -r variable_name; do
        set_env_value "${MAIN_ENV_FILE}" "${variable_name}" "$(read_env_value "${MAIN_ENV_EXAMPLE_FILE}" "${variable_name}")"
        echo "Added to ${MAIN_ENV_FILE}, with the value of the example: ${variable_name}"
        needs_review=true
    done < <(list_missing_variables "${MAIN_ENV_EXAMPLE_FILE}" "${MAIN_ENV_FILE}")
}


# An installation older than the .env of the root has this address in env/proxy/.env only
sync_letsencrypt_email() {
    if [[ -z "$(read_main_value LETSENCRYPT_EMAIL)" && -f "${PROXY_ENV_FILE}" ]]; then
        set_env_value "${MAIN_ENV_FILE}" LETSENCRYPT_EMAIL "$(read_env_value "${PROXY_ENV_FILE}" LETSENCRYPT_EMAIL)"
    fi

    if [[ -z "$(read_main_value LETSENCRYPT_EMAIL)" ]]; then
        echo "To fill in by hand: LETSENCRYPT_EMAIL in ${MAIN_ENV_FILE}"
        needs_review=true
    fi
}


# Stops at once: a malformed value would be copied everywhere, down to the configuration of nginx
check_main_addresses() {
    local are_valid=true

    check_main_value APP_DOMAIN "${DOMAIN_PATTERN}" "a domain in lower case, such as app.example.com" || are_valid=false
    check_main_value API_DOMAIN "${DOMAIN_PATTERN}" "a domain in lower case, such as api.example.com" || are_valid=false
    check_main_value AUTH_URL "https://${DOMAIN_PATTERN}(:[0-9]+)?(/[A-Za-z0-9._~-]+)*" \
        "an address, such as https://auth.example.com, without a slash at the end" || are_valid=false

    if [[ "${are_valid}" == false ]]; then
        echo "Fix ${MAIN_ENV_FILE}, then run the command again."
        exit 1
    fi
}


check_main_value() {
    local variable_name="$1"
    local pattern="$2"
    local expected_format="$3"

    if [[ ! "$(read_main_value "${variable_name}")" =~ ^${pattern}$ ]]; then
        echo "To fix in ${MAIN_ENV_FILE}: ${variable_name} must be ${expected_format}"
        return 1
    fi
}


read_main_value() {
    local variable_name="$1"

    read_env_value "${MAIN_ENV_FILE}" "${variable_name}"
}


#############################
# The .env files of env/    #
#############################

# Downloaded before env/ is touched, so that nothing is half created when GitHub is down
download_env_examples() {
    local env_name

    for env_name in "${ENV_NAMES[@]}"; do
        curl --fail --silent --show-error --location \
            --output "${temporary_directory}/${env_name}.env.example" \
            "${GITHUB_FILES_URL}/econoris-${env_name}/${RELEASE_BRANCH}/.env.example"
    done
}


create_missing_env_files() {
    local env_name
    local env_file

    for env_name in "${ENV_NAMES[@]}"; do
        env_file="env/${env_name}/.env"
        if [[ -f "${env_file}" ]]; then
            continue
        fi

        mkdir -p "env/${env_name}"
        install -m 600 "${temporary_directory}/${env_name}.env.example" "${env_file}"

        echo "Created: ${env_file}"
        needs_review=true
    done
}


configure_proxy() {
    local variable_name

    for variable_name in APP_DOMAIN API_DOMAIN LETSENCRYPT_EMAIL; do
        update_env_value "${PROXY_ENV_FILE}" "${variable_name}" "$(read_main_value "${variable_name}")"
    done
}


configure_api() {
    update_env_value "${API_ENV_FILE}" AUTH_APP_URL "$(read_main_value AUTH_URL)"
    update_env_value "${API_ENV_FILE}" CORS_ALLOWED_ORIGINS "https://$(read_main_value APP_DOMAIN)"

    fill_empty_secret_path DB_URI_FILE "${API_DATABASE_URI_FILE}"
    fill_empty_secret_path VAPID_PRIVATE_KEY_FILE "${API_VAPID_PRIVATE_KEY_FILE}"
}


# Relative to env/api/, like every path of the docker-compose.yml of econoris-api. Another path, set by
# hand, is kept.
fill_empty_secret_path() {
    local variable_name="$1"
    local secret_file="$2"

    if [[ -z "$(read_env_value "${API_ENV_FILE}" "${variable_name}")" ]]; then
        update_env_value "${API_ENV_FILE}" "${variable_name}" "./secrets/$(basename "${secret_file}")"
    fi
}


configure_app() {
    update_env_value "${APP_ENV_FILE}" AUTH_URL "$(read_main_value AUTH_URL)"
    update_env_value "${APP_ENV_FILE}" DATA_URL "https://$(read_main_value API_DOMAIN)"

    # nginx serves this file to every visitor, from a user that must be able to read it
    chmod 644 "${APP_ENV_FILE}"
}


# Only written when it changes. The previous value is displayed, because it may have been set by hand:
# only use this function for public values.
update_env_value() {
    local env_file="$1"
    local variable_name="$2"
    local value="$3"
    local previous_value
    previous_value="$(read_env_value "${env_file}" "${variable_name}")"

    if has_env_variable "${env_file}" "${variable_name}" && [[ "${previous_value}" == "${value}" ]]; then
        return
    fi

    set_env_value "${env_file}" "${variable_name}" "${value}"
    echo "Updated in ${env_file}: ${variable_name}${previous_value:+ (it was ${previous_value})}"
}


# Run once the values above are written: what is still missing can only be set by hand
report_env_differences() {
    local env_name="$1"
    local env_file="env/${env_name}/.env"
    local example_file="${temporary_directory}/${env_name}.env.example"
    local variable_name
    local unknown_variables

    while read -r variable_name; do
        echo "Missing in ${env_file}: ${variable_name} (in the example: ${variable_name}=$(read_env_value "${example_file}" "${variable_name}"))"
        needs_review=true
    done < <(list_missing_variables "${example_file}" "${env_file}")

    # An outdated variable is harmless: the deployment goes on
    mapfile -t unknown_variables < <(list_missing_variables "${env_file}" "${example_file}")
    if (( ${#unknown_variables[@]} > 0 )); then
        echo "Not in the example, probably outdated in ${env_file}: ${unknown_variables[*]}"
    fi
}


#############################
# Private values            #
#############################

# Only for a new installation, whose env/database/.env does not exist yet: PostgreSQL applies this
# password when its volume is created. Later, a new one would not reach the database, and would hide
# that the right one is lost.
ensure_database_password() {
    if [[ -f "${DATABASE_PASSWORD_FILE}" || -f "${DATABASE_ENV_FILE}" ]]; then
        return
    fi

    write_secret_file "${DATABASE_PASSWORD_FILE}" "$(generate_database_password)"
    echo "Created: ${DATABASE_PASSWORD_FILE}"
}


# Generated once, then kept: econoris-api-role applies it in PostgreSQL on every deployment.
# Nothing to fill in by hand, so its creation does not stop the deployment.
ensure_api_database_password() {
    if [[ -f "${API_DATABASE_PASSWORD_FILE}" ]]; then
        return
    fi

    write_secret_file "${API_DATABASE_PASSWORD_FILE}" "$(generate_database_password)"
    echo "Created: ${API_DATABASE_PASSWORD_FILE}"
}


# Generated once, then never changed: the browsers subscribe to the notifications with the public key
# derived from it, and a new key would silently cut them all off. Nothing to fill in by hand.
ensure_api_vapid_private_key() {
    if [[ -f "${API_VAPID_PRIVATE_KEY_FILE}" ]]; then
        return
    fi

    write_secret_file "${API_VAPID_PRIVATE_KEY_FILE}" "$(generate_vapid_private_key)"
    echo "Created: ${API_VAPID_PRIVATE_KEY_FILE}"
}


#############################
# Files read by a container #
#############################

ensure_proxy_instance_routes() {
    if [[ -f "${PROXY_INSTANCE_ROUTES_FILE}" ]]; then
        return
    fi

    write_public_file "${PROXY_INSTANCE_ROUTES_FILE}" <<'YAML'
# Routes that only exist on this server, such as the redirection of a former address.
# The README of econoris-proxy gives an example. Nothing to write here otherwise.
YAML
    echo "Created: ${PROXY_INSTANCE_ROUTES_FILE}"
}


# The browsers only let the application call these addresses (Content-Security-Policy). Only the origin
# of AUTH_URL: with a path, only the requests to this exact path would be allowed.
write_app_api_sources() {
    local auth_origin
    auth_origin="$(read_main_value AUTH_URL | grep -oE '^https://[^/]+')"

    write_public_file "${APP_API_SOURCES_FILE}" <<NGINX
# Written by sync-env.sh on each run: the addresses are changed in the .env at the root
map "" \$api_sources {
    default "https://$(read_main_value API_DOMAIN) ${auth_origin}";
}
NGINX
}


# Writes its standard input. Readable by everyone: the containers read these files with their own user
write_public_file() {
    local file="$1"

    cat > "${file}"
    chmod 644 "${file}"
}


cd "${project_directory}"

sync_main_env_file
sync_letsencrypt_email
check_main_addresses

download_env_examples
ensure_database_password
create_missing_env_files

configure_proxy
configure_api
configure_app
for env_name in "${ENV_NAMES[@]}"; do
    report_env_differences "${env_name}"
done

ensure_api_database_password
ensure_api_vapid_private_key
ensure_proxy_instance_routes

write_migrations_env
write_api_database_uri
write_app_api_sources

# A deployment backs up the database: better to find out before anything is touched
if ! can_encrypt_backups; then
    echo "To fix: ${BACKUP_ENCRYPTION_REQUIREMENT}"
    needs_review=true
fi

if [[ "${needs_review}" == true ]]; then
    echo "Review ${MAIN_ENV_FILE} and env/, then run the command again."
    exit 1
fi
