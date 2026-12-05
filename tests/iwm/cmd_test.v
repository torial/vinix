// SPDX-License-Identifier: ISC
// Host commands, the scheduler set-up and the NVM read, against the register
// model in fake_card.v. The model only accepts a command when the queue is set
// up as the reference driver sets it up, so these tests fail if the driver
// forgets a step; `test_the_model_refuses_what_the_card_would` shows that the
// model can say no at all.
module iwm

// The boot fixture plus the default calibration triggers for the INIT image,
// which the PHY configuration command carries.
fn cmd_fixture(dqa bool) []u8 {
	mut out := boot_fixture(0)
	fixture_tlv(mut out, 22, le32_bytes([u32(1), 0x00001234, 0x00005678]))
	if dqa { fixture_tlv(mut out, 30, le32_bytes([u32(0), u32(1) << 12])) }
	return out
}

fn cmd_firmware(dqa bool) Firmware {
	bytes := cmd_fixture(dqa)
	return parse_firmware(fixture_blob(bytes)) or { panic('fixture image refused') }
}

fn alive_rig() (&Rig, Firmware) {
	mut rig := new_rig()
	fw := cmd_firmware(false)
	assert rig.nic.boot(&fw, .init)
	return rig, fw
}

fn clean(rig &Rig) {
	assert rig.card.rejected == 0, rig.card.reject_why
	assert rig.card.locked_prph == 0
	assert rig.nic.locks == 0
	assert rig.card.rx_dropped == 0
}

fn test_post_alive_sets_the_queue_up_the_way_the_reference_does() {
	mut rig, _ := alive_rig()
	assert rig.nic.post_alive()
	assert rig.nic.stage == .queue_ready
	p := rig.card.prph
	q := u32(9)
	// The byte-count table is 1 KiB aligned and its address was given shifted by 10.
	assert rig.nic.sched.bus % 1024 == 0
	assert p[scd_dram_base_addr & 0xfffff] == u32(rig.nic.sched.bus >> 10)
	status := p[scd_queue_status_bits(q) & 0xfffff]
	assert status & (u32(1) << scd_queue_stts_pos_active) != 0
	assert (status >> scd_queue_stts_pos_txf) & 7 == tx_fifo_cmd
	assert status & (u32(1) << scd_queue_stts_pos_wsl) != 0
	assert p[scd_en_ctrl & 0xfffff] & (u32(1) << q) != 0
	assert p[scd_txfact & 0xfffff] == 0xff
	assert p[scd_queue_rdptr(q) & 0xfffff] == 0
	for chnl in u32(0) .. 8 {
		assert rig.card.regs[fh_tcsr_tx_config(chnl) / 4] == fh_tcsr_tx_config_dma_chnl_enable | fh_tcsr_tx_config_dma_credit_enable
	}
	assert rig.card.regs[fh_tx_chicken_bits / 4] & fh_tx_chicken_scd_auto_retry_en != 0
	// L1-Active is allowed again, and the scheduler's SRAM context for the queue
	// holds the window and frame limit the reference writes; the rest of the
	// context area was cleared.
	assert p[apmg_pcidev_stt & 0xfffff] & apmg_pcidev_stt_l1_act_dis == 0
	ctx := rig.nic.sched_base + scd_context_queue_offset(q)
	assert rig.card.sram_word(ctx) == 0
	assert rig.card.sram_word(ctx + 4) == (64 | (u32(64) << 16))
	assert rig.card.sram_word(rig.nic.sched_base + scd_context_mem_lower) == 0
	// The register and the alive notification agree on where the scheduler is.
	assert rig.nic.sched_base_reg == rig.nic.sched_base
	clean(rig)
}

fn test_post_alive_refuses_to_run_before_alive() {
	mut rig := new_rig()
	assert !rig.nic.post_alive()
	assert rig.nic.failure == .response_malformed
	assert rig.card.prph.len == 0 // nothing was written to the scheduler
}

fn test_a_scheduler_register_that_disagrees_is_reported_not_hidden() {
	mut rig := new_rig()
	rig.card.sched_mismatch = true
	fw := cmd_firmware(false)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.post_alive()
	assert rig.nic.sched_base_reg == 0x00a00040 && rig.nic.sched_base == 0x00a00000
	assert rig.nic.sched_base_reg != rig.nic.sched_base
}

