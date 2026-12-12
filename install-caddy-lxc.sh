#!/bin/sh

set -eu
umask 077

REPO_URL="https://github.com/jakubgt/homelab-vault-gen.git"
API_ROOT="https://api.github.com/repos/jakubgt/homelab-vault-gen"
RELEASE_VERSION="2.5.1"
PINNED_INSTALLER_PROTOCOL=2
WEB_ROOT="/srv/homelab-vault"
SITE_PARENT="${WEB_ROOT%/*}"
WEB_MARKER=".homelab-vault-managed"
DEPLOYMENT_FILE=".homelab-vault-deployment"
LOCK_FILE="/run/homelab-vault/install.lock"
CADDY_CONFIG="/etc/caddy/Caddyfile"
RECOVERY_DIR="/var/backups/homelab-vault"
CADDY_HOME="/var/lib/caddy"
CA_CERT="${CADDY_HOME}/.local/share/caddy/pki/authorities/local/root.crt"
PUBLIC_CA="${WEB_ROOT}/caddy-root.crt"
UPDATE_COMMAND="/usr/local/sbin/homelab-vault-update"
MANAGED_MARKER="# Managed by the Homelab Vault installer."

TEMP_DIR=""
CANDIDATE_CONFIG=""
CONFIG_BACKUP=""
CONFIG_MUTATION_BEGUN=0
DEPLOYMENT_HEALTHY=0
HAD_CONFIG=0
HAD_WEB_ROOT=0
PUBLISH_CA=1
CADDY_WAS_ACTIVE=0
CADDY_WAS_ENABLED=0
CADDY_PREINSTALLED=0
CADDY_PACKAGE_TOUCHED=0
SITE_STAGE=""
SITE_BACKUP=""
SITE_MUTATION_BEGUN=0
UPDATE_CANDIDATE=""
SOURCE_DIR=""

say() {
    printf '\n==> %s\n' "$1"
}

die() {
    printf '\nERROR: %s\n' "$1" >&2
    exit 1
}

