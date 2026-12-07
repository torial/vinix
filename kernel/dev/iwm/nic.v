// SPDX-License-Identifier: ISC
// Bring-up of an Intel 7000-series Wi-Fi card, up to the point where its
// firmware reports "alive". Sequences follow OpenBSD's if_iwm.c (ISC):
// iwm_prepare_card_hw, iwm_apm_init, iwm_nic_init, iwm_stop_device.
//
// Everything that touches the chip goes through Hardware, so the same code
// runs against the real card and against the register model in tests/iwm.
module iwm

pub struct Hardware {
pub:
	cookie  voidptr
	read    fn (voidptr, u32) u32  = unsafe { nil }
	write   fn (voidptr, u32, u32) = unsafe { nil }
	write8  fn (voidptr, u32, u8)  = unsafe { nil }
	clock   fn (voidptr) u64       = unsafe { nil }
	delay   fn (voidptr, u32)      = unsafe { nil }
	barrier fn ()                  = unsafe { nil }
}

// Memory the card reads or writes, carved from one DMA-safe allocation.
pub struct Region {
pub mut:
	virt  &u8 = unsafe { nil }
	bus   u64
	bytes u64
}

pub struct Pool {
pub mut:
	virt  &u8 = unsafe { nil }
	bus   u64
	bytes u64
	used  u64
}

// Hand out the next aligned, zeroed piece of the pool. The pool's start must be
// aligned to at least the largest alignment asked for; asking for more than the
// pool has left is refused rather than wrapped.
pub fn (mut p Pool) carve(bytes u64, align u64) ?Region {
	if bytes == 0 || align == 0 || align & (align - 1) != 0 { return none }
	start := (p.bus + p.used + align - 1) & ~(align - 1)
	offset := start - p.bus
	if offset + bytes > p.bytes || offset + bytes < offset { return none }
	p.used = offset + bytes
	unsafe { C.memset(p.virt + offset, 0, bytes) }
	return Region{
		virt:  unsafe { p.virt + offset }
		bus:   start
		bytes: bytes
	}
}

// Where startup stopped, and why. The platform layer prints these; nothing in
// here is allowed to hide a failure behind a default.
pub enum Stage {
	idle
	hardware_ready
	apm_started
	nic_initialised
	firmware_uploaded
	cpu_released
	alive
	queue_ready // post-alive done: the command queue is live
	nvm_read    // the card's MAC address is known
	calibrated  // the INIT image reported its calibration complete
	configured  // the REGULAR image has been configured (M3)
	scanned     // a scan ran to its completion notification
}

pub enum Failure {
	none
	not_ready          // the card never reported "NIC ready"
	clock_timeout      // MAC clock did not stabilise after init-done
	nic_lock_timeout   // the card would not wake for register access
	out_of_memory      // the DMA pool was too small
	firmware_unusable  // parser refused, or a section is too large
	chunk_timeout      // a firmware chunk never reported its DMA done
	alive_timeout      // firmware was released but never answered
	alive_bad_status   // firmware answered, but not with "OK"
	hardware_error     // the card flagged a hardware or firmware error
	command_timeout    // a host command got no answer
	command_failed     // the firmware answered a host command with its failure flag
	command_refused    // the command could not be queued (too large, or one is already pending)
	response_malformed // an answer arrived whose contents do not make sense
	nvm_invalid        // the NVM data read back is not usable (for instance a bad MAC)
	calib_timeout      // the INIT image never reported its calibration complete
	scan_timeout       // a scan started but never reported completion
	no_channel_list    // the NVM held no usable channel list, so there is nothing to scan
	unsupported_firmware // this firmware needs a layout the driver does not implement
	scan_abort_timeout // firmware never confirmed the scan stopped
	join_target_invalid  // the network named for a join cannot be joined (channel or address impossible)
	join_not_ready       // a join was asked for before configuration, or while a scan runs
	join_already_active  // the contexts of an earlier join are still set up; stop the card first
}