fn test_the_model_refuses_what_the_card_would() {
	// The control for every test here: with the queue not set up, the model
	// really does ignore the doorbell. If it did not, a green run would prove
	// nothing about the driver's set-up.
	mut rig, _ := alive_rig()
	assert rig.nic.send_bt_config() == false
	assert rig.nic.failure == .command_timeout
	assert rig.card.rejected >= 1
	assert rig.card.reject_why.contains('not active') || rig.card.reject_why.contains('byte-count')
	assert rig.card.commands.len == 0
}

fn test_the_init_commands_run_and_the_mac_comes_out_unswapped() {
	mut rig, _ := alive_rig()
	assert rig.nic.run_init_commands()
	assert rig.nic.stage == .calibrated && rig.nic.failure == .none
	for i in 0 .. 6 { assert rig.nic.mac[i] == model_mac[i] }
	assert rig.nic.nvm_bytes == 1024
	assert rig.card.commands == [cmd_bt_config, cmd_nvm_access, cmd_tx_ant_config, cmd_phy_config]
	// Bluetooth coexistence: WiFi mode, the high-band-retention module.
	assert rig.card.bodies[0] == [u8(3), 0, 0, 0, 0x10, 0, 0, 0]
	// NVM: read, cache target, HW section, offset 0, 2 KiB.
	assert rig.card.bodies[1] == [u8(0), 0, 0, 0, 0, 0, 0x00, 0x08]
	// Transmit antennas come from the firmware's PHY SKU (0x00330018: chains 0 and 1).
	assert rig.card.bodies[2] == [u8(3), 0, 0, 0]
	// PHY config: the SKU, then the INIT image's flow and event triggers.
	assert rig.card.bodies[3] == le32_bytes([u32(0x00330018), 0x00001234, 0x00005678])
	assert rig.nic.phy_db_notifs == 2 && rig.nic.init_complete_seen
	assert rig.nic.radio_enabled
	assert rig.nic.stray_responses == 0 && rig.nic.commands_sent == 4
	clean(rig)
}

fn test_a_blocked_radio_still_reads_the_mac_but_does_not_calibrate() {
	mut rig := new_rig()
	rig.card.radio_blocked = true
	fw := cmd_firmware(false)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.run_init_commands()
	assert rig.nic.stage == .nvm_read && !rig.nic.radio_enabled
	for i in 0 .. 6 { assert rig.nic.mac[i] == model_mac[i] }
	assert rig.card.commands == [cmd_bt_config, cmd_nvm_access]
	clean(rig)
}

fn test_calibration_that_never_completes_is_a_timeout_not_a_success() {
	mut rig := new_rig()
	rig.card.no_init_complete = true
	fw := cmd_firmware(false)
	assert rig.nic.boot(&fw, .init)
	assert !rig.nic.run_init_commands()
	assert rig.nic.failure == .calib_timeout
	assert rig.nic.stage == .nvm_read // the MAC was read; calibration was not finished
	assert rig.nic.locks == 0
}

fn test_the_queue_works_with_the_dynamic_queue_layout() {
	mut rig := new_rig()
	fw := cmd_firmware(true)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.cmd_queue == 0
	assert rig.nic.run_init_commands()
	assert rig.nic.stage == .calibrated
	assert rig.card.regs[fh_mem_cbbc_queue(0) / 4] == u32(rig.nic.tx_desc.bus >> 8)
	assert rig.card.commands.len == 4
	clean(rig)
}

// ---- attackers on the answers -----------------------------------------------------

fn run_with(setup fn (mut c FakeCard)) (&Rig, bool) {
	mut rig := new_rig()
	setup(mut rig.card)
	fw := cmd_firmware(false)
	assert rig.nic.boot(&fw, .init)
	ok := rig.nic.run_init_commands()
	return rig, ok
}

fn test_a_card_that_never_answers_times_out_and_lets_go_of_the_lock() {
	rig, ok := run_with(fn (mut c FakeCard) { c.no_responses = true })
	assert !ok && rig.nic.failure == .command_timeout
	assert rig.nic.last_cmd_code == cmd_bt_config
	assert rig.nic.locks == 0 && !rig.nic.pend_active
}

fn test_an_answer_with_the_wrong_slot_is_not_accepted() {
	rig, ok := run_with(fn (mut c FakeCard) { c.skew_idx = true })
	assert !ok && rig.nic.failure == .command_timeout
	assert rig.nic.stray_responses >= 1
}

fn test_an_answer_on_the_wrong_queue_is_not_accepted() {
	rig, ok := run_with(fn (mut c FakeCard) { c.wrong_queue = true })
	assert !ok && rig.nic.failure == .command_timeout
	assert rig.nic.stray_responses >= 1
}

