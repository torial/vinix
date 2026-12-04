// SPDX-License-Identifier: ISC
// Rings, firmware upload and the "alive" handshake for Intel 7000-series Wi-Fi.
// Follows OpenBSD's if_iwm.c: iwm_nic_init, iwm_nic_rx_legacy_init,
// iwm_nic_tx_init, iwm_firmware_load_chunk, iwm_load_firmware_7000 and the
// IWM_ALIVE case of iwm_rx_pkt. Interrupts are not used: the driver polls the
// same status the interrupt handler would read.
module iwm

const fw_dma_bytes = u64(192 * 1024)
// Slack for alignment between the carved pieces.
pub const pool_bytes_needed = u64(2 * 1024 * 1024)

// Memory for the receive ring and buffers, the keep-warm page, the command
// queue's descriptor ring and the firmware staging buffer. Carved once.
fn (mut n Nic) prepare_memory() bool {
	if n.rx_desc.bus != 0 { return true }
	n.rx_desc = n.pool.carve(u64(rx_queue_size) * 4, 256) or { return n.fail(.out_of_memory) }
	n.rx_stat = n.pool.carve(16, 16) or { return n.fail(.out_of_memory) }
	n.rx_bufs = n.pool.carve(u64(rx_queue_size) * rbuf_size, 256) or { return n.fail(.out_of_memory) }
	n.kw = n.pool.carve(4096, 16) or { return n.fail(.out_of_memory) }
	n.tx_desc = n.pool.carve(u64(tx_ring_count) * u64(tfd_bytes), 256) or { return n.fail(.out_of_memory) }
	n.fw_dma = n.pool.carve(fw_dma_bytes, 16) or { return n.fail(.out_of_memory) }
	for i in 0 .. rx_queue_size {
		unsafe {
			*(&u32(n.rx_desc.virt + u64(i) * 4)) = u32((n.rx_bufs.bus + u64(i) * rbuf_size) >> 8)
		}
	}
	return true
}

fn (mut n Nic) nic_config() {
	radio_type := n.phy_config & 0x3
	radio_step := (n.phy_config >> 2) & 0x3
	radio_dash := (n.phy_config >> 4) & 0x3
	mac_dash := n.hw_rev & 0x3
	mac_step := (n.hw_rev >> 2) & 0x3
	mut value := mac_step << hw_if_config_pos_mac_step
	value |= mac_dash << hw_if_config_pos_mac_dash
	value |= radio_type << hw_if_config_pos_phy_type
	value |= radio_step << hw_if_config_pos_phy_step
	value |= radio_dash << hw_if_config_pos_phy_dash
	mask := hw_if_config_mask_mac_dash | hw_if_config_mask_mac_step | hw_if_config_mask_phy_step |
		hw_if_config_mask_phy_dash | hw_if_config_mask_phy_type | hw_if_config_radio_si |
		hw_if_config_mac_si
	n.wr(csr_hw_if_config, (n.rd(csr_hw_if_config) & ~mask) | value)
	// Work-around: the NIC can stick in reset after an early PCIe power-off.
	_ = n.prph_set_mask(apmg_ps_ctrl, apmg_ps_ctrl_early_pwr_off_reset_dis,
		~apmg_ps_ctrl_early_pwr_off_reset_dis)
}

fn (mut n Nic) nic_rx_init() bool {
	unsafe { C.memset(n.rx_stat.virt, 0, n.rx_stat.bytes) }
	n.rx_cur = 0
	n.disable_rx_dma()
	if !n.nic_lock() { return n.fail(.nic_lock_timeout) }
	n.wr(fh_mem_rcsr_chnl0_rbdcb_wptr, 0)
	n.wr(fh_mem_rcsr_chnl0_flush_rb_req, 0)
	n.wr(fh_rscsr_chnl0_rdptr, 0)
	n.wr(fh_rscsr_chnl0_wptr, 0)
	n.wr(fh_rscsr_chnl0_rbdcb_base, u32(n.rx_desc.bus >> 8))
	n.wr(fh_rscsr_chnl0_stts_wptr, u32(n.rx_stat.bus >> 4))
	n.wr(fh_mem_rcsr_chnl0_config, fh_rcsr_rx_config_chnl_en_enable |
		fh_rcsr_chnl0_rx_ignore_rxf_empty | fh_rcsr_chnl0_rx_config_irq_dest_int_host |
		(rx_rb_timeout << fh_rcsr_rx_config_reg_irq_rbth_pos) | fh_rcsr_rx_config_rb_size_4k |
		(rx_queue_size_log << fh_rcsr_rx_config_rbdcb_size_pos))
	n.hw.write8(n.hw.cookie, csr_int_coalescing, u8(host_int_timeout_def))
	// Work-around for an interrupt coalescing bug in the 7260 and 3160.
	if n.host_int_quirk { n.setbits(csr_int_coalescing, host_int_oper_mode) }
	n.nic_unlock()
	// 0 before any buffer is posted, 8 after the first eight are.
	n.wr(fh_rscsr_chnl0_wptr, 8)
	return true
}

