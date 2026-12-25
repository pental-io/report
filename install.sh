#!/bin/sh
# Pental Report installer: https://pental.io/report
#
# Installs Pental Report with Docker and opens it, or updates the one already
# here. Your settings (.env) and your data (Docker volumes) are kept by an
# update.
#
#   curl -fsSL https://pental.io/report/install.sh | sh
#   curl -fsSL https://pental.io/report/install.sh | sh -s -- --tailscale
#   curl -fsSL https://pental.io/report/install.sh | sh -s -- --domain reports.yourfirm.com
#
# It tells pental.io when it has installed or updated Pental Report, or at
# which step it stopped and why, and the app says once a day that it is running: a
# random ID made here, the version, the system and the processor (and, from the
# app, how it updates), and nothing else. --no-telemetry, or TELEMETRY=off in
# .env, turns all of it off.
#
# Copyright (c) Pental Limited.
# SPDX-License-Identifier: AGPL-3.0-only
set -eu

VERSION="0.1.59"
REPO="pental-io/report"
IMAGE="ghcr.io/pental-io/report"

usage() {
  cat <<'USAGE'
Pental Report installer

  curl -fsSL https://pental.io/report/install.sh | sh -s -- [options]

  --tailscale      for your team, privately: shared on your Tailscale network
                   at https://<this computer>.<your tailnet>.ts.net
  --domain NAME    serve it over HTTPS at NAME (its DNS must point here,
                   with ports 80 and 443 open)
  --local          this computer only, at http://localhost (the default)
  --dir PATH       where it lives (default ~/pental-report, /opt/pental-report as root)
  --version X.Y.Z  a release other than this installer's
  --yes            ask nothing, take the defaults
  --no-open        leave the browser closed at the end
  --no-auto-update leave updating to you: Pental Report says when a release
                   is out, with this command to run
  --no-telemetry   tell pental.io nothing: not that it was installed, and not,
                   from the app, that it is running
USAGE
}

# ── Options ────────────────────────────────────────────────────────────────
DOMAIN_ARG=""; MODE=""; DIR="${PENTAL_REPORT_DIR:-}"; YES=0; OPEN=1; AUTO_ARG=""; COUNT=1; OFF_NOW=0
while [ $# -gt 0 ]; do
  case "$1" in
    --domain) DOMAIN_ARG="${2:-}"; MODE=domain; shift; [ $# -gt 0 ] && shift ;;
    --domain=*) DOMAIN_ARG="${1#*=}"; MODE=domain; shift ;;
    --local) MODE=local; shift ;;
    --tailscale) MODE=tailscale; shift ;;
    --dir) DIR="${2:-}"; shift; [ $# -gt 0 ] && shift ;;
    --dir=*) DIR="${1#*=}"; shift ;;
    --version) VERSION="${2:-}"; shift; [ $# -gt 0 ] && shift ;;
    --version=*) VERSION="${1#*=}"; shift ;;
    --yes|-y) YES=1; shift ;;
    --no-open) OPEN=0; shift ;;
    --no-auto-update) AUTO_ARG=0; shift ;;
    --auto-update) AUTO_ARG=1; shift ;;
    --no-telemetry) COUNT=0; OFF_NOW=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
done
VERSION="${VERSION#v}"
if [ -z "$DIR" ]; then
  if [ "$(id -u)" = 0 ]; then DIR=/opt/pental-report; else DIR="$HOME/pental-report"; fi
fi
LOG="${TMPDIR:-/tmp}/pental-report-install.log"
: > "$LOG"

# ── Counting installs ──────────────────────────────────────────────────────
# So Pental knows how many use Pental Report, the installer tells pental.io
# when it has finished (installed, or updated) or stopped, and at which step,
# with this install's random ID (INSTALL_ID in .env, made here), the version,
# the system and the processor. Nothing else, and pental.io keeps no address.
# --no-telemetry, PENTAL_REPORT_TELEMETRY=off or DO_NOT_TRACK=1 sends nothing
# and writes TELEMETRY=off to .env, which keeps it so, here and in the app
# (it says once a day that it is running otherwise: server/lib/usage.js).
COUNT_URL="${PENTAL_REPORT_TELEMETRY_URL:-https://pental.io/api/report/ping}"
case "$(printf '%s' "${PENTAL_REPORT_TELEMETRY:-}" | tr 'A-Z' 'a-z')" in off|0|false|no) COUNT=0; OFF_NOW=1 ;; esac
case "$(printf '%s' "${DO_NOT_TRACK:-}" | tr 'A-Z' 'a-z')" in 1|true|yes) COUNT=0; OFF_NOW=1 ;; esac
STAGE=system
INSTALL_ID=""
if [ -r "$DIR/.env" ]; then
  # On as the app reads it: empty, on, 1, true or yes; anything else is off.
  case "$(sed -n 's/^TELEMETRY=//p' "$DIR/.env" 2>/dev/null | tail -n 1 | tr -d "\"' \r" | tr 'A-Z' 'a-z')" in ''|on|1|true|yes) ;; *) COUNT=0 ;; esac
  INSTALL_ID=$(sed -n 's/^INSTALL_ID=//p' "$DIR/.env" 2>/dev/null | tail -n 1 | tr -d "\"' \r" | tr 'A-F' 'a-f')
fi
uuid_ok() { case "$1" in *[!0-9a-f-]*|'') return 1 ;; ????????-????-????-????-????????????) return 0 ;; *) return 1 ;; esac; }
new_id() {
  _u=""
  if [ -r /proc/sys/kernel/random/uuid ]; then _u=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || true); fi
  if [ -z "$_u" ] && command -v uuidgen >/dev/null 2>&1; then _u=$(uuidgen 2>/dev/null || true); fi
  if [ -z "$_u" ]; then
    _u=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n' | sed 's/^\(.\{8\}\)\(.\{4\}\)\(.\{4\}\)\(.\{4\}\)\(.\{12\}\)$/\1-\2-\3-\4-\5/' || true)
  fi
  printf '%s' "$_u" | tr 'A-F' 'a-f'
}
uuid_ok "$INSTALL_ID" || INSTALL_ID=$(new_id)
uuid_ok "$INSTALL_ID" || INSTALL_ID=""
_jstr() { if [ -n "$1" ]; then printf '"%s"' "$1"; else printf 'null'; fi; }
send_count() {
  # send_count installed|updated|failed: one request, five seconds at most,
  # and whatever happens to it the installer carries on as it was.
  [ "$COUNT" = 1 ] && [ -n "$INSTALL_ID" ] || return 0
  _v=""; case "$VERSION" in *[!0-9.]*|'') ;; *.*.*) _v="$VERSION" ;; esac
  _o=""; case "$(uname -s 2>/dev/null)" in Linux) _o=linux ;; Darwin) _o=macos ;; esac
  _a=""; case "$(uname -m 2>/dev/null)" in x86_64|amd64) _a=x64 ;; aarch64|arm64) _a=arm64 ;; '') ;; *) _a=other ;; esac
  _s=""; [ "$1" = failed ] && _s="$STAGE"
  _b=$(printf '{"event":"%s","id":"%s","version":%s,"os":%s,"arch":%s,"stage":%s}' "$1" "$INSTALL_ID" "$(_jstr "$_v")" "$(_jstr "$_o")" "$(_jstr "$_a")" "$(_jstr "$_s")")
  if command -v curl >/dev/null 2>&1; then
    curl -fsS -m 5 -o /dev/null -X POST -H 'Content-Type: application/json' --data "$_b" "$COUNT_URL" >/dev/null 2>&1 || true
  elif command -v wget >/dev/null 2>&1; then
    wget -q -T 5 --tries=1 -O /dev/null --header='Content-Type: application/json' --post-data="$_b" "$COUNT_URL" >/dev/null 2>&1 || true
  fi
  return 0
}

