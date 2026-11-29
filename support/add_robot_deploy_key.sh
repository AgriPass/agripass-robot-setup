#!/usr/bin/env bash
# Support team: add a robot's GitHub key as a read-only deploy key on
# AgriPass/agripass-robot, so the robot can clone and pull.
#
# The robot's bootstrap shows a key request (text, QR code,
# and <computer>-github-key.txt on its Desktop). Pass that request here:
#
#   support/add_robot_deploy_key.sh beta-2-2-github-key.txt
#   support/add_robot_deploy_key.sh < request.txt          (or paste, then Ctrl+D)
#   support/add_robot_deploy_key.sh --list                 (current deploy keys)
#
# Needs the GitHub CLI logged in (gh auth login) as someone with ADMIN on the
# repo - deploy keys cannot be added with write/maintain access.
# The robot checks every 20 s and continues by itself once the key is added.

set -euo pipefail

REPO="AgriPass/agripass-robot"

if [[ "${1:-}" == "--list" ]]; then
    gh api "repos/${REPO}/keys" --jq '.[] | "\(.id)\t\(.read_only | if . then "read-only" else "READ-WRITE" end)\t\(.created_at[:10])\t\(.title)"' \
        || { echo "(404 means you are not an admin of ${REPO}.)" >&2; exit 1; }
    exit 0
fi
if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
fi

if [[ -n "${1:-}" ]]; then
    request="$(cat "$1")"
else
    [[ -t 0 ]] && echo "Paste the robot's key request, then press Ctrl+D:" >&2
    request="$(cat)"
fi

# The key on the line after "GitHub key:" (the request also holds a remote
# access key, which must never become a deploy key). Requests from before
# 2026-12 have no labels and one key.
if grep -q '^GitHub key' <<< "${request}"; then
    key="$(awk '/^GitHub key/ {f = 1; next} f && /^ssh-ed25519 / {print $1, $2; exit}' <<< "${request}")"
else
    key="$(grep -m1 -oE 'ssh-ed25519 [A-Za-z0-9+/=]+' <<< "${request}" || true)"
fi
[[ -n "${key}" ]] || { echo "No GitHub key found in the request." >&2; exit 1; }

# Title: "Robot: <name>" from the request, else the key's comment.
title="$(sed -n -E 's/^Robot:[[:space:]]+(.+)$/\1/p' <<< "${request}" | head -1)"
if [[ -z "${title}" ]]; then
    title="$(grep -m1 -oE 'ssh-ed25519 [A-Za-z0-9+/=]+ .+' <<< "${request}" | cut -d' ' -f3- || true)"
fi
[[ -n "${title}" ]] || { echo "No robot name found (no 'Robot:' line and no key comment)." >&2; exit 1; }

echo "Repo:  ${REPO}"
echo "Title: ${title}"
echo "Key:   ${key:0:40}..."
# From the terminal, not stdin: stdin may be the request file (already read).
read -r -p "Add as a read-only deploy key? [y/N] " ok < /dev/tty \
    || { echo "No terminal to confirm on - run it from a terminal." >&2; exit 1; }
[[ "${ok}" =~ ^[Yy] ]] || { echo "Nothing added."; exit 1; }

if out="$(gh api -X POST "repos/${REPO}/keys" -f title="${title}" -f key="${key}" -F read_only=true 2>&1)"; then
    echo "Added. The robot will notice within ~20 seconds and continue."
elif grep -qi "already in use" <<< "${out}"; then
    echo "This key is already on GitHub (here or on another repo/account):"
    echo "${out}"
    exit 1
else
    echo "GitHub refused it:"
    echo "${out}"
    grep -qi "not found" <<< "${out}" && echo "(404 usually means you are not an admin of ${REPO}.)"
    exit 1
fi