fn (mut n Nic) nic_tx_init() bool {
	if !n.nic_lock() { return n.fail(.nic_lock_timeout) }
	n.prph_write(scd_txfact, 0)
	n.wr(fh_kw_mem_addr, u32(n.kw.bus >> 4))
	// Only the command queue has a ring so far.
	n.wr(fh_mem_cbbc_queue(n.cmd_queue), u32(n.tx_desc.bus >> 8))
	ok := n.prph_set(scd_gp_ctrl, scd_gp_ctrl_auto_active_mode | scd_gp_ctrl_enable_31_queues)
	n.nic_unlock()
	if !ok { return n.fail(.nic_lock_timeout) }
	return true
}

fn (mut n Nic) nic_init() bool {
	if !n.apm_init() { return false }
	_ = n.prph_set_mask(apmg_ps_ctrl, apmg_ps_ctrl_pwr_src_vmain, ~apmg_ps_ctrl_msk_pwr_src)
	n.nic_config()
	if !n.nic_rx_init() || !n.nic_tx_init() { return false }
	n.setbits(csr_mac_shadow_ctrl, 0x800fffff)
	n.stage = .nic_initialised
	return true
}

// A chunk is known to be in the card's SRAM when its last bytes are there. The
// tail is overwritten with the complement of what is expected before the
// transfer starts, so data left over from an earlier boot cannot pass for it.
fn (n &Nic) tail_word(data &u8, offset u32) u32 { return n.frame_word(data, offset) }

fn (mut n Nic) poison_tail(dst u32, data &u8, bytes u32) {
	tail := if bytes >= 16 { u32(16) } else { bytes & ~u32(3) }
	if tail == 0 || dst & 3 != 0 || bytes & 3 != 0 { return }
	if !n.nic_lock() { return }
	n.wr(hbus_targ_mem_waddr, dst + bytes - tail)
	for i := u32(0); i < tail; i += 4 {
		n.wr(hbus_targ_mem_wdat, ~n.tail_word(data, bytes - tail + i))
	}
	n.nic_unlock()
}

fn (mut n Nic) tail_in_sram(dst u32, data &u8, bytes u32) bool {
	tail := if bytes >= 16 { u32(16) } else { bytes & ~u32(3) }
	if tail == 0 || dst & 3 != 0 || bytes & 3 != 0 { return false }
	if !n.nic_lock() { return false }
	n.wr(hbus_targ_mem_raddr, dst + bytes - tail)
	mut same := true
	for i := u32(0); i < tail; i += 4 {
		if n.rd(hbus_targ_mem_rdat) != n.tail_word(data, bytes - tail + i) { same = false }
	}
	n.nic_unlock()
	return same
}

fn (mut n Nic) ack_fw_load() {
	n.wr(csr_int, int_bit_fh_tx)
	n.wr(csr_fh_int_status, fh_int_tx_mask)
}