# ── How it looks ───────────────────────────────────────────────────────────
UTF=0
case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in *UTF-8*|*utf-8*|*UTF8*|*utf8*) UTF=1 ;; esac
[ "$(uname -s)" = Darwin ] && UTF=1
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; then
  E=$(printf '\033'); B="$E[1m"; D="$E[2m"; R="$E[0m"; RED="$E[38;5;124m"; OK="$E[38;5;35m"; WARN="$E[38;5;178m"; TTY=1
else
  E=""; B=""; D=""; R=""; RED=""; OK=""; WARN=""; TTY=0
fi
if [ $UTF = 1 ]; then TICK="✓"; CROSS="✗"; DOT="•"; ARROW="›"; BAR="│"; TOP="╭"; BOT="╰"; H="─"
else TICK="+"; CROSS="x"; DOT="*"; ARROW=">"; BAR="|"; TOP="+"; BOT="+"; H="-"; fi

say()  { printf '%s\n' "$*"; }
step() { printf '  %s%s%s %s\n' "$OK" "$TICK" "$R" "$*"; }
note() { printf '  %s%s %s%s\n' "$D" "$DOT" "$*" "$R"; }
warn() { printf '  %s!%s %s\n' "$WARN" "$R" "$*"; }
fail() {
  printf '\n  %s%s%s %s%s%s\n' "$RED" "$CROSS" "$R" "$B" "$1" "$R" >&2
  shift
  for l in "$@"; do printf '    %s\n' "$l" >&2; done
  if [ -s "$LOG" ]; then
    printf '\n    %sThe last of what it said:%s\n' "$D" "$R" >&2
    tail -n 12 "$LOG" | sed 's/^/      /' >&2
    printf '    %sAll of it: %s%s\n' "$D" "$LOG" "$R" >&2
  fi
  printf '\n' >&2
  send_count failed
  exit 1
}

# Asking works when the script is piped in, through the terminal itself. With
# no terminal to ask (--yes, or run by another program) the default is taken.
can_ask() { [ $YES = 0 ] && { [ -t 0 ] || ( : < /dev/tty ) 2>/dev/null; }; }
ask() {
  # ask VAR "Question" default
  _q="$2"; _d="${3:-}"; _a=""
  if ! can_ask; then eval "$1=\$_d"; return 0; fi
  printf '  %s%s%s %s ' "$RED" "$ARROW" "$R" "$_q"
  if [ -t 0 ]; then read -r _a || _a=""; else read -r _a < /dev/tty || _a=""; fi
  [ -n "$_a" ] || _a="$_d"
  eval "$1=\$_a"
}

# run "Label" command...: what the command says goes to the log, a spinner
# with the label to the screen.
run() {
  _label="$1"; shift
  if [ $TTY = 0 ]; then
    note "$_label"
    "$@" >>"$LOG" 2>&1
    return $?
  fi
  "$@" >>"$LOG" 2>&1 &
  _pid=$!
  if [ $UTF = 1 ]; then _frames="⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏"; else _frames="| / - \\"; fi
  while kill -0 "$_pid" 2>/dev/null; do
    for _f in $_frames; do
      kill -0 "$_pid" 2>/dev/null || break
      printf '\r  %s%s%s %s' "$RED" "$_f" "$R" "$_label"
      sleep 0.1
    done
  done
  printf '\r%s[K' "$E"
  wait "$_pid"
}
# The same, tried again a little later when it fails (three times in all): a
# download from Docker Hub or GitHub can fail once and work the next time.
run_again() {
  _n=1
  while :; do
    run "$@" && return 0
    [ $_n -lt 3 ] || return 1
    printf 'Trying again (%s of 3).\n' "$((_n + 1))" >>"$LOG"
    sleep $((5 * _n)); _n=$((_n + 1))
  done
}

say ""
printf '  %s%sPENTAL%s  %sReport%s  %s%s%s\n' "$B" "$RED" "$R" "$B" "$R" "$D" "$VERSION" "$R"
printf '  %sFree, open-source penetration test reporting, on your own server.%s\n' "$D" "$R"
say ""

# ── Docker ─────────────────────────────────────────────────────────────────
OS=$(uname -s)
case "$OS" in
  Linux|Darwin) ;;
  *) fail "This installer is for Linux and macOS." "On Windows, run this in PowerShell instead:" "irm https://pental.io/report/install.ps1 | iex" ;;
esac
if command -v curl >/dev/null 2>&1; then GET="curl -fsSL"
elif command -v wget >/dev/null 2>&1; then GET="wget -qO-"
else fail "curl or wget is needed to download Pental Report."; fi
command -v tar >/dev/null 2>&1 || fail "tar is needed to unpack Pental Report."

SUDO=""
[ "$(id -u)" = 0 ] || { command -v sudo >/dev/null 2>&1 && SUDO="sudo"; }

# What Docker asks of those who use Docker Desktop, said before it is installed.
docker_terms() {
  note 'Docker Desktop is free for personal use, education, non-commercial open source and'
  note 'businesses with fewer than 250 employees and under $10 million a year; others need'
  note 'a paid Docker subscription. Installing it here accepts its terms:'
  note 'https://www.docker.com/legal/docker-subscription-service-agreement'
}
# Installing is asked, or given with --yes: never taken for granted. With no
# terminal to ask, and no --yes, it stops and says how.
want_install() {
  # want_install "Question" "where to get it by hand"
  if [ $YES = 1 ]; then WANT=y
  elif can_ask; then ask WANT "$1" "y"
  else STAGE=docker_no; fail "Docker is not installed." "Install it from $2," "or run this again with --yes to have it installed for you."; fi
  case "$WANT" in [nN]*) STAGE=docker_no; fail "Pental Report runs in Docker." "Install it from $2, then run this again." ;; esac
}
# A Mac's Docker Desktop keeps its docker command in folders of its own, which
# a new terminal finds and this one may not: they are added to the PATH here,
# after whatever docker is found first already.
mac_path() {
  for _d in "$HOME/.docker/bin" /Applications/Docker.app/Contents/Resources/bin "$HOME/Applications/Docker.app/Contents/Resources/bin"; do
    if [ -x "$_d/docker" ]; then case ":$PATH:" in *":$_d:"*) ;; *) PATH="$PATH:$_d"; export PATH ;; esac; fi
  done
}
mac_app() { [ -d /Applications/Docker.app ] || [ -d "$HOME/Applications/Docker.app" ]; }
mac_running() { pgrep -f 'Docker.app/Contents/MacOS' >/dev/null 2>&1; }
# Docker Desktop for a Mac, from Docker: its disk image, checked to be signed
# by Docker, put in Applications by its own installer (with your password,
# asked for once), its terms accepted there as said above.
mac_install_docker() {
  case "$(uname -m)" in arm64|aarch64) _arch=arm64 ;; *) _arch=amd64 ;; esac
  _url="https://desktop.docker.com/mac/main/$_arch/Docker.dmg"
  _tmp=$(mktemp -d "${TMPDIR:-/tmp}/pental-report-docker.XXXXXX")
  _dmg="$_tmp/Docker.dmg"; _mnt="$_tmp/Docker"; _rc=0
  _gone() { hdiutil detach "$_mnt" -quiet >>"$LOG" 2>&1 || hdiutil detach "$_mnt" -force >>"$LOG" 2>&1 || true; rm -rf "$_tmp"; }
  if command -v curl >/dev/null 2>&1; then _dl="curl -fsSL --retry 3 --retry-delay 5 -o"; else _dl="wget -q --tries=3 -O"; fi
  run "Downloading Docker Desktop" $_dl "$_dmg" "$_url" \
    || { rm -rf "$_tmp"; STAGE=docker_download; fail "Docker Desktop could not be downloaded." "From $_url" "Check this computer can reach desktop.docker.com, then try again."; }
  mkdir -p "$_mnt"
  run "Opening it" hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$_mnt" "$_dmg" \
    || { _gone; STAGE=docker_install; fail "Docker Desktop's disk image could not be opened." "Install it from https://www.docker.com/products/docker-desktop/, then run this again."; }
  if ! run "Checking it is Docker's own" codesign --verify --deep --strict "$_mnt/Docker.app" \
    || ! codesign -dv --verbose=2 "$_mnt/Docker.app" 2>&1 | grep -q '^Authority=Developer ID Application: Docker'; then
    _gone; STAGE=docker_signature
    fail "The Docker Desktop that was downloaded is not signed by Docker, so it was not installed." "From $_url" "Try again. If it says this again, install Docker Desktop from https://www.docker.com/products/docker-desktop/."
  fi
  note "Your password is asked for once, to put Docker Desktop in Applications."
  sudo -v || { _gone; STAGE=docker_permission; fail "Docker Desktop was not installed: it needs an administrator's password." "Run this again as an administrator of this Mac, or install Docker Desktop from https://www.docker.com/products/docker-desktop/."; }
  run "Installing Docker Desktop, which takes a few minutes" sudo "$_mnt/Docker.app/Contents/MacOS/install" --accept-license --user="$(id -un)" || _rc=$?
  _gone
  { [ "$_rc" = 0 ] && mac_app; } || { STAGE=docker_install; fail "Docker Desktop could not be installed." "Install it from https://www.docker.com/products/docker-desktop/, then run this again."; }
  step "Docker Desktop installed"
}

