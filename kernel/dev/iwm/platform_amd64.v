// SPDX-License-Identifier: ISC
// Attaches the Intel 7260 driver to Vinix's PCI layer. At probe it starts the card
// (INIT image, then the REGULAR image, configured, one scan), logs every step to
// /proc/bootlog, and leaves the card running so that /dev/wlan0 can scan again and
// list what it heard. /dev/wlan0 follows the shared Wi-Fi ABI (see abi.v); it can
// scan and list networks, switch the radio off and on, and report its state. It
// joins an OPEN network (a secured one only gets the refusal test: WPA2 is not
// implemented) and then attaches itself to the IP stack as the active interface,
// taking over from the wired one for as long as the association lasts.
//
// This file is glue: the logic that can be tested without hardware is in the other
// files, and this one holds the locking and the device node only.
@[has_globals]
module iwm

import acpisync
import devcore
import dma
import errno
import event.eventstruct
import fs
import fwload
import katomic
import klock
import memory
import resource
import socket.inet
import stat
import usercopy
import x86.kio

__global (
	card_device &devcore.Device = unsafe { nil }
	card_regs   u64
	card_pool   dma.Buffer
	card_nic    Nic
	card_join_net Network // the network being joined: a global, so it stays off the heap
	card_image  &fwload.Image = unsafe { nil }
	// The parsed firmware borrows its bytes from card_image, so the two live and
	// die together: card_fw is cleared whenever card_image is released. A global
	// (rather than a local whose address is taken) keeps it off the heap, which
	// the kernel never frees. The image stays loaded while the card runs.
	card_fw         Firmware
	card_fw_missing bool // no usable microcode: the node answers, nothing runs
	card_up         bool // the REGULAR image is running and configured
	card_radio      bool // the radio is switched on (what the desktop toggles)
	// The ioctls serialise on card_gate (a mutex that may be slept on); the
	// scheduler's poll, which may not sleep, uses card_lock and card_busy. See
	// card_claim.
	card_gate voidptr
	card_lock klock.Lock
	card_busy bool
	// Taken while frames are handed to the network stack (see deliver_frames); never while
	// card_lock is held, because the stack answers some frames by sending, which takes card_lock.
	// Lock order: card_deliver, then net_lock (inside inet), then card_lock.
	card_deliver        klock.Lock
	card_net_attached   bool // this driver is the network stack's interface
	card_attach_pending bool // a join succeeded: attach once the ioctl has let go of the card
	card_send_busy      u32  // frames the stack offered while an ioctl held the card
	// Whether the stack has an address for this interface (lease.v). card_lease is read and written
	// under card_lock; the stack is asked under card_lease_lock and never with card_lock held (the
	// stack sends under its own lock, which takes card_lock). Order: card_lease_lock, then the
	// stack's lock (released again), then card_lock.
	card_lease      LeaseWatch
	card_lease_lock klock.Lock
	card_lease_cfg  LeaseConfig // the stack's answer; a global so it stays off the heap
	card_node WifiNode
	card_box  &resource.Resource = unsafe { nil }
)

fn bus_read(_ voidptr, offset u32) u32 { return kio.mmin[u32](unsafe { &u32(card_regs + offset) }) }

fn bus_write(_ voidptr, offset u32, value u32) {
	kio.mmout[u32](unsafe { &u32(card_regs + offset) }, value)
}

fn bus_write8(_ voidptr, offset u32, value u8) {
	kio.mmout[u8](unsafe { &u8(card_regs + offset) }, value)
}

fn bus_clock(_ voidptr) u64 { return devcore.now_ns() }

// Long waits yield the CPU; short ones spin.
fn bus_delay(_ voidptr, us u32) {
	if us >= 1000 {
		devcore.sleep_ms(u64(us / 1000))
	} else {
		devcore.stall(u64(us) * 1000)
	}
}

fn bus_barrier() {
	asm volatile amd64 { mfence ; ; ; memory }
}

fn card_matches(dev &devcore.Device) bool {
	return dev.bus == .pci && dev.vendor == 0x8086 && (dev.device == 0x08b1 || dev.device == 0x08b2)
}

pub fn initialise() {
	card_gate = acpisync.create(true)
	devcore.register_driver(devcore.Driver{
		name:     'iwm'
		bus:      .pci
		matches:  card_matches
		probe:    card_probe
		remove:   card_remove
		shutdown: card_shutdown
		suspend:  card_suspend
		resume:   card_resume
	}) or {}
}

fn stage_name(s Stage) &char {
	return match s {
		.idle { c'idle (card never became ready)' }
		.hardware_ready { c'hardware ready, before power-up' }
		.apm_started { c'powered up, before ring setup' }
		.nic_initialised { c'rings set up, before/while uploading firmware' }
		.firmware_uploaded { c'firmware uploaded, before releasing the CPU' }
		.cpu_released { c'CPU released, waiting for alive' }
		.alive { c'alive, before the command queue was set up' }
		.queue_ready { c'command queue ready, before reading the MAC address (INIT) or configuring (REGULAR)' }
		.nvm_read { c'MAC address read, before calibration finished' }
		.calibrated { c'INIT calibration complete' }
		.configured { c'REGULAR image configured, before the scan finished' }
		.scanned { c'scan complete' }
	}
}

fn failure_name(f Failure) &char {
	return match f {
		.none { c'none' }
		.not_ready { c'card never reported NIC ready' }
		.clock_timeout { c'MAC clock did not stabilise' }
		.nic_lock_timeout { c'card would not wake for register access' }
		.out_of_memory { c'DMA pool too small' }
		.firmware_unusable { c'firmware image unusable' }
		.chunk_timeout { c'firmware chunk DMA never completed' }
		.alive_timeout { c'firmware released but never answered' }
		.alive_bad_status { c'firmware answered with a failure status' }
		.hardware_error { c'card flagged a hardware or firmware error' }
		.command_timeout { c'a host command got no answer' }
		.command_failed { c'the firmware answered a host command with its failure flag' }
		.command_refused { c'a host command could not be queued' }
		.response_malformed { c'an answer from the firmware made no sense' }
		.nvm_invalid { c'the NVM data was not usable (bad status, or an implausible MAC)' }
		.calib_timeout { c'the INIT firmware never reported calibration complete' }
		.scan_timeout { c'the scan never reported completion within its deadline' }
		.scan_abort_timeout { c'firmware did not report completion after the scan abort' }
		.no_channel_list { c'the NVM gave no usable channel list, so there was nothing to scan' }
		.unsupported_firmware { c'this firmware needs a queue layout the driver does not implement' }
		.join_target_invalid { c'the network cannot be joined: its channel or address is impossible' }
		.join_not_ready { c'a join was asked for before the card was configured, or during a scan' }
		.join_already_active { c'the card still holds an earlier join; it must be restarted before joining again' }
	}
}

