# Sony VAIO Fit 15A (SVF15N190X) network bring-up

Status: plan, no driver code yet. Written 2026-11-29. The hardware owner has
Vinix installed on the machine and no Windows or Linux boot media available.

## What is known and what is not

| Part | Evidence | Confidence |
|---|---|---|
| Wi-Fi: Intel Wireless-N 7260 (`7260HMW BN`), half-size mini PCIe, 2x2 802.11a/b/g/n, PCI `8086:08b1` or `08b2` | Label on the card, read by the owner | high for the part; PCI ID from memory, not yet read from the machine |
| Ethernet: Realtek RTL8168/8111 | [vaiolibrary Fit 15](https://vaiolibrary.com/Fit_15), a series page, not this unit | medium. Some HM76-era laptops carry RTL8101/8106 (`10ec:8136`), which is a different driver path |
| Silicon revision of the Ethernet chip (TxConfig XID) | not read | unknown |

The Vaio's Ethernet may already be supported or may be rejected by the
revision filter, depending on that XID. Nothing below assumes either.

## What already exists upstream (checked on `origin/master` 0564d5c1a)

- `kernel/dev/rtl8169`: PCI `10ec:8168` only. It reads TxConfig, logs
  `rtl8169: PCI ... TxConfig=%08x, MAC version %d`, and drives only
  RTL8168G/GU (XID `0x4c0`, `0x509`). Other revisions are logged as
  `unsupported silicon revision; leaving it unbound`. Register sequences are
  adapted from Linux r8169 (the repository is GPL-2.0).
- `kernel/dev/ath10k`: a Qualcomm Atheros station driver (QCA9377) with scan,
  join, a host-side WPA2-PSK/CCMP handshake (`wpa.v`, `wpa_crypto.v`, ISC
  licence) and the `/dev/wlan0` ABI the desktop's Settings pane reads. It is
  the closest existing design for an x86 PCIe Wi-Fi card, and the template for
  the Intel driver.
- `/proc/bootlog` (kernel console text, readable after boot) and
  `/sys/bus/pci/devices` give a way to identify hardware without another OS.
  They exist in release `iso-2026-11-28`. The release the owner installed from
  may predate them.
- The stack supports one physical interface (`docs/thinkpad-e470-ethernet.md`).

## Corrections to earlier statements in this session

1. "The 7260's firmware does most of the 802.11 work (scan, authenticate,
   associate)" was too strong. In OpenBSD `iwm(4)` and Linux `iwlwifi/mvm`
   the firmware offloads scanning and transmit/receive mechanics, but the host
   builds the authentication and association frames, runs the state machine,
   and performs the WPA2 four-way handshake. So the work is: Intel
   command/queue driver + minimal 802.11 management + EAPOL, with CCMP done by
   firmware once keys are installed. The first honest Wi-Fi milestone is scan
   and join an open network; WPA2 follows by reusing the ath10k supplicant.
2. "Vinix has no USB host controller on x86" was wrong: `kernel/x86/xhci`
   exists (HID, mass storage, hub). What is missing is any USB network class
   or vendor driver, so a USB Wi-Fi dongle is still not usable without a new
   driver, which is about as much work as the PCIe route.

## Milestones (one in hardware test at a time)

QEMU emulates neither chip, so every hardware claim below needs the owner to
boot an image on the Vaio. Local controls: register-model fixtures in `tests/`
(as `tests/rtl8169` does), x86_64 and aarch64 builds, and a QEMU boot with
`-nic model=e1000` to show existing drivers still attach. These do not prove
the new drivers work on real silicon and must not be reported as if they do.

- **M0, identify (no code).** Owner boots `iso-2026-11-28` or newer and sends:
  `cat /proc/bootlog | grep -i rtl8169` and the vendor/device pairs under
  `/sys/bus/pci/devices`. Exit: Ethernet XID and the Wi-Fi PCI ID are facts.
- **M1, Ethernet.**
  - XID `0x4c0` or `0x509`: nothing to write; validate DHCP on the Vaio.
  - Other 8168 XID: add that revision to `rtl8169` (references: Linux
    `r8169_main.c`/`r8169_phy_config.c`, OpenBSD `re(4)`), extend the
    `tests/rtl8169` fixture first, then hardware-test.
  - `10ec:8136` (RTL8101/8106): needs its own probe path; scope it after M0.
- **M2, Intel 7260 bring-up (`kernel/dev/iwm`).** PCI probe, reset, load the
  `iwlwifi-7260` ucode through the DMA path, receive the firmware's
  "alive" notification, start the host command ring. Exit: bootlog shows
  alive with the firmware version. Requires a firmware delivery path that
  works before any network exists (ISO/initramfs, as ath10k's loader does).
  Intel's firmware redistribution terms must be checked before bundling it.
- **M3, scan.** Offloaded scan, beacon/probe-response parsing, results in the
  `/dev/wlan0` list.
- **M4, open join.** PHY context, MAC context, binding, station add, host-built
  auth/assoc frames; data path into the stack.
- **M5, WPA2-PSK.** Reuse or share the ath10k supplicant, install keys with
  the Intel station-key command. Treat the supplicant as security-critical:
  attack it with forged/replayed EAPOL, not only happy-path vectors.
- **M6, interface policy.** One physical interface means an Ethernet port that
  attaches first (even without a cable) can keep Wi-Fi from ever attaching.
  `rtl8169` attaches without carrier, so on this laptop Wi-Fi would lose. A
  policy is needed (Ethernet only when carrier is up, or more than one
  interface) before Wi-Fi is usable alongside Ethernet.

## Isolation tactics

- New code lives in `kernel/dev/iwm` behind the existing `/dev/wlan0` ABI and
  the `vinix_*_send` weak-symbol hook, so nothing outside it changes until M6.
- The supplicant is copied or shared only after the ath10k tests pass
  unchanged, so the working driver is not destabilised.

## Open questions

- Can the owner boot an ISO from USB on the Vaio, and is a cable and router
  port available for the Ethernet test?
- Which release did the owner install from?
