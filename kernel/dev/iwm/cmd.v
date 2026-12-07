// SPDX-License-Identifier: ISC
// After "alive": the transmit scheduler, host commands and what they fetch.
// Follows OpenBSD's if_iwm.c: iwm_post_alive, iwm_enable_ac_txq, iwm_send_cmd,
// iwm_cmd_done, iwm_update_sched, iwm_nvm_read_chunk, iwm_parse_nvm_data (7000
// family) and iwm_run_init_mvm_ucode. Polled, one command at a time.
//
// Deliberate differences from the reference, each written down so a hardware
// result can be read against them:
//   - iwm_ict_reset is not called: the interrupt cause table only matters to a
//     driver that takes interrupts, and this one polls.
//   - iwm_sf_config (smart FIFO) is not sent during INIT; it configures power
//     behaviour that INIT's calibration does not need.
//   - The NVM read asks for the HW section's first 2 KiB only, which holds the
//     MAC address; the other sections are for channel lists and are not needed
//     until scanning.
module iwm

fn store_half(buffer &u8, offset u32, value u16) {
	unsafe {
		buffer[offset] = u8(value)
		buffer[offset + 1] = u8(value >> 8)
	}
}

fn store_word(buffer &u8, offset u32, value u32) {
	unsafe {
		buffer[offset] = u8(value)
		buffer[offset + 1] = u8(value >> 8)
		buffer[offset + 2] = u8(value >> 16)
		buffer[offset + 3] = u8(value >> 24)
	}
}

fn load_half(buffer &u8, offset u32) u16 {
	unsafe {
		return u16(buffer[offset]) | u16(buffer[offset + 1]) << 8
	}
}

// ---- SRAM and scheduler ----------------------------------------------------

fn (mut n Nic) mem_write32(addr u32, value u32) bool {
	if !n.nic_lock() { return false }
	n.wr(hbus_targ_mem_waddr, addr)
	n.wr(hbus_targ_mem_wdat, value)
	n.nic_unlock()
	return true
}

fn (mut n Nic) mem_zero(addr u32, words u32) bool {
	if !n.nic_lock() { return false }
	n.wr(hbus_targ_mem_waddr, addr)
	for _ in 0 .. words {
		n.wr(hbus_targ_mem_wdat, 0)
	}
	n.nic_unlock()
	return true
}

// Turn the command queue on in the scheduler. The caller holds the NIC lock.
fn (mut n Nic) enable_cmd_queue() bool {
	q := n.cmd_queue
	n.wr(hbus_targ_wrptr, (q << 8) | 0)
	n.prph_write(scd_queue_status_bits(q), u32(1) << scd_queue_stts_pos_scd_act_en)
	n.prph_write(scd_aggr_sel, n.prph_read(scd_aggr_sel) & ~(u32(1) << q))
	n.prph_write(scd_queue_rdptr(q), 0)
	offset := n.sched_base + scd_context_queue_offset(q)
	if !n.mem_write32(offset, 0) { return false }
	window := ((frame_limit << scd_ctx_reg2_win_size_pos) & u32(0x7f)) |
		((frame_limit << scd_ctx_reg2_frame_limit_pos) & u32(0x7f0000))
	if !n.mem_write32(offset + 4, window) { return false }
	n.prph_write(scd_queue_status_bits(q), (u32(1) << scd_queue_stts_pos_active) |
		(tx_fifo_cmd << scd_queue_stts_pos_txf) | (u32(1) << scd_queue_stts_pos_wsl) |
		scd_queue_stts_msk)
	n.prph_write(scd_en_ctrl, n.prph_read(scd_en_ctrl) | (u32(1) << q))
	return true
}