// One line per thing that worked, so a log read after the fact shows exactly
// how far the card got; and on failure, the reason in words plus the registers
// and counters that let it be diagnosed without another run.
fn report_alive(phase &char, nic &Nic) {
	C.kprintf(c'iwm: %s firmware alive: status %04llx, %llu section(s), %llu chunk(s) [%llu seen by status bits, %llu by readback], %llu bytes; error table %08llx, log table %08llx, scheduler %08llx, %llu other notification(s)\n',
		phase, u64(nic.alive_status), u64(nic.sections_loaded), u64(nic.chunks_loaded),
		u64(nic.done_by_status), u64(nic.done_by_readback), u64(nic.bytes_loaded), u64(nic.error_table),
		u64(nic.log_table), u64(nic.sched_base), u64(nic.notifications))
}

fn report_commands(nic &Nic) {
	C.kprintf(c'iwm: INIT commands done: MAC %02llx:%02llx:%02llx:%02llx:%02llx:%02llx (NVM HW section %llu bytes)\n',
		u64(nic.mac[0]), u64(nic.mac[1]), u64(nic.mac[2]), u64(nic.mac[3]), u64(nic.mac[4]),
		u64(nic.mac[5]), u64(nic.nvm_bytes))
	radio := if nic.radio_enabled { c'enabled' } else { c'BLOCKED by the radio switch, calibration skipped' }
	calib := if nic.stage == .calibrated { c'complete' } else { c'not run' }
	C.kprintf(c'iwm: command queue %llu, scheduler base %08llx (register says %08llx), radio %s, calibration %s [%llu PHY DB notification(s)], %llu command(s) sent, %llu stray answer(s), %llu error notification(s), %llu other notification(s)\n',
		u64(nic.cmd_queue), u64(nic.sched_base), u64(nic.sched_base_reg), radio, calib,
		u64(nic.phy_db_notifs), u64(nic.commands_sent), u64(nic.stray_responses),
		u64(nic.error_notifs), u64(nic.notifications))
}

fn report_failure(phase &char, nic &Nic) {
	C.kprintf(c'iwm: %s startup FAILED: %s; last stage: %s\n', phase, failure_name(nic.failure),
		stage_name(nic.stage))
	C.kprintf(c'iwm: at failure CSR_INT=%08llx FH_INT=%08llx GP_CNTRL=%08llx RESET=%08llx TX_STATUS=%08llx; loaded %llu section(s), %llu chunk(s); alive status %04llx, notifications %llu (last code %02llx)\n',
		u64(nic.snap_int), u64(nic.snap_fh_int), u64(nic.snap_gp), u64(nic.snap_reset),
		u64(nic.snap_tx_sts), u64(nic.sections_loaded), u64(nic.chunks_loaded),
		u64(nic.alive_status), u64(nic.notifications), u64(nic.last_notification))
	C.kprintf(c'iwm: commands: last sent %02llx, %llu sent, %llu stray answer(s), %llu error notification(s) (last type %08llx), NVM status %04llx; scheduler base %08llx (register %08llx), command queue %llu\n',
		u64(nic.last_cmd_code), u64(nic.commands_sent), u64(nic.stray_responses),
		u64(nic.error_notifs), u64(nic.last_error_type), u64(nic.nvm_status),
		u64(nic.sched_base), u64(nic.sched_base_reg), u64(nic.cmd_queue))
	if nic.failure == .hardware_error {
		if nic.fw_err_ok {
			e := nic.fw_err
			C.kprintf(c'iwm: firmware error table at %08llx: valid %08llx, error id %08llx, last host command header %08llx\n',
				u64(nic.error_table), u64(e[0]), u64(e[1]), u64(e[23]))
			C.kprintf(c'iwm:   words 2-9   %08llx %08llx %08llx %08llx %08llx %08llx %08llx %08llx\n',
				u64(e[2]), u64(e[3]), u64(e[4]), u64(e[5]), u64(e[6]), u64(e[7]), u64(e[8]), u64(e[9]))
			C.kprintf(c'iwm:   words 10-17 %08llx %08llx %08llx %08llx %08llx %08llx %08llx %08llx\n',
				u64(e[10]), u64(e[11]), u64(e[12]), u64(e[13]), u64(e[14]), u64(e[15]), u64(e[16]),
				u64(e[17]))
			C.kprintf(c'iwm:   words 18-22 %08llx %08llx %08llx %08llx %08llx\n', u64(e[18]),
				u64(e[19]), u64(e[20]), u64(e[21]), u64(e[22]))
		} else {
			C.kprintf(c'iwm: firmware error table NOT READ (address %08llx unknown or the card would not wake)\n',
				u64(nic.error_table))
		}
	}
}

// INIT image: boot it, set up the command queue, read the MAC address, run the
// calibration. Then restart the card and boot the REGULAR image, which is the
// one that will do the radio work, configure it and run one scan. Stops at the
// first step that fails and says which. Returns whether the card is left up and
// usable: a scan that timed out or heard nothing still leaves it so (the next
// scan may work); a failed start-up step or a card error does not.
fn run_card() bool {
	started := bus_clock(unsafe { nil })
	if !card_nic.boot(&card_fw, .init) {
		report_failure(c'INIT', &card_nic)
		return false
	}
	report_alive(c'INIT', &card_nic)
	if !card_nic.run_init_commands() {
		report_failure(c'INIT', &card_nic)
		return false
	}
	report_commands(&card_nic)
	if !card_nic.radio_enabled { return false }
	card_nic.stop_device()
	if !card_nic.boot(&card_fw, .regular) {
		report_failure(c'REGULAR', &card_nic)
		return false
	}
	report_alive(c'REGULAR', &card_nic)
	if !card_nic.post_alive() {
		report_failure(c'REGULAR', &card_nic)
		return false
	}
	C.kprintf(c'iwm: REGULAR firmware alive with its command queue ready (queue %llu)\n',
		u64(card_nic.cmd_queue))
	if !card_nic.configure_regular() {
		report_failure(c'REGULAR configuration', &card_nic)
		report_config(&card_nic)
		return false
	}
	report_config(&card_nic)
	scanned := card_nic.run_scan()
	if !scanned {
		report_failure(c'scan', &card_nic)
	}
	report_scan(&card_nic) // whatever was heard, also before a failure
	C.kprintf(c'iwm: card up in %llu ms (INIT and REGULAR images, configuration and one scan)\n',
		u64((bus_clock(unsafe { nil }) - started) / 1000000))
	return scanned || !card_nic.failure.path_broken()
}

// What the REGULAR-image configuration did: every step's outcome, so a refused
// step is named rather than leaving a later failure to be puzzled over; what the
// card's PHY database and channel list held.
fn refused_steps(mask u32) u32 {
	mut count := u32(0)
	for bit in 0 .. 32 {
		if mask & (u32(1) << bit) != 0 { count++ }
	}
	return count
}

