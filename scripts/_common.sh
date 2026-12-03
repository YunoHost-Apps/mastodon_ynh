#!/bin/bash

#=================================================
# COMMON VARIABLES AND CUSTOM HELPERS
#=================================================

memory_needed="2560"

# Mastodon 5.0 requires Redis (or Valkey) 7.2 or newer
redis_min_version="7.2"

#=================================================
# REDIS
#=================================================

# Abort unless the Redis server Mastodon talks to (REDIS_HOST/REDIS_PORT in
# conf/.env.production.sample) is recent enough.
#
# On Debian 12 the manifest pulls redis-server from packages.redis.io when the
# Debian one is too old, but the admin may run Redis from elsewhere, so check the
# running server instead of trusting the package manager.
_mastodon_check_redis_version() {
    local redis_version
    redis_version=$(redis-cli -h localhost -p 6379 INFO server 2> /dev/null | sed -n 's/^redis_version:\([0-9.]*\).*/\1/p')

    if [ -z "$redis_version" ]; then
        ynh_die "Could not query the Redis server on localhost:6379. Mastodon needs a running Redis (or Valkey) $redis_min_version or newer."
    fi
    if dpkg --compare-versions "$redis_version" lt "$redis_min_version"; then
        ynh_die "The Redis server on localhost:6379 is version $redis_version, but Mastodon $(ynh_app_upstream_version) needs Redis (or Valkey) $redis_min_version or newer. Upgrade Redis first (on Debian 12, for example from https://packages.redis.io), then retry."
    fi
    ynh_print_info "Redis $redis_version found on localhost:6379 (Mastodon needs $redis_min_version or newer)."
}

#=================================================
# BUNDLER
#=================================================

# Install exactly the Bundler version recorded in Gemfile.lock ("BUNDLED WITH").
# Must be called from the Mastodon source directory.
_mastodon_install_bundler() {
    local bundler_version
    bundler_version=$(grep -A1 '^BUNDLED WITH' Gemfile.lock | tail -n1 | tr -d '[:space:]')
    [ -n "$bundler_version" ] || ynh_die "Could not read the Bundler version from Gemfile.lock"
    gem install bundler -v "$bundler_version" --no-document
}

#=================================================
# NODE.JS / STREAMING
#=================================================

# Abort unless $nodejs_dir holds the Node.js required by the manifest.
_mastodon_check_nodejs_dir() {
    local required_major node_version
    required_major="${nodejs_version%%.*}"
    if [ -z "${nodejs_dir:-}" ] || [ ! -x "$nodejs_dir/node" ]; then
        ynh_die "Node.js $nodejs_version is not available (expected $N_PREFIX/n/versions/node/$nodejs_version/bin/node)."
    fi
    node_version=$("$nodejs_dir/node" --version)
    node_version="${node_version#v}"
    if [ "${node_version%%.*}" != "$required_major" ]; then
        ynh_die "$nodejs_dir/node is Node.js $node_version, expected Node.js $required_major."
    fi
}

# List every systemd unit that serves this app's streaming API: the package-owned
# $app-streaming.service plus any extra units an admin created next to it
# (e.g. $app-streaming-1.service, or instances of a $app-streaming@.service template).
_mastodon_streaming_units() {
    {
        systemctl list-unit-files --no-legend --plain --full "$app-streaming*.service" 2> /dev/null
        systemctl list-units --all --no-legend --plain --full "$app-streaming*.service" 2> /dev/null
    } | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /\.service$/) { print $i; break } }' \
        | grep -v '@\.service$' | sort -u
}

# Stop every streaming unit of this app (package-owned and admin-created), so no
# old streaming process keeps running on the old code or Node.js while sources are
# replaced and migrations run.
#
# Sets the global array streaming_units_to_start: the package unit, plus every
# extra unit that was running or enabled before, to be started again by
# _mastodon_start_streaming_units.
_mastodon_stop_streaming_units() {
    local unit state
    streaming_units_to_start=("$app-streaming.service")

    for unit in $(_mastodon_streaming_units); do
        if [ "$unit" != "$app-streaming.service" ] \
            && { systemctl is-active --quiet "$unit" || [ "$(systemctl is-enabled "$unit" 2> /dev/null)" == "enabled" ]; }; then
            streaming_units_to_start+=("$unit")
        fi

        # Plain systemctl stop (not ynh_systemctl), because ynh_systemctl skips units that
        # are not "active", and a unit waiting to auto-restart is "activating"
        systemctl stop "$unit" || true
        state=$(systemctl show --property=ActiveState --value "$unit")
        if [ "$state" != "inactive" ] && [ "$state" != "failed" ]; then
            ynh_die "Could not stop $unit (state: $state)."
        fi
    done

    if [ "${#streaming_units_to_start[@]}" -gt 1 ]; then
        ynh_print_info "Stopped the extra streaming units ${streaming_units_to_start[*]:1}. They will be switched to Node.js $nodejs_version and started again at the end."
    fi
}