fn test_a_notification_dressed_as_an_answer_is_not_accepted() {
	rig, ok := run_with(fn (mut c FakeCard) { c.as_notif = true })
	// The card's origin bit says this was not an answer to anything we sent.
	assert !ok && rig.nic.failure == .command_timeout
	assert rig.nic.stray_responses == 0
	assert rig.nic.notifications >= 1 && rig.nic.last_notification == cmd_bt_config
}

fn test_a_duplicate_answer_is_counted_and_does_not_confuse_the_next_command() {
	rig, ok := run_with(fn (mut c FakeCard) { c.twice = true })
	assert ok && rig.nic.stage == .calibrated
	assert rig.nic.stray_responses == 4 // one extra answer per command
	for i in 0 .. 6 { assert rig.nic.mac[i] == model_mac[i] }
}

fn test_the_firmware_failure_flag_fails_the_command() {
	rig, ok := run_with(fn (mut c FakeCard) { c.fail_code = cmd_nvm_access })
	assert !ok && rig.nic.failure == .command_failed
	assert rig.nic.last_cmd_code == cmd_nvm_access
	assert rig.nic.stage == .queue_ready // the MAC was not accepted
}

fn test_nvm_answers_that_do_not_hold_together_are_refused() {
	// Each answer is wrong in exactly one way. None may be believed, and the
	// stage must not advance past reading the address.
	rig1, ok1 := run_with(fn (mut c FakeCard) { c.nvm_status = 2 })
	assert !ok1 && rig1.nic.failure == .nvm_invalid && rig1.nic.nvm_status == 2
	rig2, ok2 := run_with(fn (mut c FakeCard) { c.nvm_offset = 4 })
	assert !ok2 && rig2.nic.failure == .response_malformed
	rig3, ok3 := run_with(fn (mut c FakeCard) { c.nvm_extra_len = 4096 }) // claims more than was asked
	assert !ok3 && rig3.nic.failure == .response_malformed
	rig4, ok4 := run_with(fn (mut c FakeCard) { c.nvm_extra_len = 100 }) // claims more than arrived
	assert !ok4 && rig4.nic.failure == .response_malformed
	rig5, ok5 := run_with(fn (mut c FakeCard) { c.nvm_short = true }) // data shorter than the length it states
	assert !ok5 && rig5.nic.failure == .response_malformed
	rig6, ok6 := run_with(fn (mut c FakeCard) { c.nvm_section = 1 })
	assert !ok6 && rig6.nic.failure == .response_malformed
	for r in [rig1, rig2, rig3, rig4, rig5, rig6] {
		assert r.nic.stage == .queue_ready
		assert r.nic.mac == [6]u8{}
	}
}

fn test_addresses_that_cannot_be_a_cards_own_are_refused() {
	for bad in [[u8(0), 0, 0, 0, 0, 0], [u8(0xff), 0xff, 0xff, 0xff, 0xff, 0xff], [u8(0x01), 0x1e, 0x65, 0xa1, 0xb2, 0xc3]] {
		mut rig := new_rig()
		rig.card.nvm_hw = nvm_image(bad)
		fw := cmd_firmware(false)
		assert rig.nic.boot(&fw, .init)
		assert !rig.nic.run_init_commands()
		assert rig.nic.failure == .nvm_invalid
		assert rig.nic.stage == .queue_ready
	}
	// A section too short to hold an address at all.
	mut short := new_rig()
	short.card.nvm_hw = nvm_image(model_mac)[..40]
	fw := cmd_firmware(false)
	assert short.nic.boot(&fw, .init)
	assert !short.nic.run_init_commands()
	assert short.nic.failure == .nvm_invalid
}

// ---- the rings -------------------------------------------------------------------

fn test_hundreds_of_commands_cross_both_ring_wraps() {
	mut rig, _ := alive_rig()
	assert rig.nic.post_alive()
	// 700 commands: past the 256-slot command ring (twice) and the 256-buffer
	// receive ring (twice). If the host stopped giving buffers back, the card
	// would run out after about 248; the count of dropped frames says so.
	for i in 0 .. 700 {
		assert rig.nic.send_bt_config(), 'command ${i}: ${rig.nic.failure}'
	}
	assert rig.card.commands.len == 700
	assert rig.nic.stray_responses == 0
	assert rig.nic.cmd_cur == (700 % 256)
	assert rig.nic.rx_restocks >= 700
	clean(rig)
}

