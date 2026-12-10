# Sony VAIO Fit 15A (SVF15N190X) network bring-up

Status (2026-12-06): driver in `kernel/dev/iwm` (amd64 only). Confirmed on the Vaio:
firmware bring-up (INIT and REGULAR images), configuration, passive scan, and
`/dev/wlan0` listing, rescanning and radio on/off from Settings (2.4 GHz only). Not
implemented: joining a network (no station queue, no WPA), 5 GHz (the SKU has it off), and
the single-interface policy. Written 2026-11-29 as a plan; the sections below are the
dated record, newest last. The hardware owner has Vinix installed on the machine and no
Windows or Linux boot media available.

## What is known and what is not

| Part | Evidence | Confidence |
|---|---|---|
| Wi-Fi: Intel Wireless-N 7260 (`7260HMW BN`), half-size mini PCIe, 2x2 802.11a/b/g/n, PCI `8086:08b1` at `02:00.0` | Label on the card, and the PCI ID read from the running machine (M0, 2026-11-29) | confirmed |
| Ethernet: Realtek `10ec:8168` at `03:00.0`, TxConfig `53900d00` = XID `0x509` (RTL8168GU, MAC version 42) | `/proc/bootlog` on `iso-2026-11-28`, M0 | confirmed. Already supported by `rtl8169`; the log ends `link down; waiting for carrier before DHCP` (no cable plugged in) |
| Platform | host bridge `8086:0a04`, graphics `8086:0a16`, Lynx Point-LP PCH `9c..`: Haswell ULT, not the HM76 (Ivy Bridge) chipset a series page listed | confirmed |

M0 is done: the Ethernet revision is one `rtl8169` already drives, so the
remaining Ethernet work is a cable test, not code. The Wi-Fi card is
confirmed. Milestones M0 and M1 below are kept for the record.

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

## Progress

- **M2a, firmware container parser: done on the host.** `kernel/dev/iwm/firmware.v`
  parses Intel TLV microcode images with borrowed views and strict size,
  repeat and limit checks. `v run tests/iwm/run.v` runs synthetic tests (every
  proper prefix refused or unusable, wrong-size and repeated TLVs, forged
  length fields, limits). Set `VINIX_IWM_UCODE=<path to iwlwifi-7260-17.ucode>`
  to also run the real image: it parses, and its three images (regular, init,
  wowlan) each hold 3 sections totalling 262,176 bytes, 26 command versions,
  matching a separate TLV dump made with a different program. The runner
  prints a NOTE when that control is not run, because a passing V test is
  silent. The firmware binary is not committed (Intel licence: unmodified
  redistribution with the notice; no disassembly).
- Facts the loader will need: sections load at the device offsets in the
  image; offset `0xffffcccc` marks the boundary between the two embedded CPUs
  (a separator, not a load address); the image's header version word is only
  `0x11`, so the version to display is the FW_VERSION record (17.0xbfb58538).
- **M2b, bring-up to "alive": done against a model, untested on silicon.**
  `kernel/dev/iwm/{regs,nic,boot}.v` power the card, set up its receive ring,
  keep-warm page and command-queue ring, upload an image through the flow
  handler's service channel (one or two chunks of up to 128 KiB per section),
  release the CPU and wait for the firmware's ALIVE notification (the three
  layouts, 44/64/68 bytes). Hardware access goes through `Hardware`
  callbacks; `tests/iwm/fake_card.v` models the registers and DMA engines.
  Injected faults (card never ready, MAC clock never stable, chunk DMA never
  completes, CPU released but no answer, bad status, firmware error, oversized
  section, too-small pool) each end in their own `Failure` with a register
  snapshot. Deliberately breaking the driver three ways turned the tests red.
  The model is written from the reference driver's expectations, so a pass
  shows the driver's logic, not that the real card agrees.
- **Deviation from the reference, to check first if the card never goes
  alive:** the loader stops at the CPU1/CPU2 separator section (device offset
  `0xffffcccc`) and does not write it to the device, as Linux does. OpenBSD
  writes every section including the separator. Loaded totals for the 7260 image: 2 sections,
  3 chunks, 262,144 bytes per image.
- **Interrupts are not used.** Firmware chunk completion and the alive
  notification are polled from CSR_INT / the receive status area. PCI INTx is
  disabled in the command register, so a card that does raise its line cannot
  interrupt the CPU. This assumes CSR_INT latches causes while the mask is
  set, which is how the reference interrupt handler reads it; it is the
  likeliest wrong assumption if chunk loading times out on real hardware.
- `kernel/dev/iwm/platform_amd64.v` attaches to PCI `8086:08b1/08b2`, runs the
  INIT image to alive once, writes the outcome and register snapshot to
  `/proc/bootlog`, and puts the card back to sleep. It attaches no network
  interface. `build-support/iwm/stage.v` stages the pinned firmware (linux-firmware
  commit 078946281c84, SHA-256 checked) and Intel's licence into the image.

## First run on the Vaio (2026-12-03, ISO from release c34a6707 + the code above)

- **Ethernet:** `rtl8169` bound (`TxConfig=53900d00`, MAC version 42), link came
  up, DHCP lease 192.168.1.211, `RX packets` rose through the boot log. The
  wired path works on this machine with no code change.
- **Intel 7260:** found at PCI 2:0.0 (`8086:08b1`), hardware revision `00000144`,
  firmware parsed (17.bfb58538). Power-up (`apm_init`), NIC lock and ring setup
  all succeeded on real silicon. The first firmware chunk then timed out:
  `CSR_INT=0 FH_INT=0 GP_CNTRL=080003c5 RESET=00000101 TX_STATUS=05ff0000`.
  The service channel (bit 25 of `TX_STATUS`) was the one channel not idle.
- **Cause:** `platform_amd64.v` called `update_command(5, 2 | 1<<10)`, which
  clears the I/O and **bus-master** bits and sets only memory decoding. The
  Atheros driver this line was copied from re-enables bus mastering later; this
  driver never did, so the card could not read the firmware from host memory.
  The model did not catch it because it had no bus-master bit. It does now: the
  rig derives `bus_master` from `pci_command_for_polling`, and a test reproduces
  the Vaio's failure with it off.
- **Also changed:** chunk completion is now confirmed by reading the last 16
  bytes back out of SRAM (after overwriting them with their complement before
  the transfer, so stale data cannot pass), in addition to the status bits.
  This removes the "status bits may not latch while masked" risk from the first
  real success. The log line reports how many chunks were seen by each means.

## Second run on the Vaio (2026-12-04, `vinix-vaio-test2.iso`): INIT firmware alive

Boot log, photographed from the Vaio's terminal:

```
iwm: PCI 2:0.0 Intel Wireless 7260 8086:08b1
iwm: firmware intel/iwlwifi/iwlwifi-7260-17.ucode: version 17.bfb58538, 1049340 byte(s), 2 TLV(s) skipped
iwm: hardware revision 00000144; starting INIT firmware
iwm: INIT firmware alive: status cafe, 2 section(s), 3 chunk(s) [3 seen by status bits, 0 by readback], 262144 bytes; error table 0080b924, log table 00801f74, scheduler 0080d700, 0 other notification(s)
```

- **M2b is confirmed on silicon.** The bus-master fix was the whole cause of the
  first failure. Alive status `0xcafe` is the firmware's OK value.
- **Sizes cross-checked** against the image rather than taken from the log: the
  INIT image's two loadable sections are 81,920 and 180,224 bytes (sum 262,144),
  the second needing two chunks (131,072 + 49,152), hence 3 chunks. The 32-byte
  separator section is not loaded. The three table addresses lie in the device's
  `0x0080xxxx` SRAM window.
- **Resolved:** the separator-skip deviation (see Progress) is harmless for the
  INIT image, and CSR_INT does latch while masked: all 3 chunks completed by
  status bits.
- **Not resolved by this run:** the SRAM readback fallback never ran (0 by
  readback), so it is still exercised only against the model. It only matters if
  a later image or card revision stops latching.
- **Not yet shown:** the REGULAR (runtime) image, any host command, and the NVM
  read for the MAC address. The firmware has answered "alive" once; no command
  has been sent to it yet.
- **Next (M2c):** post-alive setup, host command ring, the NVM access command to
  read the MAC address, then load the REGULAR image. M3 (scan) follows.

## Allocation check (2026-12-05, rebased onto origin/master 2e57cb907)

`tests/kernel-allocs/run.sh`, run with V 0.5.2 `b563203` (the V the kernel was
built with), reports two heap allocations in this driver, both in
`kernel/dev/iwm/platform_amd64.v`:

- `firmware_names` (`const` string array): made once at boot. Needs an
  `allowed.txt` entry, or the array can become two explicit lookups.
- `fw := load_firmware()` in `card_probe`: `&fw` is passed to `boot`, so V moves
  the `Firmware` struct (it holds fixed arrays) to the heap, and nothing frees
  it. One leak per probe, so once per boot on this laptop. Make it a module
  global (no allocation) in the next change that rebuilds the kernel.

The same run also reports 41 other NEW sites in files this branch does not
touch, three of them unchanged since before `allowed.txt` was last updated
(`pipe/pipe.v`, `pci/scan.v`, `x86/cpu/features.v`), so that V reports sites the
list was not generated with, or the list is stale. Upstream `check.yml` is red
on this commit for an unrelated reason and does not run this check. Until the
project's pinned V is confirmed, treat pass/fail as unreliable and compare site
lists instead. The runtime measurements in `AGENTS.md` (`PERF-OPS`, `PERF-CHURN`)
are deferred: the probe runs once, and M2c will change the code they would
measure.

Rerun with V master (0.5.3 `d839b03`, 2026-12-05): 163 NEW sites instead of 41,
and the labels differ from `allowed.txt` (`conversion to interface` where the
list says `cast to interface`), so the list matches neither compiler and
pass/fail from this check is not usable here. The two `dev/iwm` sites above are
reported at the same lines by both compilers, so they stand. Going forward this
work builds with V master; the kernel build with it is still to be done
(M2c's build will be the first).

## M2c: host commands, MAC address, calibration, REGULAR image (2026-12-05)

Done against the register model, then **confirmed on silicon** (third run, below). The
bootlog should read, in order (each line appears only if the step before it
worked, and the first step that fails prints `iwm: <INIT|REGULAR> startup FAILED:
<reason>` plus register and counter lines):

1. `iwm: INIT firmware alive: ...` (as before)
2. `iwm: INIT commands done: MAC xx:xx:xx:xx:xx:xx (NVM HW section N bytes)`
3. `iwm: command queue Q, scheduler base ..., radio enabled, calibration complete [N PHY DB notification(s)], ...`
4. `iwm: REGULAR firmware alive: ...`
5. `iwm: REGULAR firmware alive with its command queue ready (queue Q)`

What it does (`kernel/dev/iwm/cmd.v`): post-alive set-up of the transmit
scheduler (byte-count table address, command-queue enable, DMA channels); one
host command at a time through the command queue, matched to its answer by
queue, slot and code; a single receive path that tells answers from
unsolicited notifications by the queue byte's top bit and hands the receive
buffers back to the card after each batch; BT coexistence config; an NVM read of
the HW section's first 2 KiB, from which the MAC is taken (word 0x15, bytes
swapped per pair) and validated (not all zeros, not all ones, not multicast);
antenna and PHY configuration; wait for `INIT_COMPLETE` and a PHY DB
notification; then stop, boot the REGULAR image and repeat the post-alive step.