# 2052: DOCKER ON ANY LINUX. Docker's own installer (get.docker.com) knows
# Ubuntu, Debian, Raspberry Pi OS, Fedora, CentOS, RHEL, Rocky, Alma and Oracle
# Linux, and a system that says it is one of them, and stops on the rest (Kali,
# Arch, Amazon Linux, openSUSE, Alpine and others). Where it stops, Docker comes
# from this system's own packages, or for RHEL and what is built from it
# (whose packages have none) from Docker's own repository (2348). A new
# server's first updates can hold the package manager for some minutes: waited
# for, and the install tried again.
OS_RELEASE=/etc/os-release
APT_SOURCES=/etc/apt/sources.list.d
PKG_LOCKS="/var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock"
CLI_PLUGINS=/usr/local/lib/docker/cli-plugins
YUM_REPOS=/etc/yum.repos.d
APK_REPOS=/etc/apk/repositories
MEMINFO=/proc/meminfo
os_ids() { [ -r "$OS_RELEASE" ] && ( . "$OS_RELEASE"; printf ' %s %s ' "${ID:-}" "${ID_LIKE:-}" ) | tr '[:upper:]' '[:lower:]'; }
# Another install holding the package manager, where fuser can tell.
pkg_locked() {
  command -v fuser >/dev/null 2>&1 || return 1
  for _l in $PKG_LOCKS; do
    [ -e "$_l" ] && $SUDO fuser "$_l" >/dev/null 2>&1 && return 0
  done
  return 1
}
# Until it lets go (ten minutes at most), or two minutes where that cannot be told.
pkg_wait() {
  if command -v fuser >/dev/null 2>&1; then _i=0; while pkg_locked && [ $_i -lt 300 ]; do sleep 2; _i=$((_i + 1)); done
  else sleep 120; fi
  return 0
}
# Whether this Linux is one whose own Docker this installer knows.
pkg_docker_known() { case "$(os_ids)" in *" amzn "*|*" rhel "*|*" centos "*|*" rocky "*|*" almalinux "*|*" ol "*|*" fedora "*|*" debian "*|*" ubuntu "*|*" arch "*|*" suse "*|*" opensuse "*|*" alpine "*) return 0 ;; esac; return 1; }
# Debian and what is like it (Kali, Mint, Pop!_OS and others): docker.io. Where
# Docker's installer has left its own source for a release Docker does not
# publish (Kali's), the package lists cannot be read: that source is set aside
# (renamed, not deleted), and they are read again.
apt_docker() {
  _src="$APT_SOURCES/docker.list"
  if ! $SUDO sh -c 'apt-get update -qq'; then
    if [ -f "$_src" ] && grep -q 'download\.docker\.com' "$_src" && $SUDO mv "$_src" "$_src.pental-report-off"; then
      $SUDO sh -c 'apt-get update -qq' || true
    fi
    # (2348) Another source that cannot be read (the CD-ROM a system was
    # installed from, a repository gone, or one whose key has expired) leaves
    # the others read: Docker is installed from them.
    printf 'A package source could not be read: installing from the others.\n' >>"$LOG"
  fi
  $SUDO sh -c 'DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker.io'
}
# (2348) RHEL and what is built from it (Rocky Linux, AlmaLinux, Oracle Linux,
# CentOS Stream), whose own packages have no Docker: Docker's own, from its
# repository, as Docker's guide installs them. Where Podman's runc stands in
# the way (Docker's installer stops there), Docker's guide removes Podman's
# first: dnf replaces what is in the way (--allowerasing).
rhel_docker() {
  _repo=https://download.docker.com/linux/centos/docker-ce.repo
  [ "$( (. "$OS_RELEASE"; printf '%s' "${ID:-}") 2>/dev/null)" = rhel ] && _repo=https://download.docker.com/linux/rhel/docker-ce.repo
  _rt=$(mktemp) || return 1
  $GET "$_repo" > "$_rt" && [ -s "$_rt" ] && $SUDO mkdir -p "$YUM_REPOS" && $SUDO cp "$_rt" "$YUM_REPOS/docker-ce.repo"
  _rr=$?; rm -f "$_rt"; [ $_rr = 0 ] || return 1
  if command -v dnf >/dev/null 2>&1; then
    $SUDO dnf install -y --allowerasing docker-ce docker-ce-cli containerd.io docker-compose-plugin
  else
    $SUDO yum install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
  fi
}
# (2348) Alpine: Docker is in its community repository, which a new system can
# have turned off (its line there, but commented out): turned on, this
# release's alone, and the install tried again.
apk_docker() {
  $SUDO apk add --no-cache docker && return 0
  grep -Eq '^[[:space:]]*#[[:space:]]*https?://[^[:space:]]*/v[0-9][0-9.]*/community[[:space:]]*$' "$APK_REPOS" 2>/dev/null || return 1
  $SUDO sed -i -E 's|^[[:space:]]*#[[:space:]]*(https?://[^[:space:]]*/v[0-9][0-9.]*/community)[[:space:]]*$|\1|' "$APK_REPOS" || return 1
  printf 'Alpine community repository turned on (%s).\n' "$APK_REPOS" >>"$LOG"
  $SUDO apk update && $SUDO apk add --no-cache docker
}
# (2348) Arch: where its package lists are older than its mirrors (they no
# longer have the versions the lists name), read again and tried again.
pacman_docker() {
  $SUDO pacman -S --noconfirm --needed "$@" && return 0
  $SUDO pacman -Sy --noconfirm --needed "$@"
}
# This system's own Docker, and Compose where its packages have it (a Compose
# they do not have does not keep Docker from being installed).
pkg_docker() {
  case "$(os_ids)" in
    *" amzn "*) if command -v dnf >/dev/null 2>&1; then $SUDO dnf install -y docker; else $SUDO yum install -y docker; fi ;;
    *" rhel "*|*" centos "*|*" rocky "*|*" almalinux "*|*" ol "*) rhel_docker ;;
    *" fedora "*) $SUDO dnf install -y moby-engine && { $SUDO dnf install -y docker-compose || true; } ;;
    *" debian "*|*" ubuntu "*) apt_docker ;;
    *" arch "*) pacman_docker docker && { $SUDO pacman -S --noconfirm --needed docker-compose || true; } ;;
    *" suse "*|*" opensuse "*) $SUDO zypper --non-interactive install docker && { $SUDO zypper --non-interactive install docker-compose || true; } ;;
    *" alpine "*) apk_docker && { $SUDO apk add --no-cache docker-cli-compose || true; } ;;
    *) return 1 ;;
  esac
}
# Docker's installer, downloaded whole before it is run: a download that fails
# is a failure, not an empty script that does nothing.
get_docker() {
  _gd=$(mktemp) || return 1
  $GET https://get.docker.com > "$_gd" && [ -s "$_gd" ] && $SUDO sh "$_gd"
  _gr=$?; rm -f "$_gd"; return $_gr
}
linux_install_docker() {
  if pkg_locked; then
    note "Another install is using the package manager (a new server's first updates, most often): waiting for it."
    run "Waiting for the package manager" pkg_wait
  fi
  _n=1
  while :; do
    run "Installing Docker" get_docker && command -v docker >/dev/null 2>&1 && return 0
    # Docker's installer refuses this Linux, or has no release for it: no use asking again.
    grep -Eq 'Unsupported distribution|Unsupported operating system|consult SLES|does not have a Release file' "$LOG" 2>/dev/null && break
    [ $_n -lt 3 ] || break
    printf 'Trying again (%s of 3).\n' "$((_n + 1))" >>"$LOG"
    if grep -Eq 'Could not get lock|Unable to acquire the dpkg|is another process using it' "$LOG" 2>/dev/null; then
      note "Another install is using the package manager (a new server's first updates, most often): waiting for it."
      run "Waiting for the package manager" pkg_wait
    else sleep $((10 * _n)); fi
    _n=$((_n + 1))
  done
  pkg_docker_known || { STAGE=docker_install; fail "Docker could not be installed." "Install it from https://docs.docker.com/engine/install/, then run this again."; }
  case "$(os_ids)" in
    *" amzn "*) _from="this system's packages" ;;
    *" rhel "*|*" centos "*|*" rocky "*|*" almalinux "*|*" ol "*) _from="Docker's own repository" ;;
    *) _from="this system's packages" ;;
  esac
  note "Docker's own installer did not install it here: installing Docker from $_from instead."
  run "Installing Docker from $_from" pkg_docker && command -v docker >/dev/null 2>&1 && return 0
  STAGE=docker_packages
  fail "Docker could not be installed, by Docker's own installer or from $_from." "Install it from https://docs.docker.com/engine/install/, then run this again."
}
# start_docker [--boot]: Docker's service started, and with the computer too
# where it was installed here: systemd, or OpenRC (Alpine).
start_docker() {
  {
    if command -v systemctl >/dev/null 2>&1; then
      if [ "${1:-}" = --boot ]; then $SUDO systemctl enable --now docker; else $SUDO systemctl start docker; fi
    elif command -v rc-service >/dev/null 2>&1; then
      if [ "${1:-}" = --boot ]; then $SUDO rc-update add docker default; fi
      $SUDO rc-service docker start
    elif command -v service >/dev/null 2>&1; then $SUDO service docker start; fi
  } >>"$LOG" 2>&1 || true
}
# Compose from apt: Docker's own package, Ubuntu's, or docker-compose where it
# is Compose v2 (Debian 13's and Kali's are; Debian 12's is the old v1, which
# is not installed).
apt_compose() {
  # (2348) a source that cannot be read leaves the others read, as for Docker
  $SUDO apt-get update -qq || true
  $SUDO apt-get install -y -qq docker-compose-plugin && return 0
  $SUDO apt-get install -y -qq docker-compose-v2 && return 0
  apt-cache policy docker-compose 2>/dev/null | grep -Eq 'Candidate: *[2-9]' && $SUDO apt-get install -y -qq docker-compose
}
# Compose from Docker's own releases on GitHub, where this system's packages
# have no Compose v2 (Amazon Linux's have none, and Debian 12's docker-compose
# is the old v1): checked against the checksum Docker publishes beside it, and
# put where Docker looks for it: for everyone, or, for a user of Docker with
# no sudo, in that user's own Docker folder.
compose_from_github() {
  case "$(uname -m)" in x86_64|amd64) _ca=x86_64 ;; aarch64|arm64) _ca=aarch64 ;; armv7l|armv7) _ca=armv7 ;; *) return 1 ;; esac
  command -v sha256sum >/dev/null 2>&1 || return 1
  _cp="$CLI_PLUGINS"
  [ "$(id -u)" = 0 ] || [ -n "$SUDO" ] || _cp="${DOCKER_CONFIG:-$HOME/.docker}/cli-plugins"
  _cu="https://github.com/docker/compose/releases/latest/download/docker-compose-linux-$_ca"
  _ct=$(mktemp -d) || return 1
  _rc=1
  if $GET "$_cu" > "$_ct/docker-compose" && $GET "$_cu.sha256" > "$_ct/sum" && [ -s "$_ct/docker-compose" ] \
     && [ "$(sha256sum "$_ct/docker-compose" | cut -d' ' -f1)" = "$(cut -d' ' -f1 < "$_ct/sum")" ]; then
    $SUDO mkdir -p "$_cp" && $SUDO cp "$_ct/docker-compose" "$_cp/docker-compose" && $SUDO chmod 755 "$_cp/docker-compose" && _rc=0
  fi
  rm -rf "$_ct"
  return $_rc
}

