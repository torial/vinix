// SPDX-License-Identifier: ISC
// Attaches the Intel 7260 bring-up code to Vinix's PCI layer. For now it does
// one thing: start the card, run the firmware's INIT image to "alive", log what
// happened to /proc/bootlog, and put the card back to sleep. It joins no
// network and attaches no interface, so it cannot disturb the wired one.
@[has_globals]
module iwm

import devcore
import dma
import fwload
import memory
import x86.kio

__global (
	card_device &devcore.Device = unsafe { nil }
	card_regs   u64
	card_pool   dma.Buffer
	card_nic    Nic
	card_image  &fwload.Image = unsafe { nil }
	// The parsed firmware borrows its bytes from card_image, so the two live and
	// die together: card_fw is cleared whenever card_image is released. A global
	// (rather than a local whose address is taken) keeps it off the heap, which
	// the kernel never frees.
	card_fw Firmware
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
	devcore.register_driver(devcore.Driver{
		name:     'iwm'
		bus:      .pci
		matches:  card_matches
		probe:    card_probe
		remove:   card_remove
		shutdown: card_shutdown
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
		.queue_ready { c'command queue ready, before reading the MAC address' }
		.nvm_read { c'MAC address read, before calibration finished' }
		.calibrated { c'INIT calibration complete' }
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
}

// INIT image: boot it, set up the command queue, read the MAC address, run the
// calibration. Then restart the card and boot the REGULAR image, which is the
// one that will do the radio work. Stops at the first step that fails and says
// which.
fn run_card() {
	if !card_nic.boot(&card_fw, .init) {
		report_failure(c'INIT', &card_nic)
		return
	}
	report_alive(c'INIT', &card_nic)
	if !card_nic.run_init_commands() {
		report_failure(c'INIT', &card_nic)
		return
	}
	report_commands(&card_nic)
	if !card_nic.radio_enabled { return }
	card_nic.stop_device()
	if !card_nic.boot(&card_fw, .regular) {
		report_failure(c'REGULAR', &card_nic)
		return
	}
	report_alive(c'REGULAR', &card_nic)
	if !card_nic.post_alive() {
		report_failure(c'REGULAR', &card_nic)
		return
	}
	C.kprintf(c'iwm: REGULAR firmware alive with its command queue ready (queue %llu)\n',
		u64(card_nic.cmd_queue))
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
	card_fw = load_firmware() or { return true }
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
	C.kprintf(c'iwm: hardware revision %08llx; starting INIT firmware\n', u64(bus_read(unsafe { nil },
		csr_hw_rev)))
	run_card()
	card_nic.stop_device()
	// The image was only borrowed by the parsed views, and nothing runs on the
	// card now, so let go of both. The binding stays so the card stays owned.
	card_fw = Firmware{}
	fwload.release(card_image)
	card_image = unsafe { nil }
	return true
}

fn card_shutdown(mut dev devcore.Device) {
	if card_device != unsafe { nil } { card_nic.stop_device() }
}

fn card_remove(mut dev devcore.Device) {
	if card_device == unsafe { nil } { return }
	card_nic.stop_device()
	dma.free_buffer(mut dev, card_pool)
	card_pool = dma.Buffer{}
	if card_image != unsafe { nil } {
		card_fw = Firmware{}
		fwload.release(card_image)
		card_image = unsafe { nil }
	}
	card_device = unsafe { nil }
}