Deviations from OpenBSD's `if_iwm.c`, so a hardware result can be read against
them:
- `iwm_ict_reset` is not called (no interrupts are used).
- `iwm_sf_config` (smart FIFO) is not sent during INIT.
- NVM: only the HW section is read, one chunk; channel and regulatory sections
  are for scanning (M3).
- NVM and calibration happen in one INIT boot (as Linux does); OpenBSD boots INIT
  twice, once for each.
- Calibration is skipped, not failed, when the radio switch forbids transmitting
  (CSR_GP_CNTRL bit 27 clear); the MAC is still read and reported.
- The PHY DB notifications are counted, not stored. They must be stored before
  the REGULAR image can be configured for scanning (M3).

The model's assumptions (all three held on the Vaio's first run; see the third run, below):
- Receive availability is `(write pointer - buffers filled) mod 256`, read from
  how the reference driver writes the pointer. It is why the model drops a frame
  when the host stopped restocking.
- The card ignores a doorbell unless the ring base, the queue's active bit, the
  scheduler table address and the slot's byte count are all in place. The
  reference sets them up in that order; the model has no independent source for
  *which* of them silicon really requires.
- Answers to BT, antenna and PHY commands are modelled as empty frames; real
  ones may carry a status word the driver does not read.

Tests (`tests/iwm/cmd_test.v`: 22 new, 47 across the suite): set-up register by
register, the command sequence and payloads, MAC un-swapping, a blocked radio,
calibration that never completes, the dynamic-queue layout (queue 0), a model
control showing it refuses a command when the queue is not set up, attackers on
the answers (never, wrong slot, wrong queue, notification dressed as an answer,
duplicated, firmware failure flag, six malformed NVM answers, three bad MACs, a
too-short section), 700 commands across both ring wraps, a second boot, buffer
wiping and frame walking at buffer ends.

Mutation checks (each a real bug, each applied to a fresh copy, each must turn
the suite red on an assertion; all nine did): no byte-count entry before the
doorbell; no receive restock; no buffer wipe; no scheduler table address; the
origin bit ignored; MAC bytes not swapped; slot not matched; wrong queue
enabled; short NVM answer believed. An earlier version of this check reported
"red" for every mutant because V falls back to compiling test files one at a
time when a run fails, and one test file borrowed helpers from another;
those were compile errors, not test failures. The helpers now live in
`fixture.v`, and the script treats any compile error as an invalid mutant.

Also changed: `tests/iwm/run.v` copies every driver and test file by pattern
(it listed names by hand, and a new file was silently left out).
The allocation findings above are fixed: the parsed firmware is a module global
cleared with its image, and the file-name array is two literals.

## Third run on the Vaio (2026-12-05, `vinix-vaio-test3.iso`): M2c confirmed on silicon

Release base c34a6707 plus the M2c commit. Photo of the bootlog, first attempt:

```
iwm: INIT firmware alive: status cafe, 2 section(s), 3 chunk(s) [3 seen by status bits, 0 by readback], 262144 bytes; error table 0080b924, log table 00801f74, scheduler 0080d700, 0 other notification(s)
iwm: INIT commands done: MAC 0c:8b:fd:dd:58:56 (NVM HW section 896 bytes)
iwm: command queue 0, scheduler base 0080d700 (register says 0080d700), radio enabled, calibration complete [15 PHY DB notification(s)], 4 command(s) sent, 0 stray answer(s), 0 error notification(s), 0 other notification(s)
iwm: REGULAR firmware alive: status cafe, 2 section(s), 3 chunk(s) [3 seen by status bits, 0 by readback], 262144 bytes; error table 008093ec, log table 00802aa0, scheduler 0080b380, 0 other notification(s)
iwm: REGULAR firmware alive with its command queue ready (queue 0)
```

What this shows:
- All four host commands were answered (4 sent, 0 stray answers, 0 error
  notifications). The command queue is queue 0, so this firmware uses the
  dynamic-queue layout, as the model assumed. The scheduler base read back from
  the register equals the one written.
- Receive availability, the doorbell prerequisites and empty acknowledgements
  for the BT, antenna and PHY commands (the three model assumptions above) all
  held: the exchange worked end to end.
- The radio switch allows transmitting and calibration completed, with 15 PHY
  database notifications (counted, not yet stored: M3 must store them).
- The NVM hardware section is 896 bytes (the read asked for up to 2 KiB).
- The REGULAR image booted to ALIVE after the INIT image was stopped, with its
  own error/log tables and scheduler address, and its command queue came up.
- MAC `0c:8b:fd:dd:58:56` passed the plausibility checks. It has not yet been
  compared with a printed label; that is an open independent check.
- Still not exercised on silicon: the readback fallback for firmware chunks
  (all six chunks were confirmed by status bits), the failure paths, and
  anything after the REGULAR image is alive (scan is M3).

## M3: configure the REGULAR image and scan (2026-12-05)

Done against the card model only. **Nothing here has run on silicon yet**: the
fourth run (`vinix-vaio-test4.iso`) is the first. The bootlog now continues after
`REGULAR firmware alive with its command queue ready` with, in order:

1. `iwm: REGULAR configuration: N of 12 step(s) run, M refused or unanswered; auxiliary station status S (1 is success), K PHY DB command(s) unanswered`,
   then one `step N (name) was refused or got no answer` line per failed step.
2. `iwm: PHY database from INIT: ...` (how many sections of each kind were kept
   and replayed, and how many notifications could not be kept, by reason).
3. `iwm: NVM SW section: version, radio config, SKU (2.4 GHz on/off, 5 GHz on/off); N usable 2.4 GHz and M usable 5 GHz channel(s)`.
4. `iwm: scan completed|DID NOT COMPLETE: ...`, then `iwm: scan frames: ...`
   (every counter of where frames went), then up to 16 networks, strongest
   first: `#rank  SSID  ch N (band)  -X dBm  bssid  secure|open`.

SSIDs come off the air, so the log shows anything that is not printable ASCII as
`?`.

What it does:
- **INIT image** (extra): reads the NVM SW section (SKU at word 2; 39 channel
  flag words from byte 0x40) and stores every PHY DB notification (type,
  length, data; per-group for PAPD and TX power). Notifications that cannot be
  kept are counted by reason, never dropped silently.
- **REGULAR image**, in the order of OpenBSD's `iwm_init_hw`: TX antennas, PHY
  database (configuration, calibration, PAPD groups, TX-power groups), PHY
  configuration, BT coexistence, the DQA switch (wide 8-byte header, group 5),
  the auxiliary queue (`SCD_QUEUE_CFG`), the auxiliary station (`ADD_STA` v7,
  44 bytes), three PHY contexts, thermal back-off, device power mode.
  A step the firmware refuses is recorded in a bit mask and the next step
  still runs, so one run names every refused step. A step that gets no answer,
  or a card that flags an error, ends the sequence.
- **Large commands**: a command that does not fit its 512-byte slot (the PHY DB
  entries and the 1772-byte scan request) is built in one of four 4 KiB
  buffers and described by the same single buffer pointer, as the reference
  does. The descriptor's length field is 12 bits.
- **Scan**: one passive LMAC scan over every usable NVM channel (1-13, 36-165
  where the SKU enables 5 GHz), nothing transmitted. Completion is the
  iteration-complete or the offload-complete notification; the deadline is 15 s
  and a timeout sends a scan abort. Received frames come as a PHY-info
  notification then an MPDU notification; both are dispatched by code, not by
  the origin bit on the queue byte, because that marking is not known to hold
  for them.

Left out on purpose: station TX queues and beacon filter (association, M4),
MCC (this firmware has no LAR), UMAC scan config (no UMAC scan), LTR, and the
non-DQA queue layout (refused with a named failure; the hardware's firmware
uses DQA).

Everything received is radio input anyone nearby can send. The parser checks
every element against what is left of the frame, caps SSIDs at 32 bytes, takes
the channel from the beacon's own DS element (falling back to where it was
heard), normalises hidden SSIDs to empty without letting a later hidden beacon
erase a name learnt from a probe response, spends each PHY-info record on
exactly one frame, rejects multicast and zero addresses, and keeps a fixed
32-entry table (overflow is counted). Nothing allocates.

Model assumptions that silicon has not confirmed (a hardware result that
disagrees with one of these is information, not necessarily a driver bug):
- The order the model enforces (DQA switch, then auxiliary queue, then station,
  then scan) is the reference driver's order; whether the firmware really
  refuses a different order is unknown.
- Answers to the new commands are modelled as empty acknowledgements, except
  `ADD_STA` (a status word, success = 1) and the scan request (a status word).
- Scan frames are dispatched by code; if the firmware marks them as unsolicited
  they are handled the same way, and a test covers both.
- PHY DB commands are sent without insisting on an answer in time (as the
  reference sends them without waiting); the count of unanswered ones is in the log.
- The 15-second deadline against a passive scan of about 39 channels (about
  4-5 s expected) is a guess about dwell behaviour.
- The scan request layout (1772 bytes for this firmware: 764 fixed, 40 channel entries of 12, 528 of probe request; `SCAN_REQUEST_CMD` with the version-7
  fixed part) comes from the reference driver and this firmware's capability
  flags; a wrong layout would show as a refused scan request, with the status
  word in the log.

Tests: `tests/iwm/m3_test.v` (36 tests; 83 across the suite): the configure order and every body,
PHY DB replay order regardless of arrival order, notifications that cannot be
kept, a large command byte for byte (the model faults a buffer outside the DMA
pool or a length that disagrees with the wide header), refused steps and the
dependants they take down, a card that stops answering, the channel list and the
SKU gate, the request layout field by field, a scan finding networks on both
bands with a control for a channel that is not listed, a scan that never ends,
and attackers on the receive path (overrunning elements, 33-byte SSIDs, hidden
networks, truncated and over-claiming frames, CRC and overrun flags, multicast
and zero addresses, wrong frame types, an MPDU with no PHY info, a DS channel
that disagrees with where it was heard, duplicates, a full table, 900 frames
through a 256-buffer ring).

`tests/iwm/mutants.v` runs 26 injected bugs against the suite (see the
header of that file for what counts as killed). Run it with
`v run tests/iwm/mutants.v`.

A review before the fourth run found a real defect in the first M3 draft: the
scan request's channel entries were 16 bytes (the model, the test and the driver
all derived the layout from the same constant, so all three agreed with the
mistake). The reference headers (OpenBSD `if_iwmreg.h`, Linux `fw/api/scan.h`)
give 12 bytes (`flags u32, channel_num u16, iter_count u16, iter_interval u32`),
a 764-byte fixed part and a 528-byte probe request, with the probe request after
one channel entry per slot the firmware's `N_SCAN_CHANNELS` names (40 for the
real 7260 image, 52 at most). Fixed: the request is sized from the firmware's
slot count (refused by name for 0 or more than 52), the card model now checks
the length and the template's position against literals copied from the
headers instead of the driver's constants, and a mutant that restores the
16-byte entry is killed. Also fixed in the same pass: the scan deadline is read
from the clock (counting 15000 one-millisecond sleeps would stretch to minutes
if a sleep rounds up to a scheduler tick), and an MPDU's PHY info is spent on
that frame alone. What this does not prove: that the firmware accepts the
request. Only the fourth run can say, and the scan request's status word is in
the log (`request answer`).