// PCI COMMAND register bits the card needs. Memory decoding lets the CPU reach
// its registers; bus mastering lets the card read firmware and write
// notifications in host memory (without it a DMA starts and never completes,
// which is exactly how the first test on real hardware failed); the legacy
// interrupt is disabled because this driver polls. I/O decoding is not used.
// update_command(clear, set) clears first, then sets.
pub const pci_command_clear = u16(1) // I/O space
pub const pci_command_set = u16(2) | u16(4) | (u16(1) << 10)

pub fn pci_command_for_polling(command u16) u16 {
	return (command & ~pci_command_clear) | pci_command_set
}

pub struct Nic {
pub mut:
	hw    Hardware
	pool  Pool
	locks int

	hw_rev         u32
	phy_config     u32
	cmd_queue      u32
	host_int_quirk bool // 7260/3160: extra interrupt-coalescing and oscillator steps

	rx_desc Region
	rx_stat Region
	rx_bufs Region
	kw      Region
	tx_desc Region
	fw_dma  Region
	rx_cur  int

	// M2c: the scheduler's byte-count table, the command slots, and a copy of the
	// last command answer (the receive buffer it arrived in is reused).
	sched     Region
	cmd_bufs  Region
	resp      Region
	fw_flags  u32 // TLV flags of the loaded firmware (byte-count table layout)
	cmd_cur   u32 // next command slot
	// The one command in flight. One at a time keeps the matching strict.
	pend_active bool
	pend_done   bool
	pend_failed bool
	pend_idx    u32
	pend_code   u8
	resp_len    u32
	// Answers that did not match the command in flight, and why they are counted.
	stray_responses u32
	rx_restocks     u32
	// Seen as unsolicited notifications from the firmware.
	init_complete_seen bool
	phy_db_notifs      u32
	error_notifs       u32
	last_error_type    u32
	// Results.
	sched_base_reg u32 // what the scheduler register says; compared with the alive notification
	radio_enabled  bool // the radio switch allows transmitting (CSR_GP_CNTRL bit 27 set)
	radio_blocked  bool // the last start-up read the switch as blocking the radio: the card is idle, not booting
	nvm_bytes      u32
	nvm_status     u16
	mac            [6]u8
	commands_sent  u32
	last_cmd_code  u8
	calib_flow     u32 // default calibration triggers for the image being run
	calib_event    u32

	stage   Stage
	failure Failure

	// Reported by the alive notification.
	alive_status      u16
	alive_payload_len u32
	error_table       u32
	log_table         u32
	sched_base        u32
	umac_error_table  u32
	notifications     u32 // other notifications seen while waiting
	last_notification u8

	// M3: the PHY database and channel list from the INIT image, then the scan.
	phy_db         PhyDb
	nvm_sku        u16
	nvm_version    u16
	nvm_radio_cfg  u16
	chan_flags     [nvm_channel_count]u16
	chan_ok        bool // the SW section was read and its channel list parsed
	chan_failure   Failure
	aux_ring       Region
	data_rings     [tx_data_queues]Region // station queues 5..8: descriptor rings (M4)
	tx_bufs        Region                 // frame slots for the first station queue
	large_bufs     Region
	large_cur      u32
	pend_group     u8
	lenient_misses u32
	cfg            ConfigReport
	join           JoinReport
	join_active    bool // a MAC context (and what hangs on it) may exist in the firmware
	assoc          AssocReport
	// After the association: the beacon heard from the access point (its timing goes into the MAC
	// context), the commands sent once the association id was known, and the data path itself.
	beacon         BeaconInfo
	post           PostReport
	data           DataState
	rx_stamp       u32  // the device timestamp of the latest receive PHY notification
	fw_quota_v2    bool // the firmware's TIME_QUOTA command has the low-latency word (API bit 38)
	fw_dynamic_quota bool // the firmware divides time between bindings itself (capability bit 44)
	// M4 transmit: the next slot of station queue 5, the slots still waiting for their answer
	// (bit per slot), the slot the caller is waiting on, and the rate every frame is sent at.
	tx                  TxReport
	tx_cur              u32
	tx_busy             u32
	tx_wait_idx         u32 = 0xffffffff
	tx_wait_done        bool
	tx_rate_n_flags     u32
	station_queue_ready bool // the four station queues were enabled and their ring cursor is at 0
	scan           ScanState
	scan_idle_frames u32 // scan notifications that arrived while no scan ran
	scan_capa      u32 // how many channels the firmware can scan in one request
	scan_last_antenna u32