STAGE=docker
FRESH=0
if [ "$OS" = Darwin ]; then
  mac_path
  if ! command -v docker >/dev/null 2>&1 && ! mac_app; then
    warn "Docker Desktop is not installed."
    docker_terms
    want_install "Install Docker Desktop now? [Y/n]" "https://www.docker.com/products/docker-desktop/"
    mac_install_docker
    mac_path
    FRESH=1
  fi
elif ! command -v docker >/dev/null 2>&1; then
  warn "Docker is not installed."
  want_install "Install it now with Docker's own installer (get.docker.com)? [Y/n]" "https://docs.docker.com/engine/install/"
  [ -n "$SUDO" ] && { $SUDO -v || { STAGE=docker_sudo; fail "Installing Docker needs sudo here, and sudo was not given."; }; }
  linux_install_docker
  start_docker --boot
  step "Docker installed"
fi

DOCKER="docker"
if ! docker info >/dev/null 2>&1; then
  if [ "$OS" = Darwin ]; then
    if ! mac_app; then
      # A docker command without Docker Desktop: another Docker of yours.
      STAGE=docker_start
      fail "Docker is not answering." "Start the Docker you use (Docker Desktop, OrbStack, Colima or Rancher Desktop), then run this again."
    fi
    if [ $FRESH = 1 ]; then
      open -a Docker >/dev/null 2>&1 || true
      note "Docker Desktop is opening for the first time: skip signing in, or create an account,"
      note "on to its main screen. This carries on by itself once it has started."
    else
      open -ga Docker >/dev/null 2>&1 || true
      # Opened for the first time, it does not start until its terms are accepted
      # and its sign-in skipped (or an account made), on to its main screen.
      note "If Docker Desktop asks, accept its terms, then skip signing in or create an account,"
      note "on to its main screen: it starts only then, and this carries on by itself."
    fi
    # Ten minutes, fifteen the first time; opened again when it is closed
    # meanwhile, three times at most.
    _wait_docker() {
      _i=0; _again=0
      while [ $_i -lt "$1" ]; do
        docker info >/dev/null 2>&1 && return 0
        if [ $((_i % 25)) = 24 ] && [ $_again -lt 3 ] && ! mac_running; then
          open -ga Docker >/dev/null 2>&1 || true; _again=$((_again + 1))
        fi
        sleep 2; _i=$((_i + 1))
      done
      return 1
    }
    if ! run "Starting Docker Desktop" _wait_docker "$([ $FRESH = 1 ] && echo 450 || echo 300)"; then
      if mac_running; then
        STAGE=docker_start
        fail "Docker Desktop has not started." "Open Docker Desktop: if it is on its terms or its sign-in, accept them, then skip signing in" "or create an account. Once it says it is running, run this again."
      fi
      STAGE=docker_closed
      fail "Docker Desktop was closed before it had started." "Open Docker Desktop from Applications and wait until it says it is running, then run this again."
    fi
  elif [ -n "$SUDO" ]; then
    # Not in the docker group: Docker is asked through sudo, once for the password.
    $SUDO -v || { STAGE=docker_sudo; fail "Docker needs sudo here, and sudo was not given."; }
    start_docker
    $SUDO docker info >/dev/null 2>&1 || { STAGE=docker_daemon; fail "Docker is installed but not running." "Start it with: sudo systemctl start docker, then run this again."; }
    DOCKER="$SUDO docker"
  else
    start_docker
    docker info >/dev/null 2>&1 || { STAGE=docker_daemon; fail "Docker is installed but not running." "Start it with: systemctl start docker, then run this again."; }
  fi
