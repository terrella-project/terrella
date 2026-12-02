#!/usr/bin/env bash
# terrella quadlet stack — installer.
#
# Idempotent. Performs the render + link steps the M1 CLI will absorb
# (ADR-0006): rendered artifacts live under ~/.config/terrella/, unit files are
# copied into the systemd/quadlet search paths, secrets are split from
# stack/.env into per-service env files so no container sees another's keys.
#
#   install.sh                render configs, split env, install units, daemon-reload
#   install.sh --check        show what would change, touch nothing
#   install.sh --host NAME    install as machine NAME (default: this machine's host name)
#   install.sh --role ROLE    home (the whole stack) or serving (ollama only)
#   install.sh --list-units   print the unit files this machine gets in this role, and stop
#
# One tree installs on every machine (README.md, "One tree, several machines"):
# the gateway config names each local model by the machine that serves it, and
# this script is told which machine it is on. A machine may carry a profile in
# hosts/<name>/: host.conf, a Prometheus config of its own, extra units.

set -euo pipefail

QUADLET_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STACK_DIR="$(dirname "$QUADLET_DIR")"
CFG="$HOME/.config/terrella"
UNIT_DST="$HOME/.config/containers/systemd"
TARGET_DST="$HOME/.config/systemd/user"
ENV_SRC="$STACK_DIR/.env"
GATEWAY_SRC="$STACK_DIR/observability/litellm/config.yaml"

usage() { sed -n 's/^#   \(install\.sh.*\)/\1/p' "${BASH_SOURCE[0]}" >&2; }
fail() { echo "  ✖ $*" >&2; exit 2; }

CHECK_ONLY="" LIST_UNITS="" HOST="${TERRELLA_HOST:-}" ROLE=""
while (($#)); do
    case $1 in
        --check) CHECK_ONLY=--check ;;
        --list-units) LIST_UNITS=1 ;;
        --host) (($# >= 2)) || { usage; exit 2; }; HOST=$2; shift ;;
        --host=*) HOST=${1#--host=} ;;
        --role) (($# >= 2)) || { usage; exit 2; }; ROLE=$2; shift ;;
        --role=*) ROLE=${1#--role=} ;;
        -h | --help) usage; exit 0 ;;
        *) echo "install.sh: unknown argument: $1" >&2; usage; exit 2 ;;
    esac
    shift
done

run() { if [[ $CHECK_ONLY == --check ]]; then echo "  would: $*"; else "$@"; fi; }

# ── which machine, which role ───────────────────────────────────────────────
[[ -n $HOST ]] || HOST=$(hostname -s 2>/dev/null || uname -n)
HOST=${HOST%%.*}
# The name goes into a sed expression and a path: letters, digits and dashes only.
[[ $HOST =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "not a machine name: '$HOST' (lower-case letters, digits, dashes)"

# A machine's profile. host.conf holds plain KEY=value lines:
#   OLLAMA_USER_UNIT=yes|no   install and enable ollama.service, the user unit (default yes).
#                             "no" where ollama is a system service the machine's own
#                             provisioning owns.
#   ROLE=home|serving         the role this machine has when nothing else says (default home).
PROFILE_DIR="$QUADLET_DIR/hosts/$HOST"
OLLAMA_USER_UNIT=yes
PROFILE_ROLE=home
if [[ -f $PROFILE_DIR/host.conf ]]; then
    while IFS='=' read -r key value; do
        case $key in
            '' | '#'*) ;;
            OLLAMA_USER_UNIT) OLLAMA_USER_UNIT=$value ;;
            ROLE) PROFILE_ROLE=$value ;;
            *) fail "$PROFILE_DIR/host.conf: unknown setting '$key'" ;;
        esac
    done < "$PROFILE_DIR/host.conf"
fi
[[ $OLLAMA_USER_UNIT == yes || $OLLAMA_USER_UNIT == no ]] \
    || fail "$PROFILE_DIR/host.conf: OLLAMA_USER_UNIT is yes or no, not '$OLLAMA_USER_UNIT'"

