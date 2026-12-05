#!/bin/bash
# Sequential runner for the monthly upgrade checklist. Steps run in order;
# each one is described, then approved individually before anything happens
# — there is no "approve once, run everything" mode.
#
# MUST run inside a tmux session: some steps are long (a Proxmox upgrade,
# a full highstate) and must survive a dropped SSH connection without
# leaving an upgrade half-applied.
#
# Usage:
#   documentation/upgrade-automation.sh            # run every step, in order
#   documentation/upgrade-automation.sh <n>         # run just step <n>

set -uo pipefail

if [ -z "${TMUX:-}" ]; then
    echo "Refusing to run outside tmux."
    echo "A dropped SSH connection must not leave a Proxmox upgrade or a highstate half-done."
    if tmux has-session -t upgrades 2>/dev/null; then
        echo "A tmux session named 'upgrades' already exists, join it with: tmux attach -t upgrades"
    else
        echo "Start one first: tmux new -s upgrades"
    fi
    exit 1
fi

# Checked now, before the log redirect below replaces stdout with a pipe to
# tee — after that, `[ -t 1 ]` would say "not a terminal" even when a human
# is watching this live. NO_COLOR (https://no-color.org) disables it too.
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_BOLD=$'\033[1m'
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_CYAN=$'\033[36m'
    C_RESET=$'\033[0m'
else
    C_BOLD='' C_RED='' C_GREEN='' C_YELLOW='' C_CYAN='' C_RESET=''
fi

# Every run is appended here — what ran, when, and with what result — so there's a
# history across monthly cycles instead of whatever scrolled off the terminal.
# Colors stay on the live terminal but are stripped before hitting the file,
# so the log itself is always plain text.
LOGFILE="${UPGRADE_AUTOMATION_LOG:-/var/log/voidnode-upgrades.log}"
if touch "$LOGFILE" 2>/dev/null; then
    exec > >(tee >(sed -u $'s/\033\\[[0-9;]*m//g' >> "$LOGFILE")) 2>&1
else
    echo "(couldn't write to $LOGFILE, continuing without a log file)"
fi
echo "=== Run started $(date -Is) (args: $*) ==="

# Asks a y/N question on the real terminal. Never prompts (and never acts)
# when there's no human attached to stdin — a cron/agent run just reports
# and leaves the action to a later interactive run.
confirm() {
    local prompt="$1"
    if [ ! -t 0 ]; then
        echo "    (non-interactive, skipping — rerun this script from a terminal to act on it)"
        return 1
    fi
    local answer
    read -r -p "${C_YELLOW}${C_BOLD}${prompt} [y/N]${C_RESET} " answer
    case "$answer" in
        [yY]|[yY][eE][sS]) return 0 ;;
        *) return 1 ;;
    esac
}

step_header() {
    echo "${C_CYAN}${C_BOLD}==============================================${C_RESET}"
    echo "${C_CYAN}${C_BOLD}Step $1: $2${C_RESET}"
    echo "${C_CYAN}${C_BOLD}==============================================${C_RESET}"
}

# Strips Salt's own "<minion>:" header line from a single-target cmd.run's
# plain-text output (callers still trim per-line leading spaces if they join
# the result, since that header's indentation carries through).
strip_salt_header() {
    tail -n +2
}

# refresh_db + pkg.list_upgrades as JSON, for one minion ($flag="") or a
# compound target ($flag="-C"). Shared by every apt-update-check step.
pkg_list_upgrades() {
    local flag="$1" target="$2" timeout="$3"
    salt -t "$timeout" $flag "$target" pkg.refresh_db >/dev/null 2>&1
    salt --out=json --static -t "$timeout" $flag "$target" pkg.list_upgrades 2>/dev/null
}

# Checks a pkg.upgrade/pkg.autoremove --out=json result (read from stdin): a
# module exception shows up as a plain string instead of the usual changes
# dict, so that's the failure signal to look for, per minion.
check_pkg_action() {
    python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print('${C_RED}(could not parse the result -- treating as failed)${C_RESET}')
    sys.exit(1)
if not d:
    print('${C_RED}(no minion returned -- treating as failed)${C_RESET}')
    sys.exit(1)
rc = 0
for name, res in sorted(d.items()):
    if not isinstance(res, dict):
        print(f'${C_RED}{name}: failed: {res}${C_RESET}')
        rc = 1
sys.exit(rc)
"
}