	// Progress counters, kept so a failed run can say how far it got.
	sections_loaded u32
	chunks_loaded   u32
	bytes_loaded    u32
	// How each chunk was seen to finish: the card's own status bits, or the
	// data read back out of its memory. Kept so a log can say which one worked.
	done_by_status   u32
	done_by_readback u32

	// Registers captured when a step fails.
	snap_int    u32
	snap_fh_int u32
	snap_gp     u32
	snap_reset  u32
	snap_tx_sts u32
	// The firmware's own account of a crash, read from its error table.
	fw_err    [fw_err_words]u32
	fw_err_ok bool
}

fn (n &Nic) rd(reg u32) u32 { return n.hw.read(n.hw.cookie, reg) }

fn (n &Nic) wr(reg u32, value u32) { n.hw.write(n.hw.cookie, reg, value) }

fn (n &Nic) delay(us u32) { n.hw.delay(n.hw.cookie, us) }

fn (n &Nic) setbits(reg u32, bits u32) { n.wr(reg, n.rd(reg) | bits) }

fn (n &Nic) clrbits(reg u32, bits u32) { n.wr(reg, n.rd(reg) & ~bits) }

// Wait for (reg & mask) == (bits & mask), looking every 10 microseconds.
fn (n &Nic) poll_bit(reg u32, bits u32, mask u32, timeout_us u32) bool {
	mut left := timeout_us
	for {
		if n.rd(reg) & mask == bits & mask { return true }
		if left < 10 { return false }
		left -= 10
		n.delay(10)
	}
	return false
}

fn (mut n Nic) snapshot() {
	n.snap_int = n.rd(csr_int)
	n.snap_fh_int = n.rd(csr_fh_int_status)
	n.snap_gp = n.rd(csr_gp_cntrl)
	n.snap_reset = n.rd(csr_reset)
	n.snap_tx_sts = n.rd(fh_tssr_tx_status)
}

fn (mut n Nic) fail(why Failure) bool {
	n.failure = why
	n.snapshot()
	if why == .hardware_error && !n.fw_err_ok { n.capture_fw_error() }
	return false
}

// Read the firmware's error table, if the alive notification told us where it
// is. Best effort: if the card will not wake or the address is implausible
// nothing is stored and fw_err_ok stays false, so the log says "not read"
// instead of printing zeros that look like an empty table.
fn (mut n Nic) capture_fw_error() {
	if n.error_table == 0 || n.error_table & 3 != 0 { return }
	if !n.nic_lock() { return }
	n.wr(hbus_targ_mem_raddr, n.error_table)
	for i in 0 .. fw_err_words {
		n.fw_err[i] = n.rd(hbus_targ_mem_rdat)
	}
	n.nic_unlock()
	n.fw_err_ok = true
}

// The card sleeps between accesses; ask it to stay awake before touching
// peripheral registers or SRAM, and let it sleep again afterwards.
fn (mut n Nic) nic_lock() bool {
	if n.locks > 0 {
		n.locks++
		return true
	}
	n.setbits(csr_gp_cntrl, gp_cntrl_mac_access_req)
	if n.poll_bit(csr_gp_cntrl, gp_cntrl_mac_access_en,
		gp_cntrl_mac_clock_ready | gp_cntrl_going_to_sleep, 150000) {
		n.locks++
		return true
	}
	return false
}