fn report_config(nic &Nic) {
	C.kprintf(c'iwm: REGULAR configuration: %llu of 12 step(s) run, %llu refused or unanswered; auxiliary station status %llx (1 is success), %llu PHY DB command(s) unanswered\n',
		u64(nic.cfg.steps_run), u64(refused_steps(nic.cfg.failed_mask)), u64(nic.cfg.add_sta_status),
		u64(nic.lenient_misses))
	for step in u32(1) .. u32(13) {
		if nic.cfg.failed_mask & (u32(1) << (step - 1)) != 0 {
			C.kprintf(c'iwm:   step %llu (%s) was refused or got no answer\n', u64(step),
				config_step_name(step))
		}
	}
	if nic.cfg.first_failed != 0 {
		C.kprintf(c'iwm:   first problem: step %llu (%s): %s\n', u64(nic.cfg.first_failed),
			config_step_name(nic.cfg.first_failed), failure_name(nic.cfg.first_failure))
	}
	cfg, nch, papd, txp := nic.phy_db_counts()
	C.kprintf(c'iwm: PHY database from INIT: %llu configuration, %llu calibration, %llu PAPD group(s), %llu TX-power group(s); %llu notification(s) not kept (type %llu, group %llu, length %llu)\n',
		u64(cfg), u64(nch), u64(papd), u64(txp),
		u64(nic.phy_db.rejected_type + nic.phy_db.rejected_group + nic.phy_db.rejected_length),
		u64(nic.phy_db.rejected_type), u64(nic.phy_db.rejected_group),
		u64(nic.phy_db.rejected_length))
	C.kprintf(c'iwm: PHY database sizes: largest section claimed %llu bytes (an entry holds %llu); last one not kept was type %llu, %llu bytes claimed in a %llu-byte notification; %llu section(s) missing at replay and not sent\n',
		u64(nic.phy_db.largest_seen), u64(phy_db_entry_bytes), u64(nic.phy_db.last_bad_kind),
		u64(nic.phy_db.last_bad_size), u64(nic.phy_db.last_bad_plen),
		u64(nic.phy_db.skipped_empty))
	if nic.chan_ok {
		mut valid5 := 0
		for i in nvm_num_2ghz_channels .. nvm_channel_count {
			if nic.chan_flags[i] & nvm_channel_valid != 0 { valid5++ }
		}
		C.kprintf(c'iwm: NVM channel flags mark %llu 5 GHz channel(s) valid, whatever the SKU says\n',
			u64(valid5))
		low, high := nic.usable_channels()
		C.kprintf(c'iwm: NVM SW section: version %04llx, radio config %04llx, SKU %04llx (2.4 GHz %s, 5 GHz %s); %llu usable 2.4 GHz and %llu usable 5 GHz channel(s)\n',
			u64(nic.nvm_version), u64(nic.nvm_radio_cfg), u64(nic.nvm_sku),
			if nic.nvm_sku & nvm_sku_band_24ghz != 0 { c'on' } else { c'off' },
			if nic.nvm_sku & nvm_sku_band_52ghz != 0 { c'on' } else { c'off' }, u64(low), u64(high))
	} else {
		C.kprintf(c'iwm: NVM SW section not usable: %s\n', failure_name(nic.chan_failure))
	}
}

// What the scan heard. Names come off the air, so anything that is not a plain
// printable character is shown as '?': a neighbour's access point must not be
// able to put escape sequences or line breaks into the log.
fn report_scan(nic &Nic) {
	s := &nic.scan
	status := if nic.stage == .scanned { c'completed' } else { c'DID NOT COMPLETE' }
	C.kprintf(c'iwm: scan %s: %llu channel(s) asked for, firmware says %llu scanned (status %llu, last channel %llu), request answer %llu, %llu ms, aborted %llu\n',
		status, u64(s.requested), u64(s.scanned), u64(s.status), u64(s.last_channel),
		u64(s.answer_status), u64(s.elapsed_ms), u64(if s.aborted { 1 } else { 0 }))
	C.kprintf(c'iwm: scan frames: %llu PHY info, %llu frame(s) [%llu without PHY info, %llu too short, %llu flagged bad by the card, %llu not beacons or probe responses, %llu malformed]; %llu kept, %llu network(s), %llu dropped for a full table; completion: iteration %llu, offload %llu\n',
		u64(s.phy_seen), u64(s.mpdu_seen), u64(s.mpdu_no_phy), u64(s.dropped_short),
		u64(s.dropped_status), u64(s.dropped_type), u64(s.dropped_bad), u64(s.accepted),
		u64(s.count), u64(s.table_full), u64(if s.iter_done { 1 } else { 0 }),
		u64(if s.offload_done { 1 } else { 0 }))
	// Every channel, including the silent ones: "channel:frames heard/beacons kept".
	C.kprintf(c'iwm: scan by channel (channel:heard/beacons)')
	for ch in 1 .. chan_slots {
		C.kprintf(c' %llu:%llu/%llu', u64(ch), u64(s.chan_heard[ch]), u64(s.chan_beacons[ch]))
	}
	C.kprintf(c'; other numbers %llu/%llu; %llu beacon(s) named a channel other than the one they were heard on\n',
		u64(s.chan_heard[0]), u64(s.chan_beacons[0]), u64(s.ds_differs))
	shown := if s.count > 16 { 16 } else { s.count }
	for rank in 0 .. shown {
		i := nic.nth_strongest(rank)
		if i < 0 { break }
		net := &s.networks[i]
		mut name := [33]u8{}
		for k in 0 .. int(net.ssid_len) {
			ch := net.ssid[k]
			name[k] = if ch >= 0x20 && ch < 0x7f { ch } else { u8(`?`) }
		}
		band := if net.channel <= 14 { c'2.4' } else { c'5' }
		C.kprintf(c'iwm:   #%llu  %.*s  ch %llu (%s GHz)  %lld dBm  %02llx:%02llx:%02llx:%02llx:%02llx:%02llx  %s%s\n',
			u64(rank + 1), i32(net.ssid_len), &name[0], u64(net.channel), band, i64(net.rssi),
			u64(net.bssid[0]), u64(net.bssid[1]), u64(net.bssid[2]), u64(net.bssid[3]),
			u64(net.bssid[4]), u64(net.bssid[5]), if net.secure { c'secure' } else { c'open' },
			if net.ssid_len == 0 { c' (hidden)' } else { c'' })
	}
}

fn load_firmware() ?Firmware {
	for attempt in 0 .. 2 {
		name := if attempt == 0 { 'intel/iwlwifi/iwlwifi-7260-17.ucode' } else { 'iwlwifi-7260-17.ucode' }
		card_image = fwload.request(name) or { continue }
		fw := parse_firmware(Blob{ data: card_image.data, len: u32(card_image.size) }) or {
			C.kprintf(c'iwm: %.*s is not a usable microcode image\n', i32(name.len), name.str)
			fwload.release(card_image)
			card_image = unsafe { nil }
			return none
		}
		C.kprintf(c'iwm: firmware %.*s: version %llu.%08llx, %llu byte(s), %llu TLV(s) skipped\n',
			i32(name.len), name.str, u64(fw.fw_major), u64(fw.fw_minor), card_image.size,
			u64(fw.skipped_tlvs))
		return fw
	}
	C.kprintf(c'iwm: no microcode found; install iwlwifi-7260-17.ucode under /lib/firmware (intel/iwlwifi/)\n')
	return none
}