// Send one piece (at most 128 KiB) of firmware to the card's SRAM with the
// flow handler's service channel, and wait for the transfer to finish.
fn (mut n Nic) load_chunk(dst u32, data &u8, bytes u32) bool {
	if u64(bytes) > n.fw_dma.bytes || bytes > fh_mem_tb_max_length { return n.fail(.firmware_unusable) }
	unsafe { C.memcpy(n.fw_dma.virt, data, bytes) }
	n.hw.barrier()
	extended := dst >= fw_mem_extended_start && dst <= fw_mem_extended_end
	if extended && !n.prph_set(lmpm_chick, lmpm_chick_extended_addr_space) {
		return n.fail(.nic_lock_timeout)
	}
	n.ack_fw_load()
	n.poison_tail(dst, data, bytes)
	if !n.nic_lock() { return n.fail(.nic_lock_timeout) }
	n.wr(fh_tcsr_tx_config(fh_srvc_chnl), fh_tcsr_tx_config_dma_chnl_pause)
	n.wr(fh_srvc_sram_addr(fh_srvc_chnl), dst)
	n.wr(fh_tfdib_ctrl0(fh_srvc_chnl), u32(n.fw_dma.bus))
	n.wr(fh_tfdib_ctrl1(fh_srvc_chnl), u32((n.fw_dma.bus >> 32) & 0xf) << fh_mem_tfdib_reg1_addr_bitshift | bytes)
	n.wr(fh_tcsr_tx_buf_sts(fh_srvc_chnl), (u32(1) << fh_tcsr_buf_sts_pos_tb_num) |
		(u32(1) << fh_tcsr_buf_sts_pos_tb_idx) | fh_tcsr_buf_sts_tfdb_valid)
	n.wr(fh_tcsr_tx_config(fh_srvc_chnl), fh_tcsr_tx_config_dma_chnl_enable |
		fh_tcsr_tx_config_dma_credit_disable | fh_tcsr_tx_config_cirq_host_endtfd)
	n.nic_unlock()
	mut done := false
	for poll in 0 .. 1000 { // one second, looking every millisecond
		if n.rd(csr_int) & int_bit_fh_tx != 0 || n.rd(csr_fh_int_status) & fh_int_tx_mask != 0 {
			done = true
			n.done_by_status++
			break
		}
		// If the status bits do not latch while interrupts are masked, the
		// data itself says whether the transfer finished.
		if poll > 0 && n.tail_in_sram(dst, data, bytes) {
			done = true
			n.done_by_readback++
			break
		}
		n.delay(1000)
	}
	if done { n.ack_fw_load() }
	if extended { _ = n.prph_clear(lmpm_chick, lmpm_chick_extended_addr_space) }
	if !done { return n.fail(.chunk_timeout) }
	n.chunks_loaded++
	n.bytes_loaded += bytes
	return true
}

fn (mut n Nic) load_section(dst u32, data Blob) bool {
	chunk := if data.len < fh_mem_tb_max_length { data.len } else { fh_mem_tb_max_length }
	mut offset := u32(0)
	for offset < data.len {
		left := data.len - offset
		length := if left < chunk { left } else { chunk }
		if !n.load_chunk(dst + offset, unsafe { data.data + offset }, length) { return false }
		offset += length
	}
	n.sections_loaded++
	return true
}

// Load an image's sections, stopping at the CPU1/CPU2 separator. The separator
// is a marker (device offset 0xffffcccc), not an address; Linux's iwlwifi
// never writes it, and on a one-CPU image like the 7260's nothing follows it.
fn (mut n Nic) load_image(fw &Firmware, image ImageType) bool {
	list := fw.images[int(image)]
	if list.count == 0 { return n.fail(.firmware_unusable) }
	for i in 0 .. list.count {
		section := list.sections[i]
		if section.device_offset == 0xffffcccc || section.device_offset == 0xaaaabbbb { break }
		if section.data.len == 0 || u64(section.data.len) > fw_dma_bytes { return n.fail(.firmware_unusable) }
		if !n.load_section(section.device_offset, section.data) { return false }
	}
	n.stage = .firmware_uploaded
	return true
}

fn (n &Nic) frame_word(buffer &u8, offset u32) u32 {
	unsafe {
		return u32(buffer[offset]) | u32(buffer[offset + 1]) << 8 | u32(buffer[offset + 2]) << 16 |
			u32(buffer[offset + 3]) << 24
	}
}

