// SPDX-License-Identifier: ISC
// M4, part two: sending one frame on the first station queue. The card model checks the
// descriptor, the command header, the TX command, the header padding and the scheduler's byte
// count against what the reference driver's iwm_tx writes (typed there, not taken from the
// driver's constants), and answers with the TX response the firmware sends. Expected bytes here
// are typed from the reference too. A pass shows the driver does what the reference does; that
// the real firmware agrees is for the first hardware run to say.
module iwm

fn mgmt_frame(addr1 []u8, subtype u8, body []u8) []u8 {
	mut f := []u8{len: 24}
	f[0] = subtype << 4
	f[2] = 0x3a // duration, as the card will overwrite it
	f[3] = 0x01
	for i in 0 .. 6 {
		f[4 + i] = addr1[i]
		f[10 + i] = model_mac[i]
		f[16 + i] = bss(7)[i]
	}
	f << body
	return f
}

fn data_frame(payload []u8) []u8 {
	mut f := []u8{len: 24}
	f[0] = 0x08 // data
	f[1] = 0x01 // to the distribution system
	for i in 0 .. 6 {
		f[4 + i] = bss(7)[i]
		f[10 + i] = model_mac[i]
		f[16 + i] = [u8(0x02), 0x99, 0x88, 0x77, 0x66, 0x55][i]
	}
	f << payload
	return f
}

fn send(rig &Rig, f []u8, hdr_len u32, kind TxKind) TxOutcome {
	mut r := unsafe { rig }
	return r.nic.tx_frame(f.data, u32(f.len), hdr_len, kind)
}

const auth_body = [u8(0), 0, 1, 0, 0, 0] // open system, sequence 1, status 0

// ---- one frame, field by field ----------------------------------------------------------

fn test_an_authentication_frame_goes_out_as_the_reference_builds_it() {
	mut rig, before := joined_rig()
	f := mgmt_frame(bss(7), 11, auth_body)
	assert send(rig, f, 24, .management) == .acked, rig.card.reject_why
	assert rig.card.tx_frames == [f] // header unpadded, then the body: nothing lost, nothing added
	tx := rig.card.tx_cmds[0]
	assert tx.len == 56
	assert w16(tx, 0) == 30 // the frame's length
	assert w16(tx, 2) == 0 // no header padding for a 24-byte header
	assert w32(tx, 4) == 0x3008 // ACK, no bluetooth coexistence delay, the card numbers the frame
	assert w32(tx, 12) == 0x420a // 1 Mb/s (PLCP 10), CCK, antenna A
	assert tx[16] == 0 && tx[17] == 0 // station 0, not encrypted
	assert w32(tx, 40) == 0xffffffff // never expires
	assert tx[49] == 3 && tx[50] == 3 && tx[51] == 8 // retries, and the management TID
	assert w16(tx, 52) == 2 // the firmware waits this long for a response frame
	r := rig.nic.tx
	assert r.sent == 1 && r.answered == 1 && r.acked == 1 && r.failed == 0 && r.timed_out == 0
	assert r.last_status == 1 && r.last_len == 30
	assert rig.nic.join.tx_ridx == 0
	assert rig.card.commands.len == before + 9 // nothing but the join: the frame is not a command
	clean(rig)
}

fn test_an_association_request_asks_the_firmware_to_wait_a_little_longer() {
	mut rig, _ := joined_rig()
	f := mgmt_frame(bss(7), 0, [u8(0x01), 0x00, 0x0a, 0x00])
	assert send(rig, f, 24, .association) == .acked
	assert w16(rig.card.tx_cmds[0], 52) == 3
	clean(rig)
}

fn test_a_group_addressed_frame_asks_for_no_acknowledgement() {
	mut rig, _ := joined_rig()
	f := mgmt_frame([u8(0xff), 0xff, 0xff, 0xff, 0xff, 0xff], 4, [u8(0), 0]) // a probe request
	assert send(rig, f, 24, .management) == .acked
	assert w32(rig.card.tx_cmds[0], 4) == 0x3000
	clean(rig)
}