fn (mut n Nic) nic_unlock() {
	if n.locks > 0 {
		n.locks--
		if n.locks == 0 { n.clrbits(csr_gp_cntrl, gp_cntrl_mac_access_req) }
	}
}

// Peripheral registers are reached through an address/data window and need the
// lock held. Callers that forget get a clear refusal, not a silent write.
fn (n &Nic) prph_read(addr u32) u32 {
	n.wr(hbus_targ_prph_raddr, (addr & 0x000fffff) | (u32(3) << 24))
	n.hw.barrier()
	return n.rd(hbus_targ_prph_rdat)
}

fn (n &Nic) prph_write(addr u32, value u32) {
	n.wr(hbus_targ_prph_waddr, (addr & 0x000fffff) | (u32(3) << 24))
	n.hw.barrier()
	n.wr(hbus_targ_prph_wdat, value)
}

fn (mut n Nic) prph_set_mask(reg u32, bits u32, keep u32) bool {
	if !n.nic_lock() { return false }
	n.prph_write(reg, (n.prph_read(reg) & keep) | bits)
	n.nic_unlock()
	return true
}

fn (mut n Nic) prph_set(reg u32, bits u32) bool { return n.prph_set_mask(reg, bits, ~u32(0)) }

fn (mut n Nic) prph_clear(reg u32, bits u32) bool { return n.prph_set_mask(reg, 0, ~bits) }

// Is the card ready to be driven? Asks it to become so, if not.
fn (mut n Nic) set_hw_ready() bool {
	n.setbits(csr_hw_if_config, hw_if_config_nic_ready)
	ready := n.poll_bit(csr_hw_if_config, hw_if_config_nic_ready, hw_if_config_nic_ready,
		hw_ready_timeout_us)
	if ready { n.setbits(csr_mbox_set, mbox_set_os_alive) }
	return ready
}

fn (mut n Nic) prepare_card() bool {
	if n.set_hw_ready() { return true }
	n.setbits(csr_dbg_link_pwr_mgmt, reset_link_pwr_mgmt_disabled)
	n.delay(1000)
	mut waited := u32(0)
	for _ in 0 .. 10 {
		n.setbits(csr_hw_if_config, hw_if_config_prepare)
		for waited < 150000 {
			if n.set_hw_ready() { return true }
			n.delay(200)
			waited += 200
		}
		waited = 0
		n.delay(25000)
	}
	return false
}

// Power the card up to its active state (D0A). Does not load or start any
// firmware.
fn (mut n Nic) apm_init() bool {
	// 7000 family: disable the L0S exit timer (platform NMI workaround).
	n.setbits(csr_gio_chicken_bits, gio_chicken_dis_l0s_exit_timer)
	n.setbits(csr_gio_chicken_bits, gio_chicken_l1a_no_l0s_rx)
	n.setbits(csr_dbg_hpet_mem, dbg_hpet_mem_val)
	n.setbits(csr_hw_if_config, hw_if_config_hap_wake_l1a)
	// The reference enables L0S only when the BIOS left L1 ASPM off. The
	// platform layer turns ASPM off entirely, so L0S stays disabled here.
	n.clrbits(csr_gio_reg, gio_reg_l0s_enabled)
	n.setbits(csr_gp_cntrl, gp_cntrl_init_done)
	if !n.poll_bit(csr_gp_cntrl, gp_cntrl_mac_clock_ready, gp_cntrl_mac_clock_ready, 25000) {
		return n.fail(.clock_timeout)
	}
	if n.host_int_quirk {
		// Read twice, set a bit, read twice again: the hardware wants it so.
		if n.nic_lock() {
			_ = n.prph_read(osc_clk)
			_ = n.prph_read(osc_clk)
			n.nic_unlock()
		}
		if !n.prph_set(osc_clk, osc_clk_force_control) { return n.fail(.nic_lock_timeout) }
		if n.nic_lock() {
			_ = n.prph_read(osc_clk)
			_ = n.prph_read(osc_clk)
			n.nic_unlock()
		}
	}
	// 7000 family: enable the DMA clock, disable L1-Active, clear a stale
	// RF-kill interrupt in APMG.
	if n.nic_lock() {
		n.prph_write(apmg_clk_en, apmg_clk_dma_clk_rqt)
		n.nic_unlock()
	}
	n.delay(20)
	if !n.prph_set(apmg_pcidev_stt, apmg_pcidev_stt_l1_act_dis) { return n.fail(.nic_lock_timeout) }
	if n.nic_lock() {
		n.prph_write(apmg_rtc_int_stt, apmg_rtc_int_stt_rfkill)
		n.nic_unlock()
	}
	return true
}

