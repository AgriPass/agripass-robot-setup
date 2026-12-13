#!/usr/bin/env bash
# AgriPass robot bootstrap - stage 0 of robot PC setup.
#
# Takes a fresh Ubuntu 24.04 PC from "nothing" to "agripass-robot cloned":
#   1. turns off automatic updates, asks for the robot name
#   2. creates this robot's GitHub SSH key and shows it (text + QR code) to send
#      to the AgriPass support team, who add it as a read-only deploy key on
#      AgriPass/agripass-robot; waits until the key works
#   3. clones the private agripass-robot repo over SSH
#   4. sets the hostname to the robot name
#   5. sets up the system and desktop while support approves the key
#   6. reboots if needed and continues by itself after login (saved copy, --resume)
#   7. stage 2: builds and sets up the robot software in the clone, opens the app
#
# Run as the normal robot user (sudo is used internally):
#   bash <(wget -qO- https://raw.githubusercontent.com/AgriPass/agripass-robot-setup/main/bootstrap.sh)
#
# Safe to re-run: every step checks before acting.
#
# THIS REPO IS PUBLIC. Never add IPs, ports, passwords, tokens or keys here.
#
# Overrides (environment):
#   AGRIPASS_BRANCH     branch to clone             (default: the newest release, see newest_release)
#   AGRIPASS_CLONE_DIR  where to clone              (default: ~/git/agripass-robot)
#   AGRIPASS_NO_GUI=1   terminal prompts only, no dialogs
#   AGRIPASS_EXPECTED_USER  robot user (default: agripass)
#
#   bootstrap.sh --doctor   check everything, change nothing
#   bootstrap.sh --resume   (used after the reboot) continue without the welcome

set -euo pipefail
MODE=run
RESUME=0
case "${1:-}" in
    "") ;;
    --doctor) MODE=doctor ;;
    --resume) RESUME=1 ;;
    *) echo "usage: bootstrap.sh [--doctor | --resume]" >&2; exit 2 ;;
esac
USER="${USER:-$(id -un)}"   # unset in some su/cron contexts
EXPECTED_USER="${AGRIPASS_EXPECTED_USER:-agripass}"

REPO_SSH="git@github.com:AgriPass/agripass-robot.git"
# Empty = the newest release branch that can be set up (newest_release), picked
# at download time: until support adds the GitHub key the robot cannot see them.
BRANCH="${AGRIPASS_BRANCH:-}"
BRANCH_FALLBACK=develop   # until a release has the robot steps
CLONE_DIR="${AGRIPASS_CLONE_DIR:-${HOME}/git/agripass-robot}"
STATE_DIR="${HOME}/.local/state/agripass-setup"
STATE_FILE="${STATE_DIR}/robot.env"
# No AGRIPASS_BRANCH on a re-run: keep the branch this robot was set up with,
# instead of silently moving it to another one.
if [[ -z "${AGRIPASS_BRANCH:-}" && -f "${STATE_FILE}" ]]; then
    # shellcheck disable=SC1090
    BRANCH="$(. "${STATE_FILE}"; echo "${BRANCH:-}")"
fi
if [[ -z "${BRANCH}" && -d "${CLONE_DIR}/.git" ]]; then   # downloaded, state lost
    BRANCH="$(git -C "${CLONE_DIR}" branch --show-current 2>/dev/null || true)"
fi
LOG_FILE="${STATE_DIR}/bootstrap.log"
TITLE="AgriPass Robot Setup"

# GitHub's published ed25519 host key (https://api.github.com/meta, "ssh_keys").
# Pinned so the first connection never blindly trusts whoever answers.
GITHUB_HOST_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"

mkdir -p "${STATE_DIR}"
if [[ "${MODE}" == run ]]; then
    exec > >(tee -a "${LOG_FILE}") 2>&1
    echo ""
    echo "=== bootstrap $(date -Is) ==="
fi

# ---------------------------------------------------------------- UI helpers
# Native GNOME dialogs (zenity ships with Ubuntu desktop) when a desktop is
# available; plain terminal prompts otherwise. The terminal always shows the log.

if [[ "${MODE}" == run && "${AGRIPASS_NO_GUI:-0}" != "1" && -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]] \
        && command -v zenity >/dev/null 2>&1; then
    GUI=1
else
    GUI=0
fi

say()  { echo "[setup] $*"; }

# AgriPass look: the green robot as the dialog icon, a green title line, and
# markup-escaped body text (messages can contain <, & from command output).
ICON_NAME="agripass-robot"
ICON_URL="https://raw.githubusercontent.com/AgriPass/agripass-robot-setup/main/assets/agripass-robot.png"
ICON_FILE="${HOME}/.local/share/icons/hicolor/256x256/apps/${ICON_NAME}.png"
GREEN="#3E9A1F"
Z_ICON=()

install_icon() {  # fetched on every run, so a new logo also reaches robots that have the old one
    (( GUI )) || return 0
    mkdir -p "$(dirname "${ICON_FILE}")"
    # One quick try: this runs before the internet check, offline must not hang here.
    if wget -q --tries=1 --timeout=5 -O "${ICON_FILE}.tmp" "${ICON_URL}" && [[ -s "${ICON_FILE}.tmp" ]]; then
        mv -f "${ICON_FILE}.tmp" "${ICON_FILE}"
    else
        rm -f "${ICON_FILE}.tmp"   # keep the icon we have; with none, dialogs show the default
    fi
    [[ -s "${ICON_FILE}" ]] && Z_ICON=(--icon="${ICON_NAME}")
    return 0
}

