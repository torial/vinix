// SPDX-License-Identifier: ISC
// Configuring the REGULAR image so it can scan. Follows the order of OpenBSD's
// iwm_init_hw after the image is alive: antennas, PHY database, PHY
// configuration, bluetooth coexistence, the DQA switch, the auxiliary queue and
// station, the PHY contexts, the thermal back-off and the device power mode.
//
// Left out on purpose (written down so a hardware result can be read against
// it): the station TX queues and the beacon filter (association, M4), the
// monitor-mode queue, LTR and SoC latency (not set for this firmware's
// capabilities), MCC_UPDATE (this firmware has no LAR), the UMAC scan config
// (this firmware has no UMAC scan). This firmware has DQA but not the STA_TYPE
// API; the legacy (non-DQA) queue layout is not implemented and is refused.
//
// A step the firmware refuses (its failure flag, a bad status) is recorded and
// the next step still runs, so one run reports every step that failed. A step
// that gets no answer, or a card that flags an error, ends the sequence: the
// command path itself is then gone and later steps could not be trusted.
module iwm

fn (n &Nic) tx_antennas() u32 {
	return (n.phy_config & fw_phy_cfg_tx_chain) >> fw_phy_cfg_tx_chain_pos
}

fn (n &Nic) rx_antennas() u32 {
	return (n.phy_config & fw_phy_cfg_rx_chain) >> fw_phy_cfg_rx_chain_pos
}

fn (mut n Nic) config_step(ok bool) bool {
	n.cfg.steps_run++
	if ok { return true }
	n.cfg.failed_mask |= u32(1) << (n.cfg.steps_run - 1)
	if n.cfg.first_failed == 0 {
		n.cfg.first_failed = n.cfg.steps_run
		n.cfg.first_failure = n.failure
	}
	// Carry on only when the card is still answering.
	return !n.failure.path_broken()
}

fn (mut n Nic) enable_aux_queue() bool {
	return n.enable_tx_queue(aux_sta_id, aux_queue_dqa, max_tid_count, tx_fifo_mcast)
}

// Ask the firmware to set up one transmit queue (DQA layout) the way the reference's
// iwm_enable_txq does: the write pointer starts at slot 0, written with the card awake, then
// SCD_QUEUE_CFG names the station, the queue, the FIFO it feeds and the window.
fn (mut n Nic) enable_tx_queue(sta_id u8, queue u32, tid u8, fifo u8) bool {
	if !n.nic_lock() { return n.fail(.nic_lock_timeout) }
	n.wr(hbus_targ_wrptr, (queue << 8) | 0)
	n.nic_unlock()
	mut body := [12]u8{}
	unsafe {
		body[0] = 0 // token
		body[1] = sta_id
		body[2] = tid
		body[3] = u8(queue)
		body[4] = 1 // enable
		body[5] = 0 // aggregate
		body[6] = fifo
		body[7] = u8(frame_limit)
	}
	return n.send_cmd(cmd_scd_queue_cfg, &body[0], 12)
}

fn (mut n Nic) add_aux_station() bool {
	mut body := [add_sta_cmd_bytes]u8{}
	store_half(&body[0], 2, 0xffff) // tid_disable_tx
	store_word(&body[0], 4, mac_index_aux) // mac_id_n_color: id 4, colour 0
	unsafe { body[16] = aux_sta_id }
	store_word(&body[0], 40, u32(1) << aux_queue_dqa) // tfd_queue_msk
	if !n.send_cmd(cmd_add_sta, &body[0], add_sta_cmd_bytes) { return false }
	n.cfg.add_sta_status = n.resp_word()
	if n.cfg.add_sta_status & add_sta_status_mask != add_sta_success { return n.fail(.command_failed) }
	return true
}

fn (mut n Nic) add_phy_context(id u32) bool {
	// 2.4 GHz channel 1, 20 MHz; a join moves the context to the access point's channel.
	return n.send_phy_context(id, fw_ctxt_action_add, 1)
}

fn (mut n Nic) send_phy_context(id u32, action u32, channel u8) bool {
	mut body := [phy_context_cmd_bytes]u8{}
	store_word(&body[0], 0, id) // id and colour 0
	store_word(&body[0], 4, action)
	// channel info: 2.4 GHz, 20 MHz
	unsafe {
		body[16] = phy_band_24
		body[17] = channel
	}
	store_word(&body[0], 20, n.tx_antennas())
	rx := n.rx_antennas()
	store_word(&body[0], 24, (rx << phy_rx_chain_valid_pos) | (u32(1) << phy_rx_chain_cnt_pos) |
		(u32(1) << phy_rx_chain_mimo_cnt_pos))
	return n.send_cmd(cmd_phy_context, &body[0], phy_context_cmd_bytes)
}

// Run the configuration. Returns false only when the command path is gone (the
// failure says how); steps that were refused are in n.cfg.
pub fn (mut n Nic) configure_regular() bool {
	if n.stage != .queue_ready { return n.fail(.response_malformed) }
	if n.cmd_queue != cmd_queue_dqa { return n.fail(.unsupported_firmware) }
	n.cfg = ConfigReport{}
	// A freshly booted image holds no contexts, whatever the last one did.
	n.join = JoinReport{}
	n.join_active = false
	n.assoc = AssocReport{}
	n.data_reset()
	n.tx = TxReport{}
	n.tx_cur = 0
	n.tx_busy = 0
	n.tx_wait_idx = 0xffffffff
	n.station_queue_ready = false
	if !n.config_step(n.send_tx_ant_config()) { return false } // 1
	if !n.config_step(n.send_phy_db()) { return false } // 2
	if !n.config_step(n.send_phy_config()) { return false } // 3
	if !n.config_step(n.send_bt_config()) { return false } // 4
	mut dqa := [4]u8{}
	store_word(&dqa[0], 0, cmd_queue_dqa)
	if !n.config_step(n.send_cmd_ex(cmd_dqa_enable, group_data_path, &dqa[0], 4, false)) { return false } // 5
	if !n.config_step(n.enable_aux_queue()) { return false } // 6
	if !n.config_step(n.add_aux_station()) { return false } // 7
	for id in u32(0) .. u32(num_phy_ctx) {
		if !n.config_step(n.add_phy_context(id)) { return false } // 8, 9, 10
	}
	mut backoff := [4]u8{}
	if !n.config_step(n.send_cmd_ex(cmd_thermal_backoff, 0, &backoff[0], 4, true)) { return false } // 11
	mut power := [4]u8{}
	store_half(&power[0], 0, device_power_save_enable)
	if !n.config_step(n.send_cmd(cmd_power_table, &power[0], 4)) { return false } // 12
	n.failure = .none
	n.stage = .configured
	return true
}

// Names for the report, in step order.
pub fn config_step_name(step u32) &char {
	return match step {
		1 { c'TX antennas' }
		2 { c'PHY database' }
		3 { c'PHY configuration' }
		4 { c'bluetooth coexistence' }
		5 { c'DQA switch' }
		6 { c'auxiliary queue' }
		7 { c'auxiliary station' }
		8 { c'PHY context 0' }
		9 { c'PHY context 1' }
		10 { c'PHY context 2' }
		11 { c'thermal back-off' }
		12 { c'device power mode' }
		else { c'unknown step' }
	}
}