## Fourth run on the Vaio (2026-12-05, `vinix-vaio-test4.iso`): the REGULAR image crashed during PHY database replay

What the bootlog showed (photo, SVF15N190X, Intel 7260):
- INIT image, MAC, calibration (15 PHY DB notifications) and the REGULAR image
  alive with its command queue: all as in run 3.
- `REGULAR configuration: 2 of 12 step(s) run, 1 refused or unanswered`, first
  problem `step 2 (PHY database): card flagged a hardware or firmware error`.
  `CSR_INT=82000001`: bit 25 is the firmware's software-error bit. 4 commands
  were sent (TX antennas, then three PHY DB commands), one PHY DB command got no
  answer in 100 ms. The scan never ran.
- `PHY database from INIT: 1 configuration, 0 calibration, 0 PAPD group(s), 9
  TX-power group(s); 5 notification(s) not kept (type 0, group 0, length 5)`:
  all five rejections were for length. 1 + 9 + 5 = the 15 notifications the INIT
  image sent, so the five dropped were the non-channel calibration and the PAPD
  groups, i.e. the large ones.
- NVM SW section: version 0a2a, radio config 33d0, **SKU 0005** (2.4 GHz on,
  5 GHz off), 13 usable 2.4 GHz and 0 usable 5 GHz channels.

Cause (the part that is established): the driver held at most 1024 bytes per
PHY DB section. That number was a guess of mine; the card model's sections were
4 to 24 bytes, so every test passed with it. The real sections are larger than
1024 bytes, so five were dropped and the REGULAR image was then sent a
zero-length non-channel calibration. Whether that zero-length section (or the
missing PAPD groups) is what made the firmware raise its error is the most
likely reading, not a proven one; the firmware's own error table was not read,
so its error id is unknown.

Changes for the next run:
- `phy_db_entry_bytes` is 4084: the most a section can be, given a 4 KiB
  receive buffer (8 bytes of frame header, 4 of section header) and the
  4095-byte transmit buffer limit. The `PhyDb` (20 entries) is now about 82 KB
  inside the global `Nic`.
- A calibration or configuration missing at replay time is not sent as an empty
  section; it is counted (`skipped_empty`) and the log says how many.
- New log line `PHY database sizes`: the largest section the firmware claimed,
  the last notification that could not be kept (type, claimed size, bytes in
  the notification), and the number of sections missing at replay.
- New log line `NVM channel flags mark N 5 GHz channel(s) valid, whatever the
  SKU says`, to separate "the card is 2.4 GHz only" from "the SKU word is read
  wrongly". The scan still honours the SKU, as the reference drivers do.
- On a firmware error the driver reads the firmware's error table (address from
  the alive notification, 24 words: valid, error id, diagnostics, last host
  command header) and prints it. If the table cannot be read it says so; it
  does not print zeros.

Tests: the card model's default PHY database now has a 2600-byte calibration
and PAPD sections of 1200-2400 bytes, on both sides of the old limit; three new
tests (largest section kept and replayed byte for byte; an absent calibration is
not replayed empty; the error table reaches the failure state, and is reported
as not read when its address was never learned). Three new mutants, each
killed: restoring the 1024-byte entry (the model then keeps 10 sections and
drops 5, the same picture as the hardware log), replaying an empty section, and
never reading the error table.

Lesson: a limit chosen without a measurement needs a model whose data
straddles it. The mutation runner proved the tests could see the *defences*;
it could not see a guess the model and the driver shared. The hardware run
supplied the missing measurement.

The "Nothing here has run on silicon" claims in the M3 section above are
superseded: the REGULAR image's first two configuration steps ran in run 4.
Steps 3-12 and the scan are still unconfirmed.

## Fifth run on the Vaio (2026-12-06, `vinix-vaio-test5.iso`): configuration and passive scan confirmed on silicon

