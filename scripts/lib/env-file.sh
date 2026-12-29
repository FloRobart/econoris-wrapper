#!/usr/bin/env bash
# Helpers to edit the configuration of this server: the .env at the root, and env/. This file is
# sourced by the other scripts, which run from the root of this repository.

# The only file filled in by hand: sync-env.sh copies its values where each repository reads them
readonly MAIN_ENV_FILE=".env"
readonly MAIN_ENV_EXAMPLE_FILE=".env.example"

readonly PROXY_ENV_FILE="env/proxy/.env"
readonly DATABASE_ENV_FILE="env/database/.env"
readonly API_ENV_FILE="env/api/.env"
readonly APP_ENV_FILE="env/app/.env"

# Routes of this server only, mounted over the ones of econoris-proxy by docker-compose.override.yml
readonly PROXY_INSTANCE_ROUTES_FILE="env/proxy/instance-routes.yml"

readonly DATABASE_PASSWORD_FILE="env/database/secrets/db_password"
readonly MIGRATIONS_ENV_FILE="env/database/secrets/migrations.env"

# Created by econoris-api-role of econoris-database, which applies this password on every deployment
readonly API_DATABASE_ROLE="econoris_api"
readonly API_DATABASE_PASSWORD_FILE="env/database/secrets/api_db_password"

# Private values of the API, read by the docker-compose.yml of econoris-api
readonly API_DATABASE_URI_FILE="env/api/secrets/db_uri"
readonly API_VAPID_PRIVATE_KEY_FILE="env/api/secrets/vapid_private_key"
readonly API_PRIVATE_FILES=("${API_DATABASE_URI_FILE}" "${API_VAPID_PRIVATE_KEY_FILE}")

# Addresses that the web application may call, mounted in its nginx by docker-compose.override.yml
readonly APP_API_SOURCES_FILE="env/app/api-sources.conf"

readonly BACKUP_RECIPIENTS_FILE="env/backup-recipients.txt"
readonly BACKUP_ENCRYPTION_REQUIREMENT="backups need age to be installed and an age public key in ${BACKUP_RECIPIENTS_FILE}"


read_env_value() {
    local env_file="$1"
    local variable_name="$2"

    sed -n "s/^${variable_name}=//p" "${env_file}"
}


has_env_variable() {
    local env_file="$1"
    local variable_name="$2"

    grep -q "^${variable_name}=" "${env_file}"
}


# Replaces the line of the variable, or adds one at the end of the file. The other lines are kept.
set_env_value() {
    local env_file="$1"
    local variable_name="$2"
    local value="$3"
    local escaped_value

    if ! has_env_variable "${env_file}" "${variable_name}"; then
        end_with_line_break "${env_file}"
        printf '%s=%s\n' "${variable_name}" "${value}" >> "${env_file}"
        return
    fi

    escaped_value="$(escape_sed_replacement "${value}")"
    sed -i "s|^${variable_name}=.*|${variable_name}=${escaped_value}|" "${env_file}"
}


# Without it, a line added at the end would be glued to the last one
end_with_line_break() {
    local file="$1"

    if [[ -s "${file}" && -n "$(tail -c 1 "${file}")" ]]; then
        printf '\n' >> "${file}"
    fi
}


# The characters that sed reads in a replacement: its separator, "&" (the matched text) and "\"
escape_sed_replacement() {
    local value="$1"

    printf '%s' "${value}" | sed -e 's/[\\|&]/\\&/g'
}


# Prints the variables of the first file that the second one lacks, one per line
list_missing_variables() {
    local reference_file="$1"
    local compared_file="$2"
    local variable_name

    while read -r variable_name; do
        if ! has_env_variable "${compared_file}" "${variable_name}"; then
            printf '%s\n' "${variable_name}"
        fi
    done < <(sed -n 's/^\([A-Z_][A-Z0-9_]*\)=.*/\1/p' "${reference_file}")
}


# Letters and digits only: the password goes unescaped in a connection URL and in SQL statements
generate_database_password() {
    openssl rand -hex 32
}


# A P-256 private key in base64url without padding (32 bytes), the format of web-push.
# In the DER output of OpenSSL, the key comes right after a header of 7 bytes:
# 30 77 (sequence), 02 01 01 (version), 04 20 (the 32 bytes of the key follow).
generate_vapid_private_key() {
    openssl ecparam -name prime256v1 -genkey -noout -outform DER \
        | tail -c +8 \
        | head -c 32 \
        | base64 \
        | tr -d '=\n' \
        | tr '/+' '_-'
}


# Each container reads its secrets with its own unprivileged user, so the file must be readable
# by everyone. The directory is what protects it on the host: containers do not go through it.
write_secret_file() {
    local secret_file="$1"
    local secret_value="$2"

    install -d -m 700 "$(dirname "${secret_file}")"

    # Left as it is when nothing changes: deploy.sh recreates a service whose files are newer than it
    if [[ -f "${secret_file}" && "$(cat "${secret_file}")" == "${secret_value}" ]]; then
        return
    fi

    printf '%s\n' "${secret_value}" > "${secret_file}"
    chmod 644 "${secret_file}"
}


# A trial encryption, because age alone can tell whether a key is valid. It also refuses a
# private key pasted by mistake, which must never be on this server.
can_encrypt_backups() {
    age --encrypt --recipients-file "${BACKUP_RECIPIENTS_FILE}" < /dev/null > /dev/null 2>&1
}


# Only made of other values, and compared with them on each run, so it can never drift from them
write_migrations_env() {
    local database_user
    local database_name
    local database_password

    database_user="$(read_env_value "${DATABASE_ENV_FILE}" DB_USER)"
    database_name="$(read_env_value "${DATABASE_ENV_FILE}" DB_NAME)"
    database_password="$(cat "${DATABASE_PASSWORD_FILE}")"

    write_secret_file "${MIGRATIONS_ENV_FILE}" \
        "DATABASE_URL=postgres://${database_user}:${database_password}@econoris-database:5432/${database_name}?sslmode=disable"
}


# Same rule as above: the password of the role of the API stays in env/database/secrets/, where
# econoris-api-role reads it, and this address follows it.
# Its local variables avoid the names of the scripts, which hold readonly ones.
write_api_database_uri() {
    local database_name
    local database_role_password

    database_name="$(read_env_value "${DATABASE_ENV_FILE}" DB_NAME)"
    database_role_password="$(cat "${API_DATABASE_PASSWORD_FILE}")"

    write_secret_file "${API_DATABASE_URI_FILE}" \
        "postgresql://${API_DATABASE_ROLE}:${database_role_password}@econoris-database:5432/${database_name}"
}