fi
# Docker from a Linux's own packages can come without Compose: added from the
# same packages, when this system has them and you say yes.
if ! $DOCKER compose version >/dev/null 2>&1; then
  if [ "$OS" = Linux ]; then
    warn "Docker Compose v2 is not installed (the 'docker compose' command)."
    if [ $YES = 1 ]; then WANT=y; elif can_ask; then ask WANT "Install it now? [Y/n]" "y"; else WANT=n; fi
    case "$WANT" in
      [nN]*) ;;
      *)
        if [ -n "$SUDO" ]; then $SUDO -v || true; fi
        if command -v apt-get >/dev/null 2>&1; then
          run "Installing Docker Compose" apt_compose || true
        elif command -v dnf >/dev/null 2>&1; then
          run "Installing Docker Compose" $SUDO dnf install -y docker-compose-plugin || true
        elif command -v yum >/dev/null 2>&1; then
          run "Installing Docker Compose" $SUDO yum install -y docker-compose-plugin || true
        fi
        # 2052: where this system's packages have no Compose v2, Docker's own release of it.
        $DOCKER compose version >/dev/null 2>&1 || run "Installing Docker Compose from Docker's releases" compose_from_github || true
        ;;
    esac
    $DOCKER compose version >/dev/null 2>&1 && step "Docker Compose installed"
  fi
  if ! $DOCKER compose version >/dev/null 2>&1; then
    STAGE=docker_compose
    if [ "$OS" = Darwin ]; then fail "Docker Compose v2 is needed (the 'docker compose' command)." "Update Docker Desktop, then run this again."; fi
    fail "Docker Compose v2 is needed (the 'docker compose' command)." "Install the Compose plugin: https://docs.docker.com/compose/install/"
  fi
fi
DV=$($DOCKER version --format '{{.Server.Version}}' 2>/dev/null || true)
step "Docker${DV:+ $DV} is ready"

# ── Download ───────────────────────────────────────────────────────────────
STAGE=download
UPDATE=0
[ -f "$DIR/.env" ] && UPDATE=1
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
URL="https://github.com/$REPO/archive/refs/tags/v$VERSION.tar.gz"
run_again "Downloading Pental Report $VERSION" sh -c "rm -rf '${TMP:?}'/* && $GET '$URL' | tar -xzf - -C '$TMP'" \
  || fail "Pental Report $VERSION could not be downloaded." "From $URL" "Check this computer can reach github.com, then try again."
SRC=$(find "$TMP" -mindepth 1 -maxdepth 1 -type d | head -n 1)
{ [ -n "$SRC" ] && [ -f "$SRC/docker-compose.yml" ]; } || fail "That download was not a Pental Report release." "From $URL"
mkdir -p "$DIR"
# The app's own files are replaced whole; .env and anything else of yours stay.
for d in server web db; do rm -rf "${DIR:?}/$d"; done
cp -R "$SRC"/. "$DIR"/
step "Pental Report $VERSION is in $DIR"
cd "$DIR"

# ── Settings ───────────────────────────────────────────────────────────────
STAGE=settings
port_busy() {
  # (2213) On a Mac, lsof sees only this user's own programs, so a port another
  # user's or the system's holds looked free and Docker could not take it:
  # netstat, which sees every program's, is asked too.
  if [ "$OS" = Darwin ]; then
    { command -v lsof >/dev/null 2>&1 && lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; } && return 0
    { command -v netstat >/dev/null 2>&1 && netstat -an -p tcp 2>/dev/null | grep -i listen | grep -Eq "[:.]$1 "; } && return 0
    return 1
  fi
  if command -v ss >/dev/null 2>&1; then ss -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]$1\$"
  elif command -v lsof >/dev/null 2>&1; then lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1
  elif command -v netstat >/dev/null 2>&1; then netstat -an 2>/dev/null | grep -i listen | grep -Eq "[:.]$1 "
  else return 1; fi
}
envget() { sed -n "s/^$1=//p" .env | tail -n 1; }
envset() {
  if grep -q "^$1=" .env; then
    _v=$(printf '%s' "$2" | sed 's/[\\&|]/\\&/g')
    ( umask 077; sed "s|^$1=.*|$1=$_v|" .env > .env.next ) && cat .env.next > .env && rm -f .env.next
  else printf '%s=%s\n' "$1" "$2" >> .env; fi
}
secret() {
  if command -v openssl >/dev/null 2>&1; then openssl rand -base64 "$1" | tr -d '\n=' | tr '+/' '-_'
  else head -c "$1" /dev/urandom | base64 | tr -d '\n=' | tr '+/' '-_'; fi
}

if [ $UPDATE = 0 ]; then
  if [ -z "$MODE" ] && can_ask; then
    say ""
    printf '  %sWhere will your team open it?%s\n' "$B" "$R"
    printf '    %s1%s  On this computer, to try it\n' "$RED" "$R"
    printf '    %s2%s  On your Tailscale network: your team opens it from their own computers, privately\n' "$RED" "$R"
    printf '    %s3%s  On a domain of yours over HTTPS, such as reports.yourfirm.com\n' "$RED" "$R"
    ask CHOICE "Choose 1, 2 or 3 [1]:" "1"
    case "$CHOICE" in 2*) MODE=tailscale ;; 3*) MODE=domain ;; *) MODE=local ;; esac
    say ""
  fi
  [ -n "$MODE" ] || MODE=local
  DOMAIN=""
  if [ "$MODE" = domain ]; then
    DOMAIN="$DOMAIN_ARG"
    [ -n "$DOMAIN" ] || ask DOMAIN "Domain name:" ""
    DOMAIN=$(printf '%s' "$DOMAIN" | tr -d '[:space:]' | sed -e 's#^https\{0,1\}://##' -e 's#/.*$##')
    case "$DOMAIN" in *.*) ;; *) fail "That is not a domain name: '$DOMAIN'." "Give one such as reports.yourfirm.com, or choose this computer." ;; esac
    for p in 80 443; do port_busy $p && warn "Port $p is already in use here, and Caddy needs it to serve $DOMAIN."; done
    if ! { getent hosts "$DOMAIN" >/dev/null 2>&1 || host "$DOMAIN" >/dev/null 2>&1 || nslookup "$DOMAIN" >/dev/null 2>&1; }; then
      warn "$DOMAIN does not resolve yet. Point it at this server: its certificate is fetched once it does."
    fi
  fi
  PORT=8080
  while port_busy $PORT; do PORT=$((PORT + 1)); done
  [ $PORT = 8080 ] || note "Port 8080 is in use, so it listens on $PORT"
  DOMAIN="$DOMAIN" PORT="$PORT" QUIET=1 sh ./setup.sh >>"$LOG" 2>&1 || fail "The settings could not be written."
  step "Settings made, with new secrets, in $DIR/.env"