fn test_a_data_frame_uses_the_data_tid_and_retry_limit() {
	mut rig, _ := joined_rig()
	f := data_frame([u8(0xaa), 0xaa, 0x03, 0, 0, 0, 0x08, 0x00, 1, 2, 3, 4])
	assert send(rig, f, 24, .data) == .acked
	tx := rig.card.tx_cmds[0]
	assert rig.card.tx_frames == [f]
	assert w16(tx, 0) == u32(f.len) && w32(tx, 4) == 0x3008
	assert tx[50] == 7 && tx[51] == 0 && w16(tx, 52) == 0
	clean(rig)
}

fn test_a_header_that_is_not_a_multiple_of_four_is_padded_and_flagged() {
	mut rig, _ := joined_rig()
	mut f := data_frame([u8(1), 2, 3, 4, 5, 6, 7, 8])
	// A QoS data frame has a 26-byte header: two bytes of QoS control after the addresses.
	mut q := f[..24].clone()
	q[0] = 0x88
	q << [u8(0), 0]
	q << f[24..]
	f = q.clone()
	assert send(rig, f, 26, .data) == .acked
	tx := rig.card.tx_cmds[0]
	assert w16(tx, 2) == 0x2000 // the pad bit in the offload field
	assert w32(tx, 4) & 0x100000 != 0 // and the header-padding flag
	assert rig.card.tx_frames == [f]
	clean(rig)
}

fn test_the_scheduler_count_follows_the_firmwares_table_format() {
	// With the dword table (the real image's flags): 30 + 8 = 38 bytes, ten dwords, station 0,
	// at the slot's index and again 256 entries on.
	mut a, _ := joined_rig()
	assert send(a, mgmt_frame(bss(7), 11, auth_body), 24, .management) == .acked, a.card.reject_why
	base := unsafe { a.nic.sched.virt + 5 * 640 }
	assert unsafe { *(&u16(base)) } == 10 && unsafe { *(&u16(base + 512)) } == 10
	// A firmware without it counts bytes, and the model then wants 38.
	mut b := configured_rig()
	b.nic.fw_flags &= ~ucode_flags_dw_bc_table
	b.card.dw_bc_table = false
	net := ap_net(6, 7, typical_rates, 100)
	assert b.nic.join_contexts(&net)
	assert send(b, mgmt_frame(bss(7), 11, auth_body), 24, .management) == .acked, b.card.reject_why
	assert unsafe { *(&u16(b.nic.sched.virt + 5 * 640)) } == 38
	clean(a)
	clean(b)
}

// ---- the ring and its slots -------------------------------------------------------------

fn test_the_ring_wraps_and_slots_are_reused_as_answers_arrive() {
	mut rig, _ := joined_rig()
	for i in 0 .. 300 { // past 32 slots and past the 256-entry ring
		f := mgmt_frame(bss(7), 11, [u8(0), 0, u8(i), 0, 0, 0])
		assert send(rig, f, 24, .management) == .acked, 'frame ${i}'
	}
	r := rig.nic.tx
	assert r.sent == 300 && r.acked == 300 && r.stray == 0 && r.refused_full == 0
	assert rig.nic.tx_busy == 0
	assert rig.nic.tx_cur == u32(300 - 256)
	assert rig.card.tx_frames.len == 300 && rig.card.tx_frames[299][26] == u8(299 & 0xff)
	clean(rig)
}

fn test_a_thirty_third_frame_in_flight_is_refused_and_the_first_slot_is_not_overwritten() {
	mut rig, _ := joined_rig()
	rig.card.tx_no_answer = true
	first := mgmt_frame(bss(7), 11, [u8(0), 0, 0xf0, 0, 0, 0])
	for i in 0 .. 32 {
		f := if i == 0 { first.clone() } else { mgmt_frame(bss(7), 11, [u8(0), 0, u8(i), 0, 0, 0]) }
		assert send(rig, f, 24, .management) == .timed_out, 'frame ${i}'
	}
	assert rig.nic.tx_busy == 0xffffffff
	n := rig.card.tx_frames.len
	assert send(rig, mgmt_frame(bss(7), 11, [u8(0), 0, 0x99, 0, 0, 0]), 24, .management) == .refused
	assert rig.nic.tx.refused_full == 1 && rig.card.tx_frames.len == n
	// Slot 0 still holds the first frame: the refused one did not land on it.
	assert unsafe { rig.nic.tx_bufs.virt[86] } == 0xf0
	// The first frame's late answer frees its slot, and the next frame can go.
	rig.card.tx_no_answer = false
	mut p := []u8{len: 44}
	p[0] = 1
	put16(p.data, 36, 1)
	rig.card.deliver(0x1c, 0, 0, 5, p)
	_ = rig.nic.poll_rx()
	assert rig.nic.tx_busy == 0xfffffffe
	assert send(rig, mgmt_frame(bss(7), 11, [u8(0), 0, 0x77, 0, 0, 0]), 24, .management) == .acked
	assert rig.nic.tx.timed_out == 32 && rig.nic.tx.stray == 0
	clean(rig)
}