fn card_probe(mut dev devcore.Device) bool {
	if card_device != unsafe { nil } { return false }
	C.kprintf(c'iwm: PCI %llx:%llx.%llx Intel Wireless 7260 8086:%04llx\n', u64(dev.pci.bus),
		u64(dev.pci.slot), u64(dev.pci.function), u64(dev.device))
	pm := dev.pci.capability(1)
	if pm != 0 {
		control := dev.pci.read[u16](u32(pm) + 4)
		if control & 3 != 0 {
			dev.pci.write[u16](u32(pm) + 4, control & ~u16(0x8103))
			devcore.sleep_ms(10)
		}
	}
	// Memory decoding and bus mastering on (the card DMAs its firmware and its
	// notifications), legacy interrupts off because this driver polls. See
	// pci_command_for_polling: this once cleared bus mastering by mistake.
	dev.pci.update_command(pci_command_clear, pci_command_set)
	bar := dev.pci.get_bar(0)
	if !bar.is_mmio || bar.base == 0 || bar.size < 0x2000 || bar.base + bar.size < bar.base {
		C.kprintf(c'iwm: BAR 0 is not usable memory (base %llx, size %llx)\n', u64(bar.base),
			u64(bar.size))
		return false
	}
	card_regs = bar.base + memory.get_hhdm_offset()
	if bar.base + bar.size > 0x100000000 {
		for page := bar.base & ~u64(4095); page < bar.base + bar.size; page += 4096 {
			kernel_pagemap.map_page(page + memory.get_hhdm_offset(), page,
				memory.pte_present | memory.pte_writable | memory.pte_noexec | u64(0x18)) or {
				return false
			}
		}
	}
	// ASPM off while the driver polls, and the PCI "retry timeout" byte at
	// 0x41 cleared, as the reference driver does.
	pcie := dev.pci.capability(0x10)
	if pcie != 0 {
		link := dev.pci.read[u16](u32(pcie) + 0x10)
		dev.pci.write[u16](u32(pcie) + 0x10, link & ~u16(0x103))
	}
	retry := dev.pci.read[u32](0x40)
	dev.pci.write[u32](0x40, retry & ~u32(0xff00))
	dma.set_address_bits(mut dev, 32)
	card_pool = dma.alloc_buffer(mut dev, pool_bytes_needed) or {
		C.kprintf(c'iwm: could not allocate %llu bytes of DMA memory\n', pool_bytes_needed)
		return false
	}
	card_device = unsafe { dev }
	card_radio = true
	card_nic = Nic{
		hw:             Hardware{
			read:    bus_read
			write:   bus_write
			write8:  bus_write8
			clock:   bus_clock
			delay:   bus_delay
			barrier: bus_barrier
		}
		pool:           Pool{
			virt:  unsafe { &u8(card_pool.virt) }
			bus:   card_pool.bus
			bytes: card_pool.bytes
		}
		host_int_quirk: true
	}
	// The node exists before the card is started, so a card that fails to start
	// (or has no microcode) still answers with its state instead of vanishing.
	if card_box == unsafe { nil } {
		// 0o666 because the node is a device of the seat (kernel/fs/devtmpfs.v): the
		// seat gate decides which login session may open it, and the mode bits still
		// apply first, so a root-only node would refuse the desktop user (test6, test7).
		card_node.stat.mode = stat.ifchr | 0o666
		card_node.stat.rdev = resource.create_dev_id()
		card_node.stat.blksize = 1518
		card_box = &resource.Resource(unsafe { &card_node })
	}
	fs.devtmpfs_add_device(card_box, 'wlan0')
	acpisync.acquire(card_gate, 0xffff)
	card_claim()
	card_fw = load_firmware() or {
		card_fw_missing = true
		card_release()
		acpisync.signal(card_gate)
		return true
	}
	card_fw_missing = false
	C.kprintf(c'iwm: hardware revision %08llx; starting INIT firmware\n', u64(bus_read(unsafe { nil },
		csr_hw_rev)))
	_ = bring_up()
	card_release()
	acpisync.signal(card_gate)
	return true
}

// ---- Running the card -----------------------------------------------------------

// Start the card from cold and leave it running: the INIT image, then the REGULAR
// image, configured, with one scan done. That sequence is the one confirmed on
// silicon, so a restart repeats it exactly. The caller holds the gate and has
// claimed the card (it sleeps). On failure the card is put back to sleep and the
// failure stays in the Nic for the status to report.
fn bring_up() bool {
	card_up = false
	if card_fw_missing { return false }
	if run_card() {
		card_up = true
		return true
	}
	if card_nic.radio_blocked {
		C.kprintf(c'iwm: the hardware radio switch blocks the radio; the card is idle. Release the switch, then turn the radio on again (Settings, or the radio ioctl)\n')
	}
	card_nic.stop_device()
	return false
}

// Switch the card off: stop the firmware and let the hardware sleep.
fn radio_off() {
	card_up = false
	net_teardown()
	card_nic.scan.active = false
	card_nic.stop_device()
}

// Stop frames flowing and give the network stack its interface back. The caller has claimed the
// card, so the poll leaves it alone; what it may still be doing is handing the stack a frame, and
// taking and letting go of card_deliver waits that out before anything is reset.
fn net_teardown() {
	card_lock.acquire()
	card_nic.data_stop()
	card_lock.release()
	card_deliver.acquire()
	card_deliver.release()
	if card_net_attached {
		card_net_attached = false
		card_lease_lock.acquire()
		card_lock.acquire()
		card_lease.clear()
		card_lock.release()
		card_lease_lock.release()
		inet.detach_owned(inet.driver_iwm)
		C.kprintf(c'iwm: detached from the network stack\n')
	}
}

// The poll and the ioctls share the card. The ioctls serialise on card_gate, which
// they may sleep on. The scheduler's poll may not sleep or wake anyone, so it never
// takes the gate: it takes card_lock only for the moment it reads the receive ring,
// and skips the card entirely while an ioctl has claimed it. card_lock is held for
// microseconds and never across a sleep.
fn card_claim() {
	card_lock.acquire()
	card_busy = true
	card_lock.release()
}

fn card_release() {
	card_lock.acquire()
	card_busy = false
	card_lock.release()
}

