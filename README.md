# airpods-dualboot

Fix Bluetooth pairing breaking when you switch between Linux and Windows on a dual-boot laptop.

---

## The problem

When you pair a Bluetooth device, the device and the host computer exchange a secret key. The device stores one key per adapter MAC address — not one per OS.

So when you pair on Linux, the device learns key A. When you boot into Windows and pair again, the device overwrites its memory with key B. Now Linux tries to connect using key A, the device only knows key B, and the connection fails. The last OS to pair always wins, locking out the other.

## The fix

Make both OSes use the same key.

1. Pair on both OSes (Linux first, then Windows).
2. Extract the key Windows negotiated from the Windows registry.
3. Write that same key into the Linux BlueZ config.

Both OSes now speak to the device using identical keys, and it just works.

Two scripts handle this:

- `extract-bt-keys.ps1` — runs on Windows, reads BLE pairing keys from the registry, prints them in a plain-text format.
- `import-bt-keys.sh` — runs on Linux, reads that output and patches the BlueZ `info` file for each device.

## Tested with

- AirPods 3 on Fedora 43 + Windows 11
- AirPods Pro on Fedora 43 + Windows 11 (bonded over Bluetooth Classic / BR/EDR)

The scripts handle both **BLE** devices (which bond with a long-term key) and
**Bluetooth Classic / BR/EDR** devices like AirPods and most headsets (which
bond with a link key), and work on **any Linux distro that uses BlueZ**
(Ubuntu, Arch, Debian, openSUSE, etc.). The import script detects which kind of
key the device uses and patches the right section automatically.

> ### ⚠️ AirPods: the key must be *current*
>
> AirPods keep only **one** Bluetooth-Classic bond for a given adapter, and
> they readily evict it (e.g. after syncing with an iPhone/iCloud). The
> key-copy trick only works while the AirPods still hold the exact key stored
> in the Windows registry. In practice: **pair on Windows last, extract the key
> immediately, then import it on Linux and connect — without re-pairing.** If
> the key in the registry has gone stale, Linux will present it, the AirPods
> will reject it and fall back to a (failing) fresh pairing. Re-pair on Windows
> to mint a new shared key and try again.

---

## Prerequisites