// ---- what the firmware may answer -------------------------------------------------------

fn test_a_status_other_than_success_is_a_failure_and_is_kept() {
	for status in [u16(0x82), 0x04, 0x100, 0x0] {
		mut rig, _ := joined_rig()
		rig.card.tx_status = status
		rig.card.tx_failure_frame = 3
		assert send(rig, mgmt_frame(bss(7), 11, auth_body), 24, .management) == .failed, 'status ${status:x}'
		r := rig.nic.tx
		assert r.failed == 1 && r.acked == 0 && r.last_status == u32(status) && r.last_failure_frame == 3
		assert rig.nic.tx_busy == 0 // answered, so the slot is free
	}
}

fn test_a_frame_the_card_never_answers_times_out_and_keeps_its_slot() {
	mut rig, _ := joined_rig()
	rig.card.tx_no_answer = true
	assert send(rig, mgmt_frame(bss(7), 11, auth_body), 24, .management) == .timed_out
	assert rig.nic.tx.timed_out == 1 && rig.nic.tx_busy == 1
	assert rig.nic.failure == .none // a missing answer is not a card fault
}

fn test_an_answer_on_the_wrong_queue_or_for_two_frames_is_not_taken_for_this_frame() {
	mut a, _ := joined_rig()
	a.card.tx_resp_wrong_queue = true
	assert send(a, mgmt_frame(bss(7), 11, auth_body), 24, .management) == .timed_out
	assert a.nic.tx.stray == 1 && a.nic.tx.answered == 0
	mut b, _ := joined_rig()
	b.card.tx_two_frames = true
	assert send(b, mgmt_frame(bss(7), 11, auth_body), 24, .management) == .timed_out
	assert b.nic.tx.malformed == 1 && b.nic.tx.answered == 0 && b.nic.tx_busy == 1
}

fn test_a_short_answer_and_an_answer_for_nothing_are_counted_and_do_not_complete_anything() {
	mut rig, _ := joined_rig()
	rig.card.deliver(0x1c, 0, 0, 5, []u8{len: 20}) // too short to be a response
	mut nine := []u8{len: 44}
	nine[0] = 1
	rig.card.deliver(0x1c, 0, 9, 5, nine) // no frame is waiting in slot 9
	_ = rig.nic.poll_rx()
	assert rig.nic.tx.malformed == 1 && rig.nic.tx.stray == 1 && rig.nic.tx.answered == 0
	assert rig.nic.tx_busy == 0
}

fn test_a_repeated_answer_completes_the_frame_once() {
	mut rig, _ := joined_rig()
	rig.card.tx_resp_twice = true
	assert send(rig, mgmt_frame(bss(7), 11, auth_body), 24, .management) == .acked
	_ = rig.nic.poll_rx()
	assert rig.nic.tx.answered == 1 && rig.nic.tx.stray == 1
}

fn test_an_answer_dressed_as_a_firmware_notification_is_still_taken() {
	mut rig, _ := joined_rig()
	rig.card.tx_resp_origin_bit = true
	assert send(rig, mgmt_frame(bss(7), 11, auth_body), 24, .management) == .acked
}

fn test_a_transmit_answer_beside_a_command_answer_does_not_confuse_either() {
	mut rig, _ := joined_rig()
	mut p := []u8{len: 44}
	p[0] = 1
	rig.card.deliver(0x1c, 0, 3, 5, p) // an answer for a frame nobody sent, ahead of the next command's
	assert rig.nic.send_bt_config()
	assert rig.nic.stray_responses == 0 // the command path saw nothing foreign
	assert rig.nic.tx.stray == 1
}