// Everything that has to happen after the firmware reports alive and before
// the host can send it a command: tell the scheduler where its byte-count
// table is, clear its context, switch on the command queue and the DMA
// channels.
pub fn (mut n Nic) post_alive() bool {
	if n.stage != .alive { return n.fail(.response_malformed) }
	if !n.nic_lock() { return n.fail(.nic_lock_timeout) }
	n.sched_base_reg = n.prph_read(scd_sram_base_addr)
	n.nic_unlock()
	// The firmware says where its scheduler context lives in two places, the
	// alive notification and this register. They should agree; if they do not
	// that is worth knowing, and the notification's value is the one used.
	words := (scd_trans_tbl_mem_upper - scd_context_mem_lower) / 4
	if !n.mem_zero(n.sched_base + scd_context_mem_lower, words) { return n.fail(.nic_lock_timeout) }
	if !n.nic_lock() { return n.fail(.nic_lock_timeout) }
	n.prph_write(scd_dram_base_addr, u32(n.sched.bus >> 10))
	n.prph_write(scd_chainext_en, 0)
	ok := n.enable_cmd_queue()
	if !ok {
		n.nic_unlock()
		return n.fail(.nic_lock_timeout)
	}
	n.prph_write(scd_txfact, 0xff)
	for chnl in u32(0) .. u32(fh_tcsr_chnl_num) {
		n.wr(fh_tcsr_tx_config(chnl), fh_tcsr_tx_config_dma_chnl_enable |
			fh_tcsr_tx_config_dma_credit_enable)
	}
	n.setbits(fh_tx_chicken_bits, fh_tx_chicken_scd_auto_retry_en)
	n.nic_unlock()
	// 7000 family: allow L1-Active again.
	if !n.prph_clear(apmg_pcidev_stt, apmg_pcidev_stt_l1_act_dis) { return n.fail(.nic_lock_timeout) }
	n.stage = .queue_ready
	return true
}

// ---- Receive: one place that understands every frame --------------------------

// What a frame from the card is. `qid` is the queue byte as the card wrote it:
// its top bit marks a notification the firmware started on its own, as opposed
// to the answer to a host command.
fn (mut n Nic) handle_frame(code u8, flags u8, idx u8, qid u8, payload &u8, plen u32) bool {
	if code == notif_alive {
		return n.take_alive(payload, plen)
	}
	// Received radio frames, their PHY info and the scan-complete notifications
	// never answer a host command, and whether the card marks them as unsolicited
	// is not something to depend on: they are told apart by their code alone.
	// While no scan runs they are stragglers (an aborted scan's last frames, the
	// idle card's own traffic): counted, and kept out of the table and out of the
	// next scan's completion flags.
	match code {
		notif_rx_phy {
			// The card's own clock at the start of the frame (a beacon's timing needs it).
			if plen >= 8 { n.rx_stamp = n.frame_word(payload, 4) }
			// While an association waits for its answer, or the data path runs, the PHY info is not
			// needed (the frame is matched by address, not by channel), so it is dropped without
			// counting as a straggler.
			if n.scan.active {
				n.scan_phy(payload, plen)
			} else if n.assoc.waiting == 0 && !n.data.up {
				n.scan_idle_frames++
			}
			return false
		}
		notif_rx_mpdu {
			if n.scan.active {
				n.scan_mpdu(payload, plen)
			} else if n.assoc.waiting != 0 {
				n.take_join_mpdu(payload, plen)
			} else if n.data.up {
				n.take_data_mpdu(payload, plen)
			} else {
				n.scan_idle_frames++
			}
			return false
		}
		notif_scan_iter_complete {
			if n.scan.active { n.scan_iter_complete(payload, plen) } else { n.scan_idle_frames++ }
			return false
		}
		notif_tx_resp {
			// The answer to a frame sent on a station queue. It names the queue it came from and
			// is matched by slot, never against the command in flight.
			n.take_tx_response(idx, qid, payload, plen)
			return false
		}
		notif_time_event {
			n.take_time_event(payload, plen)
			return false
		}
		notif_scan_offload_complete {
			if n.scan.active {
				n.scan_offload_complete(payload, plen)
			} else {
				n.scan.abort_pending = false
				n.scan_idle_frames++
			}
			return false
		}
		else {}
	}
	if qid & rx_origin_firmware == 0 {
		group := flags & 0x3f
		if n.pend_active && !n.pend_done && qid == u8(n.cmd_queue) && u32(idx) == n.pend_idx &&
			code == n.pend_code && group == n.pend_group {
			if plen > u32(n.resp.bytes) {
				n.stray_responses++
				return false
			}
			unsafe { C.memcpy(n.resp.virt, payload, plen) }
			n.resp_len = plen
			n.pend_failed = flags & cmd_flag_failed != 0
			n.pend_done = true
		} else {
			n.stray_responses++
		}
		return false
	}
	match code {
		notif_init_complete {
			n.init_complete_seen = true
		}
		notif_calib_phy_db {
			n.phy_db_notifs++
			n.phy_db_store(payload, plen)
		}
		notif_error {
			n.error_notifs++
			if plen >= 4 { n.last_error_type = n.frame_word(payload, 0) }
		}
		else {
			n.notifications++
			n.last_notification = code
		}
	}
	return false
}