safe_remove_tree() {
    target=$1
    case "$target" in
        */../*|*/..|*/./*)
            printf 'Refusing a non-canonical cleanup path: %s\n' "$target" >&2
            return 1
            ;;
    esac
    case "$target" in
        "$SITE_PARENT"/.homelab-vault.new.*|\
        "$SITE_PARENT"/.homelab-vault.failed.*|\
        "$SITE_PARENT"/.homelab-vault.previous.*)
            rm -rf -- "$target"
            ;;
        *)
            printf 'Refusing to remove unexpected path: %s\n' "$target" >&2
            return 1
            ;;
    esac
}

restore_previous_site() {
    set +e
    site_restore_failed=0
    failed_site=""
    moved_failed_site=0
    printf '\nInstallation failed after changing the site; restoring the previous files.\n' >&2

    if [ "$HAD_WEB_ROOT" -eq 1 ] && [ -d "$SITE_BACKUP" ]; then
        if [ -e "$WEB_ROOT" ] || [ -L "$WEB_ROOT" ]; then
            failed_site="${SITE_PARENT}/.homelab-vault.failed.$$"
            if [ -e "$failed_site" ] || [ -L "$failed_site" ]; then
                site_restore_failed=1
            elif ! mv -- "$WEB_ROOT" "$failed_site"; then
                site_restore_failed=1
            else
                moved_failed_site=1
            fi
        fi

        if [ "$site_restore_failed" -eq 0 ] && ! mv -- "$SITE_BACKUP" "$WEB_ROOT"; then
            site_restore_failed=1
        fi
    elif [ "$HAD_WEB_ROOT" -eq 1 ]; then
        [ -d "$WEB_ROOT" ] || site_restore_failed=1
    elif [ -d "$WEB_ROOT" ] && [ -f "${WEB_ROOT}/${WEB_MARKER}" ]; then
        failed_site="${SITE_PARENT}/.homelab-vault.failed.$$"
        if [ -e "$failed_site" ] || [ -L "$failed_site" ] || ! mv -- "$WEB_ROOT" "$failed_site"; then
            site_restore_failed=1
        else
            moved_failed_site=1
        fi
    fi

    if [ "$moved_failed_site" -eq 1 ] && [ -d "$failed_site" ]; then
        safe_remove_tree "$failed_site" || site_restore_failed=1
    fi

    if [ "$site_restore_failed" -ne 0 ]; then
        printf 'WARNING: Automatic site rollback failed. Recovery files were kept under %s.\n' "$SITE_PARENT" >&2
    fi

    return "$site_restore_failed"
}

restore_previous_caddy() {
    set +e
    caddy_restore_failed=0
    # A package upgrade may have started before a local edit was detected.
    # Leave that edit intact if we never swapped in the Vault configuration.
    if [ "$HAD_CONFIG" -eq 1 ] && [ "$CONFIG_MUTATION_BEGUN" -eq 0 ] && ! config_matches_snapshot; then
        printf 'Caddy configuration changed during installation. Preserving the current file.\n' >&2
        return 1
    fi
    printf '\nRestoring the previous Caddy configuration and service state.\n' >&2

    if [ "$HAD_CONFIG" -eq 1 ] && [ -f "$CONFIG_BACKUP" ]; then
        rollback_config="${CADDY_CONFIG}.rollback.$$"
        if ! install -o root -g root -m 0644 "$CONFIG_BACKUP" "$rollback_config" \
            || ! mv -f -- "$rollback_config" "$CADDY_CONFIG"; then
            caddy_restore_failed=1
        fi
    elif [ "$HAD_CONFIG" -eq 1 ]; then
        caddy_restore_failed=1
    else
        rm -f -- "$CADDY_CONFIG" || caddy_restore_failed=1
    fi

    if systemctl cat caddy >/dev/null 2>&1; then
        if [ "$CADDY_WAS_ACTIVE" -eq 1 ]; then
            systemctl restart caddy >/dev/null 2>&1 || caddy_restore_failed=1
        else
            systemctl stop caddy >/dev/null 2>&1 || caddy_restore_failed=1
        fi

        if [ "$CADDY_WAS_ENABLED" -eq 1 ]; then
            systemctl enable caddy >/dev/null 2>&1 || caddy_restore_failed=1
        else
            systemctl disable caddy >/dev/null 2>&1 || caddy_restore_failed=1
        fi
    fi

    if [ "$caddy_restore_failed" -ne 0 ]; then
        printf 'WARNING: Automatic Caddy rollback failed. Inspect %s and the caddy service manually.\n' \
            "$CADDY_CONFIG" >&2
    fi

    return "$caddy_restore_failed"
}

cleanup() {
    status=$?
    trap - EXIT HUP INT TERM
    set +e
    rollback_failed=0

    if [ "$status" -ne 0 ] && [ "$DEPLOYMENT_HEALTHY" -eq 0 ]; then
        if [ "$SITE_MUTATION_BEGUN" -eq 1 ]; then
            restore_previous_site || rollback_failed=1
        fi
        if [ "$CONFIG_MUTATION_BEGUN" -eq 1 ] || [ "$CADDY_PACKAGE_TOUCHED" -eq 1 ]; then
            restore_previous_caddy || rollback_failed=1
        fi
    fi

    if [ -n "$CANDIDATE_CONFIG" ] && [ -f "$CANDIDATE_CONFIG" ]; then
        rm -f -- "$CANDIDATE_CONFIG"
    fi

    if [ -n "$UPDATE_CANDIDATE" ] && [ -f "$UPDATE_CANDIDATE" ]; then
        rm -f -- "$UPDATE_CANDIDATE"
    fi

    if [ -n "$SITE_STAGE" ] && [ -d "$SITE_STAGE" ]; then
        safe_remove_tree "$SITE_STAGE" || rollback_failed=1
    fi

    if [ "$status" -eq 0 ] && [ -n "$SITE_BACKUP" ] && [ -d "$SITE_BACKUP" ]; then
        safe_remove_tree "$SITE_BACKUP" || rollback_failed=1
    fi

    if [ "$rollback_failed" -eq 0 ] && [ -n "$TEMP_DIR" ] && [ -d "$TEMP_DIR" ]; then
        case "$TEMP_DIR" in
            /tmp/homelab-vault-install.*) rm -rf -- "$TEMP_DIR" ;;
        esac
    fi

    if [ "$rollback_failed" -ne 0 ]; then
        printf 'Rollback needs manual attention. Temporary recovery data remains at: %s\n' \
            "$TEMP_DIR" >&2
        [ "$status" -ne 0 ] || status=1
    fi

    exit "$status"
}

github_metadata() {
    curl --proto '=https' --tlsv1.2 --fail --silent --show-error \
        --connect-timeout 15 --max-time 60 --max-filesize 1048576 \
        -H 'Accept: application/vnd.github+json' \
        -H 'X-GitHub-Api-Version: 2026-03-10' "${API_ROOT}/$1"
}

# Python parses untrusted API JSON; no API value is evaluated as shell code.
validate_metadata() {
    command -v python3 >/dev/null 2>&1 || die "Install python3 before using this updater."
    python3 -I -c '
import json, re, sys
try:
    obj = json.load(sys.stdin)
    if not isinstance(obj, dict):
        raise ValueError("API response must be an object")
    if sys.argv[1] == "main":
        commit = obj.get("commit")
        if obj.get("name") != "main" or obj.get("protected") is not True:
            raise ValueError("main must be protected")
        if not isinstance(commit, dict) or not isinstance(commit.get("sha"), str) or not re.fullmatch(r"[0-9a-f]{40}", commit["sha"]):
            raise ValueError("main has no valid commit SHA")
        print(commit["sha"])
    else:
        tag = obj.get("tag_name")
        if not isinstance(tag, str) or not re.fullmatch(r"v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)", tag):
            raise ValueError("release tag must be stable vX.Y.Z")
        if sys.argv[2] != "latest" and tag != sys.argv[2]:
            raise ValueError("release tag differs from requested tag")
        if obj.get("draft") is not False or obj.get("prerelease") is not False:
            raise ValueError("release must be published and stable")
        if not isinstance(obj.get("published_at"), str) or not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z", obj["published_at"]):
            raise ValueError("release has no publication timestamp")
        if obj.get("immutable") is not True:
            raise ValueError("release must be immutable; use an explicitly reviewed full SHA for rollback")
        print(tag)
except (ValueError, TypeError, KeyError) as error:
    print("Invalid GitHub metadata: " + str(error), file=sys.stderr)
    sys.exit(1)
' "$@"
}

# Release names are accepted only through published immutable release metadata.
# An explicit SHA is a deliberate rollback request; fetch_revision still checks
# protected main history before it checks out or executes any repository files.
resolve_revision() {
    requested_ref=$1
    case "$requested_ref" in
        ''|*[!a-z0-9.]*) die "Invalid revision. Use latest, vX.Y.Z, or a full lowercase commit SHA." ;;
    esac
    if [ "${#requested_ref}" -eq 40 ] && printf '%s\n' "$requested_ref" | grep -Eq '^[0-9a-f]{40}$'; then
        RESOLVED_COMMIT=$requested_ref
    else
        if [ "$requested_ref" = latest ]; then
            release_endpoint=releases/latest
        elif printf '%s\n' "$requested_ref" | grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'; then
            release_endpoint="releases/tags/${requested_ref}"
        else
            die "Use an immutable stable release (v2.2.1), a reviewed full lowercase commit SHA, or latest."
        fi
        release_metadata="$(github_metadata "$release_endpoint")" \
            || die "Cannot retrieve release metadata; no update will run. Check connectivity/API rate limits and retry."
        requested_ref="$(printf '%s' "$release_metadata" | validate_metadata release "$requested_ref")" \
            || die "Release trust validation failed; no update will run."
        remote_refs="$(git ls-remote --exit-code "$REPO_URL" \
            "refs/tags/${requested_ref}" "refs/tags/${requested_ref}^{}")" \
            || die "Cannot resolve the published release tag ${requested_ref}."
        RESOLVED_COMMIT="$(printf '%s\n' "$remote_refs" \
            | awk '/\^\{\}$/ { peeled=$1 } !/\^\{\}$/ { direct=$1 } END { print peeled ? peeled : direct }')"
    fi
    if [ "${#RESOLVED_COMMIT}" -ne 40 ] || ! printf '%s\n' "$RESOLVED_COMMIT" | grep -Eq '^[0-9a-f]{40}$'; then
        die "GitHub returned an invalid commit SHA."
    fi
    RESOLVED_REF=$requested_ref
}

fetch_revision() {
    checkout_dir=$1
    checkout_commit=$2
    if [ "${#checkout_commit}" -ne 40 ] || ! printf '%s\n' "$checkout_commit" | grep -Eq '^[0-9a-f]{40}$'; then
        die "Refusing an invalid candidate commit SHA."
    fi
    main_metadata="$(github_metadata branches/main)" \
        || die "Cannot retrieve protected main metadata; no checkout will run. Check connectivity/API rate limits and retry."
    trusted_tip="$(printf '%s' "$main_metadata" | validate_metadata main)" \
        || die "Protected main validation failed; no checkout will run."
    git -c init.defaultBranch=main init --quiet "$checkout_dir" \
        || die "Cannot initialize the verification checkout."
    git -C "$checkout_dir" remote add origin "$REPO_URL" \
        || die "Cannot configure the verification remote."
    # No shallow fetch: ancestry checks need main's complete first-parent history.
    git -C "$checkout_dir" fetch --quiet --no-tags origin \
        '+refs/heads/main:refs/remotes/origin/main' \
        || die "Cannot fetch protected main history; no checkout will run."
    [ "$(git -C "$checkout_dir" rev-parse refs/remotes/origin/main)" = "$trusted_tip" ] \
        || die "main changed during verification. Retry the update."
    git -C "$checkout_dir" rev-list --first-parent refs/remotes/origin/main \
        >"${checkout_dir}/.git/reviewed-main-commits" \
        || die "Cannot inspect protected main history."
    grep -Fxq "$checkout_commit" "${checkout_dir}/.git/reviewed-main-commits" \
        || die "Commit ${checkout_commit} is not on protected main's first-parent history."
    git -C "$checkout_dir" checkout --quiet --detach "$checkout_commit" \
        || die "Cannot check out the verified commit."
    [ "$(git -C "$checkout_dir" rev-parse HEAD)" = "$checkout_commit" ] \
        || die "Downloaded checkout does not match the selected commit."
}

read_deployment_value() {
    [ -r "${WEB_ROOT}/${DEPLOYMENT_FILE}" ] || return 0
    sed -n "s/^${1}=//p" "${WEB_ROOT}/${DEPLOYMENT_FILE}"
}

# Only the installed IPv4 address varies in each historical rendering. Put
# the template placeholder back and compare every other byte, including any
# management marker. A marker by itself cannot authorize replacing a site.
known_vault_config() {
    previous_ip="$(awk '
        /^https:\/\/[0-9.]+ \{$/ {
            ip = substr($1, 9)
            if (++seen != 1 || split(ip, parts, "[.]") != 4) exit 1
            for (i = 1; i <= 4; i++)
                if (parts[i] !~ /^(0|[1-9][0-9]?[0-9]?)$/ || parts[i] > 255) exit 1
            print ip
        }
        END { if (seen != 1) exit 1 }
    ' "$1")" || return 1
    metadata="${WEB_ROOT}/${DEPLOYMENT_FILE}"
    [ ! -L "$metadata" ] || return 1
    if [ -e "$metadata" ]; then
        [ -f "$metadata" ] || return 1
        [ "$(read_deployment_value IP)" = "$previous_ip" ] || return 1
    fi

    normalized="${TEMP_DIR}/Caddyfile.normalized"
    sed -E 's|^https://[0-9.]+ \{$|https://<LXC_IPV4> {|' "$1" >"$normalized" || return 1
    config_digest="$(sha256sum "$normalized")" || return 1
    # SHA-256 of the template minus the guard line, with the installer marker
    # prepended except for the original manual setup. Test new templates too.
    case "${config_digest%% *}" in
        a22ac4e9a40c0663733e08b9cca0e97c24f4e78cd41339989827de6fd24d35df) return 0 ;; # cbb1f86
        acad70f3576afc1e0cae2fbc6d94e367c26fa9f1bfef2ee47c6bed4b9f8e7177) return 0 ;; # v2.1
        9036b1aa0c3921b5ac3ff983e46d32dd66091fd2f851e9460bde7d2b0b63d6c0) return 0 ;; # v2.2
        ff6069344ce4755236b3561e36d3b2895ea939087e6f9c414d9a045a77eb10ff) return 0 ;; # v2.3–v2.5
        *) return 1 ;;
    esac
}

inspect_caddy_config() {
    if [ -L "$CADDY_CONFIG" ]; then
        die "${CADDY_CONFIG} is a symbolic link. Refusing to replace it."
    elif [ -f "$CADDY_CONFIG" ]; then
        HAD_CONFIG=1
        CONFIG_BACKUP="${TEMP_DIR}/Caddyfile.previous"
        cp -- "$CADDY_CONFIG" "$CONFIG_BACKUP"
        known_vault_config "$CONFIG_BACKUP" \
            || die "${CADDY_CONFIG} is edited, shared or unfamiliar. Preserve your settings and use a dedicated Vault installation or update your site manually."
    elif [ -e "$CADDY_CONFIG" ]; then
        die "${CADDY_CONFIG} is not a regular file. Refusing to replace it."
    elif [ "$CADDY_WAS_ACTIVE" -eq 1 ]; then
        die "An active Caddy service has no ${CADDY_CONFIG}; refusing to replace an unknown deployment."
    fi
}

config_matches_snapshot() {
    [ ! -L "$CADDY_CONFIG" ] && [ -f "$CADDY_CONFIG" ] && cmp -s "$CONFIG_BACKUP" "$CADDY_CONFIG"
}

require_unchanged_config() {
    if [ "$HAD_CONFIG" -eq 1 ]; then
        config_matches_snapshot || die "${CADDY_CONFIG} changed during installation. Review the change before retrying."
    elif [ "$CADDY_PACKAGE_TOUCHED" -eq 0 ] && { [ -e "$CADDY_CONFIG" ] || [ -L "$CADDY_CONFIG" ]; }; then
        die "${CADDY_CONFIG} appeared during installation. Review it before retrying."
    fi
}

save_config_recovery() {
    [ "$HAD_CONFIG" -eq 1 ] || return 0
    [ ! -L "$RECOVERY_DIR" ] || die "Refusing a symbolic link at ${RECOVERY_DIR}."
    install -d -o root -g root -m 0700 "$RECOVERY_DIR"
    recovery_tmp="$(mktemp "${RECOVERY_DIR}/Caddyfile.XXXXXX")"
    install -o root -g root -m 0600 "$CONFIG_BACKUP" "$recovery_tmp"
    mv -fT -- "$recovery_tmp" "${RECOVERY_DIR}/Caddyfile.previous"
    say "Previous Caddy configuration saved to ${RECOVERY_DIR}/Caddyfile.previous"
}

show_status() {
    deployed_commit="$(read_deployment_value COMMIT)"
    if [ -z "$deployed_commit" ]; then
        printf 'No versioned deployment metadata found. Run this command as root; legacy installs need one update.\n'
        return 0
    fi
    printf 'Version: %s\nCommit:  %s\nSite:    https://%s\nCaddy:   ' \
        "$(read_deployment_value VERSION)" "$deployed_commit" "$(read_deployment_value IP)"
    systemctl is-active caddy || true
}

check_update() (
    resolve_revision latest
    check_dir="$(mktemp -d /tmp/homelab-vault-check.XXXXXX)" \
        || die "Cannot create a temporary update-check directory."
    trap 'rm -rf -- "$check_dir"' EXIT
    trap 'exit 130' HUP INT TERM
    fetch_revision "${check_dir}/source" "$RESOLVED_COMMIT"
    deployed_commit="$(read_deployment_value COMMIT)"
    printf 'Latest immutable release on protected main: %s\nCommit: %s\n' "$RESOLVED_REF" "$RESOLVED_COMMIT"
    if [ "$deployed_commit" = "$RESOLVED_COMMIT" ]; then
        printf 'The deployed site is current.\n'
    elif [ -z "$deployed_commit" ]; then
        printf 'Installed version is unknown. Run as root or update a legacy installation.\n'
    else
        printf 'The latest immutable release differs from the deployed commit. To install it, run:\n  homelab-vault-update %s\n' "$RESOLVED_REF"
    fi
)

bootstrap_update() (
    [ "$(id -u)" -eq 0 ] || die "Run updates as root inside the Debian LXC."
    resolve_revision "$1"
    bootstrap_dir="$(mktemp -d /tmp/homelab-vault-update.XXXXXX)" \
        || die "Cannot create a temporary update directory."
    trap 'rm -rf -- "$bootstrap_dir"' EXIT
    trap 'exit 130' HUP INT TERM
    fetch_revision "${bootstrap_dir}/source" "$RESOLVED_COMMIT"
    grep -Fxq "PINNED_INSTALLER_PROTOCOL=${PINNED_INSTALLER_PROTOCOL}" \
        "${bootstrap_dir}/source/install-caddy-lxc.sh" \
        || die "That revision predates the protected-main updater or uses an unsupported installer protocol. Versions before 2.2.1 cannot be executed by this updater."
    printf 'Installing %s (%s).\n' "$RESOLVED_REF" "$RESOLVED_COMMIT"
    VAULT_REF="$RESOLVED_COMMIT" /bin/sh "${bootstrap_dir}/source/install-caddy-lxc.sh" install
)

activate_site() {
    if [ -d "$WEB_ROOT" ]; then
        SITE_BACKUP="${SITE_PARENT}/.homelab-vault.previous.$$"
        if [ -e "$SITE_BACKUP" ] || [ -L "$SITE_BACKUP" ]; then
            die "Temporary backup path already exists: ${SITE_BACKUP}"
        fi
    fi
    SITE_MUTATION_BEGUN=1
    [ -z "$SITE_BACKUP" ] || mv -- "$WEB_ROOT" "$SITE_BACKUP"
    mv -- "$SITE_STAGE" "$WEB_ROOT"
    SITE_STAGE=""
}

publish_ca_if_enabled() {
    # New installs offer the public certificate for initial client setup.
    # An upgrade must respect a download removed from an existing Vault site.
    if [ -n "$SITE_BACKUP" ] && [ -f "${SITE_BACKUP}/index.html" ] && \
        { [ ! -f "${SITE_BACKUP}/caddy-root.crt" ] || [ -L "${SITE_BACKUP}/caddy-root.crt" ]; }; then
        PUBLISH_CA=0
        digest_line="$(sha256sum "$CA_CERT")"
    else
        install -o root -g caddy -m 0640 "$CA_CERT" "$PUBLIC_CA"
        digest_line="$(sha256sum "$PUBLIC_CA")"
    fi
    certificate_digest="${digest_line%% *}"
}

acquire_install_lock() {
    command -v flock >/dev/null 2>&1 || die "Install Debian's util-linux package (flock is required)."
    lock_directory=${LOCK_FILE%/*}
    if [ -L "$lock_directory" ] || [ -L "$LOCK_FILE" ]; then
        die "Refusing a symbolic link in the installer lock path."
    fi
    # /run is root-owned. Keep the lock outside world-writable /run/lock so an
    # unprivileged user cannot pre-create a lockfile or redirect a root write.
    install -d -m 0700 "$lock_directory"
    exec 9>"$LOCK_FILE"
    flock -n 9 || die "Another Homelab Vault installation or update is running."
}

# BEGIN INSTALLER MAIN (the shell harness loads only the functions above).
case "${0##*/}" in
    homelab-vault-update) action=${1:-update} ;;
    *) action=${1:-install} ;;