// Called by the scheduler's device poll. Reads what the card sent, which finishes
// a scan in progress and keeps the receive ring from filling while nothing scans.
// Sends no command and never sleeps; a scan that timed out is only flagged here
// and is aborted by the next ioctl (settle_scan).
//
// While the data path is up the poll also reads frames into the card's ring, frees transmit slots
// whose answers are overdue and keeps an idle association alive; then, with card_lock released,
// it hands the converted frames to the network stack. An access point that drops us ends the
// data path here and returns the stack's interface.
pub fn poll() {
	if !card_lock.test_and_acquire() { return }
	mut deliver := false
	mut dropped := false
	mut kind := u16(0)
	mut reason := u16(0)
	mut lease_due := false
	if card_up && !card_busy {
		if card_nic.data.up {
			_ = card_nic.poll_rx()
			card_nic.data_tick(devcore.now_ns())
			if card_nic.data.dropped {
				dropped = true
				kind = card_nic.data.drop_kind
				reason = card_nic.data.drop_reason
				card_nic.data_stop()
			} else {
				deliver = card_nic.eth_pending()
			}
		} else if !card_nic.poll_scan() {
			_ = card_nic.poll_rx()
		}
	}
	lease_due = card_net_attached && card_lease.due(devcore.now_ns())
	card_lock.release()
	if dropped {
		C.kprintf(c'iwm: the access point sent %s, reason %llu: the link is down\n',
			if kind == fc_deauth { c'a deauthentication' } else { c'a disassociation' }, u64(reason))
		if card_net_attached {
			card_net_attached = false
			card_lease_lock.acquire()
			card_lock.acquire()
			card_lease.clear()
			card_lock.release()
			card_lease_lock.release()
			inet.detach_owned(inet.driver_iwm)
		}
	} else if deliver {
		deliver_frames()
	}
	if lease_due && !dropped { lease_check() }
}

// The stack's answer to "do you have an address for this interface?", into card_lease_cfg:
// (held, configured). `held` is false when another driver holds the stack; the stack decides that
// under its own lock, so an address that is not ours is never reported as ours.
// Caller holds card_lease_lock and not card_lock.
fn lease_ask() (bool, bool) {
	unsafe {
		return inet.configuration_owned(inet.driver_iwm, &card_lease_cfg.address, &card_lease_cfg.netmask,
			&card_lease_cfg.gateway, &card_lease_cfg.dns)
	}
}

fn put_ip(address u32) {
	C.kprintf(c'%llu.%llu.%llu.%llu', u64(address & 0xff), u64((address >> 8) & 0xff),
		u64((address >> 16) & 0xff), u64((address >> 24) & 0xff))
}

// The address, mask, gateway and servers the stack holds, as one line fragment (no newline).
fn put_lease() {
	C.kprintf(c'%s ', if inet.ipv4_uses_dhcp() { c'DHCP lease' } else { c'static address' })
	put_ip(card_lease_cfg.address)
	C.kprintf(c', netmask ')
	put_ip(card_lease_cfg.netmask)
	C.kprintf(c', gateway ')
	put_ip(card_lease_cfg.gateway)
	C.kprintf(c', DNS')
	mut any := false
	for i in 0 .. 3 {
		if card_lease_cfg.dns[i] == 0 { continue }
		C.kprintf(c' ')
		put_ip(card_lease_cfg.dns[i])
		any = true
	}
	if !any { C.kprintf(c' none') }
}

// Called by the poll, with no lock held, while the interface is the stack's and no lease was
// seen yet: ask the stack and log the change once (lease.v decides when). One asker at a time.
fn lease_check() {
	if !card_lease_lock.test_and_acquire() { return }
	held, have := lease_ask()
	card_lock.acquire()
	now := devcore.now_ns() // read under the lock, so a start() in between cannot be later than it
	mut event := LeaseEvent.nothing
	if held {
		event = card_lease.observe(have, now)
	} else {
		card_net_attached = false
		card_lease.clear()
	}
	waited_ms := card_lease.waited_ms(now)
	after_ms := card_lease.lease_after_ms()
	card_lock.release()
	if !held {
		C.kprintf(c'iwm: another driver took over the network stack; this interface is no longer the one the stack uses\n')
	}
	match event {
		.obtained {
			C.kprintf(c'iwm: the stack has an address %llu ms after the link came up: ', after_ms)
			put_lease()
			C.kprintf(c'\n')
		}
		.still_none {
			C.kprintf(c'iwm: no address from the stack %llu ms after the link came up; it is still asking (`report` shows the state). The access point may not be answering, or its answers may not be reaching the stack.\n', waited_ms)
		}
		.nothing {}
	}
	card_lease_lock.release()
}

// Hand the converted frames to the network stack, oldest first. One CPU at a time (the others
// find card_deliver taken and leave the frames to it). A frame stays in the ring until the stack
// is done with it, so its bytes cannot be overwritten while the stack reads them: only the poll
// writes a new slot, and only when the ring has room.
fn deliver_frames() {
	if !card_deliver.test_and_acquire() { return }
	for _ in 0 .. eth_ring_slots {
		card_lock.acquire()
		mut frame := unsafe { &u8(nil) }
		mut flen := u32(0)
		if card_nic.data.up { frame, flen = card_nic.eth_front() }
		card_lock.release()
		if frame == unsafe { nil } { break }
		taken := inet.receive_owned(inet.driver_iwm, voidptr(frame), u64(flen))
		card_lock.acquire()
		card_nic.eth_pop()
		if taken { card_nic.data.rx_taken++ } else { card_nic.data.rx_refused++ }
		card_lock.release()
	}
	card_deliver.release()
}

// The stack's transmit callback, called with net_lock held. Never waits for the card: a frame
// the card cannot take now is refused, and the stack's own retransmission covers it.
@[export: 'vinix_iwm_send']
pub fn send(frame voidptr, length u64) i32 {
	card_lock.acquire()
	defer { card_lock.release() }
	if card_busy {
		card_send_busy++
		return -11 // an ioctl is using the card
	}
	if !card_up || !card_nic.data.up || card_nic.data.dropped { return -100 }
	if length < 14 || length > 1518 { return -22 }
	return match card_nic.data_send(unsafe { &u8(frame) }, u32(length)) {
		.queued { 0 }
		.no_slot { -11 }
		.fault { -5 }
		else { -22 }
	}
}

fn card_shutdown(mut dev devcore.Device) {
	if card_device == unsafe { nil } { return }
	acpisync.acquire(card_gate, 0xffff)
	card_claim()
	radio_off()
	card_release()
	acpisync.signal(card_gate)
}

// System sleep. The card loses power, so its firmware stops; the radio setting the user chose
// (`card_radio`) is left alone by `radio_off` and decides whether the card is started again.
// Without these two callbacks `pci_power_down_blocker` refuses every sleep while the card is bound,
// including when the microcode is missing or the radio is off.
fn card_suspend(mut dev devcore.Device) bool {
	card_shutdown(mut dev)
	return true
}

fn card_resume(mut dev devcore.Device) bool {
	if card_device == unsafe { nil } { return true }
	acpisync.acquire(card_gate, 0xffff)
	card_claim()
	if card_radio && !card_fw_missing && !card_up { _ = bring_up() }
	card_release()
	acpisync.signal(card_gate)
	// A card that did not come back is reported by its status (a fault), not by failing the
	// resume of the whole machine.
	return true
}