// Walk the frames of one receive buffer. Returns true when the alive
// notification was among them.
fn (mut n Nic) scan_buffer(buffer &u8) bool {
	mut offset := u32(0)
	mut found := false
	for offset + 8 <= u32(rbuf_size) {
		head := n.frame_word(buffer, offset)
		if head == rx_frame_invalid || head & rx_frame_size_mask == 0 { break }
		length := head & rx_frame_size_mask
		code := unsafe { buffer[offset + 4] }
		flags := unsafe { buffer[offset + 5] }
		idx := unsafe { buffer[offset + 6] }
		qid := unsafe { buffer[offset + 7] }
		if length < 4 || offset + 4 + length > u32(rbuf_size) { break }
		if code == 0 && idx == 0 && qid == 0 { break }
		if n.handle_frame(code, flags, idx, qid, unsafe { buffer + offset + 8 }, length - 4) {
			found = true
		}
		offset += (length + 4 + rx_frame_align - 1) & ~(rx_frame_align - 1)
	}
	return found
}

// Tell the card how far we have read. It insists on a multiple of 8, and the
// reference writes the position just behind the card's own, which hands it
// nearly the whole ring again.
fn (mut n Nic) restock(closed int) {
	last := if closed == 0 { rx_queue_size - 1 } else { closed - 1 }
	n.wr(fh_rscsr_chnl0_wptr, u32(last) & ~u32(7))
	n.rx_restocks++
}

// Process every receive buffer the card has closed. A buffer is cleared once
// read, so a later, shorter frame cannot leave an older one to be mistaken for
// a second frame behind it. Returns true if the alive notification was seen.
fn (mut n Nic) poll_rx() bool {
	n.hw.barrier()
	low := unsafe { n.rx_stat.virt[0] }
	high := unsafe { n.rx_stat.virt[1] }
	closed := int((u16(high) << 8 | u16(low)) & 0xfff) & (rx_queue_size - 1)
	mut alive := false
	mut any := false
	for n.rx_cur != closed {
		buffer := unsafe { n.rx_bufs.virt + u64(n.rx_cur) * rbuf_size }
		if n.scan_buffer(buffer) { alive = true }
		unsafe { C.memset(buffer, 0, rbuf_size) }
		n.rx_cur = (n.rx_cur + 1) & (rx_queue_size - 1)
		any = true
	}
	if any { n.restock(closed) }
	return alive
}

// ---- Host commands -------------------------------------------------------------

// The scheduler's byte-count table wants an entry for every command slot, and
// it must be there before the doorbell. A command has no payload bytes beyond
// the CRC and delimiter the hardware adds.
fn (mut n Nic) update_sched(idx u32) {
	mut length := tx_crc_size + tx_delimiter_size
	if n.fw_flags & ucode_flags_dw_bc_table != 0 { length = (length + 3) / 4 }
	table := unsafe { n.sched.virt + u64(n.cmd_queue) * scd_bc_bytes_per_queue }
	store_half(table, idx * 2, u16(length))
	if idx < 64 { store_half(table, (u32(256) + idx) * 2, u16(length)) }
}

// Queue one command and wait for the firmware's answer, which is left in
// n.resp / n.resp_len. The NIC lock is held for the whole exchange, as the
// reference does on the 7000 family, so the card cannot go to sleep with a
// command in flight.
fn (mut n Nic) send_cmd(code u8, data &u8, len u32) bool {
	return n.send_cmd_ex(code, 0, data, len, false)
}

