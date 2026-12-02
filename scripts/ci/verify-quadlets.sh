#!/usr/bin/env bash
# Validate the quadlet stack the way systemd will load it.
#
#   scripts/ci/verify-quadlets.sh [DIR]         verify DIR (default: stack/quadlet)
#   scripts/ci/verify-quadlets.sh --host NAME   verify the set of units machine NAME gets
#   scripts/ci/verify-quadlets.sh --self-test
#
# Two passes: podman's quadlet generator converts every .container/.volume/
# .network into a service unit (it rejects unknown keys), then
# `systemd-analyze --user verify` loads those plus DIR's plain .service and
# .target units. Needs podman and systemd (CI runs it in a Fedora container).
#
# Failure modes this guards, because each one passes silently otherwise:
# - systemd-analyze verify exits 0 on an unknown key or an unparsable value;
#   it only prints a warning. ANY output from it fails the check.
# - A generator that skips files (a relative dir, which it ignores; a renamed
#   binary) leaves nothing to verify, and verifying nothing passes. DIR is
#   made absolute, and every source must produce its unit.
# - Plain units that start a binary under %h (ollama.service) fail verify
#   when it is missing; a throwaway HOME gets an executable stub there.
# - `--user` verify needs a runtime dir; a CI container has none, and every
#   unit then "fails" for that reason alone. A private XDG_RUNTIME_DIR is set.
# - A machine with a profile (stack/quadlet/hosts/NAME) gets a different set:
#   units of its own, and not every unit of the stack. --host asks the
#   installer which files that machine gets as the stack's home, and verifies
#   exactly those together, as systemd would load them there.
# --self-test feeds known-bad units through the same checks and fails unless
# each is rejected FOR ITS OWN REASON (the expected message must appear), and
# a good set is accepted.

set -euo pipefail

QUADLET_BIN=${QUADLET_BIN:-/usr/libexec/podman/quadlet}
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

die() { echo "verify-quadlets: $*" >&2; exit 1; }

# The unit a quadlet source file becomes.
generated_name() {
    local base=${1##*/}
    case $base in
        *.container) echo "${base%.container}.service" ;;
        *.volume) echo "${base%.volume}-volume.service" ;;
        *.network) echo "${base%.network}-network.service" ;;
        *) return 1 ;;
    esac
}