**Windows:**
- [PsExec](https://learn.microsoft.com/en-us/sysinternals/downloads/psexec) from Sysinternals — needed to run PowerShell as the SYSTEM account, which is the only account allowed to read Bluetooth keys from the registry.
- PowerShell — built into Windows, no installation needed.

**Linux:**
- `bash` (version 4 or newer — standard on any modern distro)
- `systemctl` — used to restart the Bluetooth service after patching
- Root access (`sudo`)

---

## Usage

### Step 1 — Pair the device on Linux

Put your device in pairing mode and pair it normally through your Linux desktop environment or `bluetoothctl`. The device must be paired on Linux first so BlueZ creates the configuration files that the import script will patch.

### Step 2 — Reboot into Windows and pair there too

Put the device in pairing mode again and pair it from Windows Settings. After this, the device will only accept connections using the key Windows chose — which is why the next step is necessary.

### Step 3 — Extract the keys on Windows

Open a command prompt in the directory where you placed `extract-bt-keys.ps1` and `PsExec.exe`. Run:

```
.\PsExec.exe -s -i powershell.exe -ExecutionPolicy Bypass -File C:\path\to\extract-bt-keys.ps1
```

The `-s` flag tells PsExec to run PowerShell as the SYSTEM account, which is required — the registry path holding BLE keys is ACL-protected and not readable by regular Administrators.

Example output:

```
=== BT KEYS (94:DB:56:A1:02:C3) ===
ADAPTER_MAC=D8:F2:CA:4E:11:7A
DEVICE_MAC=94:DB:56:A1:02:C3
LTK=3A7F2C9D1B4E6F0A8C5D2E3F1A4B7C9D
ERAND=12345678901234567
EDIV=12345
ENC_SIZE=16
IRK=1F2E3D4C5B6A7988776655443322110F
CSRK=
=== END ===

Copy the block(s) above and transfer to your Linux system.
```

Copy the entire block (including the `=== BT KEYS` and `=== END ===` lines) to your Linux machine. Save it to a file, paste it into a terminal, or send it over SSH — any method works.

#### Alternatives to PsExec

If you don't have PsExec, `run-extract-as-system.ps1` does the same thing via a one-shot SYSTEM Scheduled Task. From an **elevated** PowerShell:

```powershell
Set-ExecutionPolicy -Scope Process Bypass -Force
.\run-extract-as-system.ps1
```

It writes the same `=== BT KEYS ===` blocks to `bt-keys-output.txt`.

You can also export the registry subtree directly and parse it on Linux with `parse-reg-export.py`. The export **must run as SYSTEM** — `reg export` (or regedit) run as a normal Administrator silently skips the ACL-protected `Keys` branch and produces a `.reg` with no key material. From a SYSTEM shell (e.g. `PsExec64.exe -s -i cmd.exe`):

```cmd
reg export "HKLM\SYSTEM\CurrentControlSet\Services\BTHPORT\Parameters\Keys" C:\btkeys.reg
```

Then on Linux, pipe it straight into the importer:

```bash
./parse-reg-export.py btkeys.reg | sudo ./import-bt-keys.sh
```

`parse-reg-export.py` handles the UTF-16 encoding, multi-line hex values, and both registry layouts (per-device subkeys and flat LTK-on-adapter values), and errors out clearly if the `Keys` subtree is missing.

### Step 4 — Import the keys on Linux

Boot back into Linux. Run the import script as root.

**Interactive mode** — paste the output directly:

```bash
sudo ./import-bt-keys.sh
```

The script will prompt you to paste the block and press `Ctrl+D` when done.

**File mode** — if you saved the output to a file:

```bash
sudo ./import-bt-keys.sh keys.txt
```

The script will find the matching BlueZ config file, back it up, patch the keys, and restart the Bluetooth service. After that, your device should connect automatically on both OSes without any re-pairing.

---

## When do I need to redo this?

Only if the pairing itself is reset. Common reasons:

- You factory-reset the device.
- Windows reinstalled or updated its Bluetooth driver, causing it to re-pair and generate a new key.
- You unpaired and re-paired from either OS.

Normal reboots between Linux and Windows do not require redoing this.

---

## Troubleshooting

**"Adapter not found" on Linux**

The adapter MAC in the key block doesn't match any adapter directory under `/var/lib/bluetooth/`. Check what's there:

```bash
ls /var/lib/bluetooth/
```

This can happen if your adapter MAC is reported differently by Windows vs. Linux (rare). The script does case-insensitive matching, so case differences are handled automatically.

**"Device not found" on Linux**

The device hasn't been paired on Linux yet — BlueZ has no config file to patch. Go back to Step 1 and pair the device on Linux first.

**"No BLE devices found" on Windows**

The script is probably not running as SYSTEM. Running as a regular Administrator is not enough — the registry keys are behind an ACL that only SYSTEM can read. Use the PsExec command shown in Step 3:

```
.\PsExec.exe -s -i powershell.exe -ExecutionPolicy Bypass -File C:\path\to\extract-bt-keys.ps1
```

**Device connects but there's no audio**

This usually means the higher-level audio profile (A2DP or HFP) didn't negotiate properly. Try removing the device on Linux, re-pairing it there, then repeating the full process from Step 1.

---

## How it works (technical details)

**Windows** stores BLE pairing keys in the registry at:

```
HKLM\SYSTEM\CurrentControlSet\Services\BTHPORT\Parameters\Keys\<adapter_mac>\<device_mac>
```

**Linux** (BlueZ) stores them in:

```
/var/lib/bluetooth/<adapter_mac>/<device_mac>/info
```

For **Bluetooth Classic / BR/EDR** devices (AirPods, headsets), the same
registry path instead holds the Classic **link key**, and BlueZ stores it as:

```
/var/lib/bluetooth/<adapter_mac>/<device_mac>/info  →  [LinkKey] Key=
```

The import script detects a `[LinkKey]` section and patches it (replacing only
`Key=`, keeping the negotiated `Type`/`PINLength`); otherwise it patches the LE
sections below:

| BlueZ section | Key | Source value | Conversion |
|---|---|---|---|
| `[LongTermKey]` | `Key` | `LTK` (REG_BINARY) | byte array → uppercase hex string |
| `[LongTermKey]` | `Rand` | `ERand` (REG_BINARY, 8 bytes LE) | little-endian bytes → unsigned 64-bit decimal |
| `[LongTermKey]` | `EDiv` | `EDIV` (REG_DWORD) | hex value → decimal |
| `[LongTermKey]` | `EncSize` | `KeyLength` (REG_DWORD) | as-is (defaults to 16) |
| `[IdentityResolvingKey]` | `Key` | `IRK` (REG_BINARY) | byte array → uppercase hex string |
| `[LocalSignatureKey]` | `Key` | `CSRK` (REG_BINARY) | byte array → uppercase hex string |

The import script creates a timestamped backup of the original `info` file before making any changes, so you can always restore the previous state.

**Why the script reloads `btusb`:** editing the `info` file and merely
restarting `bluetooth` is not enough — the kernel/controller caches link keys
independently, so on the next reconnect BlueZ serves the *old* key and the
device rejects it (visible in `btmon` as the stale key on the wire followed by
a failed re-pair). The script stops bluetooth, patches the file, reloads the
`btusb` driver to flush that cache, then starts bluetooth so the patched key is
actually used. If `btusb` is built into your kernel rather than a module, a
one-time reboot achieves the same thing.

---

## Contributing

PRs are welcome. If you test this on a device or distro combination not listed above, please open an issue or PR to update the tested hardware list. The more hardware reports, the more confidence others will have before trying it.

---

## License

MIT