else
  step "Your settings are kept ($DIR/.env)"
fi
envset REPORT_VERSION "$VERSION"
# What Pental Report is told of this computer, so the app can give the exact
# command that updates it, and the token its updater asks with (update.sh).
case "$OS" in Darwin) envset REPORT_HOST macos ;; *) envset REPORT_HOST linux ;; esac
envset REPORT_DIR "$DIR"
if [ "$(id -u)" = 0 ]; then envset REPORT_ROOT 1; else envset REPORT_ROOT 0; fi
[ -n "$(envget UPDATE_TOKEN)" ] || envset UPDATE_TOKEN "$(secret 32)"
# This install's random ID, kept; and not counted, kept so for the app too.
[ -z "$INSTALL_ID" ] || [ "$(envget INSTALL_ID)" = "$INSTALL_ID" ] || envset INSTALL_ID "$INSTALL_ID"
[ $OFF_NOW = 0 ] || envset TELEMETRY off
PORT=$(envget PORT); PORT=${PORT:-8080}
DOMAIN=$(envget DOMAIN)
ADDR=$(envget PUBLIC_URL); ADDR=${ADDR:-http://localhost:$PORT}
# Shared over Tailscale before, or asked for now (an install made for this
# computer alone can be shared with --tailscale later, the same way).
SHARE=0
if [ "$MODE" = tailscale ] || [ "$(envget TAILSCALE)" = 1 ]; then
  [ -z "$DOMAIN" ] || fail "This Pental Report is served at https://$DOMAIN already." "Tailscale is for one without a domain of its own."
  SHARE=1
fi

# ── Start ──────────────────────────────────────────────────────────────────
# (2348) PostgreSQL and Pental Report need about 1 GB of memory between them:
# said before they start, where this computer has less.
MEM_MB=""
if [ "$OS" = Linux ] && [ -r "$MEMINFO" ]; then MEM_MB=$(awk '/^MemTotal:/ { print int($2 / 1024) }' "$MEMINFO" 2>/dev/null || true); fi
case "$MEM_MB" in ''|*[!0-9]*) MEM_MB="" ;; esac
if [ -n "$MEM_MB" ] && [ "$MEM_MB" -lt 900 ]; then warn "This computer has $MEM_MB MB of memory: Pental Report needs about 1 GB, and may not start with less."; fi
# (2213) Each step its own stage, so where an install stops here is told as
# fetching, building, starting or answering, not as one.
STAGE=start_fetch
if [ -n "$DOMAIN" ]; then
  run_again "Fetching PostgreSQL and Caddy" $DOCKER compose pull --quiet db caddy || fail "PostgreSQL and Caddy could not be fetched." "Check this computer can reach Docker Hub, then try again."
else
  run_again "Fetching PostgreSQL" $DOCKER compose pull --quiet db || fail "PostgreSQL could not be fetched." "Check this computer can reach Docker Hub, then try again."
fi
step "PostgreSQL${DOMAIN:+ and Caddy} fetched"
if run_again "Fetching Pental Report $VERSION" $DOCKER pull --quiet "$IMAGE:$VERSION"; then
  step "Pental Report $VERSION fetched"
else
  STAGE=start_build
  run "Building Pental Report $VERSION from its source" $DOCKER compose build report || fail "Pental Report could not be built."
  step "Pental Report $VERSION built"
fi
STAGE=start_up
# What Docker said as it refused, this time: the log from where this try began.
_said() { sed -n "$((_from + 1)),\$p" "$LOG" 2>/dev/null | grep -Ei 'error|denied|failed|not available|already|unhealthy|cannot'; }
up_said() { _said | grep -Eiq "$1"; }
_tries=0
while :; do
  _from=$(wc -l < "$LOG" 2>/dev/null | tr -d ' '); _from=${_from:-0}
  run "Starting it" $DOCKER compose up -d --no-build --remove-orphans && break
  _tries=$((_tries + 1))
  if up_said 'port is already allocated|address already in use|ports are not available'; then
    if [ -n "$DOMAIN" ] && _said | grep -Ei 'port is already allocated|address already in use|ports are not available' | grep -Eq '[:.](80|443)([^0-9]|$)'; then
      fail "Port 80 or 443 is taken by another program on this computer." "Caddy needs both to serve $DOMAIN: stop that program, then run this again."
    fi
    # A new install moves to the next free port, its address with it; one being
    # updated keeps the address its team uses, and says so.
    { [ $UPDATE = 0 ] && [ $_tries -le 3 ]; } || fail "Port $PORT is taken by another program on this computer." "Stop that program, or set PORT in $DIR/.env to a free one, then run this again."
    _was=$PORT; PORT=$((PORT + 1)); while port_busy $PORT; do PORT=$((PORT + 1)); done
    envset PORT "$PORT"
    [ "$(envget PUBLIC_URL)" != "http://localhost:$_was" ] || envset PUBLIC_URL "http://localhost:$PORT"
    note "Port $_was is taken by another program, so it listens on $PORT"
    continue
  fi
  if up_said 'mounts denied|is not shared from the host|not known to docker'; then
    fail "Docker cannot reach $DIR." "Add that folder in Docker Desktop, Settings, Resources, File sharing," "or install it in your home folder (run this again with --dir \$HOME/pental-report)."
  fi
  { $DOCKER compose logs --no-color --tail 20 db; $DOCKER compose logs --no-color --tail 20 report; } >>"$LOG" 2>&1 || true
  fail "Pental Report could not be started."
done
ADDR=$(envget PUBLIC_URL); ADDR=${ADDR:-http://localhost:$PORT}

STAGE=start_wait
answers() { $GET "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; }
# A service's container as Docker has it (ct_is report '{{.State.Status}}').
ct_is() { _ct=$($DOCKER compose ps -aq "$1" 2>/dev/null | head -n 1); [ -n "$_ct" ] && $DOCKER inspect -f "$2" "$_ct" 2>/dev/null; }
# (2348) Fifteen minutes at most while it runs: its first start sets up its
# database before it answers, which a small server takes some minutes over
# (it was five minutes, and two installs stopped here). Given up at once where
# it has stopped, or has started again twice since the wait began, which
# waiting does not mend.
until_up() {
  _r0=$(ct_is report '{{.RestartCount}}' || true); case "$_r0" in ''|*[!0-9]*) _r0=0 ;; esac
  _i=0
  while [ $_i -lt 450 ]; do
    answers && return 0
    if [ $((_i % 5)) = 4 ]; then
      # shellcheck disable=SC2046 # its two words, split on purpose
      set -- $(ct_is report '{{.State.Status}} {{.RestartCount}}' || true)
      case "${1:-}" in exited|dead) return 2 ;; esac
      case "${2:-}" in ''|*[!0-9]*) ;; *) [ "$2" -ge $((_r0 + 2)) ] && return 2 ;; esac
    fi
    sleep 2; _i=$((_i + 1))
  done
  return 1
}
[ $UPDATE = 1 ] || note "Its first start sets up its database before it answers: some minutes on a small server."
_up=0
run "Waiting for it to answer" until_up || _up=$?
if [ $_up != 0 ]; then
  # What it was doing, at the end of the log (fail shows its last lines): the database's, then its own.
  { $DOCKER compose ps -a; $DOCKER compose logs --no-color --tail 20 db; $DOCKER compose logs --no-color --tail 30 report; } >>"$LOG" 2>&1 || true
  if [ "$(ct_is report '{{.State.OOMKilled}}' || true)" = true ] || [ "$(ct_is db '{{.State.OOMKilled}}' || true)" = true ]; then
    fail "Pental Report ran out of memory as it started." "It needs about 1 GB of memory${MEM_MB:+ (this computer has $MEM_MB MB)}: free some, or use a larger server, then run this again."
  fi
  [ $_up = 2 ] && fail "Pental Report stopped as it started." "See what it said: cd $DIR && $DOCKER compose logs --tail 50 report"
  fail "Pental Report did not answer on port $PORT." "See what it is doing: cd $DIR && $DOCKER compose logs --tail 50 report"
