# USB Wi-Fi on Vinix: Atheros AR9271 (plan, 2026-12-09)

Status: **plan only, nothing built.** Written before the stick arrives. Facts marked (6.6) were read in the Linux 6.6
`drivers/net/wireless/ath/ath9k/` sources (`hif_usb.[ch]`, `htc_hst.[ch]`, `wmi.[ch]`, `htc_drv_init.c`,
`htc_drv_main.c`) on 2026-12-09. Nothing here was run against a device. Sizes are file sizes from the same tree.

## The device

- Sold as model XF-W157PW; the listing says chip **AR9271L**, 1T1R, 2.4 GHz, 802.11 b/g/n, 150 Mbit/s, USB 2.0.
  FCC ID on the listing is MDZAZW9271-240. This is a no-name stick: **verify the chip on arrival** with
  `lsusb` (expect `0cf3:9271`). A different ID changes this whole plan.
- Linux driver: `ath9k_htc`. Firmware file `htc_9271.fw` (also installed as `ath9k_htc/htc_9271-1.4.0.fw`; the driver
  tries the versioned name first). The firmware is open source (`open-ath9k-htc-firmware`). Its licence has not been read
  here; do not commit the blob. Fetching it is a download that needs Sean's yes.

- **Driver licence.** The `ath9k` files read for this plan (`hif_usb.c`, `htc_hst.c`, `wmi.c`, `htc_drv_main.c`, `hw.c`)
  carry the ISC licence text (permission to use, copy, modify and distribute with the notice kept). Vinix is ISC too, so
  a port can keep the Atheros copyright notice and stay under one licence. This was checked for those files only.

## What the Linux driver does (6.6)