fn test_a_second_boot_starts_with_empty_rings_and_sets_the_queue_up_again() {
	mut rig, _ := alive_rig()
	assert rig.nic.run_init_commands()
	rig.nic.stop_device()
	fw := cmd_firmware(false)
	assert rig.nic.boot(&fw, .regular)
	assert rig.nic.stage == .alive
	// Nothing from the first run survives, and the model forgot the queue too
	// (a reset empties the scheduler), so this works only if post_alive runs again.
	assert rig.nic.cmd_cur == 0 && rig.nic.notifications == 0 && rig.nic.stray_responses == 0
	assert rig.nic.send_bt_config() == false // not yet set up: the card ignores it
	assert rig.nic.failure == .command_timeout
	rig.nic.stop_device()
	assert rig.nic.boot(&fw, .regular)
	assert rig.nic.post_alive()
	assert rig.nic.send_bt_config()
}

fn test_a_processed_receive_buffer_is_cleared() {
	mut rig, _ := alive_rig()
	assert rig.nic.post_alive()
	assert rig.nic.send_bt_config()
	// Buffer 0 held alive, buffer 1 the answer; both were read and wiped.
	for slot in 0 .. 2 {
		buffer := unsafe { rig.nic.rx_bufs.virt + u64(slot) * rbuf_size }
		for i in 0 .. 64 { assert unsafe { buffer[i] } == 0 }
	}
}

// ---- frame walking ---------------------------------------------------------------

fn put_frame(buffer &u8, offset u32, code u8, flags u8, idx u8, qid u8, payload_len u32) {
	store_word(buffer, offset, payload_len + 4)
	unsafe {
		buffer[offset + 4] = code
		buffer[offset + 5] = flags
		buffer[offset + 6] = idx
		buffer[offset + 7] = qid
	}
}

fn test_several_frames_in_one_buffer_are_all_read() {
	mut rig, _ := alive_rig()
	mut buf := []u8{len: 4096}
	put_frame(buf.data, 0, 0x55, 0, 0, rx_origin_firmware, 8)
	put_frame(buf.data, 64, 0x56, 0, 0, rx_origin_firmware, 8)
	put_frame(buf.data, 128, notif_init_complete, 0, 0, rx_origin_firmware, 4)
	rig.nic.notifications = 0
	assert !rig.nic.scan_buffer(buf.data)
	assert rig.nic.notifications == 2 && rig.nic.last_notification == 0x56
	assert rig.nic.init_complete_seen
}

fn test_frames_that_run_off_the_buffer_or_are_empty_stop_the_walk() {
	mut rig, _ := alive_rig()
	rig.nic.notifications = 0
	mut buf := []u8{len: 4096}
	// A frame claiming to be far larger than the buffer, at its end.
	put_frame(buf.data, 4032, 0x55, 0, 0, rx_origin_firmware, 0x3000)
	assert !rig.nic.scan_buffer(buf.data)
	assert rig.nic.notifications == 0
	// A length of under four cannot even hold the command header.
	mut tiny := []u8{len: 4096}
	store_word(tiny.data, 0, 2)
	tiny[4] = 0x55
	tiny[7] = rx_origin_firmware
	assert !rig.nic.scan_buffer(tiny.data)
	assert rig.nic.notifications == 0
	// The all-zero header is how an unwritten buffer looks.
	zero := []u8{len: 4096}
	assert !rig.nic.scan_buffer(zero.data)
	// The invalid marker the card or a previous owner may leave.
	mut marked := []u8{len: 4096}
	store_word(marked.data, 0, rx_frame_invalid)
	assert !rig.nic.scan_buffer(marked.data)
	assert rig.nic.notifications == 0
}

fn test_a_stale_second_frame_behind_a_short_first_one_is_not_a_frame_once_wiped() {
	// Why poll_rx wipes buffers: a short frame written over a longer older one
	// leaves the older one's bytes behind it.
	mut rig, _ := alive_rig()
	mut buf := []u8{len: 4096}
	put_frame(buf.data, 0, 0x55, 0, 0, rx_origin_firmware, 4)
	put_frame(buf.data, 64, 0x66, 0, 0, rx_origin_firmware, 4) // leftover from an earlier lap
	rig.nic.notifications = 0
	assert !rig.nic.scan_buffer(buf.data)
	assert rig.nic.notifications == 2 // read as two frames: this is the hazard
	for i in 0 .. buf.len { buf[i] = 0 } // what poll_rx does after reading a buffer
	put_frame(buf.data, 0, 0x55, 0, 0, rx_origin_firmware, 4)
	rig.nic.notifications = 0
	assert !rig.nic.scan_buffer(buf.data)
	assert rig.nic.notifications == 1
}