fi
step "Pental Report is running"

# ── Your team, over Tailscale ──────────────────────────────────────────────
# Tailscale's own HTTPS proxy (tailscale serve) shares the app with your
# tailnet at this computer's name there, with a certificate Tailscale issues:
# nothing is opened to the internet, and there is no domain to set up. The
# app stays listening on this computer alone; the address the team uses is
# PUBLIC_URL (the links Pental Report hands out, and security keys, are made
# for it), and Tailscale's proxy is the one in front (TRUST_PROXY=1).
if [ $SHARE = 1 ]; then
  STAGE=tailscale
  TS=""; TS_SUDO=""
  if command -v tailscale >/dev/null 2>&1; then TS=tailscale
  elif [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]; then TS=/Applications/Tailscale.app/Contents/MacOS/Tailscale
  fi
  if [ -z "$TS" ]; then
    [ "$OS" = Darwin ] && fail "Tailscale is not installed." "Install it from https://tailscale.com/download/mac and sign in," "then run this installer again with --tailscale."
    warn "Tailscale is not installed."
    if [ $YES = 1 ]; then WANT=y
    elif can_ask; then ask WANT "Install it now with Tailscale's own installer (tailscale.com/install.sh)? [Y/n]" "y"
    else fail "Tailscale is not installed." "Install it from https://tailscale.com/download, or run this again with --yes to have it installed for you."; fi
    case "$WANT" in [nN]*) fail "Sharing with your team over Tailscale needs Tailscale." "Install it from https://tailscale.com/download, then run this again." ;; esac
    run "Installing Tailscale" sh -c "$GET https://tailscale.com/install.sh | $SUDO sh" \
      || fail "Tailscale could not be installed." "Install it from https://tailscale.com/download, then run this again."
    TS=tailscale
    step "Tailscale installed"
  fi
  # On Linux, Tailscale is changed as root.
  [ "$OS" = Linux ] && [ "$(id -u)" != 0 ] && TS_SUDO="$SUDO"
  ts_get() { $TS_SUDO $TS status --json 2>/dev/null | grep -o "\"$1\": *\"[^\"]*\"" | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/'; }
  if [ "$(ts_get BackendState)" != Running ]; then
    [ "$OS" = Darwin ] && fail "Tailscale is not signed in." "Open Tailscale, sign in, then run this installer again with --tailscale."
    say ""
    note "Sign this computer in to your Tailscale network, at the link it shows:"
    $TS_SUDO $TS up || fail "Tailscale did not sign in." "Sign in with: $TS_SUDO $TS up, then run this installer again."
    say ""
  fi
  # 443 unless something else of yours is served there already.
  TS_PORT=443
  NOW=$($TS_SUDO $TS serve status --json 2>/dev/null || true)
  if printf '%s' "$NOW" | grep -q '"443"' && ! printf '%s' "$NOW" | grep -q "127.0.0.1:$PORT"; then TS_PORT=8443; fi
  # (2348) A new tailnet's HTTPS certificates are off, and sharing needs them:
  # said first, with where to turn them on. Tailscale's own command shows a
  # link that turns them on, and waits; with no terminal to show it on, this
  # stops and says how, rather than waiting on no one.
  ts_https() { $TS_SUDO $TS status --json 2>/dev/null | tr -d '\n' | grep -Eq '"CertDomains": *\[ *"'; }
  if ! ts_https; then
    note "HTTPS certificates are off on your tailnet, and sharing it needs them."
    note "Turn them on at https://login.tailscale.com/admin/dns (HTTPS Certificates), or at the link Tailscale shows next."
    { [ -t 1 ] || ( : < /dev/tty ) 2>/dev/null; } \
      || fail "HTTPS certificates are off on your tailnet." "Turn them on at https://login.tailscale.com/admin/dns (HTTPS Certificates)," "then run this installer again with --tailscale."
  fi
  # In the open, not in the log: the first time, Tailscale may show a link to
  # turn sharing on for the tailnet, and waits until it is.
  note "Sharing it on your tailnet. If Tailscale shows a link to turn on HTTPS, open it and say yes."
  if ! $TS_SUDO $TS serve --bg --https=$TS_PORT "http://127.0.0.1:$PORT"; then
    # (2348) serve --bg is Tailscale 1.52's (October 2023): an older one is said as such.
    _tv=$($TS_SUDO $TS version 2>/dev/null | head -n 1 | tr -d ' \r')
    case "$_tv" in
      1.[0-9]|1.[0-9].*|1.[1-4][0-9]|1.[1-4][0-9].*|1.5[01]|1.5[01].*)
        fail "Tailscale $_tv is too old to share it: 1.52 or later is needed." "Update it (on Linux: sudo tailscale update), then run this installer again with --tailscale." ;;
    esac
    fail "Tailscale could not share it." "Turn on HTTPS for your tailnet (Tailscale's admin console, DNS, HTTPS Certificates)," "then run this installer again with --tailscale. On Linux, run it as root or with sudo."
  fi
  NAME=$(ts_get DNSName); NAME=${NAME%.}
  [ -n "$NAME" ] || fail "Tailscale did not say this computer's name on your tailnet." "Check Tailscale is signed in (tailscale status), then run this again."
  ADDR="https://$NAME"; [ "$TS_PORT" = 443 ] || ADDR="$ADDR:$TS_PORT"
  if [ "$(envget PUBLIC_URL)" != "$ADDR" ] || [ "$(envget TRUST_PROXY)" != 1 ] || [ "$(envget TAILSCALE)" != 1 ]; then
    envset PUBLIC_URL "$ADDR"; envset TRUST_PROXY 1; envset TAILSCALE 1
    run "Restarting it at $ADDR" $DOCKER compose up -d --no-build report || fail "Pental Report could not be restarted."
    run "Waiting for it to answer" until_up \
      || fail "Pental Report did not answer on port $PORT." "See what it is doing: cd $DIR && $DOCKER compose logs --tail 50 report"
  fi
  step "Shared with your tailnet at $ADDR"
fi