# verify DIR: 0 when every unit in DIR is valid, 1 (with the reasons) when not.
verify() {
    local src work out home run sources=() plain=() units=() f unit log
    [[ -d $1 ]] || die "no such directory: $1"
    # Absolute: the generator ignores a relative QUADLET_UNIT_DIRS and still
    # exits 0, having generated nothing.
    src=$(cd "$1" && pwd)
    work=$(mktemp -d)
    # shellcheck disable=SC2064  # expand now: $work is local
    trap "rm -rf '$work'" RETURN
    out=$work/units home=$work/home run=$work/run
    mkdir -p "$out" "$home" "$run"
    chmod 700 "$run"

    shopt -s nullglob
    sources=("$src"/*.container "$src"/*.volume "$src"/*.network)
    plain=("$src"/*.service "$src"/*.target)
    shopt -u nullglob
    (( ${#sources[@]} + ${#plain[@]} > 0 )) || die "no units in $src"

    if (( ${#sources[@]} > 0 )); then
        [[ -x $QUADLET_BIN ]] || die "quadlet generator not found at $QUADLET_BIN (install podman)"
        log=$work/quadlet.log
        if ! QUADLET_UNIT_DIRS=$src HOME=$home XDG_RUNTIME_DIR=$run "$QUADLET_BIN" -user "$out" >"$log" 2>&1; then
            cat "$log" >&2
            echo "verify-quadlets: the quadlet generator rejected $src" >&2
            return 1
        fi
        for f in "${sources[@]}"; do
            unit=$(generated_name "$f")
            [[ -f $out/$unit ]] || { echo "verify-quadlets: $f produced no $unit" >&2; return 1; }
        done
    fi

    for f in "${plain[@]}"; do
        cp "$f" "$out/"
        # ExecStart=%h/path: give the throwaway HOME an executable stub.
        sed -n 's|^ExecStart=[-@:+!]*%h/\([^ ]*\).*|\1|p' "$f" | while read -r rel; do
            mkdir -p "$home/$(dirname "$rel")"
            printf '#!/bin/sh\n' > "$home/$rel"
            chmod +x "$home/$rel"
        done
    done

    shopt -s nullglob
    units=("$out"/*.service "$out"/*.target)
    shopt -u nullglob
    log=$work/verify.log
    local rc=0
    HOME=$home XDG_RUNTIME_DIR=$run SYSTEMD_UNIT_PATH="$out:" systemd-analyze --user verify "${units[@]}" >"$log" 2>&1 || rc=$?
    if (( rc != 0 )) || [[ -s $log ]]; then
        cat "$log" >&2
        echo "verify-quadlets: systemd-analyze verify reported problems in $src (exit $rc)" >&2
        return 1
    fi
    echo "verify-quadlets: ${#sources[@]} quadlet + ${#plain[@]} plain units in $src: OK (${#units[@]} units verified)"
}

# verify_host NAME [ROOT]: the units stack/quadlet/install.sh installs for NAME
# as home. ROOT is the tree to read (default: this repository).
verify_host() {
    local stage list f root=${2:-$REPO_ROOT}
    [[ $1 =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "not a machine name: $1"
    [[ -d $root/stack/quadlet/hosts/$1 ]] || die "no profile for $1 in stack/quadlet/hosts"
    list=$("$root/stack/quadlet/install.sh" --host "$1" --role home --list-units) \
        || die "install.sh could not list the units of $1"
    [[ -n $list ]] || die "install.sh listed no units for $1"
    stage=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf '$stage'" RETURN
    mkdir "$stage/$1"
    while read -r f; do
        [[ -f $f ]] || die "install.sh listed $f for $1, which is not a file"
        case $f in
            # A drop-in keeps its place: <unit>.d/<name>.conf beside the unit.
            *.d/*.conf)
                mkdir -p "$stage/$1/$(basename "$(dirname "$f")")"
                cp "$f" "$stage/$1/$(basename "$(dirname "$f")")/"
                ;;
            *) cp "$f" "$stage/$1/" ;;
        esac
    done <<< "$list"
    verify "$stage/$1"
}

# Each case is a directory of units that must be rejected, with the message
# that says why; a rejection for any other reason is a self-test failure.
self_test() {
    local root failed=0 name expect
    root=$(mktemp -d)
    # shellcheck disable=SC2064
    trap "rm -rf '$root'" RETURN
    mkdir -p "$root"/{quadlet-key,systemd-key,systemd-value,missing-dep,good,dropin-key/x.container.d}

    printf '[Container]\nImage=docker.io/library/alpine\nNotAKey=1\n' \
        > "$root/quadlet-key/x.container"
    printf '[Unit]\nDescription=x\n[Container]\nImage=docker.io/library/alpine\n[Service]\nRestartt=always\n' \
        > "$root/systemd-key/x.container"
    printf '[Unit]\nDescription=x\n[Service]\nType=bogus\nExecStart=/bin/true\n' \
        > "$root/systemd-value/x.service"
    printf '[Unit]\nDescription=x\nRequires=not-there.service\n[Service]\nExecStart=/bin/true\n' \
        > "$root/missing-dep/x.service"
    printf '[Unit]\nDescription=x\n[Container]\nImage=docker.io/library/alpine\n' \
        > "$root/good/x.container"
    # A drop-in changes a unit from a folder beside it: its keys are checked too.
    cp "$root/good/x.container" "$root/dropin-key/x.container"
    printf '[Container]\nNotInADropIn=1\n' > "$root/dropin-key/x.container.d/10-bad.conf"
    printf '[Unit]\nDescription=x\n[Service]\nExecStart=%%h/.local/bin/stub serve\n' \
        > "$root/good/y.service"

    local -A expected=(
        [quadlet-key]="unsupported key 'NotAKey'"
        [dropin-key]="unsupported key 'NotInADropIn'"
        [systemd-key]="Unknown key 'Restartt'"
        [systemd-value]="Failed to parse Type=bogus"
        [missing-dep]="not-there.service not found"
    )
    for name in quadlet-key dropin-key systemd-key systemd-value missing-dep; do
        expect=${expected[$name]}
        if verify "$root/$name" >"$root/$name.log" 2>&1; then
            echo "verify-quadlets: self-test: '$name' was NOT rejected" >&2
            failed=1
        elif grep -qF -- "$expect" "$root/$name.log"; then
            echo "verify-quadlets: self-test: '$name' rejected: $expect"
        else
            cat "$root/$name.log" >&2
            echo "verify-quadlets: self-test: '$name' rejected, but not for \"$expect\"" >&2
            failed=1
        fi
    done
    # Given as a relative path, the way CI passes stack/quadlet.
    if (cd "$root" && verify good) >"$root/good.log" 2>&1 \
        && grep -q '1 quadlet + 1 plain units' "$root/good.log"; then
        echo "verify-quadlets: self-test: 'good' accepted (relative path)"
    else
        cat "$root/good.log" >&2
        echo "verify-quadlets: self-test: 'good' was rejected" >&2
        failed=1
    fi

    # --host verifies what the installer lists, each drop-in in its place. A
    # stand-in tree whose installer lists a unit and a bad drop-in for it must
    # be rejected for the drop-in's key: that only happens when the drop-in was
    # staged beside its unit. The same tree without the bad key is accepted.
    local tree=$root/tree
    mkdir -p "$tree/stack/quadlet/hosts/m/x.container.d"
    cp "$root/good/x.container" "$tree/stack/quadlet/x.container"
    printf '[Container]\nNotStaged=1\n' > "$tree/stack/quadlet/hosts/m/x.container.d/10-bad.conf"
    printf '#!/bin/sh\necho "%s"\necho "%s"\n' "$tree/stack/quadlet/x.container" \
        "$tree/stack/quadlet/hosts/m/x.container.d/10-bad.conf" > "$tree/stack/quadlet/install.sh"
    chmod +x "$tree/stack/quadlet/install.sh"
    if (verify_host m "$tree") >"$root/host-bad.log" 2>&1; then
        echo "verify-quadlets: self-test: a bad drop-in in a machine's set was NOT rejected" >&2
        failed=1
    elif grep -qF -- "unsupported key 'NotStaged'" "$root/host-bad.log"; then
        echo "verify-quadlets: self-test: '--host' rejected a bad drop-in: unsupported key 'NotStaged'"
    else
        cat "$root/host-bad.log" >&2
        echo "verify-quadlets: self-test: '--host' rejected the set, but not for the drop-in's key" >&2
        failed=1
    fi
    printf '[Container]\nEnvironment=A=b\n' > "$tree/stack/quadlet/hosts/m/x.container.d/10-bad.conf"
    if (verify_host m "$tree") >"$root/host-good.log" 2>&1 \
        && grep -q '1 quadlet + 0 plain units' "$root/host-good.log"; then
        echo "verify-quadlets: self-test: '--host' accepted a good set with a drop-in"
    else
        cat "$root/host-good.log" >&2
        echo "verify-quadlets: self-test: '--host' rejected a good set" >&2
        failed=1
    fi
    # An installer that fails has listed only part of the set, if anything:
    # verifying that part would pass and prove nothing.
    printf '#!/bin/sh\necho "%s"\nexit 3\n' "$tree/stack/quadlet/x.container" > "$tree/stack/quadlet/install.sh"
    if (verify_host m "$tree") >"$root/host-failed.log" 2>&1; then
        echo "verify-quadlets: self-test: '--host' went on after the installer failed" >&2
        failed=1
    elif grep -qF -- "could not list the units" "$root/host-failed.log"; then
        echo "verify-quadlets: self-test: '--host' stopped when the installer failed"
    else
        cat "$root/host-failed.log" >&2
        echo "verify-quadlets: self-test: '--host' failed, but not because the installer did" >&2
        failed=1
    fi
    return "$failed"
}

case ${1:-} in
    --self-test) self_test ;;
    --host) [[ -n ${2:-} ]] || die "--host needs a machine name"; verify_host "$2" ;;
    -h|--help) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//' ;;
    *) verify "${1:-$REPO_ROOT/stack/quadlet}" ;;
esac