// ---- refusals ----------------------------------------------------------------------------

fn test_nothing_is_sent_before_the_station_exists() {
	mut rig := configured_rig()
	f := mgmt_frame(bss(7), 11, auth_body)
	assert send(rig, f, 24, .management) == .refused
	assert rig.nic.tx.refused_state == 1 && rig.nic.tx.sent == 0 && rig.card.q_next[5] == 0
	// And a join that stopped short has no station either.
	mut cut := configured_rig()
	cut.card.fail_code = cmd_add_sta
	net := ap_net(6, 7, typical_rates, 100)
	assert !cut.nic.join_contexts(&net)
	assert send(cut, f, 24, .management) == .refused
	assert cut.card.q_next[5] == 0
}

fn test_a_frame_that_cannot_be_laid_out_is_refused_and_nothing_is_sent() {
	mut rig, _ := joined_rig()
	ok := mgmt_frame(bss(7), 11, auth_body)
	assert send(rig, ok, 23, .management) == .refused // shorter than any header with three addresses
	assert send(rig, ok, 33, .management) == .refused // longer than any header
	assert send(rig, ok, 40, .management) == .refused // longer than the frame
	big := mgmt_frame(bss(7), 11, []u8{len: 2000}) // 2024 bytes: more than a slot holds
	assert send(rig, big, 24, .management) == .refused
	assert rig.nic.tx.refused_size == 4 && rig.nic.tx.sent == 0 && rig.card.q_next[5] == 0
	// The largest frame that fits a slot goes.
	fits := mgmt_frame(bss(7), 11, []u8{len: 1900})
	assert send(rig, fits, 24, .management) == .acked
	clean(rig)
}

// ---- the rate every frame is sent at --------------------------------------------------------

fn test_the_rate_is_the_lowest_basic_rate_with_the_cck_flag_only_for_cck() {
	rates := [
		typical_rates.clone(), // 1 Mb/s basic: PLCP 10, CCK
		[u8(0x8c), 0x12, 0x98, 0x24, 0xb0, 0x48], // 6 Mb/s basic: PLCP 13, no CCK
		[u8(0x02), 0x04, 0x8b, 0x96], // 5.5 Mb/s the lowest basic: PLCP 55
		[u8(0x0c), 0x12, 0x18, 0x24], // none basic: the lowest listed (6 Mb/s)
		[u8(0xec)], // only 54 Mb/s: PLCP 3
		[]u8{}, // none listed: 1 Mb/s
	]
	want_index := [0, 4, 2, 4, 15, 0]
	want_flags := [u32(0x420a), 0x400d, 0x4237, 0x400d, 0x4003, 0x420a]
	for i, r in rates {
		net := ap_net(1, 1, r, 100)
		ridx := min_basic_ridx(&net)
		assert ridx == want_index[i], 'case ${i}: index ${ridx}'
		got := tx_rate_n_flags(ridx, 3)
		assert got == want_flags[i], 'case ${i}: flags ${got:x}, wanted ${want_flags[i]:x}'
	}
	// Antenna B alone is valid: the rate names B.
	assert tx_rate_n_flags(0, 2) == 0x820a
}

// ---- notifications the firmware starts on its own ---------------------------------------------

fn test_a_time_event_notification_is_counted_and_kept_raw() {
	mut rig, _ := joined_rig()
	mut p := []u8{len: 24}
	put32(p.data, 16, 1) // action
	put32(p.data, 20, 7) // status
	rig.card.deliver(0x2a, 0, 0, 0, p) // without the origin bit
	rig.card.deliver(0x2a, 0, 0, rx_origin_firmware, p) // and with it
	_ = rig.nic.poll_rx()
	assert rig.nic.join.te_note_count == 2
	assert rig.nic.join.te_note_action == 1 && rig.nic.join.te_note_status == 7
	assert rig.nic.stray_responses == 0
}

// ---- the scheduler's table has room for every queue ---------------------------------------------

fn test_the_scheduler_table_holds_every_station_queue() {
	rig := configured_rig()
	assert rig.nic.sched.bytes >= u64(9) * scd_bc_bytes_per_queue // queues 0 to 8, entries and duplicates
	assert u64(max_queues) * scd_bc_bytes_per_queue <= rig.nic.sched.bytes
}