fn card_remove(mut dev devcore.Device) {
	if card_device == unsafe { nil } { return }
	acpisync.acquire(card_gate, 0xffff)
	card_claim()
	radio_off()
	_ = fs.devtmpfs_remove_device('wlan0', card_box)
	dma.free_buffer(mut dev, card_pool)
	card_pool = dma.Buffer{}
	if card_image != unsafe { nil } {
		card_fw = Firmware{}
		fwload.release(card_image)
		card_image = unsafe { nil }
	}
	card_device = unsafe { nil }
	card_release()
	acpisync.signal(card_gate)
}

// ---- Joining ---------------------------------------------------------------------

// The access point's name with anything that is not a plain printable character shown as '?'.
fn printable_ssid(net &Network, name &u8) {
	for k in 0 .. int(net.ssid_len) {
		ch := net.ssid[k]
		unsafe { name[k] = if ch >= 0x20 && ch < 0x7f { ch } else { u8(`?`) } }
	}
}

// What the join's contexts did, step by step with the raw answers (which polarity the time event
// uses, what the binding and station said), then what the transmit path saw.
fn report_join(nic &Nic) {
	j := &nic.join
	if j.refused != .none {
		C.kprintf(c'iwm: join REFUSED before anything was sent: %s\n', failure_name(j.refused))
		return
	}
	C.kprintf(c'iwm: join contexts: %llu of 6 step(s) run, %llu refused or unanswered, %s; rate index %llu, binding status %llx (0 is success), station status %llx (1 is success), time event answer %llu byte(s): status %llx id %llx unique %llx colour %llx; %llu time event notification(s), last action %llx status %llx\n',
		u64(j.steps_run), u64(refused_steps(j.failed_mask)), if j.complete { c'complete' } else { c'NOT complete' },
		u64(j.tx_ridx), u64(j.binding_status), u64(j.add_sta_status), u64(j.te_len), u64(j.te_status),
		u64(j.te_id), u64(j.te_unique), u64(j.te_color), u64(j.te_note_count), u64(j.te_note_action),
		u64(j.te_note_status))
	for step in u32(1) .. u32(7) {
		if j.failed_mask & (u32(1) << (step - 1)) != 0 {
			C.kprintf(c'iwm:   join step %llu (%s) was refused or got no answer\n', u64(step), join_step_name(step))
		}
	}
	if j.first_failed != 0 {
		C.kprintf(c'iwm:   first problem: step %llu (%s): %s\n', u64(j.first_failed),
			join_step_name(j.first_failed), failure_name(j.first_failure))
	}
}

// The authentication and association exchange: each side's statuses apart, the transmit counters,
// and what the receive path set aside, so silence can be told from frames that were heard.
fn report_assoc(nic &Nic, result AssocResult) {
	a := &nic.assoc
	t := &nic.tx
	C.kprintf(c'iwm: association: %s\n', assoc_result_name(result))
	C.kprintf(c'iwm:   authentication: %llu sent, %llu acknowledged, last: %s; answer %s (algorithm %llu, sequence %llu, status %llu)\n',
		u64(a.auth_sent), u64(a.auth_acked), if a.auth_sent == 0 { c'not sent' } else { tx_outcome_name(a.auth_tx) },
		if a.auth_seen { c'received' } else { c'NOT received' }, u64(a.auth_alg), u64(a.auth_seq),
		u64(a.auth_status))
	C.kprintf(c'iwm:   association request: %llu sent, %llu acknowledged, last: %s; answer %s (status %llu, capabilities %llx, id field %llx, id %llu)\n',
		u64(a.assoc_sent), u64(a.assoc_acked), if a.assoc_sent == 0 { c'not sent' } else { tx_outcome_name(a.assoc_tx) },
		if a.assoc_seen { c'received' } else { c'NOT received' }, u64(a.assoc_status), u64(a.assoc_caps),
		u64(a.aid_raw), u64(a.aid))
	if a.drop_seen {
		C.kprintf(c'iwm:   the access point sent %s, reason %llu\n',
			if a.drop_kind == fc_deauth { c'a deauthentication' } else { c'a disassociation' }, u64(a.drop_reason))
	}
	C.kprintf(c'iwm:   received while waiting: %llu frame(s), %llu too short, %llu flagged bad by the card, %llu not for us, %llu of another kind, %llu malformed answers\n',
		u64(a.rx_seen), u64(a.rx_short), u64(a.rx_status), u64(a.rx_not_ours), u64(a.rx_other), u64(a.rx_bad))
	C.kprintf(c'iwm:   transmit: %llu sent, %llu answered (%llu acknowledged, %llu failed), %llu without an answer, %llu refused (state %llu, size %llu, full %llu), %llu stray, %llu malformed; last status %llx, rate %llx, unacknowledged attempts %llu\n',
		u64(t.sent), u64(t.answered), u64(t.acked), u64(t.failed), u64(t.timed_out),
		u64(t.refused_state + t.refused_size + t.refused_full), u64(t.refused_state), u64(t.refused_size),
		u64(t.refused_full), u64(t.stray), u64(t.malformed), u64(t.last_status), u64(t.last_rate),
		u64(t.last_failure_frame))
}

// Join the network named in the request (the shared 104-byte layout: SSID length, password length,
// the name, then the password). An open network gets the real exchange. A secured one gets the
// REFUSAL TEST: the password is not used, the driver authenticates and associates as an open
// station, logs what the access point says (it should refuse the association), and answers "not
// supported". WPA2 is not implemented; this proves the join path against a real access point
// without claiming a connection. An open network that accepts the association is finished (see
// finish_association) and the caller then attaches the network stack (join_finish_net).
fn join_request(arg voidptr) int {
	mut data := [104]u8{}
	defer { unsafe { C.memset(&data[0], 0, 104) } } // the password is never kept
	if !usercopy.copy_from_user(unsafe { &data[0] }, u64(arg), 104) { return -14 }
	ssid_len := card_nic.frame_word(unsafe { &data[0] }, 0)
	pass_len := card_nic.frame_word(unsafe { &data[0] }, 4)
	if ssid_len == 0 || ssid_len > 32 || pass_len > 63 || (pass_len != 0 && pass_len < 8) { return -22 }
	return join_by_name(unsafe { &data[8] }, ssid_len, pass_len != 0, true)
}