# ── Updates ────────────────────────────────────────────────────────────────
# The updater (update.sh) asks Pental Report every minute whether to update,
# and installs a new release when an administrator presses Update Now, or
# overnight when updates are automatic (Settings, Updates), or, where the
# computer was off through the night, the next time it is on, once the release
# has been out a day (2067). On Linux a systemd
# timer runs it (cron where there is no systemd), as root because it runs
# Docker; on macOS a launchd agent, as you. Without it, Pental Report still
# says when a release is out, with the command that installs it.
STAGE=updates
UNIT=pental-report-update
AGENT=io.pental.report.update
PLIST="$HOME/Library/LaunchAgents/$AGENT.plist"
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
as_root() {
  [ "$(id -u)" = 0 ] && return 0
  [ -n "$SUDO" ] || return 1
  $SUDO -n true 2>/dev/null && return 0
  can_ask || return 1
  note "Setting up updates asks for your password, once."
  $SUDO -v
}
setup_updater() {
  case "$OS" in
    Linux)
      as_root || { warn "Updating by itself is set up as root (through sudo), which is not available here."; return 1; }
      if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        printf '%s\n' "[Unit]" "Description=Pental Report's updater: asks Pental Report whether to update, and does" \
          "After=docker.service" "Wants=docker.service" "" "[Service]" "Type=oneshot" "ExecStart=/bin/sh \"$DIR/update.sh\"" \
          "TimeoutStartSec=1h" "LogLevelMax=notice" | $SUDO tee "/etc/systemd/system/$UNIT.service" >/dev/null || return 1
        printf '%s\n' "[Unit]" "Description=Pental Report's updater, every minute" "" "[Timer]" "OnBootSec=2min" "OnUnitActiveSec=1min" \
          "AccuracySec=15s" "" "[Install]" "WantedBy=timers.target" | $SUDO tee "/etc/systemd/system/$UNIT.timer" >/dev/null || return 1
        $SUDO systemctl daemon-reload >>"$LOG" 2>&1 && $SUDO systemctl enable --now "$UNIT.timer" >>"$LOG" 2>&1 || return 1
      elif [ -d /etc/cron.d ]; then
        printf '* * * * * root /bin/sh "%s/update.sh" >/dev/null 2>&1\n' "$DIR" | $SUDO tee "/etc/cron.d/$UNIT" >/dev/null || return 1
      else
        warn "This computer has neither systemd nor cron to run the updater."; return 1
      fi ;;
    Darwin)
      [ "$(id -u)" != 0 ] || { warn "On macOS the updater runs as you, so run the installer without sudo to set it up."; return 1; }
      mkdir -p "$HOME/Library/LaunchAgents"
      cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$AGENT</string>
  <key>ProgramArguments</key><array><string>/bin/sh</string><string>$(xml "$DIR")/update.sh</string></array>
  <key>StartInterval</key><integer>60</integer>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>/usr/local/bin:/opt/homebrew/bin:$(xml "$HOME")/.docker/bin:/Applications/Docker.app/Contents/Resources/bin:/usr/bin:/bin:/usr/sbin:/sbin</string></dict>
</dict>
</plist>
PLISTEOF
      launchctl bootout "gui/$(id -u)/$AGENT" >/dev/null 2>&1 || true
      launchctl bootstrap "gui/$(id -u)" "$PLIST" >>"$LOG" 2>&1 || return 1 ;;
  esac
  return 0
}
remove_updater() {
  case "$OS" in
    Linux)
      if [ -f "/etc/systemd/system/$UNIT.timer" ] || [ -f "/etc/cron.d/$UNIT" ]; then
        as_root || return 1
        if [ -f "/etc/systemd/system/$UNIT.timer" ]; then
          $SUDO systemctl disable --now "$UNIT.timer" >>"$LOG" 2>&1 || true
          $SUDO rm -f "/etc/systemd/system/$UNIT.timer" "/etc/systemd/system/$UNIT.service"
          $SUDO systemctl daemon-reload >>"$LOG" 2>&1 || true
        fi
        $SUDO rm -f "/etc/cron.d/$UNIT"
      fi ;;
    Darwin)
      launchctl bootout "gui/$(id -u)/$AGENT" >/dev/null 2>&1 || true
      rm -f "$PLIST" ;;
  esac
  return 0
}
UPD=""
if [ "${PENTAL_REPORT_UPDATER:-}" = 1 ]; then
  # Run by the updater itself: it stays as it is.
  UPD=on
else
  WANT_UPD="$AUTO_ARG"
  [ -n "$WANT_UPD" ] || WANT_UPD=$(envget UPDATER)
  if [ -z "$WANT_UPD" ]; then
    if can_ask; then
      say ""
      ask A "Keep Pental Report up to date by itself? New releases install overnight, or the next time it is on, after a copy of the database [Y/n]" "y"
      case "$A" in [nN]*) WANT_UPD=0 ;; *) WANT_UPD=1 ;; esac
    else WANT_UPD=1; fi
  fi
  envset UPDATER "$WANT_UPD"
  if [ "$WANT_UPD" = 1 ]; then
    if setup_updater; then UPD=on; step "It updates itself: new releases install overnight, or the next time it is on"
    else UPD=none; note "Updates are yours to install: Pental Report says when one is out, with the command"; fi
  else
    remove_updater || true
    UPD=off
  fi
fi

FIRST=0
case "$($GET "http://127.0.0.1:$PORT/reporter/v1/config" 2>/dev/null || true)" in *'"first_run":true'*) FIRST=1 ;; esac
TOKEN=$(envget SETUP_TOKEN)

# ── Done ───────────────────────────────────────────────────────────────────
STAGE=done
rule() { _n=60; _s=""; while [ $_n -gt 0 ]; do _s="$_s$H"; _n=$((_n - 1)); done; printf '  %s%s%s%s\n' "$D" "$1" "$_s" "$R"; }
bar()  { printf '  %s%s%s  %s\n' "$D" "$BAR" "$R" "$*"; }
say ""
rule "$TOP"
if [ $UPDATE = 1 ]; then bar "${B}Pental Report is updated to $VERSION.${R}"; else bar "${B}Pental Report is installed.${R}"; fi
bar ""
bar "${D}Open${R}         ${B}$ADDR${R}"
if [ $FIRST = 1 ]; then
  bar "${D}Setup code${R}   ${B}$TOKEN${R}"
  bar ""
  bar "${D}The setup code makes you its first administrator. It is also${R}"
  bar "${D}SETUP_TOKEN in $DIR/.env.${R}"
fi
if [ -n "$DOMAIN" ]; then
  bar ""
  bar "${D}$DOMAIN must point at this server, with ports 80 and 443 open:${R}"
  bar "${D}its certificate is fetched the first time it is opened.${R}"
fi
if [ $SHARE = 1 ]; then
  bar ""
  bar "${D}Your team opens it at that address from their own computers,${R}"
  bar "${D}once they are on your tailnet (Tailscale's admin console, Users).${R}"
  bar "${D}Nothing is open to the internet. Keep this computer on.${R}"
fi
rule "$BOT"
say ""
printf '  %sLives in%s  %s\n' "$D" "$R" "$DIR"
printf '  %sLogs%s      cd %s && %s compose logs -f report\n' "$D" "$R" "$DIR" "$DOCKER"
printf '  %sStop%s      cd %s && %s compose stop\n' "$D" "$R" "$DIR" "$DOCKER"
if [ "$UPD" = on ]; then printf '  %sUpdates%s   install by themselves overnight, or the next time it is on (Settings, Updates)\n' "$D" "$R"
else printf '  %sUpdate%s    run this installer again\n' "$D" "$R"; fi
if [ "$COUNT" = 1 ]; then
  printf '  %sCounting%s  pental.io counts installs and running copies by a random ID, with\n' "$D" "$R"
  printf '            the version, the system and how it updates only. TELEMETRY=off\n'
  printf '            in .env turns it off.\n'
else
  printf '  %sCounting%s  off (TELEMETRY=off in .env)\n' "$D" "$R"
fi
say ""
rm -f "$LOG"

if [ $OPEN = 1 ] && [ $FIRST = 1 ] && [ -z "$DOMAIN" ]; then
  # The setup code after a #, so the first-run page fills it in. A # part is
  # never sent to the server, and the page takes it off the address at once.
  GO="$ADDR/#setup=$TOKEN"
  if [ "$OS" = Darwin ]; then open "$GO" >/dev/null 2>&1 || true
  elif [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] && command -v xdg-open >/dev/null 2>&1; then xdg-open "$GO" >/dev/null 2>&1 || true
  fi
fi

# Last, so nothing above waits on it.
if [ $UPDATE = 1 ]; then send_count updated; else send_count installed; fi