fn (mut n Nic) apm_stop() {
	n.setbits(csr_dbg_link_pwr_mgmt, reset_link_pwr_mgmt_disabled)
	n.setbits(csr_hw_if_config, hw_if_config_prepare | hw_if_config_enable_pme)
	n.delay(1000)
	n.clrbits(csr_dbg_link_pwr_mgmt, reset_link_pwr_mgmt_disabled)
	n.delay(5000)
	n.setbits(csr_reset, reset_stop_master)
	_ = n.poll_bit(csr_reset, reset_master_disabled, reset_master_disabled, 100)
	n.clrbits(csr_gp_cntrl, gp_cntrl_init_done)
}

fn (n &Nic) disable_interrupts() {
	n.wr(csr_int_mask, 0)
	n.wr(csr_int, ~u32(0))
	n.wr(csr_fh_int_status, ~u32(0))
}

// Reset the chip and bring up its power state. After this the card can be
// given a firmware, but nothing is running on it.
pub fn (mut n Nic) start_hw() bool {
	n.failure = .none
	n.stage = .idle
	if !n.prepare_card() { return n.fail(.not_ready) }
	n.stage = .hardware_ready
	n.wr(csr_reset, reset_sw_reset)
	n.delay(5000)
	if !n.apm_init() { return false }
	n.stage = .apm_started
	return true
}

// Put the card back to sleep: stop its DMA, drop the power-state request, and
// reset it. Safe to call in any state, and more than once.
pub fn (mut n Nic) stop_device() {
	n.disable_interrupts()
	if n.nic_lock() {
		n.prph_write(scd_txfact, 0)
		for chnl in u32(0) .. u32(fh_tcsr_chnl_num) {
			n.wr(fh_tcsr_tx_config(chnl), 0)
			for _ in 0 .. 200 {
				if n.rd(fh_tssr_tx_status) & fh_tssr_tx_status_idle(chnl) != 0 { break }
				n.delay(20)
			}
		}
		n.nic_unlock()
	}
	n.disable_rx_dma()
	if n.nic_lock() {
		n.prph_write(apmg_clk_dis, apmg_clk_dma_clk_rqt)
		n.nic_unlock()
	}
	n.delay(5)
	n.clrbits(csr_gp_cntrl, gp_cntrl_mac_access_req)
	n.locks = 0
	n.apm_stop()
	n.wr(csr_reset, reset_sw_reset)
	n.delay(5000)
	n.disable_interrupts()
	_ = n.prepare_card()
	n.stage = .idle
}

fn (mut n Nic) disable_rx_dma() {
	if n.nic_lock() {
		n.wr(fh_mem_rcsr_chnl0_config, 0)
		for _ in 0 .. 1000 {
			if n.rd(fh_mem_rssr_rx_status) & fh_rssr_chnl0_rx_status_idle != 0 { break }
			n.delay(10)
		}
		n.nic_unlock()
	}
}