esac
case "$action" in
    help|--help|-h)
        printf '%s\n' \
            'Install:     install-caddy-lxc.sh (defaults to its embedded release tag)' \
            'Update:      homelab-vault-update [update] [latest|vX.Y.Z|full-commit-SHA]' \
            'Inspect:     homelab-vault-update status' \
            'Check release: homelab-vault-update check-update' \
            'Release names require published stable immutable GitHub releases.' \
            'Every revision must be on protected main first-parent history; updater execution requires protocol 2.' \
            'Override the initial installer ref with VAULT_REF; its bytes must match that reviewed revision.'
        exit 0
        ;;
    status) [ "$#" -le 1 ] || die "Usage: homelab-vault-update status"; show_status; exit 0 ;;
    check-update) [ "$#" -le 1 ] || die "Usage: homelab-vault-update check-update"; check_update; exit 0 ;;
    update)
        [ "$#" -eq 0 ] || shift
        [ "$#" -le 1 ] || die "Usage: homelab-vault-update [update] [tag|commit]"
        bootstrap_update "${1:-latest}"
        exit 0
        ;;
    install) [ "$#" -le 1 ] || die "Usage: install-caddy-lxc.sh [install]" ;;
    *)
        [ "$#" -eq 1 ] || die "Usage: homelab-vault-update [status|check-update|update|tag|commit]"
        bootstrap_update "$action"
        exit 0
        ;;