esc() {  # escape text for zenity's Pango markup
    # sed, not ${var//&/...}: in bash 5.2 an & in that replacement means "the match".
    printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

header() {  # header ["subtitle"] -> green title (+ subtitle) markup, no trailing newline
    printf '<span size="x-large" weight="bold" foreground="%s">🌱 AgriPass Robot Setup</span>' "${GREEN}"
    [[ -n "${1:-}" ]] && printf '\n<span size="large" weight="bold">%s</span>' "$(esc "$1")"
    return 0   # no trailing blank line here: $( ) would strip it - callers add ${NL2}
}
NL2=$'\n\n'   # blank line between header and body

ui_info() {   # ui_info "text" ["subtitle"]
    say "$1"
    if (( GUI )); then
        zenity --info "${Z_ICON[@]}" --title="${TITLE}" --width=500 \
            --text="$(header "${2:-}")${NL2}$(esc "$1")" 2>/dev/null || true
    fi
}

# ------------------------------------------------------------- welcome robot
# The welcome dialog shows the logo (assets/agripass-robot.png) big and in
# colour, as part of its text: the 32x32 pixels below, one letter per pixel
# ('.' = none), drawn with half blocks - one text character holds two pixels
# (top = text colour, bottom = background colour), so the pixels stay square.
ROBOT_PALETTE="A:#4caf50 B:#81c784 C:#2e7d32 D:#6b6b6b E:#1b3a1e F:#c8facc G:#ffffff H:#151515 I:#388e3c J:#6a6a6a K:#333333 L:#8a8a8a M:#454545 N:#a8a8a8 O:#7a7a7a P:#8d6e63 Q:#6d4c41"
ROBOT_PIXELS=(
    ................................
    ......................ABAAA.....
    ......................CCCCC.....
    ........................D.......
    ........................D.......
    ......EEEEEEEEEEEEEEEEEEEE......
    .....EEBBBBBBBBBBBBBBBBBBEE.....
    .....EBBBBBBBBBBBBBBBBBBBBE.....
    .....EAAAAAAAAAAAAAAAAAAAAE.....
    .....EAAFFFFFFFFFFFFFFFFAAE.....
    .....EAAAAAAAAAAAAAAAAAAAAE.....
    .....EAAAAGHAAAAAAAAGHAAAAE.....
    .....EAAAAHHAAAAAAAAHHAAAAE.....
    .....EAAAAAAAAAAAAAAAAAAAAE.....
    .....EIIIIIIIIIIIIIIIIIIIIE.....
    .JJJ.EIIIIIIIIIIIIIIIIIIIIE.JJJ.
    JKKKJECCCCCCCCCCCCCCCCCCCCEJKKKJ
    JLLLJECCCCCCCCCCCCCCCCCCCCEJLLLJ
    JKKKJEEEEEEEEEEEEEEEEEEEEEEJKKKJ
    JLLLJDDDDDDDDDDDDDDDDDDDDDDJLLLJ
    JKKKJMMMMMMMMMMMMMMMMMMMMMMJKKKJ
    JLLLJ...N.N.N.N.N.N.N.N....JLLLJ
    JKKKJ...N.N.N.N.N.N.N.N....JKKKJ
    JLLLJ...N.N.N.N.N.N.N.N....JLLLJ
    JKKKJ...N.N.N.N.N.N.N.N....JKKKJ
    JLLLJ...N.N.N.N.N.N.N.N....JLLLJ
    JKKKJ...O.O.O.O.O.O.O.O....JKKKJ
    JKKKJ......................JKKKJ
    .JJJ........................JJJ.
    PPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPP
    PPPQPPPPPPPQPPPPPPQPPPPPPQPPPPQP
    QQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQ
)

robot_art() {  # -> Pango markup of the robot, no trailing newline
    local -A pal
    local e y x t b line out
    for e in ${ROBOT_PALETTE}; do pal[${e%%:*}]=${e#*:}; done
    out='<span font_family="monospace" size="7pt" line_height="0.85">'
    for (( y = 0; y < 32; y += 2 )); do
        line=""
        for (( x = 0; x < 32; x++ )); do
            t=${ROBOT_PIXELS[y]:x:1}; b=${ROBOT_PIXELS[y+1]:x:1}
            if [[ ${t} == . && ${b} == . ]]; then line+=" "
            elif [[ ${b} == . ]]; then line+="<span foreground=\"${pal[${t}]}\">▀</span>"
            elif [[ ${t} == . ]]; then line+="<span foreground=\"${pal[${b}]}\">▄</span>"
            else line+="<span foreground=\"${pal[${t}]}\" background=\"${pal[${b}]}\">▀</span>"
            fi
        done
        out+="${line%"${line##*[! ]}"}"   # no trailing spaces
        (( y < 30 )) && out+=$'\n'
    done
    printf '%s</span>' "${out}"
}

ui_welcome() {  # ui_welcome "text" ["subtitle"]: ui_info with the big robot on top
    # (keeps the small icon: without one zenity shows its blue "i", and an empty one a broken image)
    say "$1"
    if (( GUI )); then
        zenity --info "${Z_ICON[@]}" --title="${TITLE}" --width=500 \
            --text="$(robot_art)${NL2}$(header "${2:-}")${NL2}$(esc "$1")" 2>/dev/null || true
    fi
}

ui_error() {  # ui_error "text"  (does not exit)
    echo "[setup] ERROR: $1" >&2
    if (( GUI )); then
        zenity --error "${Z_ICON[@]}" --title="${TITLE}" --width=500 \
            --text="$(header "Something went wrong")${NL2}$(esc "$1")" 2>/dev/null || true
    fi
}

die() { progress_close; restore_terminal; ui_error "$1"; exit 1; }

ui_password() {  # ui_password "prompt" -> prints secret; non-zero on cancel
    if (( GUI )); then
        zenity --password "${Z_ICON[@]}" --title="${TITLE}: $1" 2>/dev/null
    else
        local reply
        read -r -s -p "[setup] $1: " reply || return 1
        echo "" >&2
        echo "${reply}"
    fi
}

# Setup state: reboot marks, AnyDesk password set, confirmed time zone.
INSTALL_STATE="${STATE_DIR}/install.state"
state_get() {  # state_get KEY
    [[ -f "${INSTALL_STATE}" ]] || return 0
    sed -n "s/^$1=//p" "${INSTALL_STATE}" | tail -1
}
state_set() {  # state_set KEY VALUE
    mkdir -p "${STATE_DIR}"; touch "${INSTALL_STATE}"
    local tmp; tmp="$(mktemp)"
    grep -v "^$1=" "${INSTALL_STATE}" > "${tmp}" || true
    echo "$1=$2" >> "${tmp}"
    mv "${tmp}" "${INSTALL_STATE}"
}

ui_confirm() {  # ui_confirm "question" -> 0 yes / 1 no
    if (( GUI )); then
        zenity --question "${Z_ICON[@]}" --title="${TITLE}" --width=500 \
            --text="$(header)${NL2}$(esc "$1")" 2>/dev/null
    else
        local reply
        read -r -p "[setup] $1 [y/N] " reply
        [[ "${reply}" =~ ^[Yy] ]]
    fi
}

ui_entry() {  # ui_entry "prompt" "default" -> prints answer; non-zero on cancel
    if (( GUI )); then
        zenity --entry "${Z_ICON[@]}" --title="${TITLE}" --width=500 \
            --text="$1" --entry-text="$2" 2>/dev/null   # plain: --entry shows markup as text
    else
        local reply
        # Fail at end of input (no keyboard attached) instead of answering the
        # default forever.
        read -r -p "[setup] $1 [${2}] " reply || return 1
        echo "${reply:-$2}"
    fi
}

# ---------------------------------------------------------- progress window
# One window stays open for the whole run: a bar, the current step, and - for
# slow steps - a slowly creeping bar, so the setup always looks (and is) alive.
# Above them rhic_progress.py (below) draws the RHIC weeding a row: it moves
# along with the bar and counts the weeds. Without python3 the window is the
# plain bar. Questions pop up in front of it. Terminal mode: lines only.

PROGRESS_FD=""
PROGRESS_PID=""
TICKER_PID=""
RHIC_ANIM="${STATE_DIR}/rhic_progress.py"

progress_open() {
    (( GUI )) || return 0
    [[ -z "${PROGRESS_FD}" ]] || return 0
    PROGRESS_ANIM=0
    if command -v python3 >/dev/null 2>&1 && write_rhic_anim; then
        PROGRESS_ANIM=1
        exec {PROGRESS_FD}> >(python3 "${RHIC_ANIM}" 2>/dev/null | zenity --progress "${Z_ICON[@]}" \
            --title="${TITLE}" --width=760 --percentage=0 --no-cancel --auto-close \
            --text="Starting ..." 2>/dev/null)
    else
        exec {PROGRESS_FD}> >(zenity --progress "${Z_ICON[@]}" --title="${TITLE}" --width=520 \
            --percentage=0 --no-cancel --auto-close --text="Starting ..." 2>/dev/null)
    fi
    PROGRESS_PID=$!
    minimize_terminal
}

# ---------------------------------------------------------- our terminal
# While the progress window is up, the terminal behind it is only noise:
# minimize it (the output is still in the log). On X11 with xdotool, found by
# its title; elsewhere (Wayland, before the X11 reboot) the xterm "iconify"
# code is tried - terminals that do not support it ignore it. On an error it
# comes back, so the operator can read what happened.
TERM_TITLE="AgriPass Robot Setup"

term_x11() { [[ "${XDG_SESSION_TYPE:-}" == x11 && -n "${DISPLAY:-}" ]] && command -v xdotool >/dev/null 2>&1; }

minimize_terminal() {
    (( GUI )) || return 0
    { : > /dev/tty; } 2>/dev/null || return 0          # not started from a terminal
    printf '\e]0;%s\a' "${TERM_TITLE}" > /dev/tty 2>/dev/null || true
    if term_x11; then
        local _
        for _ in 1 2 3 4 5 6 7 8 9 10; do               # the new title takes a moment to show
            if xdotool search --name "^${TERM_TITLE}\$" >/dev/null 2>&1; then
                xdotool search --name "^${TERM_TITLE}\$" windowminimize %@ >/dev/null 2>&1 || true
                return 0
            fi
            sleep 0.1
        done
    else
        printf '\e[2t' > /dev/tty 2>/dev/null || true
    fi
    return 0
}

restore_terminal() {
    { : > /dev/tty; } 2>/dev/null || return 0
    if term_x11; then
        xdotool search --name "^${TERM_TITLE}\$" windowactivate %@ >/dev/null 2>&1 || true
    else
        printf '\e[1t' > /dev/tty 2>/dev/null || true
    fi
    return 0
}

progress() {  # progress PCT "what is happening"
    progress_busy_end
    say "$2"
    [[ -n "${PROGRESS_FD}" ]] || return 0
    # Plain text, not markup: no esc() here, or "&" would show up as "&amp;".
    printf '%s\n# %s\n' "$1" "$2" 1>&"${PROGRESS_FD}" 2>/dev/null || true
}

progress_busy() {  # progress_busy FROM TO "text" [hook]: bar creeps FROM->TO
    # hook: prints the step's own progress (e.g. "images 4/5"), asked every 5 s.
    progress "$1" "$3"
    [[ -n "${PROGRESS_FD}" ]] || return 0
    local from="$1" to="$2" text="$3" hook="${4:-}" fd="${PROGRESS_FD}" parent="$$"
    # shellcheck disable=SC2034  # read by the step's hook (progress_build)
    STEP_STARTED="$(date +%s)"
    (
        p="${from}"; tick=0; extra=""
        while sleep 1; do
            kill -0 "${parent}" 2>/dev/null || exit 0
            # Slows down as it nears TO and never passes it: alive, not a lie.
            (( p < to - 1 )) && p=$(( p + ( (to - p) / 12 > 0 ? (to - p) / 12 : 1 ) ))
            if [[ -n "${hook}" ]] && (( tick++ % 5 == 0 )); then extra="$("${hook}" 2>/dev/null)"; fi
            printf '%s\n# %s%s\\n%s\n' "${p}" "${text}" "${extra:+   ·   ${extra}}" "$(last_log_line)" \
                1>&"${fd}" || exit 0
        done
    ) >/dev/null 2>&1 &
    TICKER_PID=$!
}

# shellcheck disable=SC1003  # tr -d '\\' deletes backslashes (zenity reads them as escapes)
last_log_line() {  # newest output line (not our own "[setup]" lines), cleaned for the window
    [[ -f "${LOG_FILE:-}" ]] || return 0
    tail -n 30 "${LOG_FILE}" 2>/dev/null | tr '\r' '\n' | grep -v -e '^\[setup\]' -e '^[[:space:]]*$' \
        | tail -n 1 | tr -d '\\' | tr -cd '[:print:]' | cut -c1-90 | sed 's/^/   /'
}

progress_busy_end() {
    if [[ -n "${TICKER_PID}" ]]; then
        kill "${TICKER_PID}" 2>/dev/null || true
        wait "${TICKER_PID}" 2>/dev/null || true
        TICKER_PID=""
    fi
}

progress_done() {  # progress_done "text": the robot drives to the end of the row, then close
    progress_busy_end
    say "$1"
    [[ -n "${PROGRESS_FD}" ]] || return 0
    if (( PROGRESS_ANIM )); then
        printf '99\n# %s\n!done\n' "$1" 1>&"${PROGRESS_FD}" 2>/dev/null || true
    fi
    progress_close
}

progress_close() {
    progress_busy_end
    if [[ -n "${PROGRESS_FD}" ]]; then
        printf '100\n' 1>&"${PROGRESS_FD}" 2>/dev/null || true
        exec {PROGRESS_FD}>&-
        PROGRESS_FD=""
        # Wait for the window to go, so the next dialog does not pop up under it.
        # At most ~10 s (the end animation is shorter): never hang here, or an
        # error dialog that follows would never be shown.
        local _t
        for (( _t = 0; _t < 100; _t++ )); do
            if [[ -z "${PROGRESS_PID}" ]] || ! kill -0 "${PROGRESS_PID}" 2>/dev/null; then break; fi
            sleep 0.1
        done
        PROGRESS_PID=""
    fi
}

write_rhic_anim() {  # the progress animation
    mkdir -p "${STATE_DIR}" 2>/dev/null || return 1
    cat > "${RHIC_ANIM}" 2>/dev/null <<'RHIC_PY' || return 1
#!/usr/bin/env python3
"""The setup's progress window animation: a pixel-art RHIC weeding a row.

Sits between the setup and zenity:

    setup --> rhic_progress.py --> zenity --progress

It reads zenity's progress protocol from stdin ("PCT" lines, "# text" lines)
plus one extra line, "!done", and writes the same protocol to zenity four
times a second with a fresh frame on top of the status text:

  * the RHIC (shaped after assets/agripass-robot.png), side view, driving
    along a row: the field scrolls past and the wheels turn.
  * the robot drives right to left and moves forward across the window as
    the percentage grows.
  * under the status text: "N weeds left" - the field starts with WEEDS and
    the count follows the real progress down to 0 at the end of the row - and
    the time since setup started, so a long step visibly keeps going.
  * after "!done": the end-of-row post comes in, the robot drives up to it
    and stops; then the window closes.

On end of input without "!done" (an error, or a reboot in the middle) it
closes the window at once. zenity's status text is plain text in a
proportional font, so the picture is Braille characters: each is a 2x4 block
of dots and all have the same width. 128x40 dots = 64 characters x 10 lines.

Preview without zenity (needs Pillow):  rhic_progress.py --preview DIR
"""
import math
import sys
import threading
import time

W, H = 128, 40
SOIL = 34                     # soil surface row
PERIOD = 120                  # field length before the pattern repeats
SPEED = 2                     # field scroll per frame, px
FPS = 4
TRAVEL = 24                   # px the robot moves forward from 0 % to 100 %
WEEDS = 100                   # weeds in the row at 0 %; "weeds left" counts down with the progress
PARKED_FRAMES = 10            # how long it stands at the post before closing

# Everything is drawn facing right, then mirrored (FLIP) so the robot drives
# to the left; text is placed so it still reads left to right.
FLIP = True

# Robot, in its own coordinates (shifted forward by its travel when drawn).
# The body is drawn at high x, then mirrored within the robot (BODY_MIRROR).
BODY_MIRROR = 8 + 86          # x -> BODY_MIRROR - x (the chassis is symmetric)
FRONT = 86                    # front end of the chassis
WHEELS = (21, 73)             # wheel centres (rear, front)
WHEEL_Y, WHEEL_R = 25, 9
TOOL_X = 45                   # front tool centre
TOOL_TOP = 20                 # rod top (on the chassis)
HEAD = {"lift": 26, "rest": 31, "half": 34, "dig": 37}   # tool head row
BEHIND = 3                    # tools drawn behind the front one
BEHIND_STEP = (4, -1)         # offset per tool further back

CROP = ["...#.#...",
        ".#.###.#.",
        "##.###.##",
        ".###.###.",
        "..#####..",
        "....#...."]
WEED = ["#.#.#",
        ".###.",
        "#.#.#",
        "..#.."]
# Field pattern: (x, kind), repeated every PERIOD px
FIELD = [(6, "crop"), (24, "weed"), (34, "weed"), (48, "crop"), (66, "weed"),
         (82, "crop"), (98, "weed"), (108, "weed")]

FONT = {  # 5x7 dot-matrix letters (I is 1 wide)
    "A": [".###.", "#...#", "#...#", "#####", "#...#", "#...#", "#...#"],
    "G": [".###.", "#...#", "#....", "#.###", "#...#", "#...#", ".###."],
    "I": ["#", "#", "#", "#", "#", "#", "#"],
    "P": ["####.", "#...#", "#...#", "####.", "#....", "#....", "#...."],
    "R": ["####.", "#...#", "#...#", "####.", "#.#..", "#..#.", "#...#"],
    "S": [".####", "#....", "#....", ".###.", "....#", "....#", "####."],
}


class Canvas:
    def __init__(self):
        self.px = [[0] * W for _ in range(H)]
        self.ox = 0                         # x offset for everything drawn
        self.mirror = False                 # mirror within the robot (the body)

    def set(self, x, y, v=1, raw=False):
        if not raw:                         # raw: screen x, no offset or mirroring
            if self.mirror:
                x = BODY_MIRROR - x
            x += self.ox
            if FLIP:
                x = W - 1 - x
        if 0 <= x < W and 0 <= y < H:
            self.px[y][x] = v

    def rect(self, x0, y0, x1, y1, v=1):
        for y in range(y0, y1 + 1):
            for x in range(x0, x1 + 1):
                self.set(x, y, v)

    def sprite(self, rows, x0, y0):
        for dy, row in enumerate(rows):
            for dx, c in enumerate(row):
                if c == "#":
                    self.set(x0 + dx, y0 + dy)

    def braille(self):
        dots = ((0, 0, 0x01), (0, 1, 0x02), (0, 2, 0x04), (1, 0, 0x08),
                (1, 1, 0x10), (1, 2, 0x20), (0, 3, 0x40), (1, 3, 0x80))
        px = self.px
        return "\\n".join(
            "".join(chr(0x2800 + sum(bit for dx, dy, bit in dots if px[by + dy][bx + dx]))
                    for bx in range(0, W, 2))
            for by in range(0, H, 4))


def text_width(text, gap=2):
    return sum(len(FONT[ch][0]) for ch in text) + gap * (len(text) - 1)


def write(c, text, x, y, gap=2):
    if c.mirror:
        x = BODY_MIRROR - x - text_width(text, gap) + 1
    x += c.ox
    if FLIP:                                # same place, letters not mirrored
        x = W - x - text_width(text, gap)
    for ch in text:
        for dy, row in enumerate(FONT[ch]):
            for dx, v in enumerate(row):
                if v == "#":
                    c.set(x + dx, y + dy, raw=True)
        x += len(FONT[ch][0]) + gap


def draw_body(c, bob):
    y = bob
    c.mirror = True
    # rear block and the taller main body, both with bevelled top corners
    c.rect(12, 7 + y, 38, 17 + y)
    c.rect(38, 4 + y, 80, 17 + y)
    for i in range(3):
        c.rect(12, 7 + y + i, 14 - i, 7 + y + i, 0)
        c.rect(38, 4 + y + i, 40 - i, 4 + y + i, 0)
    for i in range(5):                      # sloped front
        c.rect(80 - 4 + i, 4 + y + i, 80, 4 + y + i, 0)
    # a light name panel along the body with dot-matrix letters
    pw = text_width("AGRIPASS")
    x0 = 12 + (69 - pw) // 2
    c.rect(x0 - 2, 8 + y, x0 + pw + 1, 16 + y, 0)
    write(c, "AGRIPASS", x0, 9 + y)
    # mast on the front corner
    c.rect(77, 1 + y, 77, 4 + y)
    c.rect(76, 0 + y, 82, 2 + y)
    c.set(82, 2 + y, 0)
    c.mirror = False
    # open chassis frame with the tool beam
    c.rect(8, 18 + y, FRONT, 19 + y)
    c.rect(TOOL_X - 3, 20 + y, TOOL_X + 3 + BEHIND * BEHIND_STEP[0], 20 + y)


def draw_wheel(c, cx, angle):
    for y in range(WHEEL_Y - WHEEL_R - 2, WHEEL_Y + WHEEL_R + 3):
        for x in range(cx - WHEEL_R - 2, cx + WHEEL_R + 3):
            d = math.hypot(x - cx, y - WHEEL_Y)
            a = math.atan2(y - WHEEL_Y, x - cx) - angle
            lug = math.cos(a * 8) > 0.3     # tread lugs on the tyre
            if d <= WHEEL_R - 2.5:
                c.set(x, y, 0)
            if WHEEL_R - 2.5 < d <= WHEEL_R + (1.0 if lug else 0):
                c.set(x, y, 1)
            elif d <= 2.2:                  # hub
                c.set(x, y, 1)
    for k in range(4):                      # spokes show the wheel turning
        a = angle + k * math.pi / 2
        for r in (3.0, 4.5):
            c.set(round(cx + r * math.cos(a)), round(WHEEL_Y + r * math.sin(a)))


def draw_tool(c, x, head, bob, dotted=False):
    for y in range(TOOL_TOP + bob, head):   # rod: dashed when further back
        if not dotted or y % 2 == 0:
            c.set(x, y)
    for dx in (-1, 0, 1):
        c.set(x + dx, head)
    if not dotted:
        c.set(x, head + 1)


class Scene:
    def __init__(self):
        self.i = 0                # frames drawn
        self.offset = 0           # how far the field has scrolled
        self.rx = 0               # robot travel across the window
        self.target_rx = 0
        self.weeds = 0            # weeds removed
        self.dug = set()
        self.post = None          # end-of-row post (field x), once finishing
        self.parked = 0           # frames shown parked

    @property
    def finished(self):
        return self.parked >= PARKED_FRAMES

    def finish(self):
        if self.post is None:
            self.target_rx = TRAVEL
            self.post = self.offset + W + 2

    def frame(self):
        c = Canvas()
        moving = self.parked == 0
        bob = 1 if moving and self.i % 4 >= 2 else 0
        tool_x = TOOL_X + self.rx
        # soil: surface line plus a scrolling texture
        c.rect(0, SOIL, W - 1, SOIL)
        for y in range(SOIL + 1, H):
            for x in range(W):
                if ((x + self.offset) * 7 + y * 13) % 11 == 0:
                    c.set(x, y)
        # plants
        state = "rest"
        first = (self.offset - 20) // PERIOD
        for k in range(first, first + 3):
            for j, (pos, kind) in enumerate(FIELD):
                fx = pos + k * PERIOD
                x = fx - self.offset
                if x < -10 or x > W or (self.post is not None and fx > self.post - 12):
                    continue
                if kind == "crop":
                    c.sprite(CROP, x, SOIL - len(CROP))
                    if abs(x + 4 - tool_x) <= 6:
                        state = "lift"
                    continue
                d = x + 2 - tool_x          # weed centre to the tool
                if self.post is not None and d > 2:
                    continue                # end of the row: nothing left ahead
                if 0 <= d <= 2:
                    state = "dig"
                    if (k, j) not in self.dug:
                        self.dug.add((k, j))
                        self.weeds += 1
                elif 3 <= d <= 4 and state == "rest":
                    state = "half"
                if d > 0:                   # not dug yet
                    c.sprite(WEED, x, SOIL - len(WEED))
                elif d >= -5 and moving:    # just dug: clods fly up
                    for cx, cy in ((-3, -2), (2, -4), (4, -1), (-2, -5)):
                        c.set(tool_x + cx + d // 2, SOIL + cy)
        self.dug = {w for w in self.dug if w[0] >= first - 1}
        if self.post is not None:           # end-of-row post with a flag
            px = self.post - self.offset
            c.rect(px, 16, px + 1, SOIL - 1)
            c.rect(px + 2, 16, px + 7, 20)
        # the robot
        c.ox = self.rx
        draw_body(c, bob)
        for k in range(BEHIND, 0, -1):      # the row of tools behind, furthest first
            stab = moving and (self.i * 5 + k * 7) % 11 == 0
            self.weeds += stab
            dx, dy = BEHIND_STEP[0] * k, BEHIND_STEP[1] * k
            draw_tool(c, TOOL_X + dx, HEAD["dig" if stab else "rest"] + dy, bob + dy, dotted=True)
        draw_tool(c, TOOL_X, HEAD[state if moving else "rest"], bob)
        if state == "dig" and moving:       # head in the ground: open the surface
            c.set(TOOL_X - 2, SOIL, 0); c.set(TOOL_X + 2, SOIL, 0)
        for wx in WHEELS:
            draw_wheel(c, wx, self.offset / WHEEL_R)
        self.advance()
        return c.braille()

    def advance(self):
        self.i += 1
        if self.parked:
            self.parked += 1
            return
        if self.rx < self.target_rx:        # creep forward with the progress
            self.rx += 1
        if self.post is not None and self.post - self.offset <= FRONT + self.rx + 3:
            self.parked = 1                 # reached the end of the row
            return
        self.offset += SPEED


def status(text, pct, elapsed, done=False):
    left = 0 if done else max(1, math.ceil(WEEDS * (100 - pct) / 100))
    noun = "weed" if left == 1 else "weeds"
    m, s = divmod(int(elapsed), 60)
    h, m = divmod(m, 60)
    clock = f"{h}:{m:02d}:{s:02d}" if h else f"{m}:{s:02d}"
    return f"{text}\\n\\n🌱 {left} {noun} left    ⏱ {clock}"


def run():
    st = {"pct": 0, "text": "Starting ...", "done": False, "eof": False}

    def read():
        for line in sys.stdin:
            line = line.rstrip("\n")
            if line == "!done":
                st["done"] = True
            elif line.startswith("#"):
                st["text"] = line[1:].strip()
            else:
                try:
                    st["pct"] = max(0, min(100, int(float(line))))
                except ValueError:
                    pass
        st["eof"] = True

    threading.Thread(target=read, daemon=True).start()
    scene = Scene()
    started = time.monotonic()
    try:
        while True:
            if st["eof"] and not st["done"]:
                break                       # error or reboot: close at once
            if st["done"]:
                scene.finish()
            else:
                scene.target_rx = st["pct"] * TRAVEL // 100
            frame = scene.frame()
            # 100 would close the window (--auto-close): only at the very end
            sys.stdout.write(f"{min(st['pct'], 99)}\n# {frame}\\n\\n"
                             f"{status(st['text'], st['pct'], time.monotonic() - started, st['done'])}\n")
            sys.stdout.flush()
            if scene.finished and st["eof"]:
                break
            time.sleep(1 / FPS)
        sys.stdout.write("100\n")
        sys.stdout.flush()
    except BrokenPipeError:                 # window closed
        pass


def preview(out_dir):
    """Write a run (0 % -> 100 % -> parked) as enlarged PNGs."""
    from pathlib import Path
    from PIL import Image
    d = Path(out_dir)
    d.mkdir(parents=True, exist_ok=True)
    scene = Scene()
    n = 0
    while not scene.finished:
        if n < 80:
            scene.target_rx = min(n, 79) * TRAVEL // 80
        else:
            scene.finish()
        c = scene.frame().replace("\\n", "\n")
        # decode the Braille back into dots, so the preview is what zenity gets
        bits = {(0, 0): 0x01, (0, 1): 0x02, (0, 2): 0x04, (1, 0): 0x08,
                (1, 1): 0x10, (1, 2): 0x20, (0, 3): 0x40, (1, 3): 0x80}
        rows = c.split("\n")
        img = Image.new("L", (W, H), 255)
        img.putdata([0 if (ord(rows[y // 4][x // 2]) - 0x2800) & bits[(x % 2, y % 4)] else 255
                     for y in range(H) for x in range(W)])
        img.resize((W * 5, H * 5), Image.NEAREST).save(d / f"frame{n:03d}.png")
        n += 1
    print(f"{n} frames, {scene.weeds} weeds removed")


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--preview":
        preview(sys.argv[2])
    else:
        run()
RHIC_PY
}

# --------------------------------------------------------------- preflight

preflight() {
    [[ "$(id -u)" -ne 0 ]] || die "Run this as the normal robot user, not root.
(sudo is used internally where needed.)"

    if [[ "${USER}" != "${EXPECTED_USER}" ]]; then
        ui_confirm "Robots are set up as the user '${EXPECTED_USER}', but you are '${USER}'.
The software would be installed for '${USER}' (/home/${USER}).

Continue anyway?" || exit 1
    fi

    # shellcheck disable=SC1091
    . /etc/os-release
    if [[ "${ID:-}" != "ubuntu" || "${VERSION_ID:-}" != "24.04" ]]; then
        ui_confirm "This setup is made for Ubuntu 24.04, but this PC runs ${PRETTY_NAME:-an unknown OS}.

Continue anyway?" || exit 1
    fi

    progress 3 "🌐 Checking the internet connection ..."
    wget -q --spider --timeout=15 https://github.com \
        || die "Cannot reach github.com. Connect this PC to the internet and run the script again."

    # One password prompt up front, then keep sudo alive for the whole run.
    # Wrong password: ask again until it is right, or the operator cancels.
    if (( GUI )) && ! sudo -n true 2>/dev/null; then
        local pw title="${TITLE}: password for ${USER}"
        while true; do
            pw="$(zenity --password --title="${title}" 2>/dev/null)" || exit 1
            if printf '%s\n' "${pw}" | sudo -S -v 2>/dev/null; then break; fi
            title="Wrong password - try again (${USER})"
        done
        unset pw
    else
        say "sudo password for ${USER} may be requested below (Ctrl+C to stop)."
        until sudo -v; do say "Wrong password - try again."; done
    fi
    # Output away from the log pipe: an orphaned sleep must not keep tee alive.
    # Not holding the progress window's pipe: an inherited copy kept the window
    # open forever, and progress_close (on an error) waited on it - a deadlock.
    (
        if [[ -n "${PROGRESS_FD:-}" ]]; then eval "exec ${PROGRESS_FD}>&-"; fi
        while true; do sudo -n true; sleep 50; kill -0 "$$" 2>/dev/null || exit; done
    ) >/dev/null 2>&1 &
    SUDO_KEEPALIVE_PID=$!
}

# --------------------------------------------------------------- robot name

trim() {  # no xargs: a quote in the input would make it fail and end the script
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    printf '%s' "${s%"${s##*[![:space:]]}"}"
}

# Robot name as people write it ("Beta 2.2"): letters, digits, spaces, dots,
# dashes, underscores; 1-32 characters, starting and ending with a letter/digit.
valid_name() { [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9\ ._-]{0,30}[A-Za-z0-9])?$ ]]; }

# Hostnames allow no spaces or dots: "Beta 2.2" -> "beta-2-2".
host_name_for() {
    local s="${1,,}"
    s="$(printf '%s' "${s}" | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
    printf '%s' "${s}"
}

ask_robot_name() {
    local default="" name
    if [[ -f "${STATE_FILE}" ]]; then
        # shellcheck disable=SC1090
        default="$(. "${STATE_FILE}"; echo "${ROBOT_NAME:-}")"
    fi
    if (( RESUME )) && valid_name "${default}"; then   # after the reboot: asked already
        ROBOT_NAME="${default}"; ROBOT_HOST="$(host_name_for "${default}")"
        return 0
    fi
    while true; do
        name="$(ui_entry "What is this robot's name?

For example:  Beta 2.2
Letters, digits, spaces, dots and dashes." "${default}")" || exit 1
        name="$(trim "${name}")"
        if ! valid_name "${name}"; then
            ui_error "'${name}' is not a valid robot name.
Use 1-32 letters, digits, spaces, dots, dashes or underscores,
starting and ending with a letter or digit."
            continue
        fi
        ui_confirm "Robot name:      ${name}
Computer name:   $(host_name_for "${name}")

Is this correct?" && break
    done
    ROBOT_NAME="${name}"
    ROBOT_HOST="$(host_name_for "${name}")"
    save_state
}

save_state() {
    # %q: the name may contain spaces; the file is sourced on later runs.
    {
        echo "# Written by agripass-robot-setup/bootstrap.sh - read on later runs."
        printf 'ROBOT_NAME=%q\n' "${ROBOT_NAME}"
        printf 'ROBOT_HOST=%q\n' "${ROBOT_HOST}"
        printf 'CLONE_DIR=%q\n' "${CLONE_DIR}"
        printf 'BRANCH=%q\n' "${BRANCH}"
        printf 'GITHUB_ACCOUNT=%q\n' "${GITHUB_ACCOUNT:-}"
    } > "${STATE_FILE}"
}

# --------------------------------------------------------------- updates

stop_auto_updates() {
    # First thing after sudo: on a fresh Ubuntu the background updater starts
    # minutes after boot, holds the apt lock and can swap the NVIDIA driver or
    # kernel under us. Robots never update by themselves.
    progress_busy 8 14 "🔒 Turning off automatic updates ..."
    sudo systemctl disable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
    # A run already in progress: stop it (unattended-upgrades finishes its current package first).
    progress_busy 14 24 "🔒 Stopping an update that is already running (can take a few minutes) ..."
    sudo systemctl stop apt-daily.service apt-daily-upgrade.service >/dev/null 2>&1 || true
    sudo systemctl disable --now unattended-upgrades.service >/dev/null 2>&1 || true
    progress 25 "🔒 Automatic updates: turning off snap, Software Center and update pop-ups ..."
    sudo tee /etc/apt/apt.conf.d/20auto-upgrades >/dev/null <<'EOF'
// AgriPass robot: no automatic updates (set by agripass-robot-setup/bootstrap.sh)
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Download-Upgradeable-Packages "0";
APT::Periodic::Unattended-Upgrade "0";
APT::Periodic::AutocleanInterval "0";
EOF
    # Snaps (Firefox etc.) refresh on their own too.
    sudo snap refresh --hold >/dev/null 2>&1 || true
    # GNOME Software downloads and the "updates available" popup.
    gsettings set org.gnome.software download-updates false 2>/dev/null || true
    gsettings set org.gnome.software allow-updates false 2>/dev/null || true
    mkdir -p "${HOME}/.config/autostart"
    printf '[Desktop Entry]\nHidden=true\n' > "${HOME}/.config/autostart/update-notifier.desktop"
    progress 28 "🔒 Automatic updates are off."
}

# --------------------------------------------------------------- packages

APT_WAIT=(-o DPkg::Lock::Timeout=600)   # wait for a lock instead of failing

install_packages() {
    progress_busy 29 31 "📦 Updating the package list ..."
    sudo apt-get "${APT_WAIT[@]}" update -q
    progress_busy 31 33 "📦 Installing git, ssh and helper tools ..."
    sudo apt-get "${APT_WAIT[@]}" install -y -q git openssh-client wget
    # Optional: xdotool minimizes the terminal behind the progress window (X11).
    sudo apt-get "${APT_WAIT[@]}" install -y -q xdotool || true
    # Optional helper: qrencode (key request as a QR code). Without it the
    # request is still shown as text and saved to a file, so it is not fatal.
    # only changes how the key reaches GitHub, so a failure here is not fatal.
    sudo apt-get "${APT_WAIT[@]}" install -y -q qrencode || say "qrencode not available - the key will be shown as text."
}

# --------------------------------------------------------------- ssh key

KEY_FILE=""
REMOTE_KEY_FILE=""   # sent with the GitHub key; robot_steps.sh sets up what uses it

setup_ssh_key() {
    KEY_FILE="${HOME}/.ssh/github_${ROBOT_HOST}"
    REMOTE_KEY_FILE="${HOME}/.ssh/remote_access_${ROBOT_HOST}"
    mkdir -p "${HOME}/.ssh"
    chmod 700 "${HOME}/.ssh"
    # No passphrase: both are used unattended.
    [[ -f "${REMOTE_KEY_FILE}" ]] || ssh-keygen -q -t ed25519 -N "" -C "${ROBOT_NAME}" -f "${REMOTE_KEY_FILE}"

    if [[ -f "${KEY_FILE}" ]]; then
        say "GitHub key already exists at ${KEY_FILE} - keeping it."
    else
        progress 34 "🔑 Creating this robot's GitHub key ..."
        # No passphrase: the robot must git pull unattended.
        ssh-keygen -q -t ed25519 -N "" -C "${ROBOT_NAME}" -f "${KEY_FILE}"
    fi

    # Our github.com block goes first in ~/.ssh/config (first match wins).
    local cfg="${HOME}/.ssh/config" tmp
    touch "${cfg}"
    chmod 600 "${cfg}"
    tmp="$(mktemp)"
    {
        echo "# >>> agripass-github (managed by bootstrap.sh) >>>"
        echo "Host github.com"
        echo "    HostName github.com"
        echo "    User git"
        echo "    IdentityFile ${KEY_FILE}"
        echo "    IdentitiesOnly yes"
        echo "# <<< agripass-github <<<"
        sed '/^# >>> agripass-github/,/^# <<< agripass-github/d' "${cfg}"
    } > "${tmp}"
    mv "${tmp}" "${cfg}"
    chmod 600 "${cfg}"

    local kh="${HOME}/.ssh/known_hosts"
    touch "${kh}"
    if ! ssh-keygen -F github.com -f "${kh}" 2>/dev/null | grep -qF "${GITHUB_HOST_KEY#ssh-ed25519 }"; then
        echo "github.com ${GITHUB_HOST_KEY}" >> "${kh}"
    fi
}

GITHUB_ACCOUNT=""

github_access_ok() {
    # ssh -T always exits 1 on GitHub; success is in the greeting.
    local out
    out="$(ssh -T -o BatchMode=yes -o ConnectTimeout=15 git@github.com 2>&1 || true)"
    if [[ "${out}" =~ Hi\ ([^!]+)! ]]; then
        GITHUB_ACCOUNT="${BASH_REMATCH[1]}"
        return 0
    fi
    return 1
}

# ----------------------------------------------- system setup (stage 1)
# Generic Ubuntu setup that needs no AgriPass code, so it runs here while the
# support team approves the key: base packages, VS Code, NVIDIA driver,
# Docker, and holding driver + kernel. This is the only copy: to repair any of
# it later, run the bootstrap command again (each item is checked first).
#
# After this, the driver, the docker group, autologin and X11 need a reboot:
# recorded in the state (record_reboot_needed), done before stage 2.

BASE_PACKAGES=(
    git wget curl vim net-tools rsync
    openssh-server        # remote access to this PC
    python3.12-venv       # UI virtual environment
    python3-yaml          # recording sync scripts run on the host python
    libxcb-cursor-dev     # PyQt6 UI
    ubuntu-drivers-common # picks the NVIDIA driver (ubuntu-drivers)
)

check_base_packages() {
    local missing=() p
    for p in "${BASE_PACKAGES[@]}"; do
        dpkg-query -W -f='${Status}' "${p}" 2>/dev/null | grep -qE ' ok installed$' || missing+=("${p}")
    done
    if (( ${#missing[@]} )); then
        echo "missing packages: ${missing[*]}"
        return 1
    fi
}

run_base_packages() {
    sudo apt-get "${APT_WAIT[@]}" update -q
    sudo DEBIAN_FRONTEND=noninteractive apt-get "${APT_WAIT[@]}" install -y -q "${BASE_PACKAGES[@]}"
}


# ------------------------------------------------------------------ VS Code

check_vscode() {
    command -v code >/dev/null 2>&1 || { echo "VS Code is not installed"; return 1; }
}

run_vscode() {
    # The .deb adds Microsoft's apt repo itself; say yes up front so it does not ask.
    echo "code code/add-microsoft-repo boolean true" | sudo debconf-set-selections
    local deb
    deb="$(mktemp --suffix=.deb)"
    wget -q -O "${deb}" "https://code.visualstudio.com/sha/download?build=stable&os=linux-deb-x64"
    chmod 644 "${deb}"   # apt's sandbox user must be able to read it
    sudo DEBIAN_FRONTEND=noninteractive apt-get "${APT_WAIT[@]}" install -y -q "${deb}"
    rm -f "${deb}"
}


# ------------------------------------------------------------------ NVIDIA driver

MIN_NVIDIA=580
NOUVEAU_BLACKLIST=/etc/modprobe.d/blacklist-nouveau.conf

# "Installed" is "<want> ok installed": "install ok installed", or "hold ok
# installed" once hold_packages has run - matching only the first made every
# check after the hold fail (and re-run its step) forever.
nvidia_installed_version() {  # highest installed nvidia-driver-N, or nothing
    dpkg-query -W -f='${Package} ${Status}\n' 'nvidia-driver-*' 2>/dev/null \
        | awk '/ ok installed$/ {print $1}' \
        | sed -n -E 's/^nvidia-driver-([0-9]+).*/\1/p' | sort -n | tail -1
}

pick_nvidia_driver() {  # prints "<driver package> <signed kernel modules package>"
    # Ubuntu's recommendation knows the GPU (e.g. open modules only on newer
    # GPUs); take it when it is new enough, else the plain 580.
    local list rec want line mods
    list="$(ubuntu-drivers list 2>/dev/null || true)"
    [[ -n "${list}" ]] || return 1
    rec="$(ubuntu-drivers devices 2>/dev/null | awk '/recommended/ {print $3; exit}')"
    if [[ "${rec}" =~ ^nvidia-driver-([0-9]+) ]] && (( BASH_REMATCH[1] >= MIN_NVIDIA )); then
        want="${rec}"
    else
        want="nvidia-driver-${MIN_NVIDIA}"
    fi
    line="$(grep -E "^${want}," <<< "${list}" | head -1)"
    [[ -n "${line}" ]] || return 1
    mods="$(sed -n -E 's/.*kernel modules provided by ([^)]+)\).*/\1/p' <<< "${line}")"
    echo "${want} ${mods}"
}

check_nvidia_driver() {
    local v
    v="$(nvidia_installed_version)"
    if [[ -z "${v}" ]]; then echo "no NVIDIA driver installed"; return 1; fi
    if (( v < MIN_NVIDIA )); then echo "NVIDIA driver ${v} installed, need >= ${MIN_NVIDIA}"; return 1; fi
    # Ours or the NVIDIA packages' own file - ask modprobe, not one path. Captured
    # first: "| grep -q" would stop reading early, modprobe dies of SIGPIPE, and
    # with pipefail the check fails although the line is there.
    local cfg
    cfg="$(modprobe --showconfig 2>/dev/null || true)"
    grep -qxF 'blacklist nouveau' <<< "${cfg}" || { echo "nouveau is not blacklisted"; return 1; }
}

run_nvidia_driver() {
    lspci 2>/dev/null | grep -qi nvidia || { echo "no NVIDIA GPU found on this PC"; return 1; }
    command -v ubuntu-drivers >/dev/null 2>&1 \
        || { echo "ubuntu-drivers is missing (package ubuntu-drivers-common)"; return 1; }
    local pick
    pick="$(pick_nvidia_driver)" || { echo "Ubuntu offers no NVIDIA driver >= ${MIN_NVIDIA} for this GPU"; return 1; }
    # Blacklist first: the driver install rebuilds the boot image (initramfs)
    # itself and picks this up. A second "update-initramfs -u" afterwards cost
    # several more silent minutes (the image carries the driver's firmware).
    printf 'blacklist nouveau\noptions nouveau modeset=0\n' | sudo tee "${NOUVEAU_BLACKLIST}" >/dev/null
    echo "Installing ${pick} (the boot image rebuild at the end takes a few quiet minutes)"
    # shellcheck disable=SC2086  # two package names
    sudo DEBIAN_FRONTEND=noninteractive apt-get "${APT_WAIT[@]}" install -y -q ${pick}
}


# ------------------------------------------------------------------ Docker

DOCKER_PACKAGES=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)

check_docker() {
    local p
    for p in "${DOCKER_PACKAGES[@]}"; do
        dpkg-query -W -f='${Status}' "${p}" 2>/dev/null | grep -qE ' ok installed$' \
            || { echo "${p} is not installed"; return 1; }
    done
    id -nG "${USER}" | tr ' ' '\n' | grep -qx docker \
        || { echo "${USER} is not in the docker group"; return 1; }
}

run_docker() {
    # Docker's own apt repo (docs.docker.com/engine/install/ubuntu).
    sudo install -m 0755 -d /etc/apt/keyrings
    sudo wget -q -O /etc/apt/keyrings/docker.asc https://download.docker.com/linux/ubuntu/gpg
    sudo chmod a+r /etc/apt/keyrings/docker.asc
    # shellcheck disable=SC1091
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "${UBUNTU_CODENAME:-${VERSION_CODENAME}}") stable" \
        | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
    sudo apt-get "${APT_WAIT[@]}" update -q
    sudo DEBIAN_FRONTEND=noninteractive apt-get "${APT_WAIT[@]}" install -y -q "${DOCKER_PACKAGES[@]}"
    sudo usermod -aG docker "${USER}"   # takes effect after the reboot below
    sudo systemctl enable --now docker
}


# ------------------------------------------------------------------ hold packages

held_candidates() {  # installed driver + kernel packages that must not change by accident
    dpkg-query -W -f='${Package} ${Status}\n' 'nvidia-driver-*' 'linux-modules-nvidia-*' \
        'linux-generic*' 'linux-image-generic*' 'linux-headers-generic*' 2>/dev/null \
        | awk '/ ok installed$/ {print $1}'
}

check_hold_packages() {
    local held missing=() p
    held="$(apt-mark showhold 2>/dev/null)"
    while read -r p; do
        [[ -n "${p}" ]] || continue
        grep -qx "${p}" <<< "${held}" || missing+=("${p}")
    done <<< "$(held_candidates)"
    if (( ${#missing[@]} )); then echo "not held: ${missing[*]}"; return 1; fi
}

run_hold_packages() {
    local pkgs
    mapfile -t pkgs < <(held_candidates)
    (( ${#pkgs[@]} )) || return 0
    sudo apt-mark hold "${pkgs[@]}"
}

# ----------------------------------------------- automatic updates (check for --doctor)

check_no_auto_updates() {   # stop_auto_updates (above) does the work, first thing
    local u
    for u in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service; do
        if systemctl is-enabled --quiet "${u}" 2>/dev/null; then echo "${u} is enabled"; return 1; fi
    done
    if grep -qsE '"1"' /etc/apt/apt.conf.d/20auto-upgrades; then
        echo "/etc/apt/apt.conf.d/20auto-upgrades still turns updates on"; return 1
    fi
}

# ----------------------------------------------- automatic login

GDM_CONF=/etc/gdm3/custom.conf

check_autologin() {
    grep -qiE '^[[:space:]]*AutomaticLoginEnable[[:space:]]*=[[:space:]]*true[[:space:]]*$' "${GDM_CONF}" 2>/dev/null \
        || { echo "automatic login is off (${GDM_CONF})"; return 1; }
    grep -qE "^[[:space:]]*AutomaticLogin[[:space:]]*=[[:space:]]*${USER}[[:space:]]*\$" "${GDM_CONF}" 2>/dev/null \
        || { echo "automatic login is not for ${USER}"; return 1; }
}

run_autologin() {
    # Before the reboot, so setup resumes after it without a password.
    [[ -f "${GDM_CONF}" ]] || printf '[daemon]\n' | sudo tee "${GDM_CONF}" >/dev/null
    sudo sed -i -E '/^[[:space:]]*#?[[:space:]]*AutomaticLogin(Enable)?[[:space:]]*=/d' "${GDM_CONF}"
    grep -q '^\[daemon\]' "${GDM_CONF}" || echo '[daemon]' | sudo tee -a "${GDM_CONF}" >/dev/null
    sudo sed -i "/^\[daemon\]/a AutomaticLoginEnable=true\nAutomaticLogin=${USER}" "${GDM_CONF}"
}

# ----------------------------------------------- X11

check_x11() {
    grep -qiE '^[[:space:]]*WaylandEnable[[:space:]]*=[[:space:]]*false[[:space:]]*$' "${GDM_CONF}" 2>/dev/null \
        || { echo "Wayland is not turned off in ${GDM_CONF} (AnyDesk needs X11)"; return 1; }
}

run_x11() {
    # AnyDesk needs X11 for incoming sessions; the containers use xhost too.
    [[ -f "${GDM_CONF}" ]] || printf '[daemon]\n' | sudo tee "${GDM_CONF}" >/dev/null
    sudo sed -i -E '/^[[:space:]]*#?[[:space:]]*WaylandEnable[[:space:]]*=/d' "${GDM_CONF}"
    grep -q '^\[daemon\]' "${GDM_CONF}" || echo '[daemon]' | sudo tee -a "${GDM_CONF}" >/dev/null
    sudo sed -i "/^\[daemon\]/a WaylandEnable=false" "${GDM_CONF}"
}

# ----------------------------------------------- no lock / blank / sleep

# "schema key=wanted value", the value as gsettings prints it
SCREEN_SETTINGS=(
    "org.gnome.desktop.screensaver lock-enabled=false"
    "org.gnome.desktop.lockdown disable-lock-screen=true"      # Win+L / "Lock" do nothing
    "org.gnome.desktop.screensaver ubuntu-lock-on-suspend=false"
    "org.gnome.desktop.session idle-delay=uint32 0"
    "org.gnome.settings-daemon.plugins.power sleep-inactive-ac-type='nothing'"
    "org.gnome.settings-daemon.plugins.power sleep-inactive-battery-type='nothing'"
    "org.gnome.settings-daemon.plugins.power idle-dim=false"
)

check_no_screen_lock() {
    local kv key want have
    for kv in "${SCREEN_SETTINGS[@]}"; do
        key="${kv%%=*}"; want="${kv#*=}"
        # shellcheck disable=SC2086  # "schema key"
        have="$(gsettings get ${key} 2>/dev/null)" || { echo "cannot read ${key} (no desktop session?)"; return 1; }
        [[ "${have}" == "${want}" ]] || { echo "${key} is ${have}, want ${want}"; return 1; }
    done
}

run_no_screen_lock() {
    local kv key want
    for kv in "${SCREEN_SETTINGS[@]}"; do
        key="${kv%%=*}"; want="${kv#*=}"
        # shellcheck disable=SC2086  # "schema key"
        gsettings set ${key} "${want#uint32 }"
    done
}

# ----------------------------------------------- light mode

check_light_theme() {
    local scheme theme
    scheme="$(gsettings get org.gnome.desktop.interface color-scheme 2>/dev/null)" \
        || { echo "cannot read the colour scheme (no desktop session?)"; return 1; }
    theme="$(gsettings get org.gnome.desktop.interface gtk-theme 2>/dev/null)"
    [[ "${scheme}" == "'default'" ]] || { echo "colour scheme is ${scheme}, want light ('default')"; return 1; }
    [[ "${theme}" != *-dark\' ]] || { echo "GTK theme is ${theme}, want a light one"; return 1; }
}

run_light_theme() {
    # Read outdoors in the sun. Keeps the accent (Yaru-blue-dark -> Yaru-blue).
    local theme
    gsettings set org.gnome.desktop.interface color-scheme 'default'
    theme="$(gsettings get org.gnome.desktop.interface gtk-theme | tr -d "'")"
    [[ "${theme}" != *-dark ]] || gsettings set org.gnome.desktop.interface gtk-theme "${theme%-dark}"
}

# ----------------------------------------------- time zone

current_timezone() { timedatectl show -p Timezone --value 2>/dev/null; }

check_timezone() {
    local tz; tz="$(current_timezone)"
    [[ -n "${tz}" && "$(state_get timezone)" == "${tz}" ]] \
        || { echo "time zone ${tz:-unknown} not confirmed by the operator"; return 1; }
}

guess_timezone() {  # from the robot's public IP; empty if offline or unknown
    local tz svc
    for svc in https://ipapi.co/timezone https://ipinfo.io/timezone; do
        tz="$(wget -q -T 5 -t 1 -O - "${svc}" 2>/dev/null | tr -d '[:space:]')" || tz=""
        if [[ -n "${tz}" ]] && grep -qxF -- "${tz}" <<< "$(timedatectl list-timezones)"; then
            echo "${tz}"; return 0
        fi
    done
}

choose_timezone() {  # choose_timezone DEFAULT -> prints the chosen zone; non-zero on cancel
    # The list: the Americas (US, South America), Europe and Israel.
    if (( GUI )); then
        # shellcheck disable=SC2046  # one list row per zone
        zenity --list "${Z_ICON[@]}" --title="${TITLE}: time zone" --width=420 --height=560 \
            --text="Choose the robot's time zone (type to search):" --column="Time zone" \
            $(timedatectl list-timezones | grep -E '^(America|Europe)/|^Asia/Jerusalem$') 2>/dev/null
    else
        ui_entry "Time zone (e.g. Asia/Jerusalem, America/Chicago)" "$1"
    fi
}

run_timezone() {
    # The operator always confirms: the IP can belong to a gateway in another country.
    local tz guess source
    guess="$(guess_timezone)"
    if [[ -n "${guess}" ]]; then
        tz="${guess}"; source="found from the robot's internet location"
    else
        tz="$(current_timezone)"; source="could not look it up - this is the current setting"
    fi
    if ! ui_confirm "Time zone: ${tz}
(${source})

Is this right? Choose No to pick another one."; then
        tz="$(choose_timezone "${tz}")" || return 75
        [[ -n "${tz}" ]] || return 75
    fi
    grep -qxF -- "${tz}" <<< "$(timedatectl list-timezones)" || { echo "unknown time zone: ${tz}"; return 1; }
    sudo timedatectl set-timezone "${tz}"
    sudo timedatectl set-ntp true || true
    state_set timezone "${tz}"
    echo "Time zone set to ${tz}."
}

# ----------------------------------------------- AnyDesk

check_anydesk() {
    command -v anydesk >/dev/null 2>&1 || { echo "AnyDesk is not installed"; return 1; }
    systemctl is-active --quiet anydesk || { echo "the AnyDesk service is not running"; return 1; }
    [[ "$(state_get anydesk_password)" == "set" ]] || { echo "no unattended-access password set"; return 1; }
}

run_anydesk() {
    # Unattended-access password: asked here, never stored by us.
    if ! command -v anydesk >/dev/null 2>&1; then
        sudo install -m 0755 -d /etc/apt/keyrings
        sudo wget -q -O /etc/apt/keyrings/keys.anydesk.com.asc https://keys.anydesk.com/repos/DEB-GPG-KEY
        sudo chmod a+r /etc/apt/keyrings/keys.anydesk.com.asc
        echo "deb [signed-by=/etc/apt/keyrings/keys.anydesk.com.asc] https://deb.anydesk.com all main" \
            | sudo tee /etc/apt/sources.list.d/anydesk-stable.list >/dev/null
        sudo apt-get "${APT_WAIT[@]}" update -q
        sudo DEBIAN_FRONTEND=noninteractive apt-get "${APT_WAIT[@]}" install -y -q anydesk
    fi
    sudo systemctl enable --now anydesk

    if [[ "$(state_get anydesk_password)" != "set" ]]; then
        local pw pw2
        while true; do
            pw="$(ui_password "AnyDesk unattended-access password (8+ characters; Cancel = later)")" || return 75
            (( ${#pw} >= 8 )) || { ui_error "Use at least 8 characters."; continue; }
            pw2="$(ui_password "AnyDesk password again")" || return 75
            [[ "${pw}" == "${pw2}" ]] && break
            ui_error "The two passwords are not the same."
        done
        printf '%s\n' "${pw}" | sudo anydesk --set-password
        unset pw pw2
        state_set anydesk_password set
    fi
    local id
    id="$(anydesk --get-id 2>/dev/null || sudo anydesk --get-id 2>/dev/null || true)"
    [[ -z "${id}" ]] || { state_set anydesk_id "${id}"; ui_info "AnyDesk is ready. This robot's AnyDesk ID:  ${id}" "AnyDesk"; }
}

# ----------------------------------------------- the list
# Questions first (time zone, AnyDesk password) while the operator is still here.

SYSTEM_STEPS=(timezone anydesk base_packages vscode nvidia_driver docker hold_packages
              autologin x11 no_screen_lock light_theme)
SYSTEM_TITLES=("Time zone" "AnyDesk remote access" "Base packages" "Visual Studio Code"
               "NVIDIA driver ${MIN_NVIDIA}+" "Docker" "Driver and kernel held"
               "Automatic login (no password at start)" "X11 desktop (needed by AnyDesk)"
               "No lock screen, blanking or sleep" "Light mode (not dark)")
# shellcheck disable=SC2034  # read through run_phase's nameref
SYSTEM_WEIGHTS=(1 3 2 3 8 4 1 1 1 1 1)    # share of the bar, roughly minutes
NEEDS_REBOOT=0

run_phase() {  # run_phase SYSTEM|RUNTIME FROM TO: each step checked, run only if needed
    local -n ids="$1_STEPS" titles="$1_TITLES" weights="$1_WEIGHTS"
    local from="$2" to="$3" n i id title a b out rc wsum=0 wdone=0 hook
    n=${#ids[@]}
    for (( i = 0; i < n; i++ )); do wsum=$(( wsum + weights[i] )); done
    for (( i = 0; i < n; i++ )); do
        id="${ids[i]}"; title="${titles[i]}"
        a=$(( from + (to - from) * wdone / wsum )); wdone=$(( wdone + weights[i] ))
        b=$(( from + (to - from) * wdone / wsum ))
        if "check_${id}" >/dev/null 2>&1; then
            progress "${b}" "✅ ${title} (already done)"
            continue
        fi
        if [[ "$1" == RUNTIME ]] && ! app_closed_for_update; then
            progress "${b}" "⏭️ ${title}: skipped for now (the ${APP_NAME} app is open)"
            continue
        fi
        hook=""; declare -F "progress_${id}" >/dev/null && hook="progress_${id}"
        progress_busy "${a}" "${b}" "⚙️ ${title} ..." "${hook}"
        # Subshell outside any condition, so set -e stops the step at its first error.
        set +e
        ( set -e; "run_${id}" )
        rc=$?
        set -e
        if (( rc == 75 )); then      # the operator chose "later"; a rerun asks again
            progress "${b}" "⏭️ ${title}: skipped for now"
            continue
        fi
        (( rc == 0 )) || die "Step failed (exit ${rc}): ${title}
See ${LOG_FILE}. Run the setup again to retry - finished steps are skipped."
        out="$("check_${id}" 2>&1)" || die "Step ran but is still not done: ${title}
${out}"
        case "${id}" in nvidia_driver|docker|autologin|x11) NEEDS_REBOOT=1 ;; esac
        progress "${b}" "✅ ${title}"
    done
    if (( NEEDS_REBOOT )); then record_reboot_needed; fi
    return 0
}

record_reboot_needed() {
    # A rerun in the same boot (e.g. after a failed step) still knows it needs the reboot.
    local f="${STATE_DIR}/install.state" boot tmp
    boot="$(cat /proc/sys/kernel/random/boot_id)"
    touch "${f}"
    tmp="$(mktemp)"
    grep -v '^reboot_system=' "${f}" > "${tmp}" || true
    echo "reboot_system=${boot}" >> "${tmp}"
    mv "${tmp}" "${f}"
}

# ------------------------------------------- deploy key: send to support, wait
# Nobody signs in to GitHub on (or for) the robot. The robot shows its public
# key; the person in the field sends it to the AgriPass support team, who add
# it as a read-only deploy key on AgriPass/agripass-robot
# (support/add_robot_deploy_key.sh in this repo). The robot checks
# every CHECK_EVERY seconds and continues by itself once the key works.

CHECK_EVERY=20
DEPLOY_KEYS_URL="https://github.com/AgriPass/agripass-robot/settings/keys/new"
REQUEST_FILE=""

write_key_request() {
    local desktop
    desktop="$(xdg-user-dir DESKTOP 2>/dev/null || echo "${HOME}/Desktop")"
    [[ -d "${desktop}" ]] || desktop="${HOME}"
    REQUEST_FILE="${desktop}/${ROBOT_HOST}-github-key.txt"
    cat > "${REQUEST_FILE}" <<EOF
AgriPass robot - key request
Robot:    ${ROBOT_NAME}
Computer: ${ROBOT_HOST}
Send to:  ${SUPPORT_EMAIL:-the AgriPass support team}

$(key_list)

GitHub key: read-only deploy key on AgriPass/agripass-robot, added at
  ${DEPLOY_KEYS_URL}
  (or: support/add_robot_deploy_key.sh from agripass-robot-setup, with this file)
Remote access key: added by the AgriPass support team's own tool.
EOF
}

# The QR code is a mailto: link - a phone camera offers "Open in Mail" with
# the email to support already written (a plain-text QR only offers a web
# search on iPhone). The body is what the support script parses.
# No address in this public repo. The QR still needs one: an iPhone reads a
# mailto: without an address as a contact, not an email. So "To" holds a
# placeholder that the operator replaces with the support address; .invalid
# never delivers, so an email sent without replacing it bounces.
# AGRIPASS_SUPPORT_EMAIL=... in front of the command pre-fills the real
# address without it ever being committed.
SUPPORT_EMAIL="${AGRIPASS_SUPPORT_EMAIL:-}"
SUPPORT_PLACEHOLDER="enter-support-address@agripass.invalid"
QR_TO="${SUPPORT_EMAIL:-${SUPPORT_PLACEHOLDER}}"

urlencode() {  # percent-encode everything but unreserved characters (RFC 3986)
    local s="$1" out="" c i
    for (( i = 0; i < ${#s}; i++ )); do
        c="${s:i:1}"
        case "${c}" in
            [A-Za-z0-9.~_-]) out+="${c}" ;;
            *) out+="$(printf '%%%02X' "'${c}")" ;;
        esac
    done
    printf '%s' "${out}"
}

key_list() {  # the support tools read each key from the line after its label
    printf 'GitHub key:\n%s\n\nRemote access key:\n%s\n' \
        "$(cat "${KEY_FILE}.pub")" "$(cat "${REMOTE_KEY_FILE}.pub")"
}

key_email_body() {
    printf 'AgriPass robot keys\nRobot: %s\nComputer: %s\n\n%s\n' \
        "${ROBOT_NAME}" "${ROBOT_HOST}" "$(key_list)"
}

qr_payload() {
    printf 'mailto:%s?subject=%s&body=%s' "${QR_TO}" \
        "$(urlencode "Robot keys: ${ROBOT_NAME}")" "$(urlencode "$(key_email_body)")"
}

QR_WINDOW="${STATE_DIR}/key_qr_window.py"

write_qr_window() {  # GTK 3 (on every Ubuntu desktop): exit 0 Sent, 1 Didn't work, 3 cannot show
    cat > "${QR_WINDOW}" <<'QRPY'
#!/usr/bin/env python3
# AgriPass setup: the key request QR code in one window, with Sent / Didn't work.
#
#     key_qr_window.py QR_PNG TITLE TOP_MARKUP BOTTOM_MARKUP
#
# Exit 0 = Sent, 1 = Didn't work or closed, 3 = the window cannot be shown.
import sys

try:
    import gi
    gi.require_version("Gtk", "3.0")
    from gi.repository import Gtk
except Exception:
    sys.exit(3)

png, title, top, bottom = sys.argv[1:5]
result = [1]


def finish(rc):
    result[0] = rc
    Gtk.main_quit()


try:
    win = Gtk.Window(title=title)
except Exception:          # no display
    sys.exit(3)
win.set_icon_name("agripass-robot")
win.set_position(Gtk.WindowPosition.CENTER)
win.set_resizable(False)
win.set_keep_above(True)
win.connect("delete-event", lambda *_: finish(1) or False)

box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
for side in ("top", "bottom", "start", "end"):
    getattr(box, f"set_margin_{side}")(22)

for markup in (top, None, bottom):
    if markup is None:
        box.pack_start(Gtk.Image.new_from_file(png), False, False, 6)   # native size: crisp modules
        continue
    label = Gtk.Label()
    label.set_markup(markup)
    label.set_xalign(0)
    box.pack_start(label, False, False, 0)

buttons = Gtk.Box(spacing=10, halign=Gtk.Align.END)
no = Gtk.Button(label="Didn't work")
no.connect("clicked", lambda *_: finish(1))
yes = Gtk.Button(label="✅ Sent")
yes.get_style_context().add_class("suggested-action")
yes.connect("clicked", lambda *_: finish(0))
buttons.pack_start(no, False, False, 0)
buttons.pack_start(yes, False, False, 0)
box.pack_start(buttons, False, False, 4)

win.add(box)
win.show_all()
yes.grab_focus()
Gtk.main()
sys.exit(result[0])
QRPY
}

show_key_request() {
    write_key_request
    local qr_png=""
    echo ""
    echo "================ Send this to the AgriPass support team ================"
    cat "${REQUEST_FILE}"
    echo ""
    echo "(also saved to ${REQUEST_FILE})"
    if command -v qrencode >/dev/null 2>&1; then
        echo "Scan with your phone camera -> Open in Mail -> To: ${SUPPORT_EMAIL:-replace ${SUPPORT_PLACEHOLDER} with the support address} -> Send:"
        qr_payload | qrencode -t ANSIUTF8
        qr_png="${STATE_DIR}/github_key_request_qr.png"
        qr_payload | qrencode -s 7 -m 4 -o "${qr_png}"   # full quiet zone: scans more reliably
    fi
    echo "========================================================================"
    echo ""
    (( GUI )) || return 0

    # 1) One window: QR code + instructions + "Sent" / "Didn't work" (a small
    #    GTK window - zenity cannot show pictures). If it cannot be shown, the
    #    QR code opens as an image next to a zenity dialog, as before.
    if [[ -n "${qr_png}" ]]; then
        local top bottom step3 rc=3
        if [[ -n "${SUPPORT_EMAIL}" ]]; then
            step3="Check that it goes to <b>$(esc "${SUPPORT_EMAIL}")</b> and tap <b>Send</b>"
        else
            step3="In <b>To</b>, replace <b>$(esc "${SUPPORT_PLACEHOLDER}")</b>
      with the <b>AgriPass support</b> address and tap <b>Send</b>"
        fi
        top="$(header "Send this robot's keys to support")${NL2}  1.  Point your <b>phone camera</b> at the QR code below
  2.  Tap <b>Open in Mail</b> - subject and keys are already written
  3.  ${step3}"
        bottom="Then press <b>Sent</b>. If the QR code does not work, press <b>Didn't work</b>
to see the keys as text.

While support adds the keys, this PC installs its drivers and tools
(10-20 minutes) - no need to wait for the answer."
        if command -v python3 >/dev/null 2>&1 && write_qr_window; then
            set +e
            python3 "${QR_WINDOW}" "${qr_png}" "${TITLE}: send the keys" "${top}" "${bottom}" 2>>"${LOG_FILE}"
            rc=$?
            set -e
        fi
        if (( rc == 0 )); then return 0; fi           # Sent -> wait for approval
        if (( rc == 3 )); then                         # no GTK window: the old two-window way
            xdg-open "${qr_png}" >/dev/null 2>&1 || true
            if zenity --question "${Z_ICON[@]}" --title="${TITLE}: send the keys" --width=520 \
                --ok-label="✅ Sent" --cancel-label="Didn't work" \
                --text="${top/below/in the image window}${NL2}${bottom}" 2>/dev/null; then
                return 0
            fi
        fi
    fi

    # 2) No QR, or it did not work: the request as text, to copy or send by hand.
    local manual="${STATE_DIR}/github_key_request_manual.txt"
    {
        echo "Send the text below to the AgriPass support team${SUPPORT_EMAIL:+ (${SUPPORT_EMAIL})}."
        echo "Select it all (Ctrl+A), copy (Ctrl+C) and paste it into an email or message."
        echo "It is also saved on this robot as ${REQUEST_FILE}"
        echo "--------------------------------------------------------------------------"
        echo ""
        cat "${REQUEST_FILE}"
    } > "${manual}"
    zenity --text-info "${Z_ICON[@]}" --title="${TITLE}: send this to support" \
        --width=680 --height=440 --filename="${manual}" \
        --ok-label="✅ Sent - wait for approval" --cancel-label="Stop for now" 2>/dev/null \
        || pause_for_support
}

pause_for_support() {
    progress_close
    ui_info "Setup is paused until the support team has added the key.

The request is saved here:
  ${REQUEST_FILE}

When support confirms, run the same command again - it continues from here." "Waiting for support"
    exit 0
}

wait_for_key() {
    progress 84 "📨 Waiting for approval: the support team adds the key ..."
    if (( GUI )); then
        progress_close   # the waiting window below takes over while we wait
        local text
        text="$(header "Waiting for approval")${NL2}The key for <b>$(esc "${ROBOT_NAME}")</b> was sent to support.
This window checks every ${CHECK_EVERY} seconds and closes by itself
as soon as the key works.

You can stop and run the same command again later."
        (
            while ! github_access_ok; do
                echo "# Not added yet - last check $(date +%H:%M:%S)"
                sleep "${CHECK_EVERY}"
            done
            echo "100"
        ) | zenity --progress --pulsate --auto-close "${Z_ICON[@]}" --title="${TITLE}: waiting for support" \
                --width=520 --text="${text}" --cancel-label="Stop - continue later" 2>/dev/null \
            || { github_access_ok || pause_for_support; }
        progress_open
    else
        say "Waiting for support to add the key (checks every ${CHECK_EVERY}s, Ctrl+C to stop and re-run later) ..."
        until github_access_ok; do
            sleep "${CHECK_EVERY}"
            printf '.'
        done
        echo ""
    fi
}

request_key() {  # show the request - the system setup then runs while support approves
    if github_access_ok; then
        say "GitHub access already works (${GITHUB_ACCOUNT}) - skipping the key request."
        return
    fi
    progress 35 "📨 Preparing the key for the support team ..."
    show_key_request
}

await_key() {  # usually approved by the time the system setup is done
    if ! github_access_ok; then
        wait_for_key
        github_access_ok || die "GitHub still does not accept this robot's key."
    fi
    save_state
    progress 63 "🔑 GitHub access works (${GITHUB_ACCOUNT})."
}

# --------------------------------------------------------------- clone

UPDATE_ERR=""
fail_update() { UPDATE_ERR="$1"; echo "$1"; return 1; }

update_to_latest() {  # the robot runs the newest commit of its branch (after a fetch)
    local c="${CLONE_DIR}" up="origin/${BRANCH}"
    if [[ "$(git -C "${c}" rev-list --count "${up}..HEAD" 2>/dev/null)" != "0" ]]; then
        fail_update "The robot's copy of ${BRANCH} has commits of its own, so it cannot be updated to ${up}. Push or remove them, then run the setup again."
        return
    fi
    git -C "${c}" merge --ff-only -q "${up}" 2>/dev/null && return 0
    # Local changes in the way - e.g. the robot name the setup writes into the
    # robot's config: put them aside, update, put them back.
    say "Local changes are in the way - saving them aside to update ..."
    git -C "${c}" stash push -q -m "agripass-setup $(date -Is)" || { fail_update "Could not save the local changes in ${c}."; return; }
    git -C "${c}" merge --ff-only -q "${up}" || { fail_update "Could not update ${c} to ${up}."; return; }
    if ! git -C "${c}" stash pop -q >/dev/null 2>&1; then
        # They no longer fit: the new version wins; they stay in "git stash list".
        git -C "${c}" reset -q --hard HEAD
        say "Some local changes did not fit the new version - kept in 'git stash list' in ${c}."
    fi
}

newest_release() {  # newest v1.2.3-style branch whose robot steps fit this setup
    local b
    for b in $(git -C "${CLONE_DIR}" for-each-ref --format='%(refname:lstrip=3)' 'refs/remotes/origin/v*' \
            | grep -E '^v[0-9]+(\.[0-9]+)*$' | sort -rV); do
        git -C "${CLONE_DIR}" show "origin/${b}:${ROBOT_STEPS_REL}" 2>/dev/null \
            | grep -qE "^ROBOT_STEPS_API=${SETUP_API}([^0-9]|$)" && { echo "${b}"; return; }
    done
}

pick_branch() {  # after a fetch: no branch asked for = the newest release
    [[ -n "${BRANCH}" ]] && return
    BRANCH="$(newest_release)"
    BRANCH="${BRANCH:-${BRANCH_FALLBACK}}"
    say "Software branch: ${BRANCH}"
}

clone_repo() {
    if [[ -d "${CLONE_DIR}/.git" ]]; then
        local url
        url="$(git -C "${CLONE_DIR}" remote get-url origin 2>/dev/null || true)"
        [[ "${url}" == *"AgriPass/agripass-robot"* ]] \
            || die "${CLONE_DIR} already exists and is not agripass-robot (origin: ${url:-none})."
        progress_busy 64 66 "⬇️ Software already downloaded - updating ${BRANCH:-it} ..."
        git -C "${CLONE_DIR}" fetch --prune origin
        pick_branch
        if [[ "$(git -C "${CLONE_DIR}" branch --show-current)" != "${BRANCH}" ]]; then
            # Same as at clone time: be on the branch asked for.
            git -C "${CLONE_DIR}" checkout "${BRANCH}" \
                || die "Cannot switch ${CLONE_DIR} to branch ${BRANCH} - local changes are in the way:
$(git -C "${CLONE_DIR}" status --short | head -10)"
        fi
        update_to_latest || die "${UPDATE_ERR}"
        return
    fi
    [[ ! -e "${CLONE_DIR}" ]] || die "${CLONE_DIR} exists but is not a git repo. Move it away and re-run."
    progress_busy 64 66 "⬇️ Downloading the AgriPass software ..."
    mkdir -p "$(dirname "${CLONE_DIR}")"
    git clone --no-checkout "${REPO_SSH}" "${CLONE_DIR}"
    pick_branch
    git -C "${CLONE_DIR}" checkout -q "${BRANCH}" || die "Branch ${BRANCH} is not in the AgriPass software."
}

# --------------------------------------------------------------- hostname

set_hostname() {
    # Right before the reboot: renaming the host mid-session can stop new
    # windows from opening until the next login.
    if [[ "$(hostname)" == "${ROBOT_HOST}" ]]; then
        say "Hostname is already ${ROBOT_HOST}."
        return
    fi
    say "Setting hostname to ${ROBOT_HOST} (fully applied after the next reboot) ..."
    sudo hostnamectl set-hostname "${ROBOT_HOST}"
    NEEDS_REBOOT=1
    if grep -qE '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
        sudo sed -i -E "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1\t${ROBOT_HOST}/" /etc/hosts
    else
        printf '127.0.1.1\t%s\n' "${ROBOT_HOST}" | sudo tee -a /etc/hosts >/dev/null
    fi
}

# --------------------------------------------------------------- main

cleanup() {
    progress_close
    if [[ -n "${SUDO_KEEPALIVE_PID:-}" ]]; then
        kill "${SUDO_KEEPALIVE_PID}" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap "exit 130" INT TERM

main() {
    remove_resume_autostart      # this run replaces it; added again before a reboot
    install_icon
    if (( ! RESUME )); then
        ui_welcome "This setup will:
  - ask for the robot's name
  - create this robot's GitHub key
    (you send its key to the AgriPass support team, who add it)
  - install drivers and tools (NVIDIA, Docker, VS Code, AnyDesk)
  - set up the desktop (time zone, automatic login, no lock screen)
  - reboot once, then build the robot software and open the RHIC app

Software branch: ${BRANCH:-the newest release}
A log is kept in ${LOG_FILE}" "Welcome"
    fi

    progress_open
    progress 1 "🌱 Starting ..."
    preflight
    save_self
    stop_auto_updates
    progress 28 "🏷️ Waiting for the robot's name ..."
    ask_robot_name
    install_packages
    setup_ssh_key
    request_key
    run_phase SYSTEM 37 62   # while support approves the key
    await_key
    clone_repo
    save_state
    set_hostname
    if reboot_needed; then reboot_now; fi

    load_robot_steps || die "Branch ${BRANCH} has no ${ROBOT_STEPS_REL} yet, so the robot software
cannot be set up from it. Use a branch that has it, e.g.:
  AGRIPASS_BRANCH=develop bash <(wget -qO- ...)"
    run_phase RUNTIME 67 97
    finish
    cleanup
}

# ================================================================ stage 2: the robot software
# The steps that need the robot's code live in its repo, so they change with
# it: scripts/setup/robot_steps.sh, run by the same engine as the steps above.
# Its contract: it declares ROBOT_STEPS_API=1, defines check_<id> / run_<id>
# (optional progress_<id>) and registers them with step; it describes its app
# (APP_NAME, APP_DESKTOP_FILE, APP_START, APP_ICON, APP_PROCESS, APP_PROCESS_DIR,
# app_make_entry, robot_app_ready) and the setup does the rest: Desktop icon,
# dock, start at login, opening it. It shows no windows itself; it may use:
# CLONE_DIR, BRANCH, ROBOT_NAME, ROBOT_HOST, REMOTE_KEY_FILE, APT_WAIT, MIN_NVIDIA,
# STEP_STARTED, say, trim, state_get, state_set, need_file, ui_pick_file, ui_entry, note.

ROBOT_STEPS_REL="scripts/setup/robot_steps.sh"
SETUP_API=1
RUNTIME_STEPS=()
RUNTIME_TITLES=()
# shellcheck disable=SC2034  # read through run_phase's nameref
RUNTIME_WEIGHTS=()

step() {  # step ID "title" [weight]: used by robot_steps.sh
    RUNTIME_STEPS+=("$1"); RUNTIME_TITLES+=("$2"); RUNTIME_WEIGHTS+=("${3:-1}")
}

need_file() {  # need_file PATH (relative to the clone): stop the step if this branch lacks it
    [[ -e "${CLONE_DIR}/$1" ]] || { echo "this branch (${BRANCH}) has no $1"; return 1; }
}

ui_pick_file() {  # ui_pick_file "what" "pattern" -> prints the chosen path; non-zero = later
    local file
    if (( GUI )); then
        file="$(zenity --file-selection "${Z_ICON[@]}" --title="${TITLE}: choose $1 - Cancel = later" \
            --file-filter="$1 | $2" 2>/dev/null)" || return 1
    else
        file="$(ui_entry "Path to $1 (empty = later)" "")" || return 1
    fi
    [[ -n "${file}" ]] || return 1
    echo "${file}"
}

NOTES_FILE="${STATE_DIR}/notes"
note() { printf '%s\n\n' "$1" >> "${NOTES_FILE}"; }   # shown in the closing message (steps run in a subshell)

# ----------------------------------------------- the robot app: icon, dock, autostart, open

app_desktop_icon() { echo "${HOME}/Desktop/${APP_DESKTOP_FILE}"; }

check_app_launcher() {
    local icon menu="${HOME}/.local/share/applications/${APP_DESKTOP_FILE}"
    icon="$(app_desktop_icon)"
    [[ -f "${menu}" ]] || { echo "the ${APP_NAME} app entry is missing"; return 1; }
    [[ -f "${icon}" && ! -L "${icon}" && -x "${icon}" ]] \
        || { echo "the Desktop icon is missing, a link, or not executable"; return 1; }
    [[ "$(gio info -a metadata::trusted "${icon}" 2>/dev/null | awk '/trusted/ {print $2}')" == "true" ]] \
        || { echo "the Desktop icon is not trusted (GNOME would ask to 'Allow Launching')"; return 1; }
    gsettings get org.gnome.shell favorite-apps 2>/dev/null | grep -qF "'${APP_DESKTOP_FILE}'" \
        || { echo "${APP_NAME} is not pinned to the dock"; return 1; }
}

run_app_launcher() {
    # Double-click on the Desktop icon opens it, and it sits in the dock.
    local favs
    app_make_entry
    favs="$(gsettings get org.gnome.shell favorite-apps)"
    favs="$(python3 -c 'import ast, sys
apps = ast.literal_eval(sys.argv[1].replace("@as ", ""))
name = sys.argv[2]
print(apps if name in apps else apps + [name])' "${favs}" "${APP_DESKTOP_FILE}")"
    gsettings set org.gnome.shell favorite-apps "${favs}"
}

check_software_latest() {
    local c="${CLONE_DIR}" behind
    [[ "$(git -C "${c}" branch --show-current)" == "${BRANCH}" ]] \
        || { echo "on branch $(git -C "${c}" branch --show-current), not ${BRANCH}"; return 1; }
    timeout 30 git -C "${c}" fetch -q origin "${BRANCH}" 2>/dev/null || return 0   # offline: cannot tell
    behind="$(git -C "${c}" rev-list --count "HEAD..origin/${BRANCH}")"
    (( behind == 0 )) || { echo "${behind} commit(s) behind origin/${BRANCH} - run the setup again to update"; return 1; }
}

run_software_latest() {
    git -C "${CLONE_DIR}" fetch -q --prune origin
    update_to_latest
}

APP_AUTOSTART="${HOME}/.config/autostart/robot-app.desktop"

check_app_autostart() {
    [[ -f "${APP_AUTOSTART}" ]] || { echo "the ${APP_NAME} app does not start at login"; return 1; }
    grep -qF "${APP_START}" "${APP_AUTOSTART}" || { echo "${APP_AUTOSTART} points somewhere else"; return 1; }
    [[ -x "${APP_START}" ]] || { echo "${APP_START} is missing (run the build step)"; return 1; }
}

run_app_autostart() {
    rm -f "${HOME}/.config/autostart/rhic-app.desktop"     # older name
    mkdir -p "$(dirname "${APP_AUTOSTART}")"
    cat > "${APP_AUTOSTART}" <<EOF
[Desktop Entry]
Type=Application
Name=${APP_NAME}
Comment=Start the ${APP_NAME} app at login
Exec=gnome-terminal --title="${APP_NAME}" -- "${APP_START}"
Icon=${APP_ICON}
X-GNOME-Autostart-enabled=true
EOF
}

app_running() {  # the robot's app is open (started from this clone)
    local pid
    for pid in $(pgrep -f "${APP_PROCESS}" 2>/dev/null); do
        [[ "$(readlink "/proc/${pid}/cwd" 2>/dev/null)" == "${APP_PROCESS_DIR}" ]] && return 0
    done
    return 1
}

APP_KEPT_OPEN=0   # the operator chose to update later rather than close the app

app_closed_for_update() {  # 0 = the robot software steps may run now
    # They change the code and the UI's Python packages under the running app,
    # which can crash it later. Closing it is the operator's call: it may be
    # recording, and closing the UI ends that.
    (( APP_KEPT_OPEN )) && return 1
    while app_running; do
        if ! ui_confirm "The ${APP_NAME} app is open, and updating the robot software would change files it is using.

If the robot is working, press Stop in the app first. Then close the app and choose Yes.

No = update later: the setup finishes without updating the robot software."; then
            APP_KEPT_OPEN=1
            return 1
        fi
    done
}

start_app() {
    [[ -x "${APP_START}" ]] || { say "${APP_START} is missing - the build did not finish."; return 0; }
    if app_running; then
        say "The ${APP_NAME} app is already running - not opening a second one."
        return 0
    fi
    if (( GUI )) && command -v gnome-terminal >/dev/null 2>&1; then
        setsid gnome-terminal --title="${APP_NAME}" -- "${APP_START}" >/dev/null 2>&1 < /dev/null &
        say "Opened the ${APP_NAME} app."
    else
        say "Start the ${APP_NAME} app with: ${APP_START}"
    fi
}

load_robot_steps() {  # 0 = loaded; 1 = this branch has no steps file
    local f="${CLONE_DIR}/${ROBOT_STEPS_REL}"
    [[ -f "${f}" ]] || return 1
    RUNTIME_STEPS=(); RUNTIME_TITLES=(); RUNTIME_WEIGHTS=()
    step software_latest "Robot software is the latest ${BRANCH}" 1
    ROBOT_STEPS_API=0
    # shellcheck disable=SC1090
    . "${f}"
    [[ "${ROBOT_STEPS_API}" == "${SETUP_API}" ]] \
        || die "${ROBOT_STEPS_REL} in branch ${BRANCH} is for setup version ${ROBOT_STEPS_API}, this setup is version ${SETUP_API}."
    step app_launcher  "${APP_NAME} icon on the Desktop and in the dock" 1
    step app_autostart "${APP_NAME} app starts at login" 1
}

# ================================================================ reboot, resume, the end

AUTOSTART_FILE="${HOME}/.config/autostart/agripass-setup-resume.desktop"

install_resume_autostart() {  # reopens the saved copy at the next login (autologin is set)
    mkdir -p "$(dirname "${AUTOSTART_FILE}")"
    cat > "${AUTOSTART_FILE}" <<EOF
[Desktop Entry]
Type=Application
Name=AgriPass Robot Setup (resume)
Exec=gnome-terminal --title="${TERM_TITLE}" -- bash -c 'bash "${STATE_DIR}/bootstrap.sh" --resume; echo; read -r -p "Press Enter to close" _'
X-GNOME-Autostart-enabled=true
NoDisplay=true
EOF
}

remove_resume_autostart() { rm -f "${AUTOSTART_FILE}"; }

reboot_needed() {  # something changed in this boot that needs the reboot
    (( NEEDS_REBOOT )) || [[ "$(state_get reboot_system)" == "$(cat /proc/sys/kernel/random/boot_id)" ]]
}

reboot_now() {
    install_resume_autostart
    progress_close
    if ui_confirm "A reboot is needed: the NVIDIA driver, Docker access,
automatic login and the computer name take effect after it.

Setup continues by itself after the reboot, with software branch ${BRANCH}.

Reboot now?"; then
        say "Rebooting ..."
        sudo systemctl reboot
    else
        say "Reboot later - setup continues by itself after the next login."
    fi
    exit 0
}


finish() {
    progress_done "🏁 Setup finished - checking everything ..."
    local notes=""
    if [[ -s "${NOTES_FILE}" ]]; then notes="$(cat "${NOTES_FILE}")"; rm -f "${NOTES_FILE}"; fi
    if run_doctor; then
        ui_info "Robot setup complete for ${ROBOT_NAME}.

The ${APP_NAME} app opens now. Press Run in it to start the robot software.
It also opens by itself at every login.${notes:+

${notes}}" "✅ All done"
        start_app
        return 0
    fi
    local todo="" t
    for t in "${DOCTOR_FAILED[@]}"; do todo+="
  •  ${t}"; done
    # The app only needs the build; items skipped for now must not keep it closed.
    if robot_app_ready >/dev/null 2>&1; then
        ui_info "Setup is almost done for ${ROBOT_NAME}. The ${APP_NAME} app opens now.

Still to do:${todo}
${notes:+
${notes}}
Run the setup command again to finish them." "⚠️ Almost done"
        start_app
    else
        restore_terminal
        ui_info "The robot software is not built yet, so the app cannot open.

Still to do:${todo}

The details are in the terminal. Fix them and run the setup command again." "⚠️ Not done"
    fi
}

# ---------------------------------------------------------------- doctor
# bootstrap.sh --doctor: check everything, change nothing. The copy saved in
# STATE_DIR (save_self) is what resumes after the reboot.

SELF_URL="https://raw.githubusercontent.com/AgriPass/agripass-robot-setup/main/bootstrap.sh"

save_self() {
    local tmp="${STATE_DIR}/bootstrap.sh.new"
    if wget -q -O "${tmp}" "${SELF_URL}" && [[ -s "${tmp}" ]]; then
        mv "${tmp}" "${STATE_DIR}/bootstrap.sh"
    else
        rm -f "${tmp}"
        [[ -s "${STATE_DIR}/bootstrap.sh" ]] || die "Could not save a copy of the setup (needed to continue after the reboot)."
    fi
}

DOCTOR_FAILED=()   # titles of the failed checks, for the closing message

run_doctor() {
    local ids=(no_auto_updates "${SYSTEM_STEPS[@]}") titles=("No automatic updates" "${SYSTEM_TITLES[@]}")
    local i out failed=0
    if [[ -d "${CLONE_DIR}/.git" ]] && load_robot_steps; then
        ids+=("${RUNTIME_STEPS[@]}"); titles+=("${RUNTIME_TITLES[@]}")
    fi
    DOCTOR_FAILED=()
    echo ""
    echo "AgriPass robot check - $(hostname) - $(date '+%Y-%m-%d %H:%M')"
    echo "------------------------------------------------------------"
    for (( i = 0; i < ${#ids[@]}; i++ )); do
        if out="$("check_${ids[i]}" 2>&1)"; then
            printf '  PASS  %s\n' "${titles[i]}"
        else
            failed=$((failed + 1))
            DOCTOR_FAILED+=("${titles[i]}")
            printf '  FAIL  %s\n' "${titles[i]}"
            [[ -z "${out}" ]] || printf '        %s\n' "${out}"
        fi
    done
    [[ -f "${CLONE_DIR}/${ROBOT_STEPS_REL}" ]] || echo "  (robot software checks: not downloaded yet, or this branch has no ${ROBOT_STEPS_REL})"
    echo "------------------------------------------------------------"
    if (( failed )); then echo "  ${failed} of ${#ids[@]} checks failed."; return 1; fi
    echo "  All ${#ids[@]} checks passed."
}

if [[ "${MODE}" == doctor ]]; then
    GUI=0
    # shellcheck disable=SC1090
    ROBOT_NAME="$( [[ -f "${STATE_FILE}" ]] && . "${STATE_FILE}"; echo "${ROBOT_NAME:-}")"
    run_doctor
    exit $?
fi
main "$@"