# Point admin-created streaming units and drop-ins at the Node.js build the app uses.
#
# The package re-renders $app-streaming.service itself. But local units or drop-ins
# (/etc/systemd/system/$app-streaming*.service(.d/*.conf)) can hard-code
# /opt/node_n/n/versions/node/<version>/bin, and that version may be outdated or
# garbage-collected by the nodejs resource. Every such path is rewritten to
# $nodejs_dir. The original file is kept next to it as <file>.bak-ynh-<date>; systemd
# ignores that suffix.
_mastodon_sync_streaming_node_paths() {
    local unit file fragment dropin node_paths
    local node_bin_regex='/opt/node_n/n/versions/node/[0-9][0-9.]*/bin'
    local stamp
    stamp=$(date +%Y%m%d%H%M%S)

    for unit in $(_mastodon_streaming_units); do
        local files=()
        fragment=$(systemctl show --property=FragmentPath --value "$unit")
        if [ "$unit" != "$app-streaming.service" ] && [[ "$fragment" == /etc/systemd/system/* ]]; then
            files+=("$fragment")
        fi
        for dropin in $(systemctl show --property=DropInPaths --value "$unit"); do
            [[ "$dropin" == /etc/systemd/system/* ]] && files+=("$dropin")
        done

        for file in "${files[@]}"; do
            [ -f "$file" ] || continue
            node_paths=$(grep -Eo "$node_bin_regex" "$file" || true)
            if [ -n "$node_paths" ] && [ -n "$(echo "$node_paths" | grep -vxF "$nodejs_dir" || true)" ]; then
                cp -a "$file" "$file.bak-ynh-$stamp"
                sed -i -E "s#$node_bin_regex#$nodejs_dir#g" "$file"
                ynh_print_warn "$file pointed at another Node.js build. It now uses $nodejs_dir (previous version saved as $file.bak-ynh-$stamp)."
            fi
        done
    done
    systemctl daemon-reload
}

# Print the value of variable $2 from the Environment= of unit $1 (empty if unset)
_mastodon_unit_env() {
    systemctl show --property=Environment --value "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | tail -n1
}

# Show the journal of streaming unit $1, then die with message $2
_mastodon_streaming_fail() {
    journalctl --quiet --no-hostname --no-pager --lines=30 --unit="$1" >&2 || true
    ynh_die "The streaming service $1 is not working: $2"
}

# Check that streaming unit $1 really serves the streaming API on the right Node.js:
# - the unit is running, with a stable main process (no crash loop)
# - that process runs Node.js of the major version required by the manifest, or newer
# - it listens on the unit's own port and answers the health endpoint
# - it reaches PostgreSQL: a request with a random token must get the
#   "Invalid access token" 401, which needs a successful database query
# - it holds a connection to Redis
# Dies, with the unit's journal, on the first failed check.
_mastodon_verify_streaming_unit() {
    local unit="$1"
    local timeout=90
    local required_major="${nodejs_version%%.*}"
    local pid="" exe node_version node_major port="" bind socket url_base body code restarts sockets
    local curl_args=()

    # 1. Running, with a main process
    for _ in $(seq 1 "$timeout"); do
        if [ "$(systemctl show --property=ActiveState --value "$unit")" == "active" ] \
            && [ "$(systemctl show --property=SubState --value "$unit")" == "running" ]; then
            pid=$(systemctl show --property=MainPID --value "$unit")
            [ "${pid:-0}" -gt 0 ] && break
        fi
        sleep 1
    done
    [ "${pid:-0}" -gt 0 ] || _mastodon_streaming_fail "$unit" "not running after ${timeout}s"

    # 2. That process really is Node.js >= the required major version.
    # systemd reports the unit running while its main process is still the
    # systemd-executor, before it has exec'd Node.js, and the executor even
    # answers --version with the systemd version string; wait for the exec
    # to land instead of failing on that first sample.
    exe=""
    for _ in $(seq 1 30); do
        pid=$(systemctl show --property=MainPID --value "$unit")
        [ "${pid:-0}" -gt 0 ] || break
        exe=$(readlink -f "/proc/$pid/exe" 2> /dev/null || true)
        if [ -n "$exe" ] && [ -x "$exe" ] && "$exe" --version 2> /dev/null | grep -qE '^v[0-9]+\.'; then
            break
        fi
        exe=""
        sleep 1
    done
    [ -n "$exe" ] || _mastodon_streaming_fail "$unit" "process $pid is not running Node.js after 30s"
    node_version=$("$exe" --version 2> /dev/null) || _mastodon_streaming_fail "$unit" "$exe is not a working Node.js binary"
    node_version="${node_version#v}"
    node_major="${node_version%%.*}"
    if [[ ! "$node_major" =~ ^[0-9]+$ ]] || [ "$node_major" -lt "$required_major" ]; then
        _mastodon_streaming_fail "$unit" "it runs $exe (Node.js $node_version), Node.js $required_major or newer is required"
    fi
    if [ "$exe" != "$(readlink -f "$nodejs_dir/node")" ]; then
        ynh_print_warn "$unit runs $exe (Node.js $node_version), not the app's own $nodejs_dir/node."
    fi

    # 3. Answers on its own port (or socket), and that port belongs to this process
    socket=$(_mastodon_unit_env "$unit" SOCKET)
    if [ -n "$socket" ]; then
        curl_args=(--unix-socket "$socket")
        url_base="http://localhost"
    else
        port=$(_mastodon_unit_env "$unit" PORT)
        port="${port:-4000}"
        bind=$(_mastodon_unit_env "$unit" BIND)
        bind="${bind:-127.0.0.1}"
        bind="${bind#[}"
        bind="${bind%]}"
        if [[ "$bind" == *:* ]]; then url_base="http://[$bind]:$port"; else url_base="http://$bind:$port"; fi
    fi
    body=""
    for _ in $(seq 1 "$timeout"); do
        body=$(curl --silent --max-time 5 "${curl_args[@]}" "$url_base/api/v1/streaming/health" || true)
        [ "$body" == "OK" ] && break
        sleep 1
    done
    [ "$body" == "OK" ] || _mastodon_streaming_fail "$unit" "no answer from $url_base/api/v1/streaming/health after ${timeout}s"
    if [ -n "$port" ]; then
        sockets=$(ss -Hltnp "sport = :$port" || true)
        [[ "$sockets" == *"pid=$pid,"* ]] || _mastodon_streaming_fail "$unit" "port $port is not held by its main process $pid (is an old process still bound to it?)"
    fi

    # 4. Reaches PostgreSQL
    body=$(curl --silent --max-time 10 "${curl_args[@]}" --write-out '\n%{http_code}' \
        "$url_base/api/v1/streaming/public/local?access_token=$(ynh_string_random --length=40)" || true)
    code=$(echo "$body" | tail -n1)
    if [ "$code" != "401" ] || [[ "$body" != *"Invalid access token"* ]]; then
        _mastodon_streaming_fail "$unit" "the database check got HTTP $code instead of 401 'Invalid access token' (is PostgreSQL reachable?)"
    fi

    # 5. Connected to Redis
    sockets=$(ss -Htnp state established "dport = :6379" || true)
    [[ "$sockets" == *"pid=$pid,"* ]] || _mastodon_streaming_fail "$unit" "process $pid has no connection to Redis on port 6379"

    # 6. Still the same process a few seconds later (no crash loop)
    restarts=$(systemctl show --property=NRestarts --value "$unit")
    sleep 5
    if [ "$(systemctl show --property=MainPID --value "$unit")" != "$pid" ] \
        || [ "$(systemctl show --property=NRestarts --value "$unit")" != "$restarts" ]; then
        _mastodon_streaming_fail "$unit" "the process restarted during the check (crash loop?)"
    fi

    ynh_print_info "$unit works: Node.js $node_version ($exe), answering on $url_base, PostgreSQL and Redis reachable."
}

# Check the streaming API through NGINX, the route clients actually use.
_mastodon_verify_streaming_route() {
    local body code
    body=$(curl --silent --insecure --max-time 10 --resolve "$domain:443:127.0.0.1" --write-out '\n%{http_code}' \
        "https://$domain/api/v1/streaming/public/local?access_token=$(ynh_string_random --length=40)" || true)
    code=$(echo "$body" | tail -n1)
    if [ "$code" != "401" ] || [[ "$body" != *"Invalid access token"* ]]; then
        ynh_die "The streaming API does not answer through NGINX (https://$domain/api/v1/streaming got HTTP $code, expected 401 'Invalid access token')."
    fi
    ynh_print_info "The streaming API answers through NGINX at https://$domain/api/v1/streaming."
}

# Start streaming units ($@, default: the package unit) and check that each one works.
_mastodon_start_streaming_units() {
    local unit units=("$@")
    [ "${#units[@]}" -gt 0 ] || units=("$app-streaming.service")
    for unit in "${units[@]}"; do
        ynh_systemctl --service="${unit%.service}" --action="restart" --log_path="systemd"
        _mastodon_verify_streaming_unit "$unit"
    done
    _mastodon_verify_streaming_route
}
