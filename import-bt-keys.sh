#!/usr/bin/env bash
# import-bt-keys.sh — Import BLE pairing keys extracted from Windows into Linux BlueZ.
#
# USAGE:
#   sudo ./import-bt-keys.sh keys.txt        # read key blocks from a file
#   sudo ./import-bt-keys.sh                 # paste key blocks interactively, then Ctrl+D
#
# WORKFLOW:
#   1. On Windows, run extract-bt-keys.ps1 (as SYSTEM via PsExec) and copy its output.
#   2. On Linux, run this script as root (sudo) and paste the copied output.
#   3. The script patches /var/lib/bluetooth/<ADAPTER>/<DEVICE>/info and restarts bluetooth.
#
# REQUIREMENTS:
#   - Devices must already be paired on Linux (so BlueZ has created the info file).
#   - Must run as root.

set -euo pipefail

# ---------------------------------------------------------------------------
# Helper functions
# ---------------------------------------------------------------------------

die() {
    echo "ERROR: $*" >&2
    exit 1
}

warn() {
    echo "WARNING: $*" >&2
}

# Stop bluetoothd so it doesn't overwrite the info files we're about to patch.
stop_bluetooth() {
    echo "Stopping bluetooth service (so BlueZ doesn't overwrite the edits)..."
    systemctl stop bluetooth
}

# Start bluetoothd again after patching.
#
# IMPORTANT: a plain `systemctl restart bluetooth` is NOT enough. The kernel /
# controller caches link keys independently of the on-disk info file, so after
# an offline edit BlueZ keeps serving the OLD key on reconnect (observed via
# btmon: the wire carries the stale key and the device rejects it, falling back
# to a fresh pairing that fails). Reloading the btusb driver clears that cache
# and forces the patched keys to be reloaded from disk.
start_bluetooth() {
    if lsmod 2>/dev/null | grep -q '^btusb'; then
        echo "Reloading btusb to clear the controller's cached keys..."
        if ! { modprobe -r btusb && modprobe btusb; } 2>/dev/null; then
            warn "btusb reload failed; if the device won't reconnect, reboot once."
        fi
        sleep 2
    else
        warn "btusb is not a loadable module here; if the device won't reconnect, reboot once so the controller reloads the patched key."
    fi
    command -v rfkill >/dev/null 2>&1 && rfkill unblock bluetooth 2>/dev/null || true
    echo "Starting bluetooth service..."
    systemctl start bluetooth
}

# Normalise a MAC address to uppercase with colons (AA:BB:CC:DD:EE:FF).
# Accepts any case with or without colons.
normalise_mac() {
    local mac="${1//:/}"          # strip colons
    mac="${mac^^}"                # uppercase (bash 4+)
    # insert colons
    echo "${mac:0:2}:${mac:2:2}:${mac:4:2}:${mac:6:2}:${mac:8:2}:${mac:10:2}"
}

# ---------------------------------------------------------------------------
# parse_keys <block-text>
#   Parses a single === BT KEYS ... === END === block into global variables:
#     ADAPTER_MAC  DEVICE_MAC  LTK  ERAND  EDIV  ENC_SIZE  IRK  CSRK
# ---------------------------------------------------------------------------
parse_keys() {
    local block="$1"

    # Reset all variables to empty defaults
    ADAPTER_MAC=""
    DEVICE_MAC=""
    LTK=""
    ERAND="0"
    EDIV="0"
    ENC_SIZE="16"
    IRK=""
    CSRK=""

    while IFS= read -r line; do
        line="${line%$'\r'}"   # strip Windows CR

        case "$line" in
            ADAPTER_MAC=*) ADAPTER_MAC="${line#ADAPTER_MAC=}" ;;
            DEVICE_MAC=*)  DEVICE_MAC="${line#DEVICE_MAC=}"  ;;
            LTK=*)         LTK="${line#LTK=}"                ;;
            ERAND=*)       ERAND="${line#ERAND=}"            ;;
            EDIV=*)        EDIV="${line#EDIV=}"              ;;
            ENC_SIZE=*)    ENC_SIZE="${line#ENC_SIZE=}"      ;;
            IRK=*)         IRK="${line#IRK=}"                ;;
            CSRK=*)        CSRK="${line#CSRK=}"             ;;
        esac
    done <<< "$block"

    # Apply defaults for empty/zero optional fields
    if [[ -z "$ERAND"    ]]; then ERAND="0";    fi
    if [[ -z "$EDIV"     ]]; then EDIV="0";     fi
    if [[ -z "$ENC_SIZE" ]]; then ENC_SIZE="16"; fi
}

# ---------------------------------------------------------------------------
# validate
#   Checks that the required fields parsed by parse_keys are non-empty.
# ---------------------------------------------------------------------------
validate() {
    [[ -n "$ADAPTER_MAC" ]] || die "Block missing ADAPTER_MAC."
    [[ -n "$DEVICE_MAC"  ]] || die "Block missing DEVICE_MAC."
    [[ -n "$LTK"         ]] || die "Block for device $DEVICE_MAC is missing LTK."
}