// The general form. A command with a group uses the wide 8-byte header. One
// that does not fit its 512-byte slot is built in a large buffer and described
// by the same single buffer pointer, exactly as the reference does (it does not
// split a command over several pointers). The scheduler's byte count is the
// same constant for every command, as in the reference.
//
// `lenient` is for the commands the reference sends without waiting (the PHY
// database, the thermal back-off): the answer is waited for briefly so the card
// is not put to sleep with the command in flight, but its absence is counted
// in lenient_misses, not treated as a failure. The firmware's failure flag still is.
fn (mut n Nic) send_cmd_ex(code u8, group u8, data &u8, len u32, lenient bool) bool {
	n.last_cmd_code = code
	hdr := if group == 0 { u32(cmd_header_bytes) } else { u32(cmd_header_wide_bytes) }
	total := hdr + len
	if n.pend_active || total > cmd_total_max || n.cmd_bufs.bus == 0 || n.large_bufs.bus == 0 {
		return n.fail(.command_refused)
	}
	if !n.nic_lock() { return n.fail(.nic_lock_timeout) }
	idx := n.cmd_cur
	mut buf := unsafe { n.cmd_bufs.virt + u64(idx) * cmd_slot_bytes }
	mut buf_bus := n.cmd_bufs.bus + u64(idx) * cmd_slot_bytes
	mut room := u64(cmd_slot_bytes)
	if total > cmd_slot_bytes {
		which := u64(n.large_cur & u32(large_cmd_buffers - 1))
		n.large_cur++
		buf = unsafe { n.large_bufs.virt + which * large_cmd_bytes }
		buf_bus = n.large_bufs.bus + which * large_cmd_bytes
		room = large_cmd_bytes
	}
	unsafe {
		C.memset(buf, 0, room)
		buf[0] = code
		buf[1] = group
		buf[2] = u8(idx)
		buf[3] = u8(n.cmd_queue)
		if group != 0 { store_half(buf, 4, u16(len)) } // wide header: length; reserved and version stay 0
		if len > 0 { C.memcpy(buf + hdr, data, len) }
	}
	tfd := unsafe { n.tx_desc.virt + u64(idx) * u64(tfd_bytes) }
	unsafe {
		C.memset(tfd, 0, tfd_bytes)
		tfd[tfd_num_tbs_offset] = 1
	}
	store_word(tfd, tfd_tb_offset, u32(buf_bus))
	store_half(tfd, tfd_tb_offset + 4, u16(((buf_bus >> 32) & 0xf) | (u64(total) << 4)))
	n.update_sched(idx)
	n.hw.barrier()
	n.pend_active = true
	n.pend_done = false
	n.pend_failed = false
	n.pend_idx = idx
	n.pend_code = code
	n.pend_group = group
	n.resp_len = 0
	n.cmd_cur = (idx + 1) & u32(tx_ring_count - 1)
	n.commands_sent++
	n.wr(hbus_targ_wrptr, (n.cmd_queue << 8) | n.cmd_cur)
	mut hw_error := false
	patience := if lenient { 100 } else { 1000 } // milliseconds
	for _ in 0 .. patience {
		_ = n.poll_rx()
		if n.pend_done { break }
		if n.rd(csr_int) & (int_bit_hw_err | int_bit_sw_err) != 0 {
			hw_error = true
			break
		}
		n.delay(1000)
	}
	done := n.pend_done
	failed := n.pend_failed
	n.pend_active = false
	n.nic_unlock()
	if hw_error { return n.fail(.hardware_error) }
	if !done {
		if lenient {
			n.lenient_misses++
			return true
		}
		return n.fail(.command_timeout)
	}
	if failed { return n.fail(.command_failed) }
	return true
}

// The first 32-bit word of the answer, the status most commands put there.
fn (n &Nic) resp_word() u32 {
	if n.resp_len < 4 { return 0 }
	return n.frame_word(n.resp.virt, 0)
}