// Read the alive notification's payload. The three layouts differ in length;
// status, the two log tables and the scheduler pointer are at fixed offsets.
fn (mut n Nic) take_alive(payload &u8, length u32) bool {
	if length != 44 && length != 64 && length != 68 { return false }
	unsafe {
		n.alive_status = u16(payload[0]) | u16(payload[1]) << 8
	}
	n.alive_payload_len = length
	n.error_table = n.frame_word(payload, 20)
	n.log_table = n.frame_word(payload, 24)
	n.sched_base = n.frame_word(payload, 40)
	if length == 64 { n.umac_error_table = n.frame_word(payload, 56) }
	if length == 68 { n.umac_error_table = n.frame_word(payload, 60) }
	return true
}

// Walk the frames of one receive buffer, looking for the alive notification.
fn (mut n Nic) scan_buffer(buffer &u8) bool {
	mut offset := u32(0)
	mut found := false
	for offset + 8 <= u32(rbuf_size) {
		head := n.frame_word(buffer, offset)
		if head == rx_frame_invalid || head & rx_frame_size_mask == 0 { break }
		length := head & rx_frame_size_mask
		code := unsafe { buffer[offset + 4] }
		if code == notif_alive && length >= 4 {
			if offset + 8 + (length - 4) > u32(rbuf_size) { break }
			if n.take_alive(unsafe { buffer + offset + 8 }, length - 4) { found = true }
		} else {
			n.notifications++
			n.last_notification = code
		}
		offset += (length + 4 + rx_frame_align - 1) & ~(rx_frame_align - 1)
	}
	return found
}

// Wait for the firmware to announce itself. Returns true only when it did, with
// status OK.
fn (mut n Nic) wait_alive() bool {
	for _ in 0 .. 1000 { // one second
		n.hw.barrier()
		low := unsafe { n.rx_stat.virt[0] }
		high := unsafe { n.rx_stat.virt[1] }
		closed := int((u16(high) << 8 | u16(low)) & 0xfff) & (rx_queue_size - 1)
		mut alive := false
		for n.rx_cur != closed {
			buffer := unsafe { n.rx_bufs.virt + u64(n.rx_cur) * rbuf_size }
			if n.scan_buffer(buffer) { alive = true }
			n.rx_cur = (n.rx_cur + 1) & (rx_queue_size - 1)
		}
		if alive {
			// Tell the card how far we have read. It insists on a multiple of 8.
			last := if closed == 0 { rx_queue_size - 1 } else { closed - 1 }
			n.wr(fh_rscsr_chnl0_wptr, u32(last) & ~u32(7))
			if n.alive_status != alive_status_ok { return n.fail(.alive_bad_status) }
			n.stage = .alive
			return true
		}
		if n.rd(csr_int) & (int_bit_hw_err | int_bit_sw_err) != 0 { return n.fail(.hardware_error) }
		n.delay(1000)
	}
	return n.fail(.alive_timeout)
}

// Start the card from cold, upload one firmware image and wait for it to say it
// is alive. On false, failure and stage say where it stopped.
pub fn (mut n Nic) boot(fw &Firmware, image ImageType) bool {
	n.failure = .none
	n.alive_status = 0
	n.notifications = 0
	n.sections_loaded = 0
	n.chunks_loaded = 0
	n.bytes_loaded = 0
	n.done_by_status = 0
	n.done_by_readback = 0
	if !fw.usable() { return n.fail(.firmware_unusable) }
	n.phy_config = fw.phy_sku
	n.cmd_queue = if fw.has_capa(12) { cmd_queue_dqa } else { cmd_queue_legacy }
	if !n.prepare_memory() { return false }
	n.hw_rev = n.rd(csr_hw_rev)
	if !n.start_hw() { return false }
	n.wr(csr_int, ~u32(0))
	if !n.nic_init() { return false }
	n.wr(csr_ucode_drv_gp1_clr, ucode_sw_bit_rfkill)
	n.wr(csr_ucode_drv_gp1_clr, ucode_drv_gp1_bit_cmd_blocked)
	n.wr(csr_int, ~u32(0))
	n.wr(csr_int_mask, int_bit_fh_tx)
	n.wr(csr_ucode_drv_gp1_clr, ucode_sw_bit_rfkill)
	n.wr(csr_ucode_drv_gp1_clr, ucode_sw_bit_rfkill)
	if !n.load_image(fw, image) { return false }
	n.wr(csr_int_mask, int_ini_set_mask)
	n.wr(csr_reset, 0)
	n.stage = .cpu_released
	return n.wait_alive()
}