# ---------------------------------------------------------------------------
# find_device_info <adapter_mac> <device_mac>
#   Sets global INFO_FILE to the path of the BlueZ info file.
#   Performs case-insensitive directory matching.
# ---------------------------------------------------------------------------
find_device_info() {
    local want_adapter
    local want_device
    want_adapter="$(normalise_mac "$1")"
    want_device="$(normalise_mac "$2")"

    local bt_root="/var/lib/bluetooth"

    # Locate adapter directory (case-insensitive)
    local adapter_dir=""
    if [[ -d "$bt_root" ]]; then
        while IFS= read -r -d '' entry; do
            local dir_name
            dir_name="$(basename "$entry")"
            if [[ "${dir_name^^}" == "${want_adapter^^}" ]]; then
                adapter_dir="$entry"
                break
            fi
        done < <(find "$bt_root" -mindepth 1 -maxdepth 1 -type d -print0)
    fi

    if [[ -z "$adapter_dir" ]]; then
        echo "ERROR: Adapter $want_adapter not found in $bt_root." >&2
        echo "Available adapters:" >&2
        if [[ -d "$bt_root" ]]; then
            ls "$bt_root" >&2 || true
        else
            echo "  (directory $bt_root does not exist)" >&2
        fi
        exit 1
    fi

    # Locate device directory (case-insensitive)
    local device_dir=""
    while IFS= read -r -d '' entry; do
        local dir_name
        dir_name="$(basename "$entry")"
        if [[ "${dir_name^^}" == "${want_device^^}" ]]; then
            device_dir="$entry"
            break
        fi
    done < <(find "$adapter_dir" -mindepth 1 -maxdepth 1 -type d -print0)

    if [[ -z "$device_dir" ]]; then
        echo "ERROR: Device $want_device not found under adapter $want_adapter." >&2
        echo "Pair the device on Linux first, then re-run this script." >&2
        echo "Devices currently known to this adapter:" >&2
        ls "$adapter_dir" >&2 || true
        exit 1
    fi

    INFO_FILE="$device_dir/info"

    if [[ ! -f "$INFO_FILE" ]]; then
        die "Info file not found: $INFO_FILE  (pair the device on Linux first)"
    fi
}