# Latest GitHub release tag for owner/repo, or empty on failure.
latest_github_release() {
    curl -s "https://api.github.com/repos/$1/releases/latest" 2>/dev/null \
        | python3 -c "import json,sys; print(json.load(sys.stdin).get('tag_name',''))" 2>/dev/null
}

# Runs a command on a minion ($flag="") or compound target ($flag="-C") via
# cmd.run_all, which captures the command's real exit code — plain cmd.run
# doesn't: Salt counts the job as a success once the minion ran it, no matter
# what the command itself returned. Prints stdout+stderr per minion, returns
# 0 only if every targeted minion's command exited 0.
run_remote() {
    local flag="$1" target="$2" timeout="$3" cmd="$4"
    local json
    json=$(salt --out=json --static -t "$timeout" $flag "$target" cmd.run_all "$cmd" 2>/dev/null)
    echo "$json" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print('${C_RED}(could not parse the result -- treating as failed)${C_RESET}')
    sys.exit(1)
if not d:
    print('${C_RED}(no minion returned -- treating as failed)${C_RESET}')
    sys.exit(1)
rc = 0
for name, res in sorted(d.items()):
    if not isinstance(res, dict) or 'retcode' not in res:
        print(f'${C_RED}{name}: unexpected result: {res}${C_RESET}')
        rc = 1
        continue
    out = (res.get('stdout') or '') + (res.get('stderr') or '')
    if out:
        print(out)
    if res.get('retcode', 1) != 0:
        print(f'${C_RED}{name}: FAILED (retcode {res.get(\"retcode\")})${C_RESET}')
        rc = 1
sys.exit(rc)
"
}