fn (mut n Nic) send_bt_config() bool {
	mut body := [8]u8{}
	store_word(&body[0], 0, bt_coex_wifi)
	store_word(&body[0], 4, bt_coex_high_band_ret)
	return n.send_cmd(cmd_bt_config, &body[0], 8)
}

fn (mut n Nic) send_tx_ant_config() bool {
	mut body := [4]u8{}
	store_word(&body[0], 0, (n.phy_config & fw_phy_cfg_tx_chain) >> fw_phy_cfg_tx_chain_pos)
	return n.send_cmd(cmd_tx_ant_config, &body[0], 4)
}

fn (mut n Nic) send_phy_config() bool {
	mut body := [12]u8{}
	store_word(&body[0], 0, n.phy_config)
	store_word(&body[0], 4, n.calib_flow)
	store_word(&body[0], 8, n.calib_event)
	return n.send_cmd(cmd_phy_config, &body[0], 12)
}

// ---- NVM -----------------------------------------------------------------------

// Read the first 2 KiB of the HW section and take the MAC address from it. The
// answer is checked by nvm_read, then that the data reaches far enough to hold
// an address.
fn (mut n Nic) read_nvm_mac() bool {
	length := n.nvm_read(nvm_section_hw, 0, nvm_read_bytes) or { return false }
	if u32(length) < u32(nvm_hw_addr_offset) + 6 { return n.fail(.nvm_invalid) }
	r := n.resp.virt
	// The HW section stores the address as little-endian 16-bit words, so each
	// pair of bytes is swapped.
	at := u32(nvm_response_header + nvm_hw_addr_offset)
	unsafe {
		n.mac[0] = r[at + 1]
		n.mac[1] = r[at]
		n.mac[2] = r[at + 3]
		n.mac[3] = r[at + 2]
		n.mac[4] = r[at + 5]
		n.mac[5] = r[at + 4]
	}
	n.nvm_bytes = length
	if !mac_plausible(n.mac) { return n.fail(.nvm_invalid) }
	n.stage = .nvm_read
	return true
}

// An address of all zeros, all ones, or with the multicast bit set cannot be a
// card's own.
fn mac_plausible(mac [6]u8) bool {
	mut zeros := true
	mut ones := true
	for b in mac {
		if b != 0 { zeros = false }
		if b != 0xff { ones = false }
	}
	return !zeros && !ones && mac[0] & 1 == 0
}

// ---- Running the INIT image to completion ---------------------------------------

fn (mut n Nic) wait_calibration() bool {
	for _ in 0 .. 2000 { // two seconds
		_ = n.poll_rx()
		if n.init_complete_seen && n.phy_db_notifs > 0 { return true }
		if n.rd(csr_int) & (int_bit_hw_err | int_bit_sw_err) != 0 { return n.fail(.hardware_error) }
		n.delay(1000)
	}
	return n.fail(.calib_timeout)
}

// After the INIT image is alive: bring up the queue, configure bluetooth
// coexistence, read the MAC address, then, unless the radio switch forbids it,
// start the calibration and wait for the firmware to finish it.
pub fn (mut n Nic) run_init_commands() bool {
	if !n.post_alive() { return false }
	if !n.send_bt_config() { return false }
	if !n.read_nvm_mac() { return false }
	if !n.read_channels() { return false }
	n.radio_enabled = n.rd(csr_gp_cntrl) & gp_cntrl_hw_rf_kill_sw != 0
	n.radio_blocked = !n.radio_enabled
	if !n.radio_enabled { return true } // calibration needs the radio; the MAC is known
	if !n.send_tx_ant_config() { return false }
	if !n.send_phy_config() { return false }
	if !n.wait_calibration() { return false }
	// The PHY database notifications come before the completion one, but do not
	// rely on it: it has to be complete before the REGULAR image is given it.
	n.drain_rx(50)
	n.stage = .calibrated
	return true
}

// Keep reading what the card sends for a while, restocking as it goes.
fn (mut n Nic) drain_rx(milliseconds int) {
	for _ in 0 .. milliseconds {
		_ = n.poll_rx()
		n.delay(1000)
	}
}