Bootlog (photo): REGULAR configuration **12 of 12 steps run, 0 refused**,
auxiliary station status 1, 0 PHY DB commands unanswered. PHY database from
INIT: 1 configuration, 1 calibration, 4 PAPD groups, 9 TX-power groups, 0 not
kept; the largest section is **2944 bytes** (the 1024-byte guess of run 4 was
wrong by almost 3x). NVM: version 0a2a, radio config 33d0, SKU 0005, **0 5 GHz
channels marked valid in the NVM flags either**, 13 usable 2.4 GHz channels: the
SKU and the flags agree, so this card is a 2.4 GHz-only 7260 variant, not a
misread SKU. Scan: 13 channels asked for, firmware says 13 scanned (status 1,
last channel 13), request answer 0, **1701 ms**, not aborted; 6 PHY-info and 6
MPDU notifications, 0 without PHY info, 0 short, 0 flagged bad, 0 wrong type, 0
malformed; 6 kept, 5 networks, completion: iteration 1, offload 1. Networks
(all reported on channel 1): two hidden (-49 and -50 dBm), `Torial` twice
(-52 and -63 dBm, two different BSSIDs, both user's own), and a
`DIRECT-...-TS8200series` printer (-70 dBm).

Confirmed on silicon, therefore: the order DQA switch, auxiliary queue, auxiliary
station, scan; empty acknowledgements for the new commands; the scan request
layout (1772 bytes, status word 0); both completion notifications arriving; the
PHY DB replay of 15 sections up to 2944 bytes; the 15 s deadline (the scan took
1.7 s). Still not confirmed: the readback fallback and the failure paths other
than a firmware error.

Open observation (not yet explained): all six frames were heard on channel 1,
none on 6 or 11. That is plausible if the neighbourhood really is on channel 1
(both `Torial` access points are the user's own) but unusual; the log does not
say which channel each PHY-info record named, so "firmware only listened on
channel 1" and "nothing else is on the air" cannot be told apart from this run.
A per-channel frame count (from the PHY info) is the cheapest discriminator, and
a comparison with a phone's channel list is the independent one.

`/dev/wlan0` is not wired yet; the Settings label is still hardcoded.

Update (same day): the open observation is largely resolved. A Windows scan from
another machine saw the same access point's 5 GHz radio (`94:2a:6f:14:76:55`,
channel 40, matching the user's phone), and the user reports every device on
their router's 2.4 GHz radio is on channel 1, which is where the Vaio heard
`Torial` (`94:2a:6f:14:76:54`, 2.4 GHz twin of that radio). So the 2.4 GHz scan
agrees with an independent source for the user's own network. Not established:
that no other access point exists on channels 2-13 (nothing else was reported
by either scanner, which fits a quiet neighbourhood). A per-channel frame
count is still the cheap way to make "the firmware listened on all 13" visible
in the log; it is not needed to call the scan working.

## `/dev/wlan0` for the Intel 7260 (2026-12-06): list networks in Settings, 2.4 GHz only

Scope agreed with the owner: only what has been confirmed on silicon, which is a
2.4 GHz passive scan. Not in this step: joining a network (the join ioctl answers
`-95`, not supported, and the desktop shows no join button for this adapter),
5 GHz (the card cannot), the IP interface.

What it does:
- The driver registers `/dev/wlan0` at probe, before the card is started, so a
  card that fails to start (or has no microcode) still answers with its state.
- The card is **left running** after the boot-time scan (INIT image, REGULAR
  image, configuration, scan: the sequence confirmed in run 5), instead of being
  put to sleep. The firmware image stays loaded for as long as the card runs.
- Ioctls of the shared ABI: `0x5700` status (state, error, chip `0x7260` at
  offset 8, MAC, radio, scanning flag, network count, scan error), `0x5706`
  start a scan, `0x5707` list networks (strongest first), `0x5705`/`0x5702`/
  `0x5704` radio on, start and off (off stops the firmware; on repeats the cold
  start), `0x5703` join (refused by name).
- The scan is **asynchronous**: the ioctl only sends the request; the
  scheduler's device poll (`iwm.poll()` in `poll_network`) reads the receive
  ring and ends the scan. Settings calls the scan from its UI thread, so a
  blocking scan would freeze it. `poll()` sends no command and never sleeps or
  wakes a thread; a scan that passed its 15 s deadline is flagged there and
  aborted by the next ioctl (`settle_scan`). Scan frames that arrive while no
  scan runs are counted (`scan_idle_frames`) and kept out of the table and out of
  the next scan's completion flags.
- Locking: the ioctls serialise on a sleeping mutex and mark the card claimed
  (a flag under a spinlock) for their whole duration; the poll takes the
  spinlock only to read the ring and skips the card while it is claimed. The
  spinlock is never held across a sleep.
- Packing is written to the desktop's own validator
  (`desktop/wifi_client.v`): it discards a whole answer for one bad field, so an
  entry with channel 0 or above 233 is left out, a signal above 0 or below -127
  dBm is clamped, an SSID length is capped at 32, and the header count is the
  number of entries written.
- Desktop: the adapter is named from chip `0x7260` ("Intel Wireless-N 7260
  (2.4 GHz)"), `can_join()` is false for it, no password prompt appears.

Tests: `tests/iwm/wlan_test.v` (packing against an oracle that is a literal copy
of the desktop validator, with the attacker entries planted in the table, states,
a full table, a scan in progress) and the start/poll/settle tests in
`m3_test.v` (a poll that sends nothing and does not sleep, a card error found by
the poll and failed by settling, stragglers between scans, a second scan after a
timed-out one, no scan started over a running one); 18 new mutants in
`mutants.v`; a desktop test for the adapter. The device node, the poll hook and
the locking are glue and have **only been compiled and booted in QEMU, which has
no 7260**: they are first exercised on the Vaio.

Not confirmed on silicon (what the next hardware run should show): a second
scan on the running REGULAR image; the firmware staying healthy while idle for
minutes (the poll drains the ring); the radio-off and radio-on cycle; how long a
cold start takes (the log now says `card up in N ms`); and the Settings pane
itself (the test ISO is built on a release whose Settings does not know the
adapter, so it will show the old adapter name until the desktop is rebuilt).

## Sixth run on the Vaio (2026-12-06, `vinix-vaio-test6.iso`): the card stays up after bring-up (partial result)

What the photographed `/proc/bootlog | grep -i iwm` shows (the only evidence
received so far; no photo of Settings, of a second scan or of an idle period):
- Same sequence as run 5, to the end: INIT image, MAC `0c:8b:fd:dd:58:56`,
  REGULAR image, 12 of 12 configuration steps, 15 PHY database notifications
  replayed, scan of 13 channels (firmware says 13 scanned, status 1, 1698 ms,
  aborted 0), 5 frames kept, 5 networks.
- The new line is there: `card up in 2715 ms (INIT and REGULAR images,
  configuration and one scan)`. A cold start therefore takes about 2.7 s on this
  machine (the scan itself is 1.7 s of that).
- Networks listed, all on channel 1: a hidden one at -49 dBm, `Torial` at -60,
  `DIRECT-Na99-TS8200series` at -63, `hug2g292958` at -83, a hidden one at -84;
  all secure. Consistent with the earlier observation that the owner's
  2.4 GHz devices are on channel 1. Only channel 1 was heard in two runs; a
  per-channel frame count in the scan log would settle whether other channels
  hear nothing or the card does not receive on them.

What this confirms: the `/dev/wlan0` change did not break bring-up on silicon,
and the log line works. What it does **not** confirm (still open): the device
node and ioctls, Settings listing the networks, a second scan on the running
firmware, health after an idle period with the poll draining the ring, and the
radio off/on cycle. The ISO's Settings is the old release one.

### Sixth run, Settings: "Permission denied", no networks (cause: `/dev/wlan0` was root's)

The owner's photo of Settings > Wi-Fi on test6: subtitle "Broadcom BCM4378
wireless" (the old Settings' default adapter name; it does not know chip 0x7260),
a red "Permission denied. Wi-Fi controls require write access.", and "Network
scanning is unavailable until the Wi-Fi device is present." The last line is what
Settings shows when it could not read the device at all; Settings falls back from
read-write to read-only only on a permission error, so both opens failed.

Cause: the node is created `0o600` root, and the release kernel's
`seat_device_name` (kernel/fs/devtmpfs.v) did not list `wlan0`, so a signed-in
desktop session was refused. The main branch already lists it (commit 7427c449a,
written for the M1 and "not tried on the hardware yet"); the release base used for
the test ISOs predates it. test6 therefore never reached the ioctls: **the
`/dev/wlan0` ioctls, the poll hook and the locking are still unexercised.**
test7 carries only that one-line change (`174f2e038` on `vaio-net-rel`).

Lesson: the host-side tests and QEMU cannot see a permission problem on a device
node, because QEMU has no 7260 and the tests call the packers directly. A check
that the node is openable by the desktop user is now on the test sheet.

Confirmed by the owner on the test6 stick: `/dev/wlan0` exists, its mode is
`crw-------`, and the session's `id` is 1000. That is the cause as stated above.
test7 (`vinix-vaio-test7.iso`, sha256 `d731c182204e363cdcab2f25d53ea8ff4afd04d850845bbb524ec2a69c46a845`)
carries the fix; its kernel is byte-identical to the release-tree build and a QEMU
boot reaches the desktop with no panic (QEMU has no 7260, so this says nothing
about the ioctls).

### Correction after the seventh run: the seat list was not the cause

test7 (seat list fixed) still showed "Permission denied", and the owner's photo of
`ls -l /dev/wlan0` still read `crw------- 1 root root` with `id` = `uid=1000(sean)`.
The sections above named the missing `wlan0` entry in `seat_device_name` as the
cause; that was wrong, or at best insufficient. The seat flag only decides **which
login session** may open a device (`kernel/fs/vfs.v`, `fd_create_from_node`,
`proc.seat_may_open`); the node's mode bits are checked first. The node was created
`0o600` root, which refuses uid 1000 whatever the seat says. The other seat devices
(`fbdev`, `pointer`, `mouse`) and the Apple Wi-Fi node are `0o666`.

Fix: the node is `0o666` (`caed2f334`; `a733278f9` on `vaio-net-rel`), test8. The
ath10k node is also `0o600` and has the same problem for a signed-in user; not
changed here because it is not under test.

How the first diagnosis went wrong: I read that a commit existed which made the
node "a device of the seat", saw the release base lacked it, and stopped there. The
reasoning fitted the symptom, and I presented it as the cause before testing it.
The `ls -l` photo is what refuted it. Host tests and QEMU cannot see this class of
failure (no 7260 in QEMU, and the tests call the packers directly), so the
hardware run is the only check; the test sheet asks for `ls -l /dev/wlan0` first
for that reason.

Boot log of test7 (same bring-up as before, `card up in 2680 ms`, 4 networks all on
channel 1, `Torial` at -38 dBm): bring-up is stable across boots. The scan, rescan,
idle and radio parts were not run because Settings could not open the device.

### test8 and test9 (2026-12-06)

- test8 (`vinix-vaio-test8.iso`, sha256 `c4b66e6ae9d826ee6a027ae894db8b38bdfee3366484f4c4582f5d09d3fd2ea8`):
  test6 plus the `0o666` node mode (and the seat-list entry). Kernel byte-identical to
  the build; QEMU boot reaches the desktop. Not yet run on the Vaio.
- test9 (`vinix-vaio-test9.iso`, sha256 `8669d458f81a4817a9846c666918bb6ae485fc977204f41d1bd0dd0d2125b314`):
  test8 plus the per-channel scan line (`4547804e0`):
  `iwm: scan by channel (channel:heard/beacons) 1:a/b ... 14:c/d; other numbers x/y; N beacon(s) named a channel other than the one they were heard on`.
  "Heard" is the PHY info's receive channel, counted for every frame that has PHY info
  (including ones dropped later); "beacons" is the channel the beacon itself names.
  Reading it: all frames heard on channel 1 only means the other channels hear nothing;
  frames heard on several channels but beacons only on 1 means the table is filing
  them wrongly; a non-zero last count means receive and named channels disagree.
  Verified: 5 tests, 4 mutants (all killed), kernel compiled, string present in the
  built kernel, QEMU boot reaches the desktop. The log line is glue and was compiled
  but not run before hardware.

### Ninth run (test9, 2026-12-06): Settings lists and rescans networks on silicon

Result of the hardware run (photos from the owner). Confirmed:

- `ls -l /dev/wlan0` = `crw-rw-rw- 1 root root`, `id` = `uid=1000(sean)`. The `0o666`
  node mode was the cause of "Permission denied" (see the correction above).
- Settings > Wi-Fi lists 5 networks (`Torial` -32 dBm, `Torial` -46 dBm,
  `DIRECT-Na99-TS8200series` -49 dBm, two `<Hidden network>` at -53 and -75 dBm), all
  "Secured", all `ch 1`. The tray popover reads "Wi-Fi: on, 5 networks nearby". The ioctls
  0x5700 (status) and 0x5707 (networks) therefore work on the card, and the desktop
  validator accepted the 1552-byte list.
- Pressing Scan shows "Scanning" / "Searching for wireless networks...", then a new list
  with different RSSI values (`Torial` -35, `<Hidden>` -35, `Torial` -52, `DIRECT` -66,
  `<Hidden>` -76): a second scan on the already-running firmware works through
  0x5706, and the screen did not freeze.
- Boot-time scan: 13 channels, 1698 ms, aborted 0, 6 PHY info, 6 frames, 6 kept, 5 networks,
  `card up in 2786 ms` (the same ~2.7 s as runs 6 and 7).

The per-channel line, verbatim:
`1:5/6 2:1/0 3:0/0 ... 14:0/0; other numbers 0/0; 1 beacon(s) named a channel other than the one they were heard on`.

What it says: 5 frames were received on channel 1 and 1 on channel 2; all 6 beacons name
channel 1. So the table is not misfiling frames from other channels: the single frame
received on channel 2 is a channel-1 beacon (adjacent-channel leakage from the strongest
access point, which is at -32 dBm), correctly filed under the channel it names.
Channels 3..14 received nothing at all. Two explanations remain and this run cannot
separate them: (a) nothing else transmits on 2.4 GHz at the owner's location, or (b) the
card does not receive on channels other than 1 and 2. A control is needed: a phone hotspot
fixed to channel 6 or 11 (or the owner's Windows Wi-Fi list on the same machine, which
shows which channels are occupied). If the hotspot is not heard, the receive path or the
channel tuning is the next suspect.

Not covered by the photos (not claimed): the idle ~3 minute rescan, the radio off/on
cycle. Settings scans do not write to the boot log: `report_scan` runs only during
bring-up (`platform_amd64.v`), so the only per-scan evidence from Settings is the list on
screen.

Still not done before a PR: V-master full kernel build of the rebased branch, aarch64
build, `tests/kernel-allocs`; the ISOs carry the old Settings, so the adapter reads
"Broadcom BCM4378 wireless" until a desktop rebuild.

Control for the empty channels (owner, same session): a phone hotspot with "Maximize
Compatibility" on was listed on channel 1; with it off and after a rescan it was listed on
channel 6. So the card hears an access point on channel 6, which makes "the card cannot
receive beyond channel 1" much less likely, and the empty channels 3..14 in the boot scan
are most simply an empty neighbourhood. What this does not prove: the channel shown is the
one the beacon declares (its DS element), and a strong beacon can also be heard on a
neighbouring tuned channel, so it does not show that the card was tuned to channel 6 when
it heard it. The per-channel line for a Settings scan is not logged (only the bring-up scan
reports), so the heard-on counts for that scan were not captured.

### Allocation check, 2026-12-06 (branch `vaio-net`, 26 commits on origin/master a8fdc9f83)

`tests/kernel-allocs/run.sh` with V 0.5.2 `b563203` (and, for comparison, V 0.5.3
`704ce5b`: same result) reports one heap allocation in the driver:
`platform_amd64.v` `card_box = &resource.Resource(unsafe { &card_node })`, a cast to an
interface. It is made once, under the `card_box == nil` guard, then reused for every
reopen of the node and freed with it never (the node lives for the boot), which is the
"one `box` made once" pattern from AGENTS.md. It is listed in `allowed.txt` with that
reason. The two sites found on 2026-12-05 (`firmware_names`, `fw`) are gone.

The script as a whole exits 1: 162 `NEW` lines, 161 of them in files this branch does not
touch (`apple/`, `aarch64/`, `userland/`, ...), because `allowed.txt` on origin/master
does not list them. That baseline was red before this branch; it was not re-run on a
clean origin/master checkout, so "pre-existing" rests on the file list, not on a
baseline run. A dry run of the harness also needs the kernel dependencies
(`kernel/get-deps`); a checkout without them fails with "Please run the ./get-deps
script first", which is not a result.

Radio toggle (owner, same session): Settings "Turn off" then "Turn on" works, and after it
the list's signal strengths are refreshed. That confirms ioctl 0x5705 (radio) and the
restart behind it on silicon. Not covered: the exact elapsed time of the restart, and
whether the list is empty while the radio is off (not photographed).

## M4: join an open network (plan, 2026-12-06; branch `vaio-join`, from `vaio-net`)

Goal: from Settings, join an open (no password) 2.4 GHz network, obtain an address by
DHCP and carry traffic. Not in scope: WPA2 (M5), 5 GHz, power save, aggregation, roaming,
a second interface. Reference: OpenBSD `if_iwm.c` (`iwm_auth`, `iwm_run`, `iwm_tx`, `iwm_rx_rx_mpdu`,
`iwm_protect_session`, `iwm_mvm_add_sta`, `iwm_phy_ctxt_*`, `iwm_mac_ctxt_*`, `iwm_binding_update`),
kept locally in `C:\Projects\vaio-fw-download\ref\`.

### What has to exist, in order (the firmware offloads mechanics; the host runs 802.11)

1. Supported rates kept from beacons (done, `c23a44162`): an association request has to list them.
2. Contexts before any transmit, each answered and logged by step: PHY context modify to the
   AP's channel, MAC context add (station), binding, `ADD_STA` for the AP, and a session-protection
   time event so the firmware stays on the channel through authentication and association.
3. A TX queue (DQA, `SCD_QUEUE_CFG`, as the auxiliary queue already is): a TFD ring, the scheduler
   byte-count update (generalise `update_sched`), and reclaim on the TX response notification.
4. The TX response status is logged for every authentication and association frame: it says whether the
   access point ACKed, which separates "never sent" from "sent, nobody answered".
5. Authentication then association, built on the host (frame builder copied from ath10k's
   `management_frame`, not shared, so the working driver is not touched). Parse status and AID,
   update the MAC context to associated. Stay in CAM (no power save).
6. Data path: received data frames (scan drops them today as `dropped_type`) are converted from
   802.11 + LLC/SNAP to Ethernet and handed to `inet.receive_owned`; Ethernet frames from the stack
   become 802.11 ToDS frames on the data queue.
7. Failure and reset: any failed step restarts the radio by the path that already works on silicon,
   instead of undoing contexts one by one, so a failed attempt leaves no stale MAC, binding or station.
8. Scan while connected: refused with a named error (or the cached list), never a link drop.

### Seams that must agree (nothing enforces these with a type; each gets a check)

| Pair | Where | Check |
|---|---|---|
| IP-stack driver id | `kernel/netcore/core.v` and `kernel/socket/inet/inet.v` both define the ids | add `driver_iwm` to both; a test or assert that they are equal |
| send hook | `driver_send()` match arm, `C.vinix_iwm_send`, and the carrier-wait list in `vinix_net_attach` | build both architectures; aarch64 needs the same stub ath10k has |
| desktop state contract | `desktop/wifi_client.v` state and error codes during join | copy its validator into the driver test, as was done for the network list |
| join ioctl | driver returns -95 for every join today; Settings never offers Join for `.iwm7260` | open networks only: driver accepts them, Settings offers Join for them, secured stay unsupported |
| rel base vs branch | the ISOs are built from the release base plus cherry-picks | check each netcore/desktop edit applies there, and positive-control the binary |

Interface policy (M6) is not expected to block: `vinix_net_attach` detaches whatever is attached.
To confirm in code: which of `attach` and `attach_if_idle` the Ethernet driver uses.

### Isolation tactics

- New code in new files (`join.v`, `tx.v`) inside `kernel/dev/iwm`; the scan and configuration paths are
  not edited except to route data frames and keep rates.
- Join starts only from the ioctl, never at boot, so a join that crashes cannot take bring-up or the
  scan log with it.
- Failure recovery is the proven radio restart.
- netcore changes are limited to one registration per seam above.

### Hardware runs

One run should show how far the chain got: a numbered step report like the 12-step configuration
line, naming the first failed step, the TX ACK status of each management frame and any firmware error.
Each run carries a one-photo check for the claim it makes (tray "Wi-Fi: connected", an IPv4 address, a
ping to the gateway), because the permission mistake showed that a plausible cause is not a result.
The Settings label fix ships in the same ISO and needs the real desktop rebuilt, with a positive
control (the string `Intel Wireless-N 7260` present in the Settings binary inside the image).

### Risks and alternatives set aside

- The data transmit path has never run on this card (only the command queue has). The largest unknown is
  the TX descriptor and queue setup, so the model gets a TX-queue fake before hardware, and the first
  hardware run is expected to teach something, not to finish.
- A test needs an access point with no security. Every network seen so far is secured. Options: an
  open guest SSID on the owner's router for the test, an Android hotspot with security "None", or a
  spare router. Without one, nothing past authentication can be confirmed on hardware.
- Set aside: WPA2 first (needs the same data path plus the supplicant, so open comes first); sharing
  ath10k's `station.v` (would couple two drivers; copied instead); letting the firmware's UMAC drive the
  association (the 7260 image has no UMAC).

### M4 command layouts read from the reference (2026-12-06; implemented in `join.v` the same day, see "Join contexts" below; not yet run on silicon)

From OpenBSD `if_iwmreg.h` / `if_iwm.c` (all little-endian, packed). Lengths are the reference's
`sizeof`, computed here from the field lists; they are checked against the model before use.

| Command | Code | Layout | Bytes |
|---|---|---|---|
| `MAC_CONTEXT_CMD` | 0x28 | id_and_color, action, mac_type(5 = BSS station), tsf_id(0), node_addr[6]+2, bssid[6]+2, cck_rates, ofdm_rates, protection_flags, cck_short_preamble, short_slot, filter_flags, qos_flags, ac[5]{cw_min u16, cw_max u16, aifsn u8, fifos u8, txop u16}, then the station block {is_assoc, dtim_time, dtim_tsf u64, bi, bi_reciprocal, dtim_interval, dtim_reciprocal, listen_interval, assoc_id, assoc_beacon_arrive_time} in a 48-byte union | 148 |
| `BINDING_CONTEXT_CMD` | 0x2b | id_and_color, action, macs[3], phy (v1, no lmac_id: this image reports binding v1 and lacks the BINDING_CDB capability) | 24 |
| `TIME_EVENT_CMD` | 0x29 | id_and_color, action, id(0 = BSS station aggressive assoc), apply_time, max_delay, depends_on, interval, duration, repeat u8, max_frags u8, policy u16; answer {status, id, unique_id, id_and_color} | 36 |
| `PHY_CONTEXT_CMD` | 0x08 | as the three contexts already sent (action 2 = modify to change the channel) | existing |
| `ADD_STA` | 0x18 | v7 as for the auxiliary station, with the station's id, MAC, tid_disable_tx and the BSS client queue in tfd_queue_msk | 44 |

Sequence in `iwm_auth`: PHY context update to the AP's channel; MAC context ADD (filter flags: accept
group frames, plus beacons while not associated); binding ADD; ADD_STA; time event "protect session"
with duration = 2 beacon intervals and max_delay = interval / 2, policy = host event start | host event
end | start immediately. `iwm_run` (after association): ADD_STA update, MAC context MODIFY with
`is_assoc` and the AID, smart-FIFO config, multicast allowance, then power and rate setup.

Uncertainties that hardware or the firmware's own TLV flags must settle, not guesses to ship:
- Which versions the 7260-17 image uses (time event v1 or v2, binding v1 or v2): the TLV flags/API
  words say; the parser has to expose them and the driver has to refuse an unknown combination by name.
- The time-event answer: the header comment says bit 0 of `status` is success, while the reference code
  treats `status == 0` as success. Log the raw word and accept neither silently until a run shows it.
- Quotas (`TIME_QUOTA_CMD`) are set by the reference after association; whether a lone station needs them
  on this firmware is unknown.

### What the real 7260 image says about itself (read from `iwlwifi-7260-17.ucode` with the parser, 2026-12-06)

Printed by `test_real_7260_image` when `VINIX_IWM_UCODE` is set (V hides the output of a passing test;
run the test file with `-stats` to see it).

- Flags word `0x59fb4b7f`: PAN, NEWSCAN, MFP, P2P, **DW_BC_TABLE** (bit 4), UAPSD (24) and others;
  not BCAST_FILTERING (29), not NO_BASIC_SSID (12).
- API bitmap bytes `fb fc 9a 0d`: WIDE_CMD_HDR (14), NEW_VERSION (20), EXT_SCAN_PRIORITY (24),
  TX_POWER_CHAIN (27) set; WIFI_MCC_UPDATE (9) and STA_TYPE (30) clear (consistent with "no LAR").
- Capability bitmap bytes `10 10 05 01`: DQA_SUPPORT (12) and HOTSPOT_SUPPORT (18) set;
  BINDING_CDB_SUPPORT (39), DYNAMIC_QUOTA (44), UMAC_SCAN (2), LAR (1) clear.
- Command versions (group 0, command code in hex = version), 26 entries, the ones M4 uses:
  `0x08` PHY_CONTEXT v1, `0x18` ADD_STA v7, `0x28` MAC_CONTEXT v1, `0x29` TIME_EVENT v1,
  `0x2b` BINDING v1, `0x4e` LQ v1, `0x19` v2. TX_CMD (0x1c) has no entry.
  ADD_STA v7 matches what the auxiliary station already sends successfully, so the numbers in this
  list are the same numbers as the reference's `..._API_S_VER_n` comments.

Open: TIME_EVENT is listed as v1 here, while the reference's command struct is commented
`MAC_TIME_EVENT_CMD_API_S_VER_2` (and OpenBSD uses it with this very firmware). Either the list's numbering
differs for this command or the v1 layout is expected. The first hardware run sends the reference's layout and
logs the raw answer; a refusal there is information about this, not a driver bug to hide.
`DW_BC_TABLE` also means the scheduler's byte-count table may use a different entry format than the
command queue's; the TX queue work must read how `update_sched` writes it before reusing it.

### M4 TX queue design (2026-12-06; implemented the same day, see "Transmit path: implemented against the model" below)

What exists: the command queue (id 0) has a 256-entry TFD ring, a 512-byte slot per entry, the scheduler's byte-count
table (`update_sched`, which already honours `DW_BC_TABLE`) and a doorbell write (`hbus_targ_wrptr`). The auxiliary
queue (id 1) already has its own ring and its base address (`fh_mem_cbbc_queue`) programmed before the firmware starts
(`boot.v:96-97`), then enabled with `SCD_QUEUE_CFG`. It has never carried a frame.

Plan, following that pattern:
- **Corrected after reading `iwm_tx` and `iwm_enable_ac_txq` (same day): the first draft of this item was wrong.**
  The reference (OpenBSD, which works with this firmware family) uses one queue per access category in DQA mode,
  queues 5 to 8 (`DQA_MIN_MGMT_QUEUE + ac`); management frames use the best-effort queue (5). It sends no `SCD_QUEUE_CFG`
  for them. It allocates every ring and writes each ring's base (`FH_MEM_CBBC_QUEUE`) before the firmware starts
  (`iwm_nic_tx_init`), sets `SCD_GP_CTRL` auto-active + enable-31-queues (already set here), and names the queues in the
  station entry's `tfd_queue_msk` (bits 5 to 8); the firmware and the scheduler's auto-active mode do the rest.
  Whether that is enough on this card is unproven, so the first run logs the scheduler status of queue 5 before and after the first
  transmit.
- Rings 5 to 8 (the four, as the reference names all four in the mask; only 5 carries frames at first) allocated from the pool
  with their bases programmed in `boot.v` next to the auxiliary queue's.
- Frame layout, as the reference builds it: command header (code `TX_CMD`, queue, index), the TX command (len, tx_flags, rate,
  sta_id, life time, scratch pointer...), the 802.11 header copied into the command (padded to 4 bytes with the pad flag set), then
  the payload. The descriptor has two buffer pointers for the command part (the first is 16 bytes: `TB0_SIZE`) and one more for
  the payload. The scheduler byte-count entry is `sta_id << 12 | length` (length + CRC + delimiter, in dwords when the
  firmware has `DW_BC_TABLE`, which this image has); the command queue's constant entry has no station.
- Management frames use the lowest basic rate and no retry beyond the default; data uses the firmware's own rate table
  after the link-quality command (`LQ_CMD`, v1 here), so a station that never sends `LQ_CMD` transmits data at whatever the
  firmware defaults to. Open question for the first data run.
- Frame slots: one TX command header + 802.11 frame per in-flight frame. The hardware ring is 256 entries and wraps at 256,
  but at most 32 frames are in flight (slot = index mod 32), so the pool grows by about 70 KB, not 512 KB.
  `pool_bytes_needed` is 2 MiB and the receive buffers use most of it: it is raised, and the carve order is
  checked by a test that fails when the pool runs out rather than by a `.out_of_memory` on the Vaio.
- A TX queue has to be written to the model before it is written to the driver, and the model has to refuse what the
  card would refuse (a frame for a station that does not exist, a queue the scheduler was never told about, a doorbell
  past the ring), so a passing test says something.
- Reclaim: the TX response notification carries the frame's status (success, retries, the failure reason). It frees the slot and
  is logged for every management frame.

Risk to the proven bring-up: allocating the ring and writing its base is the only part that runs before a join. It is
a small, boot-time change, and the bring-up log (`card up in ... ms`) is the check that it did not disturb anything. If
that line changes or disappears, this part is reverted before anything else is looked at.

### Join contexts: implemented against the model (2026-12-06; branch `vaio-join`; not run on silicon)

`kernel/dev/iwm/join.v` gives the firmware what it needs to talk to one access point, in the reference's order
(`iwm_init_hw` for the queues, `iwm_auth` for the rest): (1) the four station TX queues (5 to 8) enabled with `SCD_QUEUE_CFG`, (2) PHY context 0 MODIFY to the access point's channel, (3) MAC context ADD, (4) binding ADD,
(5) station ADD for the access point (station 0, queues 5 to 8), (6) a protecting time event (two beacon intervals).
`Nic.join_contexts(&Network)` runs them and fills `Nic.join` (`JoinReport`: steps run, failed mask, first failure, the raw
answers). The five commands are built by functions that read only their arguments (`mac_context_cmd`, `binding_cmd`,
`ap_station_cmd`, `protect_session_cmd`, `ack_rate_masks`), so a test reads each field back at the offset the
reference gives it. The tests type those offsets and the expected bytes from the reference structures, not from the
driver's constants (`tests/iwm/join_test.v`, 21 tests); 20 mutants cover the join code (`tests/iwm/mutants.v`).

Decisions that a hardware result can overturn:
- **Order and stop rule.** Steps 1 to 5 each depend on the one before; the sequence stops at the first refusal. The time
  event only keeps the firmware on the channel, so its refusal is recorded (`failed_mask` bit 6) and the join still counts
  as complete (`JoinReport.complete`). Whether the firmware really needs the order the model insists on is not known.
- **A refusal is a report, not a card fault.** A step the firmware answers with its failure flag, or with a bad status, is
  recorded in `Nic.join` and the card's own `failure` is cleared, so `/dev/wlan0` does not report a fault for it. A card that
  stops answering (`command_timeout`, `hardware_error`, `nic_lock_timeout`) stays a fault.
- **No teardown.** Nothing here removes a context. The recovery for a failed or finished join is the radio restart that already
  boots the image again (`configure_regular` clears `join` and `join_active`). `join_active` turns on just before the first
  command is sent, even if it is refused, because the firmware may hold a queue or context; a second join is refused by name
  (`join_already_active`) until the image is restarted.
- **Answer polarity, kept raw.** The binding answer is a status where 0 is success; an answer too short to hold a status is
  `response_malformed`, never a zero. The time event's status is accepted at 0 as in the reference, but the header comment of the
  structure says bit 0 means success; the raw words (`te_status`, `te_id`, `te_unique`, `te_color`) and the answer length are kept so the
  first run settles it.
- **Not filled in.** Long preamble, long slots, the standard's default EDCA set (the access point's own is not read), no
  protection flags, no QoS update. These are values every access point accepts; association-time tuning comes with M5.
- **Acknowledgement rates.** `ack_rate_masks` follows `iwm_ack_rates`: the access point's basic rates by value (the first
  element naming a rate decides), plus the mandatory rates below the lowest, with 1 Mb/s and 6 Mb/s always allowed. Expected
  values in the test were worked out by hand from that function.

Not in this step: authentication and association frames, the TX path, the station update after association (MAC context
MODIFY with the association id, quotas, `LQ_CMD`), the data path, the platform ioctl and Settings.

### Correction to the TX queue design (2026-12-06, found while implementing the join contexts)

The bullet above that says the reference "sends no `SCD_QUEUE_CFG` for them" is wrong. `iwm_init_hw` (OpenBSD, after the
scan configuration and before authentication) calls `iwm_enable_txq(sc, IWM_STATION_ID, qid, fifo, 0, IWM_TID_NON_QOS, 0)`
for each of the four queues 5 to 8 (`qid = IWM_DQA_MIN_MGMT_QUEUE + ac`). `iwm_enable_ac_txq` (no station) was the function read
earlier, and it is only used for the command queue, the legacy layout and the legacy auxiliary queue. So each station queue
gets, as the auxiliary queue already does: a write of `HBUS_TARG_WRPTR = queue << 8 | 0`, then `SCD_QUEUE_CFG` with sta_id 0,
tid 0 (`IWM_TID_NON_QOS`), the queue number, enable 1, aggregate 0, the access category's FIFO (queue 5 best effort = FIFO 1,
6 background = 0, 7 video = 2, 8 voice = 3), window `frame_limit`, ssn 0. Everything else in the design stands. The join
sequence therefore starts by enabling the four queues (one reported step), before the PHY context, so that the station's
`tfd_queue_msk` names queues the firmware already knows.

### Transmit path: implemented against the model (2026-12-06; branch `vaio-join`; not run on silicon)

`kernel/dev/iwm/tx.v` sends one 802.11 frame at a time on queue 5 and waits for the firmware's answer. It is exercised by
`tests/iwm/tx_test.v` (the fake card now models the TX queues) and by 19 mutants in `tests/iwm/mutants.v` (all killed;
the TX mutants carry `(tx)` in their names, so `MUT_ONLY="(tx)"` runs just them).

- **Entry point.** `Nic.tx_frame(frame, frame_len, hdr_len, kind) TxOutcome`, `kind` being management, association or data.
  Outcomes: `acked`, `failed` (the firmware answered with a failure status), `timed_out` (no answer in 100 ms), `refused`
  (turned away before anything was written: no completed join, queues not enabled, header length outside 24..32, frame
  longer than a slot, slot still busy) and `fault` (the card stopped answering). `n.tx` counts each outcome and keeps the
  last raw status.
- **Slot layout** (32 slots on a 256-entry ring, slot = index mod 32): 4-byte command header (code 0x1c, index, queue),
  56-byte TX command, 802.11 header padded to 4 bytes, payload. The descriptor has three buffers: 16 bytes (`tx_tb0_bytes`),
  the rest of the command and header, then the payload. The scratch pointer is the slot's bus address + 4 + 8. The
  scheduler entry is `sta << 12 | length` (length + CRC + delimiter, in dwords because this image has `DW_BC_TABLE`), written at
  `idx` and, for `idx < 64`, again at `256 + idx`, as the reference does.
- **Flags.** ACK for unicast frames, `BT_DIS`, `SEQ_CTL` (the firmware writes the sequence number), `MH_PAD` plus offload bit
  13 when the header is not a multiple of 4. Management frames: tid 8, 3 retries, power-management timeout 2 (3 for
  association). Data: tid 0, 7 retries. Life time is unlimited.
- **Rate.** Every frame is sent at the access point's lowest basic rate (`min_basic_ridx`), CCK flag set below the first OFDM
  rate, antenna A or B from the PHY configuration. No `LQ_CMD` is sent. Whether data frames then go out at an acceptable rate
  is the open question for the first data run.
- **Answer handling.** The TX answer (code 0x1c, 44 bytes) is routed by code before command matching. It completes the frame
  only when it names queue 5, claims exactly one frame and carries the slot's index; the status is the 16-bit word at offset 36
  and 1 means success. Anything else is counted (`malformed`, `stray`, `repeated`) and never completes a frame. A frame that
  timed out keeps its slot (the firmware may still read it), so a late answer cannot be taken for a newer frame; the 33rd
  frame in flight is refused instead of overwriting slot 0.
- **Synchronous by design.** The NIC lock is held and the poll loop runs up to 100 ms per frame. That is enough for the
  handshake (two management frames) and avoids a second interrupt-free completion path before the data path exists. The
  data path (C5) will need to revisit it; the surface (`tx_frame` and `TxOutcome`) is what it would keep.
- **Time event notifications** (code 0x2a) are counted and the latest action and status words kept raw
  (`join.te_note_count/te_note_action/te_note_status`): whether the firmware must report the event started before a frame may be
  sent (Linux waits, OpenBSD does not) is only settled by a run.

Not in this step: authentication and association frames and parsing the answers, receiving, the Ethernet bridge, platform glue.
Prediction for the secured network `Torial` (open-system auth then association): authentication status 0 (many access points
answer even when they would refuse the association), association refused with a non-zero status. The two statuses must be logged
separately.

### Authentication and association: implemented against the model (2026-12-06; branch `vaio-join`; not run on silicon)

`kernel/dev/iwm/connect.v`, `tests/iwm/connect_test.v` (19 tests), 25 mutants tagged `(assoc)`, all killed.

- **Entry point.** `Nic.associate(net) AssocResult`, called after `join_contexts`. Refused (`refused_state`, nothing sent) unless the
  join completed, `net` is the access point the contexts were made for (`join.bssid`), and no exchange has run since the image was
  started. A refusal by the access point is a result, not a card fault; only a card that stops answering is `fault`.
- **Frames.** Open-system authentication request (algorithm 0, sequence 1, status 0; 30 bytes), then an association request:
  capabilities, listen interval 10, SSID element, supported rates (element 1, up to 8) and extended rates (element 50). The rates
  are the ones heard in the beacon, as the access point listed them. Capabilities are ESS always plus the privacy bit as
  advertised; short preamble and short slot are not claimed (the MAC context is long preamble, long slot). No HT. The first
  version of the builder took its capabilities only from the beacon, which would have left ESS off for a network whose scan entry
  had no capabilities; the model's access point refused it, which is how it was found.
- **Answers.** Received management frames are read only while an exchange waits (`assoc.waiting` holds the awaited frame
  control). A frame counts as an answer only if it is addressed to this station, sent by and for the joined BSSID, passed the card's CRC
  and overrun flags, is of the awaited kind, and (for authentication) is algorithm 0, sequence 2. Everything else is counted by
  reason (`rx_not_ours`, `rx_status`, `rx_short`, `rx_other`, `rx_bad`), so silence can be told from frames that were heard and set
  aside. A deauthentication or disassociation from the access point while waiting ends the exchange with its reason.
- **Retries.** Three requests of each kind, each waiting up to 300 ms after the card reports the frame sent and acknowledged. A request
  the card reports unacknowledged is sent again without waiting. `AssocResult` separates "never acknowledged" (`*_not_acked`: the
  access point did not hear us) from "acknowledged, no answer" (`*_unanswered`) from "answered with a refusal" (`*_rejected`).
- **Statuses are logged apart**: `auth_status` and `assoc_status` are separate fields, kept raw, as are the answer's algorithm and
  sequence, the capabilities, and the raw association-id field (the top two bits of the id field are always set on the air; the id
  is the low 14 bits and must be 1..2007).
- **Model.** The fake card now carries an access point (`ap_*` fields in `fake_card.v`; `start_ap`, `ap_rig` in `fixture.v`) that
  checks addresses and bodies from the standard's layout and answers through the same receive path as a scan. Attack knobs:
  refusal statuses, silence, a lost request, a deauthentication, answers for another station or from another access point,
  damaged frames, a wrong algorithm or sequence, impossible ids, and a stray authentication answer behind the association answer.
- **Not in this step.** The station update after association (MAC context MODIFY with the association id), `LQ_CMD`, quotas, the data
  path, the platform ioctl and Settings. Open question carried to the first run: whether the firmware delivers unicast management
  frames to the host with the MAC filter set as the join sets it (`rx_seen` stays 0 if it does not).

Prediction for the secured network `Torial` (open-system authentication, association without an RSN element): authentication
status 0, association refused with a non-zero status (or the access point never answers). Either way the report names which.

### Join from `/dev/wlan0` and Settings (2026-12-06; branch `vaio-join`; not run on silicon)

- **ioctl 0x5703** (`join_request` in `platform_amd64.v`) takes the shared 104-byte request (SSID length, password length, SSID,
  password). It finds the strongest scanned network with that name, copies it to a global (off the heap), and:
  1. restarts the card first if an earlier join is still held (`join_active`: the firmware keeps the contexts and nothing removes
     them), which costs a full bring-up including a scan;
  2. runs `join_contexts` and prints one log line per refused step with the raw answers (`report_join`);
  3. runs `associate` and prints each side's statuses apart, the transmit counters and what the receive path set aside
     (`report_assoc`).
  Answers: 0 for an open network that associated; -110 when nothing was acknowledged or answered; -13 when the access point
  refused; -5 for anything else; -22 for a request whose password does not match the network's security; -2 if the name is not in the
  scan table; -100 radio off or card down; -16 scan running; -95 for the refusal test (below).
- **Refusal test (secured networks).** WPA2 is not implemented. A secured network joined with a password is sent the same open-system
  authentication and an association request without an RSN element; the password is ignored (and the request buffer wiped). The
  expected outcome is a refusal, logged by status; the ioctl answers -95 whatever happened, and logs `UNEXPECTED` if the access
  point accepted. Nothing is ever attached to the network stack by this path. Remove the mode when M5 lands.
- **Status.** Offsets 212 to 232 of the 256-byte status carry the last join: steps run, refused-step mask, 0 or 1 + the association
  result, the authentication status, the association status (0xffffffff when no answer was received, so a status of 0, which
  means "accepted", is never invented), and the association id. The desktop reads none of them; they are for whoever reads the
  device.
- **Settings.** For an Intel 7260 the desktop now offers Join on every listed network: an open one joins directly, a secured one
  asks for a password first (the refusal test). The adapter label "Intel Wireless-N 7260 (2.4 GHz)" was already in the source; the
  test ISO has to be built with the desktop rebuilt for it to show (check the Settings binary for the string).
  A refused join shows the generic "Could not connect to this network."; there is no IP interface yet, so a successful open
  join shows nothing in the tray: the proof is in `/proc/bootlog` and the status words.
- **Not yet (as of test10; superseded by "The data path" below).** MAC context MODIFY with the id after association, `LQ_CMD`, the
  data path (receive into the network stack, transmit from it), carrier and DHCP. Test10 therefore tested the join chain, the
  transmit path and the association exchange, and nothing beyond. It passed on silicon (open join of `Torial-guest`: association
  status 0, id 1; refusal test of `Torial`: authentication 0, association refused with status 40).

### Terminal trigger for the join (2026-12-06; for builds whose Settings cannot join)

The release-based test image's desktop has no Join feature (its Wi-Fi client only reads status, toggles the radio and scans), so
the Settings change above cannot ride on it. `/dev/wlan0` therefore also takes one written line:

- `join NAME` joins an open network (the same path as the ioctl, `join_by_name`).
- `refusal-test NAME` sends a secured network the open exchange and expects a refusal (the ioctl's password-less equivalent of
  the refusal test). Naming the mode on the line keeps a mistyped `join` from sending an open exchange to a secured network: the
  security is checked against the scan table and a mismatch is refused in the log with the command to use instead.
- Anything else, an empty or over-long (more than 32) or non-printable name, is refused and logged; the name is never trimmed.
  Spaces belong to the name. Trailing line ends are ignored. Parsing is `parse_join_command` (pure, tested).
- The shell reports a "write error" for the refusal test: the driver answers -95 by design. The result is in `/proc/bootlog`.

### The data path (2026-12-06, overnight; branch `vaio-join`; implemented against the model, not run on silicon)

After a successful open association the driver finishes the association, starts the data path and attaches itself to the IP stack.
`/dev/wlan0` takes two more lines: `join-bare NAME` (as `join`, without the MAC context update) and `report` (writes the data path's
counters to `/proc/bootlog`; takes no name).

- **Finishing the association** (`post.v`, `finish_association`). Waits up to 300 ms for a beacon if none was heard during the
  exchange, then sends in the reference's order: MAC context MODIFY (associated, id, beacon interval, DTIM period and the time to
  the next DTIM; without a heard TIM element it sends the context as it was, beacons still passing, and says `WITHOUT beacon timing`),
  multicast filter, MAC power table (power saving off; keep-alive at least 25 s and three DTIM periods), time quota (skipped when
  the firmware shares time itself; 48-byte or 64-byte layout by capability). A refused step is recorded in a bit mask and the
  data path still starts; only a card that stops answering ends the sequence. Refused unless an association was accepted for this
  network: `AssocResult` has `.associated` as its zero value, so a fresh report looks associated, and the guard also requires
  `assoc.attempted`.
- **Codec** (`dataframe.v`, pure). 802.11 data frame (To-DS/From-DS, QoS and order bit, RFC 1042 LLC/SNAP) to Ethernet and back. A
  received frame is set aside, with its own counter per reason, if it is short, not data, of an unsupported subtype, in the wrong
  direction, for another station, from another access point, our own broadcast relayed back, encrypted, fragmented, aggregated, not
  SNAP, or oversize. A retransmission (retry bit and the sequence number of the previous unicast frame) is dropped.
- **Transmit** (`data.v`). Never waits: the frame is built into one of the 32 transmit slots and the doorbell rung; the firmware's
  answer frees the slot when the poll reads it. A slot unanswered for 3 s is freed and counted (`tx_reaped`); an answer that arrives
  later is a stray, not a second free. Sent at the lowest basic rate with an explicit rate word (no `LQ_CMD`), data TID 0, retry limit 7.
  A null frame is sent after 30 s without traffic so the access point keeps the association.
- **Receive.** The poll converts each data frame into a 16-slot ring; the frames are handed to the stack after the card lock is
  released, because the stack answers some frames (ARP, TCP) by sending, which takes the lock again. Lock order: `card_deliver`,
  then the stack's lock, then `card_lock`. A frame stays in its slot until the stack has returned, so it cannot be overwritten.
- **Stack attachment** (`platform_amd64.v`). The driver id is 9 on this branch (`driver_iwm`; it was 8 until the rebase onto master, where `driver_i219` took 8; send symbol `vinix_iwm_send`). Attaching happens after
  the join ioctl has released the card (it starts DHCP, whose first frame comes straight back into the send function). It takes
  over from any previous interface (the wired one) and logs the previous owner's number. A deauthentication or disassociation ends
  the data path in the poll, logs the reason and detaches. Scanning is refused (-16) while connected; Settings shows state 5.
- **The card is kept awake** for as long as the data path is up (one NIC lock reference), so a send never waits for the hardware.
- **What was not known** (settled on silicon by test11, see "test11 on silicon" below, except DHCP logging, added after it). Whether the firmware delivers data frames and broadcasts as modelled, whether it accepts the MAC context
  MODIFY, power table and quota command, whether lowest-rate data without `LQ_CMD` is acknowledged, and whether DHCP completes.
  `join-bare` exists to separate the first of these from the rest; `report` shows every counter in one place.

### test11 (2026-12-07): the data path on a release-based image

`vinix-vaio-test11.iso` (sha256 `7f33e58722310dffa93ed651f4508e002928ed31e9283cf93d86f3d205583ddf`) is the release base plus
the driver commits (`vaio-net-rel`: `c1237ce37` core, `82e72bcb8` glue, `f6f6dee41` tests, `7effa61ed` import). Its Settings is still the
old release one, so the join is a Terminal line (`join NAME`; fallback `join-bare NAME`; `report`). Test sheet:
`C:\Projects\vaio-test-iso-out\TEST-SHEET-test11.md`.

- Checks before hardware: the iwm suite passes (10 of 10) in both trees; the release kernel builds; the ISO's kernel is
  byte-identical to the build; the strings `join-bare`, `attached to the network stack`, `data path %s%s` and
  `after the association:` are present in it (a string that is not in it counts 0); QEMU boots it to the desktop with no panic.
  QEMU has no 7260, so none of the glue ran.
- Release-base differences met on the cherry-pick: the base lacks the `usb_ecm` and `linuxkpi` driver ids (6 and 7), so
  `driver_iwm` is 8 with no 6 or 7 defined there; the base imports `netcore` anonymously (`import netcore as _`) and `inet.v` needed a
  named import for `netcore.driver_iwm` (the first release build failed on that). Driver id 8 must stay equal in `netcore/core.v`
  and `inet.v`; in the release tree `inet.v` takes it from netcore, so they cannot differ.
- Mutants: 45 mutant lines were added for this work; the groups tagged data (31), post (11) and parse (8) are all killed on `vaio-join` (the data count was 28 of 31 until two
  invalid target texts were corrected and one equivalent mutant was replaced by a test of the real defect).
- Full mutant coverage (2026-12-07): the single 168-mutant run hit its 100-minute limit after 75, so the rest ran in groups
  (tx, assoc, the untagged ones by name; data, post and parse had run earlier). Union of all runs: every one of the 168 is killed.
  The only INVALID was `a timed-out frame frees its slot (tx)` (it named a variable the transmit refactor removed); repaired.

### test11 on silicon (2026-12-08): the data path works; DHCP, DNS and IP traffic over Wi-Fi

Read from five photos of the Vaio's screen (`/proc/bootlog` tail, `report`, `ip addr`, `ip route`, `ping`), open network
`Torial-guest` (channel 1, -40 dBm). Times are the on-screen clock, 20:23 to 20:28.

- **Join (`join Torial-guest`).** 6 of 6 join contexts, 0 refused. Authentication and association answered (status 0, capabilities
  `1021`, id `c001`/1). After the association: 4 steps run, 0 refused; MAC context update sent with the beacon timing (interval 100,
  DTIM period 1, waited 8 ms), keep-alive 25 s, time quota sent, `data path UP`. So the firmware accepted the MAC context MODIFY, the
  power table and the quota command: that open question is closed.
- **Stack.** `the network stack is held by driver 4: taking it over` (driver 4 is `rtl8169`, the wired NIC), then `attached to the
  network stack, link up, waiting for a DHCP lease`.
- **Counters (`report`, 20:24).** Transmit: 56 queued, 58 answered (all 58 acknowledged, 0 failed), 0 reaped unanswered, 0 refused.
  The 58 are the 56 data frames plus the authentication and association request. So the firmware acknowledges lowest-rate data
  without `LQ_CMD`: closed. Receive: 780 notifications = 211 data frames converted and taken by the stack (0 refused by it, 0
  duplicates, 0 ring full) + 561 beacons + 8 data frames set aside (reason: our own frame sent back, which is the access point
  relaying our broadcasts: expected). 211 + 561 + 8 = 780, so every notification is accounted for. The firmware delivers data
  frames and broadcasts to the host: closed. 0 keep-alive frames were sent, as expected inside the 30 s idle limit.
- **Addressing.** `ip addr` shows one interface, `eth0`, with MAC `0c:8b:fd:dd:58:56`. That is the card's MAC (the `INIT commands done:
  MAC` line above), not the Realtek NIC's, so the stack's only interface is the Wi-Fi card. It holds `192.168.1.15/24` (`dynamic`,
  broadcast `192.168.1.255`), and `ip route` has `default via 192.168.1.1 dev eth0`. A DHCP lease was therefore obtained through the
  firmware. `ping www.google.com` resolved the name (216.239.38.120), so a DNS query was answered over the same interface.
  The photos do not record whether the Ethernet cable was plugged in; with the stack taken over from driver 4 it makes no
  difference to which interface carried the traffic.
- **Not Wi-Fi faults.** Every `ping` stopped at `can't create raw socket: Socket type not supported`: Vinix has no raw (ICMP)
  sockets, so `ping` cannot test any link yet. `ping -c 3 GATEWAY` was a typo for the gateway address (`bad address`).
- **`join-bare` (second run, 20:28).** The card was brought up again (2034 ms) and the join ran: 6 of 6, `MAC context update SKIPPED
  (join-bare), WITHOUT beacon timing` (beacon heard, waited 54 ms), 1 time event notification, attached, link up, waiting for a
  DHCP lease. No `report` or `ip addr` was taken after it, so whether data flows without the MAC context update is not known.
  Since the full join works, `join-bare` is now only a diagnostic.

Not yet known after this run, in order of how much each blocks:

1. **A TCP or HTTP transfer over Wi-Fi.** DNS and DHCP are small UDP exchanges. Large frames, TCP windows and sustained traffic
   are unchecked (a tool such as `curl` or `wget` is needed in the guest; ICMP is not available).
2. **DHCP is not logged by the driver.** The lease is visible only through `ip addr`; the `report` line should say the address,
   or say that none was obtained (unknown, none and not yet asked need different words).
3. **What happens on disconnect.** Whether the wired interface comes back when the data path ends, Wi-Fi alone as the only
   interface policy (M6), auto-reconnect, and the deauthentication path on silicon are all unexercised.
4. **Suspend/resume and the RF-kill switch** (merged in the first pull request) are still untested on silicon.

### Rebase onto master and address logging (2026-12-09; branch `vaio-join`)

`vaio-join` was rebased onto `origin/master` (`e25b50180`, the squash of the first pull request), 23 commits, as a new branch
built by cherry-pick; the review commits that master already holds were left out (the old tip is kept as
`vaio-join-backup-pre-rebase`). The driver and test files differ from the old branch only by the reviewer's later change
(fatal interrupts are checked before a scan completes), by the order of two lists, and by this work.

- **Driver id collision, found while resolving the rebase.** Master now defines `driver_i219 = 8` (`kernel/netcore/core.v`) and the
  data path had `driver_iwm = 8`. A silent merge keeping both would have made the stack treat the Wi-Fi card as the i219 NIC
  (the send function is chosen by id). `driver_iwm` is now 9, `inet.v` exports both, and the id is also listed among the drivers
  that wait for carrier before DHCP starts (`driver != driver_iwm`). Nothing enforces distinct ids with a type; the ids are
  assigned by hand in `core.v`, so a future driver must check the list there. The release tree (test11) still has 8 for the
  iwm card: it has no `driver_i219`.
- **Address logging** (`lease.v`, glue in `platform_amd64.v`). The driver asks the stack twice a second whether it has an address for
  this interface and logs it once: `iwm: the stack has an address N ms after the link came up: DHCP lease A.B.C.D, netmask ..,
  gateway .., DNS ..`. With no address after 20 s it logs one warning and keeps asking. `report` now begins with an address line that
  asks the stack at that moment, with three distinct wordings: `not asked (the network stack does not hold this interface)`,
  `none yet, asked for N ms`, and the lease. The seen-after time is an upper bound (the lease is noticed at the next half-second
  check). The stack's DHCP trace API (`pending_dhcp_trace`) is specific to the Realtek driver, so the iwm driver reads the stack's
  configuration instead (`inet.configuration_owned`, which checks under the stack's lock that this driver holds the interface, so
  an address belonging to another driver that took the stack is never reported as ours; the report then says `not ours`, and a
  lease seen earlier and gone now says `LOST`); it cannot say how many DHCP packets were exchanged. Locks: `card_lease_lock`, then the stack's lock (released
  again), then `card_lock`; the stack is never asked with `card_lock` held.
- **Checks.** `lease_test.v` uses literal times; 11 mutants tagged `(lease)` are all killed (one survivor was a missing test, one an
  equivalent mutant that was replaced). A text check in `tests/iwm/run.v` requires `card_lease.start(` after every
  `card_net_attached = true` and `card_lease.clear()` after every `= false`; it failed on glue with a `clear` removed and refused to
  report on glue with no such assignments. The glue itself (locks, kprintf) is compiled only by the kernel build, and has not run on silicon.

## test12: the address logging on the release tree (2026-12-08; image `vinix-vaio-test12.iso`)

The hardware images are built from the release tree (`vinix-vaio-rel`, branch `vaio-net-rel`, commit `1bf68a700`), not from
`vaio-join`: it is the base test11 ran on. Only the address logging was ported to it (`lease.v`, the glue, `inet.configuration_owned`,
the lease test, the 11 lease mutants and the text seam check), so test12 differs from test11 by that one change and a difference in
join or data-path behaviour would be attributable to something else. Not ported, on purpose: the review fixes (scan abort wait,
radio-switch state, suspend and resume).

- **What differs from `vaio-join`.** The release tree's stack has no static-versus-DHCP flag, so its log line says `address` and
  claims neither; on `vaio-join` it says `DHCP lease` or `static address`. Its driver id for this card is 8 (no i219 driver there), 9 on
  `vaio-join`. `tests/iwm/run.v` there has only the lease seam check, not the suspend/resume one.
- **Checks.** iwm tests 11/11 (one test file fewer than `vaio-join`: no review test there); all 11 lease mutants killed; the seam check
  failed on glue with a `card_lease.clear()` removed; kernel build rc=0 with the new strings present; the kernel inside the ISO is
  byte-identical to the build (sha256 `eddb46cf...`); QEMU boot reached "starting the desktop". QEMU has no Wi-Fi card, so none of
  the new code ran there. ISO sha256 `326acbb3...`.
- **Image contents.** `curl`, `wget`, `ip`, `ping` and `nc` are in the guest image (`/usr/bin/curl`, `/usr/bin/wget`, `/bin/ping`).
  Whether TLS works (certificates) was not checked. Test sheet: `TEST-SHEET-test12.md` beside the ISO.
- **Not verified.** The new glue on silicon; web fetches over Wi-Fi; two interfaces at once.

### test12 hardware result (2026-12-09, Sony Vaio SVF15N190X, open AP "Torial-guest", channel 1)

First run of the address logging on silicon. Source: Sean's photographs of the screen
(not a captured log). Everything below is what was on screen.

- `join`: 6 of 6 steps, associated (auth algorithm 0 seq 2 status 0; assoc status 0, id 1),
  data path UP. The stack was held by driver 4 (`driver_rtl8169`, the wired NIC) and iwm took it over.
- Lease line: "the stack has an address 7507 ms after the link came up: address 192.168.1.15,
  netmask 255.255.255.0, gateway 192.168.1.1, DNS 45.90.28.223 45.90.30.223". `report`
  repeats it ("first seen 7507 ms"), i.e. the stored value, not a re-measurement.
- `ip addr`/`ip route`: eth0 (the stack's only non-loopback interface; MAC 0c:8b:fd:dd:58:56,
  which I believe is an Intel OUI, unverified) 192.168.1.15/24, default via 192.168.1.1.
- `ping`: "can't create raw socket: Socket type not supported", as predicted (no raw sockets).
- `curl -sS -m 20 -I http://example.com`: HTTP/1.1 200 OK from Cloudflare; the Date header
  matched the real time, so it is a live response. `wget -T 20 -O /dev/null http://example.com`: saved, 577 bytes.
- Counters between the two `report`s (before vs after curl/wget): transmit 36 -> 258
  answered, 0 failed; receive converted/taken by the stack 154 -> 1050, 0 refused by it.
  The traffic therefore went through iwm. "7 data frame(s) set aside: our own frame sent
  back 7" is identical in both reports while receive grew about 6x, so it is a startup
  constant, not growing.

Not shown / still open: HTTPS (curl https) and the optional sysfs step 8 were not
photographed; Ethernet-replug was not tried. Known cosmetic nit: `report` prints
"address: address ...". Open question: 7.5 s from link-up to address is slow for DHCP; the
logging cannot say whether that is the DHCP server, a lost first DISCOVER, or the data path
not yet passing broadcasts. Needs DHCP state-transition logging to answer.

## Review of the first pull request (2026-12-08, commit `c0aed05d4`)

A reviewer found four defects. All four were real and each was checked against the code. None was
reachable in the hardware runs so far (the card was never put to sleep, the hardware switch was
never blocked, and no scan has timed out on silicon).

1. **No suspend or resume callback** (`platform_amd64.v`). `devcore.pci_power_down_blocker()`
   (`kernel/devcore/pci_state.v`) refuses every system sleep while a bound PCI device's driver lacks
   either callback, so a machine with a 7260 could neither suspend nor hibernate, even with the radio
   off or the microcode missing. Now registered: `suspend` stops the card (the existing shutdown), and
   `resume` starts it again from cold only if the user's radio setting (`card_radio`) is on and the
   microcode is present. A card that does not come back is reported by its status (fault); it does not
   fail the machine's resume. **Not run on silicon.** The glue cannot be compiled by the model tests, so
   the automatic check is a text check in `tests/iwm/run.v` (`check_glue_seams`): it finds the driver
   registration block (its `shutdown:` entry is the control: if that is not found the check refuses to
   report) and fails if `suspend:` or `resume:` is missing. It was seen to fail on glue with either
   removed, and to refuse when the control was removed.
2. **Hardware radio switch blocked at start-up read as "booting" for ever.** `run_init_commands`
   returns success with the radio disabled; `bring_up` then stopped the card, leaving the stage short
   of `configured`, which the status reports as state 2. The desktop refuses radio control in state 2
   and the poll skips a card that is not up, so only a reboot or a manual start ioctl recovered.
   `Nic.radio_blocked` now records what the last start-up read; the status then says state 3 (ready)
   with the radio flag 0 and no error, and the log says why. Settings' "Turn on" (ioctl 0x5705) starts
   the card again, which succeeds once the switch is released (`boot` clears the flag). The driver
   still does not notice the switch being released by itself: a person has to turn the radio on again.
3. **An aborted scan's end report could be taken for the next scan's** and
4. **a failed abort was recorded as a recoverable scan timeout** were fixed by the reviewer in
   `89c244509` ("settle expired scans before starting another"): `settle_scan` keeps reading until the
   scan reports its end (bounded to 1 s, then `scan_abort_timeout`, a broken-command-path failure
   that refuses further scans until the radio is turned off and on), a scan that already reported its
   end is not aborted, and a failed abort keeps its own failure. **Unconfirmed on silicon:** that this
   firmware sends an end report after an abort. If it does not, the first timed-out scan needs a radio
   restart, and the failure name says so.

What this change added around items 3 and 4: the model's abort end report now survives a later scan
request and arrives at its own time (before, a new request erased it, so a driver that did not wait
passed the tests), a knob for an unanswered abort command (`no_abort_answer`), the tests in
`tests/iwm/review_test.v`, and mutants tagged `(review)`. Items 1 and 2 are covered by the same
tests and the text check above.