1. **Firmware load, no re-enumeration.** The device boots from ROM into a state that accepts firmware over endpoint 0.
   Vendor control OUT requests (`bmRequestType` 0x40): `0x30` FIRMWARE_DOWNLOAD, `wValue = address >> 8`, `wIndex = 0`,
   data in chunks of at most 4096 bytes, addresses starting at `0x501000` and advancing by the chunk size; then `0x31`
   FIRMWARE_DOWNLOAD_COMP, `wValue = 0x903000 >> 8`, no data. The same USB device then serves the data path (it does not
   disconnect and reappear, so Vinix's missing hotplug is not in this path).
2. **Four endpoints.** Pipe 1 bulk OUT (WLAN TX, frames), pipe 2 bulk IN (WLAN RX), pipe 3 interrupt IN (register/command
   replies, 64-byte buffers), pipe 4 interrupt OUT (commands). RX transfers are up to 16384 bytes carrying several packets,
   each with a 4-byte stream header (tag `0x4e00`, then length).
3. **HTC** (a credit-based multiplexer) on top: a 8-byte frame header (`endpoint_id`, `flags`, big-endian `payload_len`,
   4 control bytes). The target sends HTC READY (message 1: credits, credit size, max endpoints); the host connects the
   services in this order: WMI control, beacon, CAB, UAPSD, MGMT, DATA BE/BK/VI/VO (service ids `0x100`..`0x108`), sets the
   credit count (33 for AR9271), then sends SETUP COMPLETE. Messages are big-endian.
4. **WMI** commands (`wmi_cmd_hdr`: big-endian command id and sequence number) over the control service: echo, get firmware
   version, enable/disable interrupts, `ATH_INIT`, start/stop receive, `REG_READ`, `REG_WRITE`, `REG_RMW`, node create /
   update / remove, VAP create / remove, rate-control state and update, TX aggregation, `TARGET_IC_UPDATE`. Events: target
   ready (`0x1001`), beacon-miss, fatal, TX status, SWBA.
5. **The host programs the radio.** `ath9k_hw_reset()` (channel change, calibration, power) runs on the host and writes
   thousands of chip registers through WMI register commands in batches. The firmware moves frames and keeps queues; it
   does not hide the PHY.

## Correction to what I said earlier

I called this stick "easier to work with" and said its host-driven design suited the approach used for the 7260. Two
parts need qualifying. **The test loop is much easier** (logs as files, open firmware, source to read). **The amount of code
to write is larger, not smaller:** on the 7260 the firmware does the PHY work and the driver sends it commands; here
the host drives the chip. Measured from the 6.6 tree, the AR9271 path needs roughly these files (bytes): `hw.c` 87k,
`ar5008_phy.c` 40k, `eeprom_9287.c` 31k, `ar9002_calib.c` 30k, `ar9002_phy.c` 17k plus `.h` 24k, `eeprom.c` 18k,
`ani.c` 16k, `hw.h` 36k, `ar9002_hw.c` 13k, `calib.c` 13k, `ar9002_mac.c` 12k, `common-init.c` 8k, about 330k of logic
(roughly 8-9k lines of C), plus about 170k of register initialisation tables (`ar9002_initvals.h` 146k,
`ar5008_initvals.h` 20k), plus the HTC driver itself (about 5k lines). The tables are data and can be generated from the C
by a V tool. Overall this is a bigger port than the 7260 was, but each piece is readable and bounded. For comparison, a
FullMAC USB chip (firmware does 802.11, host sends "join this network") would need far less host code, but its firmware is
closed. I am not proposing to change the order; this records the trade.

## What Vinix has and lacks (tree `vaio-join`, read 2026-12-09)

- `kernel/dev/xhci` (1971 lines): synchronous, polled. `control()` does a control transfer through **one 4 KiB buffer per
  device**; this is enough for 4096-byte firmware chunks. Vendor request types pass through unchanged.
- `attach()` enumerates a device and only keeps it if it is HID or CDC-ECM; everything else is dropped after descriptors.
  There is no driver-facing API (claim a device by ID, set configuration, open endpoints, submit and wait for transfers
  on bulk and interrupt endpoints). ECM already does bulk IN/OUT and HID does interrupt IN, so the building blocks exist but are
  private to those files.
- No hubs, no hotplug, "untried on a PC" (docs/hardware-qualification.md). Taking the controller from firmware ends
  PS/2 emulation, which can cost the keyboard on a real machine.
- Interrupt transfers are only IN today (HID); AR9271 needs interrupt OUT as well.

## Milestones (each ends in something visible in a log)

| Step | What | Needs hardware |
|---|---|---|
| U0 | Pure code with tests: HTC and WMI wire codecs, the RX stream splitter, the firmware chunker. Test vectors written from the structures above. Fake AR9271 target (a model that speaks HTC/WMI) in the style of `tests/iwm/fake_card.v`. | no |
| U1 | A small shared USB layer extracted from `ecm.v`/`hid.v`; claim `0cf3:9271`; log descriptors and endpoint addresses. | stick |
| U2 | Firmware download over endpoint 0; expect the HTC READY message on the interrupt-in pipe (to be verified). | stick, firmware file |
| U3 | HTC handshake, service connects, WMI echo and firmware version. First proof of life. | stick |
| U4 | `REG_READ` of the chip revision and the EEPROM (MAC address). Read-only. | stick |
| U5 | The AR9002-family hardware layer: init tables, reset, calibration, channel set, receive; scan shows beacons. | stick |
| U6 | Open-network join with the host-built management frames (reuse the 7260 codec), TX/RX data, address logging. | stick, access point |
| later | WPA2 (the chip does CCMP in hardware), reconnect policy, suspend. | |

## Test loop

- The stick attaches to this laptop; `usbipd-win` (not installed) would pass it to WSL, and QEMU there can hand it to a
  Vinix guest (`-device qemu-xhci` plus `-device usb-host,vendorid=0x0cf3,productid=0x9271`), serial output to a file.
  WSL has the USB/IP client and the Wi-Fi stack listed as kernel modules (not confirmed present). QEMU with KVM ran earlier.
- A Linux reference run (stock `ath9k_htc` in WSL, USB capture with `usbmon`) gives the exact byte sequences for U2-U5 to
  compare against.
- What this cannot prove: Vinix's xHCI driver on the 7820's real controller. That needs one boot on the 7820.

## Open questions

- Is it really an `0cf3:9271`? (First thing on arrival.)
- Where exactly does the HTC READY message arrive (interrupt-in pipe or bulk-in)? Check `htc_hst.c`/`hif_usb.c` against a
  capture before coding U2.
- The firmware licence, and whether Sean wants the blob kept outside the repo (recommended).
- Is the shared USB layer something the Vinix maintainers will accept as a separate pull request? It touches
  `kernel/dev/xhci`, which is theirs.