# ---------------------------------------------------------------------------
# patch_section <file> <section> <key> <value> [<key> <value> ...]
#   Patches key=value pairs inside a named INI section.
#   - If the section already exists: updates each key in place (or appends
#     it inside the section if the key is absent), leaving other keys alone.
#   - If the section does not exist: appends the whole section at EOF.
#   Uses a temp file + mv for atomic replacement.
# ---------------------------------------------------------------------------
patch_section() {
    local file="$1"
    local section="$2"
    shift 2

    # Build parallel arrays of keys and values from remaining args
    local -a kkeys=()
    local -a kvals=()
    while [[ $# -ge 2 ]]; do
        kkeys+=("$1")
        kvals+=("$2")
        shift 2
    done

    local tmpfile
    tmpfile="$(mktemp "${file}.tmp.XXXXXX")"

    # Track which keys we've already written (so we don't duplicate)
    local -a written=()

    local in_section=0
    local section_found=0
    local header="[$section]"

    while IFS= read -r line || [[ -n "$line" ]]; do
        # Detect section headers
        if [[ "$line" =~ ^\[.+\]$ ]]; then
            if [[ $in_section -eq 1 ]]; then
                # We are leaving the target section.
                # Append any keys that were not already present in it.
                local i
                for i in "${!kkeys[@]}"; do
                    local found_key=0
                    local w
                    for w in "${written[@]+"${written[@]}"}"; do
                        [[ "$w" == "${kkeys[$i]}" ]] && found_key=1 && break
                    done
                    if [[ $found_key -eq 0 ]]; then
                        echo "${kkeys[$i]}=${kvals[$i]}" >> "$tmpfile"
                    fi
                done
                in_section=0
            fi
            if [[ "$line" == "$header" ]]; then
                in_section=1
                section_found=1
                written=()
            fi
            echo "$line" >> "$tmpfile"
            continue
        fi

        if [[ $in_section -eq 1 ]]; then
            # Check if this line sets one of our target keys
            local matched=0
            local i
            for i in "${!kkeys[@]}"; do
                local key="${kkeys[$i]}"
                if [[ "$line" =~ ^[[:space:]]*${key}[[:space:]]*= ]]; then
                    # Replace value
                    echo "${key}=${kvals[$i]}" >> "$tmpfile"
                    written+=("$key")
                    matched=1
                    break
                fi
            done
            if [[ $matched -eq 0 ]]; then
                echo "$line" >> "$tmpfile"
            fi
        else
            echo "$line" >> "$tmpfile"
        fi
    done < "$file"

    # If we ended the file still inside the section, flush missing keys
    if [[ $in_section -eq 1 ]]; then
        local i
        for i in "${!kkeys[@]}"; do
            local found_key=0
            local w
            for w in "${written[@]+"${written[@]}"}"; do
                [[ "$w" == "${kkeys[$i]}" ]] && found_key=1 && break
            done
            if [[ $found_key -eq 0 ]]; then
                echo "${kkeys[$i]}=${kvals[$i]}" >> "$tmpfile"
            fi
        done
    fi

    # If the section was never found, append it
    if [[ $section_found -eq 0 ]]; then
        echo "" >> "$tmpfile"
        echo "$header" >> "$tmpfile"
        local i
        for i in "${!kkeys[@]}"; do
            echo "${kkeys[$i]}=${kvals[$i]}" >> "$tmpfile"
        done
    fi

    mv "$tmpfile" "$file"
}

# ---------------------------------------------------------------------------
# process_block <block-text>
#   Parses, validates, finds the device info file, backs it up, and patches it.
# ---------------------------------------------------------------------------
process_block() {
    local block="$1"

    parse_keys "$block"
    validate

    ADAPTER_MAC="$(normalise_mac "$ADAPTER_MAC")"
    DEVICE_MAC="$(normalise_mac "$DEVICE_MAC")"

    echo ""
    echo "--- Processing device $DEVICE_MAC (adapter $ADAPTER_MAC) ---"

    # Find the BlueZ info file
    find_device_info "$ADAPTER_MAC" "$DEVICE_MAC"
    echo "Found info file: $INFO_FILE"

    # Backup
    local backup="${INFO_FILE}.bak.$(date +%s)"
    cp "$INFO_FILE" "$backup"
    echo "Backup created:  $backup"

    # Decide which key BlueZ expects based on how this device is bonded.
    #
    # BR/EDR (Bluetooth Classic) devices — AirPods and most audio headsets —
    # bond with a [LinkKey]. For those, the value Windows stores under
    # ...\BTHPORT\Parameters\Keys\<adapter>\<device> (parsed here as LTK) is the
    # Classic link key, NOT an LE long-term key. BLE devices bond with a
    # [LongTermKey] instead. Patching the wrong section silently does nothing.
    if grep -q '^\[LinkKey\]' "$INFO_FILE"; then
        # BR/EDR: replace only Key=, keeping the Type/PINLength BlueZ negotiated.
        patch_section "$INFO_FILE" "LinkKey" "Key" "$LTK"
        echo "Patched [LinkKey] (BR/EDR Classic link key)"
    else
        # BLE long-term key.
        patch_section "$INFO_FILE" "LongTermKey" \
            "Key"           "$LTK"      \
            "Authenticated" "0"         \
            "EncSize"       "$ENC_SIZE" \
            "EDiv"          "$EDIV"     \
            "Rand"          "$ERAND"
        echo "Patched [LongTermKey]"

        # Patch [IdentityResolvingKey] only when IRK is non-empty
        if [[ -n "$IRK" ]]; then
            patch_section "$INFO_FILE" "IdentityResolvingKey" \
                "Key" "$IRK"
            echo "Patched [IdentityResolvingKey]"
        fi

        # Patch [LocalSignatureKey] only when CSRK is non-empty
        if [[ -n "$CSRK" ]]; then
            patch_section "$INFO_FILE" "LocalSignatureKey" \
                "Key"           "$CSRK" \
                "Counter"       "0"     \
                "Authenticated" "0"
            echo "Patched [LocalSignatureKey]"
        fi
    fi

    echo "Done with $DEVICE_MAC."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

# Must run as root
[[ "$EUID" -eq 0 ]] || die "This script must run as root.  Use: sudo $0 $*"

# Read input: file argument or interactive stdin
if [[ $# -ge 1 ]]; then
    input_file="$1"
    [[ -f "$input_file" ]] || die "File not found: $input_file"
    raw_input="$(<"$input_file")"
else
    echo "Paste the key block(s) from extract-bt-keys.ps1 below."
    echo "Press Ctrl+D on an empty line when done."
    echo ""
    raw_input="$(cat)"
fi

# Stop bluetoothd before touching the info files, and make sure it comes back
# up even if a block fails (e.g. device not paired on Linux yet).
stop_bluetooth
trap 'start_bluetooth' EXIT

# Split input into blocks delimited by === BT KEYS ... === / === END ===
# We collect everything between a "=== BT KEYS" line and an "=== END ===" line.
block_count=0
current_block=""
in_block=0

while IFS= read -r line; do
    line="${line%$'\r'}"   # strip Windows CR

    if [[ "$line" =~ ^===\ BT\ KEYS ]]; then
        in_block=1
        current_block=""
        continue
    fi

    if [[ "$line" =~ ^===\ END ]]; then
        if [[ $in_block -eq 1 && -n "$current_block" ]]; then
            process_block "$current_block"
            (( block_count++ )) || true
        fi
        in_block=0
        current_block=""
        continue
    fi

    if [[ $in_block -eq 1 ]]; then
        current_block+="$line"$'\n'
    fi
done <<< "$raw_input"

[[ $block_count -gt 0 ]] || die "No valid BT key blocks found in the input."

echo ""
trap - EXIT          # take over the restart explicitly now that patching succeeded
start_bluetooth

echo ""
echo "All done. $block_count device(s) updated successfully."
echo "Take the device out of its case and run:  bluetoothctl connect <DEVICE_MAC>"