// What finishing the association did: each step's outcome, the beacon timing it used, and the
// state of the data path (frame counters are in `report`).
fn report_post(nic &Nic) {
	p := &nic.post
	b := &nic.beacon
	C.kprintf(c'iwm: after the association: %llu step(s) run, %llu refused or unanswered, MAC context update %s, %s; beacon %s (interval %llu, DTIM period %llu, count %llu, waited %llu ms); keep-alive %llu s; time quota %s; data path %s\n',
		u64(p.steps_run), u64(refused_steps(p.failed_mask)),
		if p.modify { c'sent' } else { c'SKIPPED (join-bare)' },
		if p.timed { c'with the beacon timing' } else { c'WITHOUT beacon timing' },
		if b.seen { c'heard' } else { c'NOT heard' }, u64(b.interval), u64(b.dtim_period),
		u64(b.dtim_count), u64(p.beacon_waited), u64(p.keep_alive_s),
		if p.quota_skipped { c'not sent (the firmware shares time itself)' } else { c'sent' },
		if p.up { c'UP' } else { c'NOT started' })
	for step in u32(1) .. u32(5) {
		if p.failed_mask & (u32(1) << (step - 1)) != 0 {
			C.kprintf(c'iwm:   step %llu (%s) was refused or got no answer\n', u64(step), post_step_name(step))
		}
	}
	if p.first_failed != 0 && nic.failure != .none {
		C.kprintf(c'iwm:   first problem: step %llu (%s): %s\n', u64(p.first_failed),
			post_step_name(p.first_failed), failure_name(nic.failure))
	}
}

// The address line of `report`: asks the stack now (the lease may have changed since the poll
// last looked) and says which of the three cases it is. Not asked, asked without an answer, and
// answered each have their own wording.
fn report_lease() {
	card_lease_lock.acquire()
	card_lock.acquire()
	attached := card_net_attached
	had_lease := card_lease.state == .leased
	after_ms := card_lease.lease_after_ms()
	card_lock.release()
	if !attached {
		C.kprintf(c'iwm: address: not asked (this driver has not handed the interface to the network stack)\n')
	} else {
		held, have := lease_ask()
		card_lock.acquire()
		waited_ms := card_lease.waited_ms(devcore.now_ns())
		card_lock.release()
		if !held {
			C.kprintf(c'iwm: address: not ours (another driver holds the network stack; this driver\'s data path is still up)\n')
		} else if have {
			C.kprintf(c'iwm: address: ')
			put_lease()
			if after_ms != 0 { C.kprintf(c' (first seen %llu ms after the link came up)', after_ms) }
			C.kprintf(c'\n')
		} else if had_lease {
			C.kprintf(c'iwm: address: LOST (a lease was seen %llu ms after the link came up; the stack now reports none)\n', after_ms)
		} else {
			C.kprintf(c'iwm: address: none yet, asked for %llu ms\n', waited_ms)
		}
	}
	card_lease_lock.release()
}

// The data path's counters, for the `report` command and a person asking "is it working?". Reads
// them under the card lock, so a poll cannot change them half way.
fn report_data() {
	report_lease()
	card_lock.acquire()
	d := &card_nic.data
	t := &card_nic.tx
	C.kprintf(c'iwm: data path %s%s; stack %s; sends refused while the card was busy %llu\n',
		if d.up { c'UP' } else { c'down' }, if d.dropped { c' (dropped by the access point)' } else { c'' },
		if card_net_attached { c'attached' } else { c'not attached' }, u64(card_send_busy))
	C.kprintf(c'iwm:   transmit: %llu queued, %llu answered (%llu acknowledged, %llu failed), %llu reaped unanswered, %llu keep-alive, refused: %llu no slot, %llu too short, %llu too big, %llu wrong source, %llu not up\n',
		u64(d.tx_queued), u64(t.answered), u64(t.acked), u64(t.failed), u64(d.tx_reaped), u64(d.tx_keepalive),
		u64(d.tx_no_slot), u64(d.tx_short), u64(d.tx_oversize), u64(d.tx_source), u64(d.tx_not_up))
	C.kprintf(c'iwm:   receive: %llu notification(s), %llu converted, %llu taken by the stack, %llu refused by it, %llu duplicates, %llu ring full, %llu too short, %llu flagged bad, %llu beacons, %llu control, %llu other management\n',
		u64(d.rx_frames), u64(d.rx_queued), u64(d.rx_taken), u64(d.rx_refused), u64(d.rx_duplicate),
		u64(d.rx_ring_full), u64(d.rx_short), u64(d.rx_status), u64(d.rx_beacons), u64(d.rx_ctrl),
		u64(d.rx_mgmt_other))
	mut set_aside := u32(0)
	for i in 1 .. rx_drop_kinds { set_aside += d.rx_drop[i] }
	C.kprintf(c'iwm:   %llu data frame(s) set aside by the converter; by reason:', u64(set_aside))
	for i in 1 .. rx_drop_kinds {
		if d.rx_drop[i] != 0 { C.kprintf(c' %s %llu', rx_drop_name(unsafe { RxDrop(i) }), u64(d.rx_drop[i])) }
	}
	C.kprintf(c'\n')
	card_lock.release()
}

// Attach to the network stack after a successful join, outside the card's claim: attaching starts
// DHCP, whose first frame comes straight back into send(), which must find the card free.
fn join_finish_net() {
	if !card_attach_pending { return }
	card_attach_pending = false
	previous := inet.owner()
	if previous != inet.driver_none {
		C.kprintf(c'iwm: the network stack is held by driver %llu: taking it over\n', u64(previous))
	}
	if inet.attach(unsafe { &card_nic.mac }, inet.driver_iwm) {
		card_lease_lock.acquire()
		card_lock.acquire()
		card_lease.start(devcore.now_ns())
		card_lock.release()
		card_lease_lock.release()
		card_net_attached = true
		inet.set_link(inet.driver_iwm, true)
		C.kprintf(c'iwm: attached to the network stack, link up, waiting for a DHCP lease\n')
	} else {
		C.kprintf(c'iwm: the network stack refused the interface; the association is kept but nothing can use it\n')
		card_lock.acquire()
		card_nic.data_stop()
		card_lock.release()
	}
}