esac

trap cleanup EXIT
trap 'exit 130' HUP INT TERM

[ "$(id -u)" -eq 0 ] || die "Run this installer as root inside the Debian LXC."
[ -r /etc/os-release ] || die "Cannot identify this operating system."

# shellcheck disable=SC1091
. /etc/os-release
[ "${ID:-}" = "debian" ] || die "This installer supports Debian LXC containers only."
[ -d /run/systemd/system ] || die "This container is not running systemd."

# The descriptor remains open until cleanup exits, including failure rollback.
acquire_install_lock

TEMP_DIR="$(mktemp -d /tmp/homelab-vault-install.XXXXXX)"

if dpkg-query -W -f='${Status}\n' caddy 2>/dev/null | grep -Fq 'install ok installed'; then
    CADDY_PREINSTALLED=1
fi

if systemctl is-active --quiet caddy 2>/dev/null; then
    CADDY_WAS_ACTIVE=1
fi

if systemctl is-enabled --quiet caddy 2>/dev/null; then
    CADDY_WAS_ENABLED=1
fi

if [ -L "$WEB_ROOT" ]; then
    die "${WEB_ROOT} is a symbolic link. Move it aside before continuing."
elif [ -d "$WEB_ROOT" ]; then
    HAD_WEB_ROOT=1
    if [ -f "${WEB_ROOT}/${WEB_MARKER}" ] \
        && [ ! -L "${WEB_ROOT}/${WEB_MARKER}" ] \
        && grep -Fxq 'Managed by Homelab Vault.' "${WEB_ROOT}/${WEB_MARKER}"; then
        :
    elif [ -z "$(find "$WEB_ROOT" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
        :
    elif grep -Fq '<title>Homelab Vault Generator</title>' "${WEB_ROOT}/index.html" 2>/dev/null \
        && [ -f "${WEB_ROOT}/styles.css" ] \
        && [ -f "${WEB_ROOT}/core.js" ] \
        && [ -f "${WEB_ROOT}/app.js" ] \
        && [ -f "${WEB_ROOT}/words.js" ] \
        && [ -f "${WEB_ROOT}/qrcode.min.js" ]; then
        say "Recognized an older Homelab Vault deployment; it will be migrated safely"
    else
        die "${WEB_ROOT} is not an installer-managed Homelab Vault site. Move it aside before continuing."
    fi
elif [ -e "$WEB_ROOT" ]; then
    die "${WEB_ROOT} is not a directory. Move it aside before continuing."
fi

inspect_caddy_config

say "Installing the required Debian packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y \
    apt-transport-https \
    ca-certificates \
    curl \
    debian-archive-keyring \
    debian-keyring \
    git \
    gnupg \
    iproute2 \
    python3

say "Fetching one verified Homelab Vault revision"
resolve_revision "${VAULT_REF:-v${RELEASE_VERSION}}"
DEPLOY_COMMIT=$RESOLVED_COMMIT
SOURCE_DIR="${TEMP_DIR}/source"
fetch_revision "$SOURCE_DIR" "$DEPLOY_COMMIT"
cmp -s "$0" "${SOURCE_DIR}/install-caddy-lxc.sh" \
    || die "This installer differs from commit ${DEPLOY_COMMIT}. Download the installer from that exact commit, or use homelab-vault-update."

for required_file in \
    deploy/Caddyfile \
    public/index.html \
    public/styles.css \
    public/core.js \
    public/app.js \
    public/words.js \
    public/qrcode.min.js \
    public/version.js \
    public/manifest.webmanifest \
    public/LICENSE \
    public/THIRD_PARTY_NOTICES.md \
    public/assets/vault-icon.png \
    public/assets/icon-192.png \
    public/assets/icon-512.png \
    install-caddy-lxc.sh
do
    if [ ! -f "${SOURCE_DIR}/${required_file}" ] || [ -L "${SOURCE_DIR}/${required_file}" ]; then
        die "The selected revision is missing a regular ${required_file}."
    fi
done

say "Choose this LXC's stable IPv4 address"
ip -4 -brief address show scope global

while :; do
    printf "Enter this LXC's reserved IPv4 address (without /24): "
    if ! IFS= read -r VAULT_IP </dev/tty; then
        die "No address was entered."
    fi

    if ip -4 -o address show scope global | awk -v ip="$VAULT_IP" '
        {
            split($4, address, "/")
            if (address[1] == ip) found = 1
        }
        END { exit !found }
    '; then
        break
    fi

    printf 'That address is not assigned to this LXC. Check its network settings and try again.\n' >&2
done

say "Installing Caddy from its official Debian repository"
curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
    --output "${TEMP_DIR}/caddy-key.asc" \
    'https://dl.cloudsmith.io/public/caddy/stable/gpg.key'
gpg --batch --yes --dearmor \
    --output "${TEMP_DIR}/caddy-key.gpg" \
    "${TEMP_DIR}/caddy-key.asc"
curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
    --output "${TEMP_DIR}/caddy-stable.list" \
    'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt'
grep -Eq '^[[:space:]]*deb ' "${TEMP_DIR}/caddy-stable.list" \
    || die "The downloaded Caddy repository definition is invalid."
install -o root -g root -m 0644 \
    "${TEMP_DIR}/caddy-key.gpg" \
    /usr/share/keyrings/caddy-stable-archive-keyring.gpg
install -o root -g root -m 0644 \
    "${TEMP_DIR}/caddy-stable.list" \
    /etc/apt/sources.list.d/caddy-stable.list
apt-get update
require_unchanged_config
save_config_recovery
CADDY_PACKAGE_TOUCHED=1
apt-get install -y caddy

# The package starts its example site automatically. Keep a new installation
# offline until the IP-specific Homelab Vault configuration has been validated.
if [ "$CADDY_PREINSTALLED" -eq 0 ]; then
    systemctl disable --now caddy >/dev/null
fi

install -d -o root -g root -m 0755 /usr/local/sbin
UPDATE_CANDIDATE="$(mktemp "${UPDATE_COMMAND}.new.XXXXXX")"
install -o root -g root -m 0755 "${SOURCE_DIR}/install-caddy-lxc.sh" "$UPDATE_CANDIDATE"
/bin/sh -n "$UPDATE_CANDIDATE"

say "Staging the static site"
install -d -o root -g root -m 0755 /srv
SITE_STAGE="$(mktemp -d /srv/.homelab-vault.new.XXXXXX)"
chown root:caddy "$SITE_STAGE"
chmod 0750 "$SITE_STAGE"
install -o root -g caddy -m 0640 \
    "${SOURCE_DIR}/public/index.html" \
    "${SOURCE_DIR}/public/styles.css" \
    "${SOURCE_DIR}/public/core.js" \
    "${SOURCE_DIR}/public/app.js" \
    "${SOURCE_DIR}/public/words.js" \
    "${SOURCE_DIR}/public/qrcode.min.js" \
    "${SOURCE_DIR}/public/LICENSE" \
    "${SOURCE_DIR}/public/THIRD_PARTY_NOTICES.md" \
    "${SOURCE_DIR}/public/manifest.webmanifest" \
    "$SITE_STAGE/"
install -o root -g caddy -m 0640 /dev/null "${SITE_STAGE}/version.js"
printf "globalThis.VAULT_BUILD = Object.freeze({ version: '%s', commit: '%s' });\n" \
    "$RELEASE_VERSION" "$DEPLOY_COMMIT" >"${SITE_STAGE}/version.js"
install -d -o root -g caddy -m 0750 "${SITE_STAGE}/assets"
install -o root -g caddy -m 0640 \
    "${SOURCE_DIR}/public/assets/vault-icon.png" \
    "${SOURCE_DIR}/public/assets/icon-192.png" \
    "${SOURCE_DIR}/public/assets/icon-512.png" \
    "${SITE_STAGE}/assets/"
install -o root -g root -m 0600 /dev/null "${SITE_STAGE}/${WEB_MARKER}"
printf '%s\n' 'Managed by Homelab Vault.' >"${SITE_STAGE}/${WEB_MARKER}"
install -o root -g root -m 0600 /dev/null "${SITE_STAGE}/${DEPLOYMENT_FILE}"
printf 'VERSION=%s\nCOMMIT=%s\nIP=%s\n' "$RELEASE_VERSION" "$DEPLOY_COMMIT" "$VAULT_IP" \
    >"${SITE_STAGE}/${DEPLOYMENT_FILE}"

template="${SOURCE_DIR}/deploy/Caddyfile"
placeholder_count="$(grep -Fc 'https://<LXC_IPV4> {' "$template" || true)"
guard_count="$(grep -Ec '^[[:space:]]*ip_address_must_be_configured[[:space:]]*$' "$template" || true)"
[ "$placeholder_count" -eq 1 ] || die "The Caddy template must contain exactly one IP placeholder."
[ "$guard_count" -eq 1 ] || die "The Caddy template setup guard is missing."

say "Validating the IP-specific Caddy configuration"
install -d -o root -g root -m 0755 /etc/caddy
install -d -o caddy -g caddy -m 0750 "$CADDY_HOME"
CANDIDATE_CONFIG="$(mktemp /etc/caddy/Caddyfile.homelab-vault.XXXXXX)"
{
    printf '%s\n' "$MANAGED_MARKER"
    sed \
        -e "s|^https://<LXC_IPV4> {|https://${VAULT_IP} {|" \
        -e '/^[[:space:]]*ip_address_must_be_configured[[:space:]]*$/d' \
        "$template"
} >"$CANDIDATE_CONFIG"
chown root:root "$CANDIDATE_CONFIG"
chmod 0644 "$CANDIDATE_CONFIG"

if grep -Eq '^https://<LXC_IPV4>[[:space:]]*\{|^[[:space:]]*ip_address_must_be_configured[[:space:]]*$' "$CANDIDATE_CONFIG"; then
    die "The Caddy IP setup guard remains in the rendered configuration."
fi

rendered_count="$(grep -Fxc "https://${VAULT_IP} {" "$CANDIDATE_CONFIG" || true)"
[ "$rendered_count" -eq 1 ] || die "The Caddy IP placeholder was not replaced exactly once."

runuser -u caddy -- env HOME="$CADDY_HOME" \
    /usr/bin/caddy validate --config "$CANDIDATE_CONFIG" --adapter caddyfile

say "Activating the staged site"
require_unchanged_config
activate_site

CONFIG_MUTATION_BEGUN=1
mv -f -- "$CANDIDATE_CONFIG" "$CADDY_CONFIG"
CANDIDATE_CONFIG=""

say "Starting Homelab Vault"
systemctl enable caddy >/dev/null
if systemctl is-active --quiet caddy; then
    systemctl reload caddy
else
    systemctl start caddy
fi

healthy=0
attempt=0
while [ "$attempt" -lt 15 ]; do
    if [ -s "$CA_CERT" ] && curl --noproxy '*' --fail --silent --show-error --max-time 5 \
        --cacert "$CA_CERT" --head "https://${VAULT_IP}/" >/dev/null; then
        healthy=1
        break
    fi
    attempt=$((attempt + 1))
    sleep 1
done

if [ "$healthy" -ne 1 ]; then
    journalctl -u caddy -n 40 --no-pager >&2 || true
    die "Caddy did not pass its local HTTPS health check."
fi

publish_ca_if_enabled
mv -f -- "$UPDATE_CANDIDATE" "$UPDATE_COMMAND"
UPDATE_CANDIDATE=""
DEPLOYMENT_HEALTHY=1

if [ -n "$SITE_BACKUP" ] && [ -d "$SITE_BACKUP" ]; then
    say "Removing the previous managed site after the successful health check"
    if safe_remove_tree "$SITE_BACKUP"; then
        SITE_BACKUP=""
    else
        printf 'WARNING: The previous managed site remains at %s\n' "$SITE_BACKUP" >&2
    fi
fi

printf '\nHomelab Vault is ready.\n'
printf 'Version:     %s\nCommit:      %s\n' "$RELEASE_VERSION" "$DEPLOY_COMMIT"
printf 'Site:        https://%s\n' "$VAULT_IP"
if [ "$PUBLISH_CA" -eq 1 ]; then
    printf 'CA download: https://%s/caddy-root.crt\n' "$VAULT_IP"
else
    printf 'CA download remains disabled. Public CA file on this LXC: %s\n' "$CA_CERT"
fi
printf 'CA file SHA-256: %s\n' "$certificate_digest"
printf 'Update later: homelab-vault-update\n'
printf 'View status:  homelab-vault-update status\n'
printf 'Check release: homelab-vault-update check-update\n'
printf '\nTrust caddy-root.crt on every client before using the generator.\n'
printf 'Compare its SHA-256 with the value above.\n'
if [ "$PUBLISH_CA" -eq 1 ]; then
    printf 'After client setup, remove the download with:\n  rm -f -- %s\n' "$PUBLIC_CA"
fi
printf 'Never copy or expose Caddy\047s root.key.\n'
