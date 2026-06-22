#!/usr/bin/env python3
"""parse-reg-export.py — Convert a Windows `reg export` of the BTHPORT Keys
subtree into the `=== BT KEYS ===` block format consumed by import-bt-keys.sh.

USAGE:
    ./parse-reg-export.py regedit-export.reg              # print blocks to stdout
    ./parse-reg-export.py regedit-export.reg | sudo ./import-bt-keys.sh

The export MUST contain the ACL-protected subtree

    HKLM\\SYSTEM\\CurrentControlSet\\Services\\BTHPORT\\Parameters\\Keys

which is readable only by the SYSTEM account. If your .reg has only
...\\Parameters\\Devices and no ...\\Parameters\\Keys, it was exported as
Administrator (not SYSTEM) and contains NO pairing keys — re-export as SYSTEM:

    reg export ^
      "HKLM\\SYSTEM\\CurrentControlSet\\Services\\BTHPORT\\Parameters\\Keys" ^
      C:\\btkeys.reg

run from a shell already running as SYSTEM (e.g. via PsExec -s or the
companion run-extract-as-system.ps1 helper).
"""

import re
import sys

KEYS_ANCHOR = r"\BTHPORT\Parameters\Keys"
MAC_RE = re.compile(r"^[0-9a-fA-F]{12}$")


def read_reg(path):
    """Read a .reg file, transparently handling UTF-16 (the reg export default)
    and UTF-8, and return its text with line continuations folded."""
    with open(path, "rb") as fh:
        raw = fh.read()

    if raw.startswith(b"\xff\xfe"):
        text = raw.decode("utf-16-le")
    elif raw.startswith(b"\xfe\xff"):
        text = raw.decode("utf-16-be")
    elif raw.startswith(b"\xef\xbb\xbf"):
        text = raw.decode("utf-8-sig")
    else:
        text = raw.decode("utf-8", errors="replace")

    text = text.replace("\r\n", "\n").replace("\r", "\n")

    # Fold reg-export hex line continuations: a line ending in "\" continues
    # on the next line (which is indented with spaces).
    folded = []
    for line in text.split("\n"):
        if folded and folded[-1].endswith("\\"):
            folded[-1] = folded[-1][:-1] + line.strip()
        else:
            folded.append(line)
    return folded


def hex_bytes(value):
    """Parse a reg `hex:..` / `hex(b):..` value into a list of byte ints."""
    value = re.sub(r"^hex(\([0-9a-fA-F]+\))?:", "", value.strip())
    if not value:
        return []
    return [int(b, 16) for b in value.split(",") if b.strip()]


def dword(value):
    """Parse a reg `dword:XXXXXXXX` value into an int."""
    return int(value.strip().split(":", 1)[1], 16)


def key_to_hex(value):
    """A 16-byte REG_BINARY key -> 32-char uppercase hex string, byte order
    preserved (matches extract-bt-keys.ps1 Format-KeyHex)."""
    return "".join(f"{b:02X}" for b in hex_bytes(value))


def erand_to_decimal(value):
    """ERand REG_BINARY (little-endian uint64) -> decimal string, matching the
    PowerShell [BitConverter]::ToUInt64 conversion."""
    b = hex_bytes(value)
    if not b:
        return "0"
    return str(int.from_bytes(bytes(b), byteorder="little"))


def fmt_mac(twelve_hex):
    s = twelve_hex.upper()
    return ":".join(s[i:i + 2] for i in range(0, 12, 2))


def keys_suffix(section):
    """Return the path components after the Keys anchor, or None if this
    section is not under ...\\BTHPORT\\Parameters\\Keys."""
    lower = section.lower()
    anchor = KEYS_ANCHOR.lower()
    idx = lower.find(anchor)
    if idx == -1:
        return None
    rest = section[idx + len(KEYS_ANCHOR):].strip("\\")
    return rest.split("\\") if rest else []


def emit(block):
    print(f"=== BT KEYS ({block['device']}) ===")
    print(f"ADAPTER_MAC={block['adapter']}")
    print(f"DEVICE_MAC={block['device']}")
    print(f"LTK={block['ltk']}")
    print(f"ERAND={block.get('erand', '0')}")
    print(f"EDIV={block.get('ediv', 0)}")
    print(f"ENC_SIZE={block.get('enc_size', 16)}")
    print(f"IRK={block.get('irk', '')}")
    print(f"CSRK={block.get('csrk', '')}")
    print("=== END ===")
    print()


def parse(lines):
    blocks = []
    adapter = None          # current adapter MAC (formatted)
    device = None           # current device subkey block being filled
    val_re = re.compile(r'^"([^"]+)"=(.*)$')

    def flush():
        if device and device.get("ltk"):
            blocks.append(device)

    for line in lines:
        line = line.strip()
        if not line:
            continue

        if line.startswith("[") and line.endswith("]"):
            flush()
            device = None
            suffix = keys_suffix(line[1:-1])
            if suffix is None:
                adapter = None
                continue
            if len(suffix) == 1 and MAC_RE.match(suffix[0]):
                adapter = fmt_mac(suffix[0])
            elif len(suffix) >= 2 and MAC_RE.match(suffix[0]) and MAC_RE.match(suffix[-1]):
                adapter = fmt_mac(suffix[0])
                device = {"adapter": adapter, "device": fmt_mac(suffix[-1])}
            else:
                adapter = None
            continue

        if adapter is None:
            continue

        m = val_re.match(line)
        if not m:
            continue
        name, value = m.group(1), m.group(2)

        # Flat layout: device LTK stored directly as a value on the adapter key,
        # named with the 12-hex device MAC.
        if device is None:
            if MAC_RE.match(name) and value.lower().startswith("hex"):
                blocks.append({
                    "adapter": adapter,
                    "device": fmt_mac(name),
                    "ltk": key_to_hex(value),
                })
            continue

        # Nested layout: named values inside the per-device subkey.
        lname = name.lower()
        if lname == "ltk":
            device["ltk"] = key_to_hex(value)
        elif lname == "keylength":
            device["enc_size"] = dword(value) or 16
        elif lname == "erand":
            device["erand"] = erand_to_decimal(value)
        elif lname == "ediv":
            device["ediv"] = dword(value)
        elif lname == "irk":
            device["irk"] = key_to_hex(value)
        elif lname == "csrk":
            device["csrk"] = key_to_hex(value)

    flush()
    return blocks


def main(argv):
    if len(argv) != 2 or argv[1] in ("-h", "--help"):
        sys.stderr.write(__doc__)
        return 2

    lines = read_reg(argv[1])

    if not any(keys_suffix(l[1:-1]) for l in lines
               if l.strip().startswith("[") and l.strip().endswith("]")):
        sys.stderr.write(
            "ERROR: no '...\\BTHPORT\\Parameters\\Keys' subtree found in this export.\n"
            "       This .reg contains no Bluetooth pairing keys.\n"
            "       The Keys branch is ACL-locked to SYSTEM; re-export it from a\n"
            "       SYSTEM shell (PsExec -s, or run-extract-as-system.ps1):\n\n"
            '         reg export "HKLM\\SYSTEM\\CurrentControlSet\\Services'
            '\\BTHPORT\\Parameters\\Keys" C:\\btkeys.reg\n')
        return 1

    blocks = parse(lines)
    if not blocks:
        sys.stderr.write(
            "ERROR: found the Keys subtree but no device had an LTK value.\n")
        return 1

    for block in blocks:
        emit(block)

    sys.stderr.write(f"Parsed {len(blocks)} device key block(s).\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