// The join itself, for a request from the ioctl (a password was supplied: `with_password`) or from
// a line written to the device (`refusal-test NAME` says so by name). The password is never used.
// The request is refused, by name in the log, when the network's security is not what the caller
// declared: an open network is joined, a secured one is only ever given the refusal test.
fn join_by_name(ssid &u8, ssid_len u32, with_password bool, modify bool) int {
	if !card_up || !card_radio { return -100 }
	if card_nic.scan.active { return -16 }
	mut found := -1
	for i in 0 .. card_nic.scan.count {
		net := &card_nic.scan.networks[i]
		if u32(net.ssid_len) != ssid_len { continue }
		mut same := true
		for k in 0 .. int(ssid_len) {
			if net.ssid[k] != unsafe { ssid[k] } { same = false }
		}
		if same && (found < 0 || net.rssi > card_nic.scan.networks[found].rssi) { found = i }
	}
	if found < 0 {
		C.kprintf(c'iwm: join refused: no network of that name was heard in the last scan (scan again from Settings, or reboot)\n')
		return -2
	}
	card_join_net = card_nic.scan.networks[found]
	if card_join_net.secure != with_password {
		C.kprintf(c'iwm: join refused: that network is %s; %s\n',
			if card_join_net.secure { c'secured' } else { c'open' },
			if card_join_net.secure { c'ask for the refusal test with "refusal-test NAME"' } else { c'use "join NAME"' })
		return -22
	}
	refusal_test := card_join_net.secure
	mut name := [33]u8{}
	printable_ssid(&card_join_net, &name[0])
	C.kprintf(c'iwm: join request for "%.*s" on channel %llu (%s)%s\n', i32(card_join_net.ssid_len),
		&name[0], u64(card_join_net.channel), if card_join_net.secure { c'secured' } else { c'open' },
		if refusal_test { c': REFUSAL TEST, the password is ignored and the exchange is sent as an open network' } else { c'' })
	// One join per image start: an earlier join leaves contexts in the firmware that nothing removes.
	if card_nic.join_active {
		C.kprintf(c'iwm: an earlier join is still held by the firmware: restarting the card first\n')
		radio_off()
		if !bring_up() { return -5 }
	}
	_ = card_nic.join_contexts(&card_join_net)
	report_join(&card_nic)
	if !card_nic.join.complete { return -5 }
	result := card_nic.associate(&card_join_net)
	report_assoc(&card_nic, result)
	if refusal_test {
		if result == .associated {
			C.kprintf(c'iwm: UNEXPECTED: a secured network accepted an association with no key; nothing is attached to it\n')
		}
		return -95
	}
	if result == .associated {
		// Tell the firmware it is associated, set the power and multicast state, and start the
		// data path. The stack is attached by the caller once the card has been let go.
		ok := card_nic.finish_association(&card_join_net, modify)
		report_post(&card_nic)
		if !ok { return -5 }
		card_attach_pending = true
		return 0
	}
	return match result {
		.associated { 0 }
		.auth_unanswered, .assoc_unanswered, .auth_not_acked, .assoc_not_acked { -110 }
		.auth_rejected, .assoc_rejected { -13 }
		else { -5 }
	}
}

// ---- /dev/wlan0 -----------------------------------------------------------------

struct WifiNode {
pub mut:
	stat     stat.Stat
	refcount int
	l        klock.Lock
	event    eventstruct.Event
	status   int
	can_mmap bool
}

fn (mut d WifiNode) read(_ voidptr, _ voidptr, _ u64, _ u64) ?i64 {
	errno.set(errno.enotsup)
	return none
}

// A line written to the device joins a network by name. This exists so a build whose Settings
// cannot join (the release image's) can still exercise the join from a Terminal, and so a join
// can be asked for without the desktop: `echo "join NAME" > /dev/wlan0` for an open network,
// `echo "refusal-test NAME" > /dev/wlan0` for a secured one (see join_by_name). The shell's
// "write error" for the refusal test is expected: that answer is -95, "not supported". The result
// is in /proc/bootlog, which is where to look.
fn (mut d WifiNode) write(_ voidptr, buf voidptr, _ u64, count u64) ?i64 {
	if count == 0 || count > 64 {
		errno.set(errno.einval)
		return none
	}
	mut text := [64]u8{}
	unsafe { C.memcpy(&text[0], buf, count) }
	command, start, length := parse_join_command(unsafe { &text[0] }, u32(count))
	if command == .invalid {
		C.kprintf(c'iwm: write to /dev/wlan0 refused: expected "join NAME" (open network), "join-bare NAME", "refusal-test NAME" (secured) or "report", one line\n')
		errno.set(errno.einval)
		return none
	}
	if command == .report {
		report_data()
		return i64(count)
	}
	acpisync.acquire(card_gate, 0xffff)
	defer { acpisync.signal(card_gate) }
	if card_device == unsafe { nil } {
		errno.set(errno.enodev)
		return none
	}
	card_claim()
	// The card is let go before the stack is attached (see join_finish_net).
	defer {
		card_release()
		join_finish_net()
	}
	if card_up { _ = card_nic.settle_scan() }
	result := join_by_name(unsafe { &text[start] }, length, command == .refusal_test, command != .open_bare)
	if result < 0 {
		errno.set(u64(-result))
		return none
	}
	return i64(count)
}

fn (mut d WifiNode) grow(_ voidptr, _ u64) ? {
	errno.set(errno.eperm)
	return none
}

fn (mut d WifiNode) mmap(_ voidptr, _ u64, _ int) voidptr { return unsafe { nil } }

fn (mut d WifiNode) unref(_ voidptr) ? { katomic.dec(mut &d.refcount) }

fn (mut d WifiNode) link(_ voidptr) ? { katomic.inc(mut &d.stat.nlink) }

fn (mut d WifiNode) unlink(_ voidptr) ? { katomic.dec(mut &d.stat.nlink) }

// The ioctls of the shared Wi-Fi ABI. What this driver does not do answers by
// name (-95, not supported) rather than falling through to a generic error:
// joining a network is not implemented, and the desktop is told so.
fn (mut d WifiNode) ioctl(handle voidptr, request u64, arg voidptr) ?int {
	acpisync.acquire(card_gate, 0xffff)
	defer { acpisync.signal(card_gate) }
	if card_device == unsafe { nil } {
		errno.set(errno.enodev)
		return none
	}
	card_claim()
	defer {
		card_release()
		join_finish_net()
	}
	// A scan the poll found out of time is stopped here, where commands may sleep.
	if card_up { _ = card_nic.settle_scan() }
	mut result := 0
	match request {
		0x5700 {
			mut data := [256]u8{}
			card_nic.pack_wlan_status(WlanView{ firmware_missing: card_fw_missing, radio: card_radio,
				connected: card_nic.data.up && !card_nic.data.dropped }, unsafe { &data[0] })
			if !usercopy.copy_to_user(u64(arg), unsafe { &data[0] }, 256) { result = -14 }
		}
		0x5702 {
			card_radio = true
			if !card_up && !bring_up() { result = if card_fw_missing { -2 } else { -5 } }
		}
		0x5703 { result = join_request(arg) }
		0x5704 {
			radio_off()
			card_radio = false
		}
		0x5705 {
			mut data := [4]u8{}
			if !usercopy.copy_from_user(unsafe { &data[0] }, u64(arg), 4) {
				result = -14
			} else if data[0] > 1 || data[1] != 0 || data[2] != 0 || data[3] != 0 {
				result = -22
			} else if data[0] == 1 {
				card_radio = true
				if !card_up && !bring_up() { result = if card_fw_missing { -2 } else { -5 } }
			} else {
				radio_off()
				card_radio = false
			}
		}
		0x5706 {
			if !card_up || !card_radio {
				result = -100
			} else if card_nic.scan.active || card_nic.data.up {
				// A scan would leave the channel the link is on, and the desktop allows scanning
				// while connected: the driver refuses by name rather than dropping the link.
				result = -16
			} else if !card_nic.start_scan() {
				result = if card_nic.failure.path_broken() { -5 } else { -11 }
			}
		}
		0x5707 {
			mut data := [1552]u8{}
			card_nic.pack_wlan_networks(unsafe { &data[0] })
			if !usercopy.copy_to_user(u64(arg), unsafe { &data[0] }, 1552) { result = -14 }
		}
		else { return resource.default_ioctl(handle, request, arg) }
	}
	if result < 0 {
		errno.set(u64(-result))
		return none
	}
	return 0
}