# The role, from the nearest of: --role; TERRELLA_ROLE in the machine's own
# stack/.env (how a machine remembers that it is no longer the home); the
# environment; the profile; home.
if [[ -z $ROLE && -f $ENV_SRC ]]; then
    ROLE=$(sed -n 's/^TERRELLA_ROLE=//p' "$ENV_SRC" | tail -n 1 | tr -d "\"'")
fi
[[ -n $ROLE ]] || ROLE=${TERRELLA_ROLE:-$PROFILE_ROLE}
[[ $ROLE == home || $ROLE == serving ]] || fail "the role is home or serving, not '$ROLE'"

# ── the unit files this machine gets ────────────────────────────────────────
# home: every container, volume and network of the stack, plus the profile's
# own and its drop-ins (hosts/<name>/<unit>.d/*.conf, which change one unit of
# the stack on that machine only). Both roles: the targets, and ollama.service
# where ollama is a user unit.
unit_sources() {
    local f seen=" " name unit
    if [[ $ROLE == home ]]; then
        shopt -s nullglob
        for f in "$QUADLET_DIR"/*.container "$QUADLET_DIR"/*.network "$QUADLET_DIR"/*.volume \
            "$PROFILE_DIR"/*.container "$PROFILE_DIR"/*.network "$PROFILE_DIR"/*.volume; do
            name=$(basename "$f")
            [[ $seen != *" $name "* ]] || fail "$name is in stack/quadlet and in hosts/$HOST: one of them must go"
            seen+="$name "
            echo "$f"
        done
        for f in "$PROFILE_DIR"/*.container.d/*.conf "$PROFILE_DIR"/*.network.d/*.conf \
            "$PROFILE_DIR"/*.volume.d/*.conf; do
            unit=$(basename "$(dirname "$f")" .d)
            [[ $seen == *" $unit "* ]] || fail "hosts/$HOST/$unit.d changes a unit this machine does not get: $unit"
            echo "$f"
        done
        shopt -u nullglob
    fi
    for f in "$QUADLET_DIR"/*.target; do echo "$f"; done
    if [[ $OLLAMA_USER_UNIT == yes ]]; then echo "$QUADLET_DIR/ollama.service"; fi
}
UNITS=$(unit_sources)

if [[ -n $LIST_UNITS ]]; then
    echo "$UNITS"
    exit 0
fi

echo "▶ machine $HOST, role $ROLE"

# ── the gateway config for this machine ─────────────────────────────────────
# The machines that serve local models, as the gateway config names them.
serving_nodes() {
    sed -n 's|^ *api_base: http://\([a-z0-9][a-z0-9-]*\):11434.*|\1|p' "$GATEWAY_SRC" | sort -u
}

# The address of another machine's ollama: OLLAMA_URL_<NAME> from the machine's
# own .env where a bare name is not enough to reach it, else its name.
node_url() {
    local var url
    var="OLLAMA_URL_$(tr 'a-z-' 'A-Z_' <<< "$1")"
    url=${!var:-}
    if [[ -z $url ]]; then
        echo "http://$1:11434"
        return
    fi
    url=${url%/}
    # It is written into a sed replacement and an env file: a plain address only.
    [[ $url =~ ^https?://[A-Za-z0-9._-]+(:[0-9]+)?$ ]] \
        || fail "$var is not a plain address such as http://name.example:11434: '$url'"
    echo "$url"
}

# The other machines whose ollama this one watches: the profile holds one
# exporter unit for each, terrella-ollama-exporter-<name>.container.
watched_nodes() {
    local f node
    shopt -s nullglob
    for f in "$PROFILE_DIR"/terrella-ollama-exporter-*.container; do
        node=$(basename "$f" .container)
        echo "${node#terrella-ollama-exporter-}"
    done
    shopt -u nullglob
}

# stdin: the tree's config. stdout: this machine's. Two transforms: this
# machine's own ollama is reached through the host gateway (spike #6), and
# another machine at the address its .env line gives, when there is one.
render_gateway_config() {
    local expr=(-e "s|http://$HOST:11434|http://host.containers.internal:11434|g") node url
    for node in $(serving_nodes); do
        [[ $node != "$HOST" ]] || continue
        url=$(node_url "$node")
        expr+=(-e "s|http://$node:11434|$url|g")
    done
    sed "${expr[@]}"
}

if [[ $ROLE == home ]]; then
    if [[ ! -f $ENV_SRC ]]; then
        echo "  ✖ $ENV_SRC missing — create it (scripts/generate-env.sh, or restore env.backup)" >&2
        exit 1
    fi
    if [[ $CHECK_ONLY != --check ]]; then
        set -a
        # shellcheck source=/dev/null  # stack/.env is generated per machine
        source "$ENV_SRC"
        set +a
    fi

    echo "▶ rendered configs → $CFG"
    if [[ $CHECK_ONLY != --check ]]; then
        # Every address is checked before anything is written.
        for node in $(serving_nodes) $(watched_nodes); do
            [[ $node == "$HOST" ]] || node_url "$node" > /dev/null
        done
        mkdir -p "$CFG"/{litellm,prometheus,exporters,env.d} && chmod 700 "$CFG/env.d"

        # LiteLLM config: single source of truth is the legacy tree.
        render_gateway_config < "$GATEWAY_SRC" > "$CFG/litellm/config.yaml"

        # Prometheus: the machine's own config where its profile has one.
        PROM_SRC="$QUADLET_DIR/config/prometheus.yml"
        if [[ -f $PROFILE_DIR/prometheus.yml ]]; then PROM_SRC="$PROFILE_DIR/prometheus.yml"; fi
        install -m 644 "$PROM_SRC" "$CFG/prometheus/prometheus.yml"

        # Grafana provisioning tree: dashboards come from the legacy tree unchanged,
        # datasources are the quadlet version (container DNS names).
        rm -rf "$CFG/grafana/provisioning"
        mkdir -p "$CFG/grafana"
        cp -r "$STACK_DIR/observability/grafana/provisioning" "$CFG/grafana/provisioning"
        install -m 644 "$QUADLET_DIR/config/grafana-datasources.yml" \
            "$CFG/grafana/provisioning/datasources/datasources.yml"

        install -m 644 "$STACK_DIR/observability/litellm/litellm_exporter.py" "$CFG/exporters/"
        install -m 644 "$STACK_DIR/observability/ollama/ollama_exporter.py" "$CFG/exporters/"
    fi

    echo "▶ per-service env files → $CFG/env.d"
    if [[ $CHECK_ONLY != --check ]]; then
        : "${OPENWEBUI_DB:=openwebui}"
        umask 177
        cat > "$CFG/env.d/postgres.env" <<EOF
POSTGRES_USER=$POSTGRES_USER
POSTGRES_PASSWORD=$POSTGRES_PASSWORD
POSTGRES_DB=$POSTGRES_DB
EOF
        cat > "$CFG/env.d/litellm.env" <<EOF
DATABASE_URL=postgresql://$POSTGRES_USER:$POSTGRES_PASSWORD@terrella-postgres:5432/$POSTGRES_DB
LITELLM_MASTER_KEY=$LITELLM_MASTER_KEY
LITELLM_SALT_KEY=$LITELLM_SALT_KEY
ANTHROPIC_API_KEY=${ANTHROPIC_API_KEY:-}
GEMINI_API_KEY=${GEMINI_API_KEY:-}
OPENAI_API_KEY=${OPENAI_API_KEY:-}
EOF
        # github-mcp ≥ v1.0: streamable HTTP at /mcp with per-request bearer auth
        # (SSE and env-only auth are gone), so the connection JSON carries the PAT.
        cat > "$CFG/env.d/openwebui.env" <<EOF
DATABASE_URL=postgresql://$POSTGRES_USER:$POSTGRES_PASSWORD@terrella-postgres:5432/$OPENWEBUI_DB
TOOL_SERVER_CONNECTIONS=[{"type":"mcp","url":"http://terrella-github-mcp:8765/mcp","auth_type":"bearer","key":"${GITHUB_PAT:-}","name":"GitHub","description":"GitHub MCP - repos, issues, PRs, code search"}]
EOF
        cat > "$CFG/env.d/grafana.env" <<EOF
GF_SECURITY_ADMIN_PASSWORD=$GRAFANA_ADMIN_PASSWORD
POSTGRES_USER=$POSTGRES_USER
POSTGRES_PASSWORD=$POSTGRES_PASSWORD
POSTGRES_DB=$POSTGRES_DB
EOF
        cat > "$CFG/env.d/github-mcp.env" <<EOF
GITHUB_PERSONAL_ACCESS_TOKEN=${GITHUB_PAT:-}
EOF
        cat > "$CFG/env.d/litellm-exporter.env" <<EOF
LITELLM_EXPORTER_API_KEY=${LITELLM_EXPORTER_API_KEY:-}
EOF
        # Each exporter for another machine's ollama is told where that ollama is.
        for node in $(watched_nodes); do
            url=$(node_url "$node")
            cat > "$CFG/env.d/ollama-exporter-$node.env" <<EOF
OLLAMA_BASE_URL=$url
EOF
        done
        umask 022
    fi
else
    # A serving machine runs ollama and nothing of the stack. The home's
    # containers are stopped and their unit files taken out, so that no start
    # of terrella.target and no boot brings a second gateway up beside the
    # home's. Their volumes, the network and ~/.config/terrella stay: the way
    # back is `install.sh --role home` and a start.
    echo "▶ serving only: the home's containers are stopped and their units taken out"
    shopt -s nullglob
    for f in "$QUADLET_DIR"/*.container "$QUADLET_DIR"/hosts/*/*.container; do
        name=$(basename "$f" .container)
        [[ -e $UNIT_DST/$name.container ]] || continue
        run systemctl --user stop "$name.service" || echo "  ($name.service was not loaded)"
        run rm -f "$UNIT_DST/$name.container"
        run rm -rf "$UNIT_DST/$name.container.d"
    done
    shopt -u nullglob
fi

# Units are COPIED, not symlinked: the deployed stack must not break when the
# repo checkout switches to a branch without stack/quadlet/ (learned the hard
# way — a broken symlink at daemon-reload deletes the generated service).
# Copying is also exactly what the M1 renderer will do.
echo "▶ quadlet units → $UNIT_DST, targets → $TARGET_DST"
run mkdir -p "$UNIT_DST" "$TARGET_DST"
while read -r f; do
    case $f in
        *.container | *.network | *.volume) run install -m 644 "$f" "$UNIT_DST/$(basename "$f")" ;;
        *.d/*.conf)
            dropin="$UNIT_DST/$(basename "$(dirname "$f")")"
            run mkdir -p "$dropin"
            run install -m 644 "$f" "$dropin/$(basename "$f")"
            ;;
    esac
done <<< "$UNITS"

while read -r f; do
    case $f in
        *.target | *.service) run install -m 644 "$f" "$TARGET_DST/$(basename "$f")" ;;
    esac
done <<< "$UNITS"

if [[ $ROLE == home ]]; then
    echo "▶ pre-pull pinned images (units assume images exist; no AutoUpdate — D5)"
    while read -r f; do
        case $f in *.container) grep -h '^Image=' "$f" ;; esac
    done <<< "$UNITS" | cut -d= -f2 | sort -u | while read -r img; do
        if podman image exists "$img"; then
            echo "  ✔ $img"
        else
            run podman pull "$img"
        fi
    done
fi

# Quadlet-generated units get their [Install] wiring from the generator, but
# plain units (targets, ollama.service) need an explicit enable to create the
# .wants links (boot start via default.target + target membership).
echo "▶ systemd reload + enable boot start"
run systemctl --user daemon-reload
ENABLE=(terrella.target terrella-inference.target)
if [[ $OLLAMA_USER_UNIT == yes ]]; then ENABLE+=(ollama.service); fi
run systemctl --user enable "${ENABLE[@]}"

echo
echo "Done. Next: systemctl --user start terrella.target"
if [[ $ROLE == home ]]; then
    echo "  (first start on a new machine: restore data first — docs/runbooks/fedora-migration.md)"
fi