# Runs a command on a minion ($flag="") or compound target ($flag="-C") as
# an independent, detached systemd unit, then polls for completion via
# separate salt calls instead of waiting on the one that launched it.
#
# Why this exists: an apt upgrade that includes salt-minion/salt-common
# restarts that service partway through (its postinst does this, same as
# any service package). A command run via plain cmd.run/pkg.upgrade is a
# child process living in salt-minion.service's own cgroup, and systemd's
# default KillMode=control-group kills every process in that cgroup on
# restart — including the apt/dpkg transaction still running inside it,
# half-done, with no warning. The minion that comes back up afterwards has
# no memory of the job, so the original salt call just hangs forever
# waiting for a return that will never arrive (confirmed hands-on on
# voidnode: the upgrade list included salt-minion, dpkg got killed
# mid-transaction, left grub/corosync/pve-cluster half-configured, and the
# triggering salt command never returned).
#
# A transient unit started via systemd-run gets its own cgroup from the
# start, so it survives salt-minion's restart untouched. Polling it also
# has to tolerate that same restart: any single poll landing exactly during
# the restart window can come back empty, so a blank reading just means
# "keep waiting," not "failed."
run_detached() {
    local flag="$1" target="$2" max_wait="$3" cmd="$4"
    local unit="salt-automation-$$-$RANDOM"

    salt -t 30 $flag "$target" cmd.run "systemd-run --unit=$unit --property=Environment=DEBIAN_FRONTEND=noninteractive -- $cmd" >/dev/null 2>&1

    local elapsed=0
    while [ "$elapsed" -lt "$max_wait" ]; do
        sleep 5
        elapsed=$((elapsed + 5))
        local states
        states=$(salt --out=json --static -t 15 $flag "$target" cmd.run "systemctl show $unit --property=ActiveState --value 2>/dev/null" 2>/dev/null)
        local pending
        pending=$(echo "$states" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print('1')
    sys.exit()
still = [m for m, v in d.items() if not isinstance(v, str) or v.strip() in ('active', 'activating', 'deactivating', '')]
print('1' if still else '0')
" 2>/dev/null)
        [ "$pending" = "0" ] && break
    done
    echo "  (waited up to ${elapsed}s)"

    local results
    results=$(salt --out=json --static -t 20 $flag "$target" cmd.run "systemctl show $unit --property=ExecMainStatus --value 2>/dev/null" 2>/dev/null)
    salt -t 20 $flag "$target" cmd.run "journalctl -u $unit --no-pager 2>/dev/null | tail -n 15" 2>/dev/null | strip_salt_header
    salt -t 20 $flag "$target" cmd.run "systemctl stop $unit 2>/dev/null; systemctl reset-failed $unit 2>/dev/null" >/dev/null 2>&1

    echo "$results" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print('${C_RED}(could not confirm the result on every host)${C_RESET}')
    sys.exit(1)
if not d:
    print('${C_RED}(no host reported back)${C_RESET}')
    sys.exit(1)
rc = 0
for name, status in sorted(d.items()):
    status = (status or '').strip()
    if status == '0':
        print(f'  {name}: ${C_GREEN}ok${C_RESET}')
    else:
        print(f'  {name}: ${C_RED}FAILED (exit {status or \"unknown\"})${C_RESET}')
        rc = 1
sys.exit(rc)
"
}

# --- Step 1: Renovate -----------------------------------------------------

step_renovate() {
    step_header 1 "Merge open Renovate PRs"
    echo "MANUAL — can't be checked or merged from here (gh isn't authenticated in this environment)."
    echo "Go to the repo's Pull Requests tab (or the Renovate dashboard) and merge what you judge safe."

    if ! confirm "Continue once you're done?"; then
        echo "  Skipped."
        return 1
    fi

    echo "  Pulling /srv/voidnode — without this, the rest of this run (and any"
    echo "  highstate) still sees the old files, not what you just merged."
    if ! git -C /srv/voidnode diff --quiet || ! git -C /srv/voidnode diff --cached --quiet; then
        echo "  ${C_RED}WARNING:${C_RESET} /srv/voidnode has uncommitted changes — not pulling automatically."
        echo "  Resolve that by hand, then rerun this step."
        return 1
    fi
    git -C /srv/voidnode pull
}

# --- Step 2: Proxmox VE & Proxmox Backup Server --------------------------

step_proxmox() {
    step_header 2 "New Proxmox VE & Proxmox Backup Server release"
    local targets=("voidnode|Proxmox VE" "pbs|Proxmox Backup Server")
    local unresolved=0

    for entry in "${targets[@]}"; do
        local minion="${entry%%|*}"
        local label="${entry#*|}"

        local json
        json=$(pkg_list_upgrades "" "$minion" 60)

        local relevant
        relevant=$(echo "$json" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin).get('$minion', {})
except Exception:
    print('PARSE_ERROR')
    sys.exit()
if not isinstance(d, dict):
    print('PARSE_ERROR')
    sys.exit()
for name, ver in d.items():
    if name in ('pve-manager', 'proxmox-backup-server') or name.startswith('pve-kernel') or name.startswith('proxmox-kernel'):
        print(f'{name} -> {ver}')
" 2>/dev/null)

        if [ "$relevant" = "PARSE_ERROR" ]; then
            echo "  $label: couldn't check (unreachable or bad result) -- ${C_YELLOW}needs attention${C_RESET}"
            unresolved=1
            continue
        fi

        if [ -z "$relevant" ]; then
            echo "  $label: ${C_GREEN}up to date${C_RESET}"
            continue
        fi

        echo "  $label: ${C_YELLOW}update available${C_RESET}"
        echo "$relevant" | sed 's/^/    /'

        if confirm "    Upgrade $minion now?"; then
            # A full apt upgrade, not just these packages: apt's own dependency
            # resolver pulls in the same wide set regardless of what's asked
            # for (confirmed hands-on — scoping the pkgs= argument here didn't
            # stop it from doing so), so there's no actual narrower command to
            # run. run_detached (not pkg.upgrade) because that set routinely
            # includes salt-minion/salt-common on this host, which restarts
            # itself mid-transaction — see run_detached's own comment.
            #
            # `apt` (not `apt-get`), because plain `apt-get upgrade` never
            # installs new packages: a new kernel build ships as a brand new
            # -signed package, so `apt-get upgrade` just keeps it back
            # instead of installing it. `apt upgrade` installs new
            # dependencies like `apt-get upgrade --with-new-pkgs` would.
            if run_detached "" "$minion" 300 "apt update" \
                && run_detached "" "$minion" 1800 "apt upgrade -y -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef" \
                && run_detached "" "$minion" 300 "apt autoremove -y"; then
                echo "    Done. A reboot may still be needed (kernel/pve-manager) — not handled here."
            else
                unresolved=1
            fi
        else
            echo "    Skipped."
            unresolved=1
        fi
    done

    [ "$unresolved" -eq 0 ]
}

# --- Step 3: OPNsense ------------------------------------------------------

step_opnsense() {
    step_header 3 "OPNsense firmware update"
    echo "MANUAL — OPNsense isn't a Salt minion, nothing to check from here."
    echo "Log into the OPNsense UI and check System > Firmware > Updates yourself."
    confirm "Continue once you're done?"
}

# --- Step 4: Highstate all minions ----------------------------------------

step_highstate() {
    step_header 4 "Highstate all minions"
    echo "Dry run first (test=True, read-only):"
    # wol excluded: unreachable from here (IOT VLAN, default-deny firewall),
    # same as steps 8/9 -- targeting it just wastes the full timeout waiting
    # for a response that never comes.
    salt -t 300 -C 'not L@wol' state.highstate test=True

    if confirm "Diffs above look right — apply the real highstate on all minions now?"; then
        salt -t 300 -C 'not L@wol' state.highstate
    else
        echo "  Skipped."
        return 1
    fi
}

# --- Step 5: Upgrade NetBox itself ----------------------------------------

step_netbox_upgrade() {
    step_header 5 "Upgrade NetBox"
    echo "Not Salt-managed (git.latest breaks on this host) — runs the same manual recipe."
    echo "  cd /opt/netbox && git pull && ./upgrade.sh && systemctl restart netbox netbox-rq"

    if confirm "Run this on netbox now?"; then
        run_remote "" netbox 1800 'cd /opt/netbox && git pull && ./upgrade.sh && systemctl restart netbox netbox-rq'
    else
        echo "  Skipped."
        return 1
    fi
}

# --- Step 6: Populate NetBox from inventory --------------------------------

step_netbox_populate() {
    step_header 6 "Populate NetBox from inventory"
    local data='{"yaml_path": "/opt/netbox/data/inventory.yaml"}'
    local script_cmd="cd /opt/netbox/netbox && /opt/netbox/venv/bin/python manage.py runscript populate_netbox.PopulateNetBox --data '$data'"

    echo "Dry run first (NetBox runs it in a transaction and rolls it back automatically):"
    run_remote "" netbox 120 "$script_cmd"

    if confirm "Apply for real now (--commit)?"; then
        run_remote "" netbox 120 "$script_cmd --commit"
    else
        echo "  Skipped."
        return 1
    fi
}

# --- Step 7: StackStorm sync_descriptions ----------------------------------

step_stackstorm_sync() {
    step_header 7 "Sync Proxmox descriptions (StackStorm)"
    echo "No dry-run for this one — it's a single st2 action, not a module."
    echo "  st2 run st2_voidnode.sync_descriptions"

    if confirm "Run this on stackstorm now?"; then
        run_remote "" stackstorm 120 'st2 run st2_voidnode.sync_descriptions'
    else
        echo "  Skipped."
        return 1
    fi
}

# --- Shared: apt upgrade across a Salt compound target ---------------------

apt_upgrade_group() {
    local target="$1"

    local json
    json=$(pkg_list_upgrades -C "$target" 120)

    local summary
    summary=$(echo "$json" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print('  (could not parse pkg.list_upgrades result)')
    print('ANY_UPDATE=1')
    sys.exit()
any_update = False
for minion, pkgs in sorted(d.items()):
    if not isinstance(pkgs, dict):
        print(f'  {minion}: ${C_YELLOW}unreachable or errored -- check it: {pkgs}${C_RESET}')
        any_update = True
        continue
    if pkgs:
        any_update = True
        print(f'  {minion}: ${C_YELLOW}{len(pkgs)} package(s) upgradable${C_RESET}')
    else:
        print(f'  {minion}: ${C_GREEN}up to date${C_RESET}')
print('ANY_UPDATE=1' if any_update else 'ANY_UPDATE=0')
" 2>/dev/null)

    if [ -z "$summary" ]; then
        echo "  (no result at all -- ${C_YELLOW}needs attention${C_RESET})"
        return 1
    fi

    echo "$summary" | grep -v '^ANY_UPDATE='

    if echo "$summary" | grep -q '^ANY_UPDATE=0'; then
        return 0
    fi

    if confirm "Run the upgrade on all of the above now?"; then
        # run_detached, not pkg.upgrade: any of these hosts can have
        # salt-minion/salt-common in its own upgrade set, which restarts
        # itself mid-transaction and kills a plain cmd.run/pkg.upgrade call
        # along with it (same failure as step 2 — see run_detached's comment).
        # Two separate run_detached calls, not one joined by && — that join would
        # be interpreted by cmd.run's own remote shell before systemd-run ever
        # sees it (systemd-run execs its argument list directly, no shell of its
        # own), so only the first half would actually run under its protection.
        #
        # `apt` (not `apt-get`), because plain `apt-get upgrade` never
        # installs new packages: a new kernel build ships as a brand new
        # -signed package, so `apt-get upgrade` just keeps it back instead
        # of installing it. `apt upgrade` installs new dependencies like
        # `apt-get upgrade --with-new-pkgs` would.
        if run_detached -C "$target" 300 "apt update" \
            && run_detached -C "$target" 1800 "apt upgrade -y -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef"; then
            run_detached -C "$target" 300 "apt autoremove -y"
        else
            return 1
        fi
    else
        echo "  Skipped."
        return 1
    fi
}

# --- Step 8: apt upgrade on VMs ---------------------------------------

step_apt_vms() {
    step_header 8 "apt upgrade on VMs"
    local target="G@virtual:kvm and not L@wol"
    echo "Target: $target (excludes voidnode, the only physical host, and wol, which"
    echo "can't reach saltmaster from the IOT VLAN anyway, but excluded explicitly too)."
    apt_upgrade_group "$target"
}

# --- Step 9: apt upgrade on LXC ----------------------------------------

step_apt_lxc() {
    step_header 9 "apt upgrade on LXC"
    local target="G@virtual:container and not L@wol"
    echo "Target: $target (ollama, openwebui, matomo, unifi right now)."
    apt_upgrade_group "$target"
}

# --- Step 10: Update community-scripts LXC containers ----------------------

step_cs_update() {
    step_header 10 "Update community-scripts LXC containers"
    local target="G@virtual:container and not L@wol"
    echo "Target: $target (ollama, openwebui, matomo, unifi right now)."
    echo "No dry-run — 'update' just does it. Confirmed safe with no TTY: it detects"
    echo "that itself (\"defaulting to silent update mode\") and skips the one"
    echo "interactive bit (an addon-update prompt) instead of hanging."

    if confirm "Run 'update' on all of the above now?"; then
        run_remote -C "$target" 600 'update'
    else
        echo "  Skipped."
        return 1
    fi
}

# --- Step 11: certbot certificates sanity check ----------------------------

step_certbot_check() {
    step_header 11 "certbot certificates sanity check"
    echo "Read-only — just reports, nothing to confirm before acting."

    local any_flag=0
    for minion in revproxy khaddict-vps; do
        echo "  == $minion =="
        local out parsed
        out=$(salt -t 30 "$minion" cmd.run 'certbot certificates 2>/dev/null' 2>/dev/null)
        parsed=$(echo "$out" | python3 -c "
import re, sys
text = sys.stdin.read()
# One block per certificate, parsed independently -- a shared alternation
# regex across VALID/EXPIRED silently dropped the EXPIRED case before.
blocks = re.split(r'(?=Certificate Name:)', text)
found = False
for block in blocks:
    m = re.search(r'Certificate Name:\s*(\S+)', block)
    if not m:
        continue
    found = True
    name = m.group(1)
    exp_m = re.search(r'Expiry Date:\s*(.+)', block)
    exp = exp_m.group(1).strip() if exp_m else '?'
    flag = ''
    if 'EXPIRED' in exp:
        flag = '  ${C_RED}<-- EXPIRED${C_RESET}'
    else:
        days_m = re.search(r'VALID:\s*(-?\d+)\s*days', exp)
        if days_m:
            if int(days_m.group(1)) < 14:
                flag = '  ${C_YELLOW}<-- renews soon, check it${C_RESET}'
        else:
            flag = '  ${C_RED}<-- unparsable${C_RESET}'
    print(f'    {name}: {exp}{flag}')
if not found:
    print('    (no certs found, or host unreachable)')
" 2>/dev/null)
        if [ -z "$parsed" ]; then
            echo "    (couldn't parse output)"
            any_flag=1
        else
            echo "$parsed"
            echo "$parsed" | grep -q '<--' && any_flag=1
        fi
    done

    confirm "Continue?" || true
    return "$any_flag"
}

# --- Step 12: Test VPS failover page ---------------------------------------

step_vps_failover() {
    step_header 12 "Test VPS failover page"
    echo "Plan: stop haproxy on revproxy -> curl https://khaddict.com/ until the"
    echo "fallback page shows (title 'Unavailable | khaddict') -> restart haproxy"
    echo "-> curl until it's gone again. haproxy is restarted unconditionally at"
    echo "the end regardless of what the checks find — never left down."

    if ! confirm "Stop HAProxy on revproxy now and run this test?"; then
        echo "  Skipped."
        return 0
    fi

    echo "  Stopping haproxy..."
    salt -t 30 'revproxy' service.stop haproxy

    echo "  Waiting for the fallback page..."
    local fallback_seen=0 i
    for i in 1 2 3 4 5 6; do
        sleep 2
        if curl -sSL --max-time 5 https://khaddict.com/ 2>/dev/null | grep -q "Unavailable | khaddict"; then
            fallback_seen=1
            break
        fi
    done

    if [ "$fallback_seen" -eq 1 ]; then
        echo "  ${C_GREEN}OK:${C_RESET} fallback page confirmed serving."
    else
        echo "  ${C_RED}WARNING:${C_RESET} fallback page never showed up within 12s of stopping haproxy."
    fi

    echo "  Restarting haproxy (unconditional)..."
    salt -t 30 'revproxy' service.start haproxy

    echo "  Waiting for recovery..."
    local recovered=0
    for i in 1 2 3 4 5 6 7 8 9 10; do
        sleep 2
        if ! curl -sSL --max-time 5 https://khaddict.com/ 2>/dev/null | grep -q "Unavailable | khaddict"; then
            recovered=1
            break
        fi
    done

    if [ "$recovered" -eq 1 ]; then
        echo "  ${C_GREEN}OK:${C_RESET} real site confirmed serving again."
    else
        echo "  ${C_RED}WARNING:${C_RESET} still seeing the fallback page after 20s — check haproxy on revproxy by hand."
    fi

    echo "  haproxy status on revproxy:"
    salt -t 20 'revproxy' cmd.run 'systemctl is-active haproxy' 2>&1 | sed 's/^/    /'

    [ "$fallback_seen" -eq 1 ] && [ "$recovered" -eq 1 ]
}

# --- Step 13: New Talos OS release -----------------------------------------

step_talos_check() {
    step_header 13 "New Talos OS release"
    echo "Report only. The actual upgrade is never done by this script — it's done by"
    echo "hand, node by node, following documentation/KUBERNETES-UPGRADE.md, verifying"
    echo "each node before moving to the next. Reminder from that doc: don't skip minor"
    echo "versions — go one at a time if the gap is more than one."

    local node_ips
    node_ips=$(salt -t 30 'kcli' cmd.run "kubectl get nodes -o wide --no-headers | awk '{print \$6}'" 2>/dev/null | strip_salt_header | tr -d ' ' | tr '\n' ',' | sed 's/,$//')

    local running
    running=$(salt -t 30 'kcli' cmd.run "talosctl version -n $node_ips --short 2>/dev/null | grep 'Tag:' | awk '{print \$2}' | sort -u" 2>/dev/null | strip_salt_header | sed 's/^ *//')

    local latest
    latest=$(latest_github_release siderolabs/talos)

    echo "  Running (per node): $(echo "$running" | tr '\n' ' ')"
    echo "  Latest release:     $latest"

    if [ -z "$running" ] || [ -z "$latest" ]; then
        echo "  -> ${C_YELLOW}Couldn't check — needs attention.${C_RESET}"
        confirm "Continue?" || true
        return 1
    fi

    local update_available=0
    if echo "$running" | grep -Fqvx "$latest"; then
        echo "  -> ${C_YELLOW}Update available.${C_RESET}"
        update_available=1
    else
        echo "  -> ${C_GREEN}Up to date.${C_RESET}"
    fi

    confirm "Continue?" || true
    return "$update_available"
}

# --- Step 14: New Kubernetes release ---------------------------------------

step_k8s_check() {
    step_header 14 "New Kubernetes release"
    echo "Report only. The apt repo pin tracks a minor line (role/kcli/files/kubernetes.sources),"
    echo "so a patch bump doesn't need a pin change, but kubelet/kubeadm/kubectl still need an"
    echo "explicit upgrade, done by hand following documentation/KUBERNETES-UPGRADE.md —"
    echo "never this script. Reminders from that doc: upgrade one minor version at a time,"
    echo "and confirm talosctl/Talos on every node actually supports the target first —"
    echo "upgrade-k8s refuses versions it doesn't know about."

    local running
    running=$(salt -t 30 'kcli' cmd.run "kubectl version 2>/dev/null | grep 'Server Version:' | awk '{print \$3}'" 2>/dev/null | strip_salt_header | sed 's/^ *//')

    local latest
    latest=$(latest_github_release kubernetes/kubernetes)

    echo "  Running: $running"
    echo "  Latest:  $latest"

    if [ -z "$running" ] || [ -z "$latest" ]; then
        echo "  -> ${C_YELLOW}Couldn't check — needs attention.${C_RESET}"
        confirm "Continue?" || true
        return 1
    fi

    local update_available=0
    if [ "$running" != "$latest" ]; then
        echo "  -> ${C_YELLOW}Update available.${C_RESET}"
        update_available=1
    else
        echo "  -> ${C_GREEN}Up to date.${C_RESET}"
    fi

    confirm "Continue?" || true
    return "$update_available"
}

# --- Step 15: Helm apt mirror up to date -----------------------------------

step_helm_check() {
    step_header 15 "Helm apt mirror up to date"

    local json
    json=$(pkg_list_upgrades "" kcli 30)

    local new_version
    new_version=$(echo "$json" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin).get('kcli', {})
except Exception:
    print('PARSE_ERROR')
    sys.exit()
if not isinstance(d, dict):
    print('PARSE_ERROR')
    sys.exit()
print(d.get('helm', ''))
" 2>/dev/null)

    if [ "$new_version" = "PARSE_ERROR" ]; then
        echo "  helm: couldn't check (unreachable or bad result) -- ${C_YELLOW}needs attention${C_RESET}"
        return 1
    fi

    if [ -z "$new_version" ]; then
        echo "  helm: ${C_GREEN}up to date${C_RESET}"
        return 0
    fi

    echo "  helm: update available -> $new_version"

    if confirm "Upgrade helm on kcli now?"; then
        salt --out=json --static -t 120 'kcli' pkg.upgrade pkgs='["helm"]' 2>/dev/null | check_pkg_action
    else
        echo "  Skipped."
        return 1
    fi
}

# --- Step 16: Run argocd.sh if ArgoCD was bumped ---------------------------

step_argocd_bootstrap() {
    step_header 16 "Run argocd.sh if ArgoCD's version was bumped"

    local pinned
    pinned=$(grep -oP '^VERSION="\K[^"]+' /srv/voidnode/role/kcli/files/bootstrap/argocd.sh 2>/dev/null)

    local deployed
    deployed=$(salt -t 30 'kcli' cmd.run "helm list -n argocd -o json" 2>/dev/null \
        | strip_salt_header | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    print(d[0]['chart'].removeprefix('argo-cd-') if d else '')
except Exception:
    print('PARSE_ERROR')
" 2>/dev/null)

    echo "  Pinned (argocd.sh):     $pinned"
    echo "  Deployed (in cluster): $deployed"

    if [ -z "$pinned" ]; then
        echo "  -> ${C_YELLOW}Couldn't read the pin from argocd.sh -- needs attention.${C_RESET}"
        return 1
    fi
    if [ -z "$deployed" ] || [ "$deployed" = "PARSE_ERROR" ]; then
        echo "  -> ${C_YELLOW}Couldn't read the deployed chart version -- needs attention.${C_RESET}"
        return 1
    fi

    if [ "$pinned" = "$deployed" ]; then
        echo "  -> ${C_GREEN}Already matches, nothing to run.${C_RESET}"
        return 0
    fi

    echo "  -> ${C_YELLOW}Mismatch — argocd.sh was never (re)run for this bump.${C_RESET}"
    if confirm "Run /root/bootstrap/argocd.sh on kcli now?"; then
        run_remote "" kcli 600 '/root/bootstrap/argocd.sh'
    else
        echo "  Skipped."
        return 1
    fi
}

# --- Step 17: Hard refresh ArgoCD + check out-of-sync ----------------------

step_argocd_sync_check() {
    step_header 17 "Hard refresh ArgoCD + check out-of-sync"
    echo "No 'argocd' CLI installed — this goes through kubectl directly."

    local json
    json=$(salt -t 30 'kcli' cmd.run "kubectl -n argocd get applications -o json" 2>/dev/null | strip_salt_header)

    local report
    report=$(echo "$json" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print('PARSE_ERROR')
    sys.exit()
problems = []
for item in d.get('items', []):
    name = item['metadata']['name']
    sync = item.get('status', {}).get('sync', {}).get('status', '?')
    health = item.get('status', {}).get('health', {}).get('status', '?')
    flag = '' if sync == 'Synced' and health == 'Healthy' else '  ${C_YELLOW}<-- needs attention${C_RESET}'
    print(f'  {name}: sync={sync} health={health}{flag}')
    if flag:
        problems.append(name)
print('PROBLEMS=' + ','.join(problems))
" 2>/dev/null)

    if echo "$report" | grep -q '^PARSE_ERROR$'; then
        echo "  ${C_YELLOW}Couldn't fetch/parse ArgoCD applications -- needs attention.${C_RESET}"
        return 1
    fi

    echo "$report" | grep -v '^PROBLEMS='
    local problems
    problems=$(echo "$report" | grep '^PROBLEMS=' | sed 's/^PROBLEMS=//')

    if [ -z "$problems" ]; then
        echo "  -> ${C_GREEN}All synced and healthy.${C_RESET}"
        return 0
    fi

    if confirm "Hard-refresh the flagged app(s) now (annotate for refresh, no CLI needed)?"; then
        local IFS=','
        local app
        local ok=0
        for app in $problems; do
            run_remote "" kcli 30 "kubectl -n argocd annotate application $app argocd.argoproj.io/refresh=hard --overwrite" || ok=1
        done
        return "$ok"
    else
        echo "  Skipped."
        return 1
    fi
}

# --- Step 18: Billing -------------------------------------------------

step_billing() {
    step_header 18 "Infomaniak renewal & payment status"
    echo "MANUAL — no account access from here."
    echo "Check the Infomaniak dashboard yourself (VPS, kDrive, domain renewal, invoices)."
    confirm "Continue once you're done?"
}

# --- Step 19: Reboot voidnode -----------------------------------------

step_reboot_voidnode() {
    step_header 19 "Reboot voidnode"
    echo "MANUAL, always — this is the hypervisor, everything else runs on it."
    echo "Only once every step above is actually done, not just confirmed through."
    echo "Never triggered by this script."
    confirm "Continue (you've rebooted it, or you're deliberately deferring it)?"
}

# --- Dispatch ---------------------------------------------------------

STEPS=(step_renovate step_proxmox step_opnsense step_highstate step_netbox_upgrade step_netbox_populate step_stackstorm_sync step_apt_vms step_apt_lxc step_cs_update step_certbot_check step_vps_failover step_talos_check step_k8s_check step_helm_check step_argocd_bootstrap step_argocd_sync_check step_billing step_reboot_voidnode)

STEP_LABELS=(
    "Merge open Renovate PRs"
    "New Proxmox VE & PBS release"
    "OPNsense firmware update"
    "Highstate all minions"
    "Upgrade NetBox"
    "Populate NetBox from inventory"
    "Sync Proxmox descriptions (StackStorm)"
    "apt upgrade on VMs"
    "apt upgrade on LXC"
    "Update community-scripts LXC containers"
    "certbot certificates sanity check"
    "Test VPS failover page"
    "New Talos OS release"
    "New Kubernetes release"
    "Helm apt mirror up to date"
    "Run argocd.sh if ArgoCD was bumped"
    "Hard refresh ArgoCD + check out-of-sync"
    "Infomaniak renewal & payment status"
    "Reboot voidnode"
)

main() {
    if [ $# -eq 0 ]; then
        local results=()
        local s
        for s in "${STEPS[@]}"; do
            "$s"
            results+=("$?")
            echo
        done

        echo "${C_CYAN}${C_BOLD}==============================================${C_RESET}"
        echo "${C_CYAN}${C_BOLD}Summary${C_RESET}"
        echo "${C_CYAN}${C_BOLD}==============================================${C_RESET}"
        local i
        for i in "${!STEPS[@]}"; do
            local tag="${C_GREEN}ok${C_RESET}"
            [ "${results[$i]}" -ne 0 ] && tag="${C_YELLOW}needs attention${C_RESET}"
            printf "  %2d. %-42s %s\n" "$((i + 1))" "${STEP_LABELS[$i]}" "$tag"
        done
    else
        if ! [[ "$1" =~ ^[0-9]+$ ]]; then
            echo "Unknown step: $1 (have 1..${#STEPS[@]})" >&2
            exit 2
        fi
        local idx=$(( $1 - 1 ))
        if [ "$idx" -lt 0 ] || [ "$idx" -ge "${#STEPS[@]}" ]; then
            echo "Unknown step: $1 (have 1..${#STEPS[@]})" >&2
            exit 2
        fi
        "${STEPS[$idx]}"
        local rc=$?
        echo "=== Run finished $(date -Is) ==="
        return "$rc"
    fi
    echo "=== Run finished $(date -Is) ==="
}

main "$@"
