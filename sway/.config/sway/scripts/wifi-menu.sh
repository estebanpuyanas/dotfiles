#!/usr/bin/env bash
# Wi-Fi menu (nmcli + wofi), opened from the waybar network module.
# One list: the connected network, then saved networks in range, then the rest.
# Running it again while the menu (or its nmtui window) is open closes it.

# Parse nmcli's messages in English without mangling non-ASCII SSIDs.
[ -n "${LC_ALL:-}" ] && export LANG="$LC_ALL" && unset LC_ALL
export LC_MESSAGES=C

LOCK=$'\xef\x80\xa3'    # nerd font padlock
WIFI=$'\xef\x87\xab'    # nerd font wifi
TOGGLE=$'\xef\x80\x91'  # nerd font power
RESCAN=$'\xef\x80\xa1'  # nerd font refresh
GEAR=$'\xef\x80\x93'    # nerd font gear

# Top right, shifted left to sit under the bar's network icon.
WOFI_OPTS=(--dmenu --location top_right --xoffset -400 --width 380
    --cache-file /dev/null --insensitive --define allow_markup=false)

# UUID of a profile created by this run that has not connected yet. It is
# removed on any exit, so a failed attempt never leaves a broken profile.
pending=""
# PID of the wofi or nmtui window this run has open, and the signal closing it.
# wofi can deadlock on SIGTERM while starting up, so it gets SIGKILL.
window=""
window_signal=TERM
cleanup() {
    [ -n "$window" ] && kill -s "$window_signal" "$window" 2>/dev/null
    release
    [ -n "$pending" ] && nmcli connection delete uuid "$pending" >/dev/null 2>&1
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# $SESSION holds the PID of the run that has, or is loading, a window. A run
# gives it up while it only connects, so a click then opens the menu as usual.
SESSION=${XDG_RUNTIME_DIR:-/tmp}/wifi-menu.pid

exec {lock}>"$SESSION.lock"

lock_session() {
    flock "$lock"
}

unlock_session() {
    flock -u "$lock"
}

# PID of another run that owns the session, in $other. Fails if there is none.
# Call with the session locked.
find_other() {
    local cmdline=""
    other=""
    [ -r "$SESSION" ] && read -r other <"$SESSION"
    [ -n "$other" ] && [ "$other" != $$ ] || return 1
    # A leftover PID may belong to an unrelated process by now.
    cmdline=$(tr '\0' ' ' 2>/dev/null <"/proc/$other/cmdline")
    [[ $cmdline == *wifi-menu.sh* ]]
}

# Take the session, unless another run owns it.
claim() {
    local status=1
    lock_session
    if ! find_other; then
        echo $$ >"$SESSION"
        status=0
    fi
    unlock_session
    return "$status"
}

release() {
    local owner=""
    lock_session
    [ -r "$SESSION" ] && read -r owner <"$SESSION"
    [ "$owner" = $$ ] && rm -f "$SESSION"
    unlock_session
}

# A second click: close what is open and stop here.
toggle() {
    lock_session
    if find_other; then
        rm -f "$SESSION"
        kill "$other" 2>/dev/null
        unlock_session
        exit 0
    fi
    echo $$ >"$SESSION"
    unlock_session
}

# show_menu [WOFI_ARG...], entries on stdin; the choice ends up in REPLY. wofi runs in the
# background so that a signal from a second click is handled at once.
show_menu() {
    local fd
    REPLY=""
    exec {fd}< <(exec wofi "${WOFI_OPTS[@]}" "$@")
    window=$! window_signal=KILL
    IFS= read -r -u "$fd" REPLY
    wait "$window"
    window=""
    exec {fd}<&-
}

notify() {
    notify-send -i network-wireless "Wi-Fi" "$1" 2>/dev/null || true
}

open_nmtui() {
    setsid ghostty -e nmtui >/dev/null 2>&1 &
    window=$! window_signal=TERM
    wait "$window"
    window=""
}

# Undo the backslash escaping of `nmcli -t` output; result in REPLY.
unescape() {
    local s=$1 out=""
    while [[ $s == *\\* ]]; do
        out+=${s%%\\*}
        s=${s#*\\}
        out+=${s:0:1}
        s=${s:1}
    done
    REPLY=$out$s
}

# saved[ssid] = UUID of the most recently used profile for that SSID.
load_saved() {
    local uuid type line stamp=0 ssid=""
    local -a ids=()
    local -A newest=()
    saved=()

    while IFS=: read -r uuid type; do
        [ "$type" = 802-11-wireless ] && ids+=(uuid "$uuid")
    done < <(nmcli -t -f UUID,TYPE connection show)
    [ ${#ids[@]} -eq 0 ] && return

    while IFS= read -r line; do
        case $line in
            connection.uuid:*) uuid=${line#*:} ;;
            connection.timestamp:*) stamp=${line#*:} ;;
            802-11-wireless.ssid:*) ssid=${line#*:} ;;
            802-11-wireless.mode:*)
                # Skip hotspot profiles: they are not networks to join.
                if [ -n "$ssid" ] && [ "${line#*:}" != ap ] &&
                    { [ -z "${saved[$ssid]:-}" ] || ((stamp > newest[$ssid])); }; then
                    saved[$ssid]=$uuid
                    newest[$ssid]=$stamp
                fi
                ;;
        esac
    done < <(nmcli -t --escape no \
        -f connection.uuid,connection.timestamp,802-11-wireless.ssid,802-11-wireless.mode \
        connection show "${ids[@]}")
}

# One entry per SSID in range: the access point in use, else the strongest.
load_networks() {
    local inuse signal security ssid
    order=()
    sig=()
    sec=()
    active=""

    while IFS=: read -r inuse signal security ssid; do
        unescape "$ssid"
        ssid=$REPLY
        [ -z "$ssid" ] && continue # hidden network
        if [ -z "${sig[$ssid]:-}" ]; then
            order+=("$ssid")
        elif [ "$inuse" != '*' ] && { [ "$ssid" = "$active" ] || ((signal <= sig[$ssid])); }; then
            continue
        fi
        sig[$ssid]=$signal
        sec[$ssid]=$security
        [ "$inuse" = '*' ] && active=$ssid
    done < <(nmcli -t -f IN-USE,SIGNAL,SECURITY,SSID device wifi list --rescan "$1")
}

label() {
    local ssid=$1 mark="   " bars suffix=""
    [ "$ssid" = "$active" ] && mark="●  "
    if ((sig[$ssid] >= 75)); then bars="▂▄▆█"
    elif ((sig[$ssid] >= 50)); then bars="▂▄▆ "
    elif ((sig[$ssid] >= 25)); then bars="▂▄  "
    else bars="▂   "; fi
    [ -n "${sec[$ssid]}" ] && [ "${sec[$ssid]}" != "--" ] && suffix="  $LOCK"
    if [ "$ssid" = "$active" ]; then
        suffix+="  connected"
    elif [ -n "${saved[$ssid]:-}" ]; then
        suffix+="  saved"
    fi
    REPLY="$mark$ssid  $bars$suffix"
}

# The password ends up in REPLY.
ask_password() {
    claim || return
    show_menu --password --height 90 --prompt "Password for $1" </dev/null
}

# activate UUID [PASSWORD]; nmcli's output ends up in $result.
# The password goes through a pipe, never onto a command line.
activate() {
    if [ $# -gt 1 ]; then
        local pw=${2//\\/\\\\}
        pw=${pw// /\\ }
        result=$(nmcli --wait 45 connection up uuid "$1" \
            passwd-file <(printf '802-11-wireless-security.psk:%s\n' "$pw") 2>&1)
    else
        result=$(nmcli --wait 45 connection up uuid "$1" 2>&1)
    fi
}

connect_saved() {
    local ssid=$1 uuid=${saved[$1]} password
    release
    notify "Connecting to $ssid…"
    if activate "$uuid"; then
        notify "Connected to $ssid"
        return
    fi
    # Ask only if the stored password is missing or rejected.
    if [[ $result == *"Secrets were required"* && ${sec[$ssid]} != *802.1X* ]] &&
        ask_password "$ssid"; then
        password=$REPLY
        [ -z "$password" ] && return
        release
        if activate "$uuid" "$password"; then
            notify "Connected to $ssid"
            return
        fi
    fi
    notify "Could not connect to $ssid: ${result##*Error: }"
}

connect_new() {
    local ssid=$1 security=${sec[$1]} password="" key_mgmt="" output
    case $security in
        *802.1X* | *WEP*)
            notify "$ssid needs more settings: set it up in nmtui"
            open_nmtui
            return
            ;;
        *WPA1* | *WPA2*) key_mgmt=wpa-psk ;;
        *WPA3*) key_mgmt=sae ;;
        *OWE*) key_mgmt=owe ;;
    esac

    if [ "$key_mgmt" = wpa-psk ] || [ "$key_mgmt" = sae ]; then
        ask_password "$ssid" || return
        password=$REPLY
        [ -z "$password" ] && return
    fi
    release

    local -a settings=(type wifi con-name "$ssid" ssid "$ssid")
    [ -n "$key_mgmt" ] && settings+=(wifi-sec.key-mgmt "$key_mgmt")

    if ! output=$(nmcli connection add "${settings[@]}" 2>&1) ||
        ! [[ $output =~ \(([0-9a-f-]{36})\)\ successfully ]]; then
        notify "Could not connect to $ssid: ${output##*Error: }"
        return
    fi
    pending=${BASH_REMATCH[1]}

    notify "Connecting to $ssid…"
    if activate "$pending" ${password:+"$password"}; then
        pending=""
        notify "Connected to $ssid"
    else
        notify "Could not connect to $ssid: ${result##*Error: }"
    fi
}

declare -A saved sig sec
declare -a order
active=""
scan=auto

toggle

while true; do
    declare -A target=()
    entries=()

    if [ "$(nmcli radio wifi)" = enabled ]; then
        load_saved
        load_networks "$scan"

        connected=()
        known=()
        unknown=()
        while IFS=$'\t' read -r _ ssid; do
            [ -z "$ssid" ] && continue
            label "$ssid"
            target[$REPLY]=$ssid
            if [ "$ssid" = "$active" ]; then connected+=("$REPLY")
            elif [ -n "${saved[$ssid]:-}" ]; then known+=("$REPLY")
            else unknown+=("$REPLY"); fi
        done < <(for ssid in "${order[@]}"; do
            printf '%s\t%s\n' "${sig[$ssid]}" "$ssid"
        done | sort -s -t $'\t' -k1,1nr)

        entries=("${connected[@]}" "${known[@]}" "${unknown[@]}"
            "$RESCAN  Rescan" "$TOGGLE  Turn Wi-Fi off")
        prompt="Wi-Fi"
    else
        entries=("$TOGGLE  Turn Wi-Fi on")
        prompt="Wi-Fi is off"
    fi
    entries+=("$GEAR  Other networks (nmtui)")

    show_menu --height 420 --prompt "$prompt" < <(printf '%s\n' "${entries[@]}")
    chosen=$REPLY

    case $chosen in
        "") exit 0 ;;
        "$RESCAN  Rescan")
            notify "$WIFI  Scanning…"
            scan=yes
            ;;
        "$TOGGLE  Turn Wi-Fi off")
            nmcli radio wifi off || notify "Could not turn Wi-Fi off"
            exit 0
            ;;
        "$TOGGLE  Turn Wi-Fi on")
            if ! nmcli radio wifi on; then
                notify "Could not turn Wi-Fi on"
                exit 1
            fi
            sleep 2
            scan=yes
            ;;
        "$GEAR  Other networks (nmtui)")
            open_nmtui
            exit 0
            ;;
        *)
            ssid=${target[$chosen]:-}
            [ -z "$ssid" ] && exit 0
            if [ "$ssid" = "$active" ]; then
                exit 0
            elif [ -n "${saved[$ssid]:-}" ]; then
                connect_saved "$ssid"
            else
                connect_new "$ssid"
            fi
            exit 0
            ;;
    esac
done
