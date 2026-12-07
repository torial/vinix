// SPDX-License-Identifier: ISC
// Transmitting one frame on the first station queue (queue 5, best effort), the way OpenBSD's
// iwm_tx does it: a command header, the TX command, the 802.11 header (padded to a multiple of
// four bytes) and the payload, described by a descriptor of two or three buffers, with the byte
// count the scheduler wants written before the doorbell. Polled and one frame at a time: the
// frame is waited for until the firmware says what became of it (or the wait runs out), because
// the callers (authentication, association, one packet at a time on the data path) need the
// answer, and the NIC lock is held so the card cannot go to sleep with a frame in flight.
//
// Deliberate differences from the reference, each written down so a hardware result can be read
// against them:
//   - Every frame goes at the lowest basic rate of the access point, data included. The
//     reference lets the firmware pick from a rate table it is given with LQ_CMD after
//     association; that command is not sent yet, so a data frame at the lowest rate is slow but
//     needs nothing else.
//   - No encryption, no aggregation, no RTS protection, no QoS: management frames and plain data.
//   - A frame that is not answered in time keeps its slot (the card may still read it); a late
//     answer frees it. Thirty-two such slots and no frame can be sent until the radio restarts.
module iwm

pub enum TxKind {
	management   // authentication, deauthentication and the like
	association  // association and reassociation requests: the firmware waits a little longer
	data         // a data frame (a non-QoS one: nothing here builds the QoS control field)
}

pub enum TxOutcome {
	queued    // on the queue, answer not waited for (the data path)
	acked     // the firmware reports the frame sent and, where one is due, acknowledged
	failed    // answered, but not as a success: see Nic.tx.last_status
	timed_out // no answer within the wait: the slot stays busy
	refused   // nothing was sent: see Nic.tx for the reason counter
	fault     // the card stopped answering or flagged an error: Nic.failure says which
}

pub struct TxReport {
pub mut:
	sent               u32 // frames handed to the card
	answered           u32 // answers matched to a frame
	acked              u32
	failed             u32
	timed_out          u32
	refused_state      u32 // no station for the access point yet
	refused_size       u32 // a frame that does not fit a slot, or a header length that cannot be
	refused_full       u32 // every slot is still waiting for its answer
	stray              u32 // answers for no frame in flight, or for another queue
	malformed          u32 // answers too short or claiming more than one frame
	last_status        u32 // the status word of the latest answer
	last_rate          u32 // the rate_n_flags it reports
	last_failure_frame u32 // attempts that went unacknowledged
	last_len           u32 // the length of the latest frame sent
}

// The lowest rate the access point lists as basic (a rate is "basic" when its top bit is set),
// by the reference's rate index; with none basic, the lowest it lists at all; with none, 1 Mb/s.
// The reference's own choice is the minimum basic rate of the BSS.
fn min_basic_ridx(net &Network) int {
	mut any := -1
	for ridx in 0 .. last_legacy_rate + 1 {
		want := legacy_rate_by_index[ridx]
		if want == 0 { continue }
		for k in 0 .. int(net.rate_count) {
			r := net.rates[k]
			if r & 0x7f != want { continue }
			if r & rate_basic_bit != 0 { return ridx }
			if any == -1 { any = ridx }
			break
		}
	}
	return if any == -1 { 0 } else { any }
}

// rate_n_flags for a legacy rate: the PLCP code, the CCK flag for 1 to 11 Mb/s, and one valid
// antenna (the reference uses antenna A for this family; the lowest valid one is the same thing
// when A is valid, and still a usable choice when only B is).
fn tx_rate_n_flags(ridx int, tx_antennas u32) u32 {
	mut flags := u32(plcp_by_index[ridx])
	if ridx < first_ofdm_rate { flags |= rate_mcs_cck_msk }
	flags |= if tx_antennas & 1 != 0 { rate_mcs_ant_a_msk } else { rate_mcs_ant_b_msk }
	return flags
}

// The scheduler's byte count for one frame: the frame, the CRC and the delimiter, in dwords
// where the firmware says so, with the station in the top four bits.
fn (n &Nic) tx_sched_entry(sta_id u8, frame_len u32) u16 {
	mut length := frame_len + tx_crc_size + tx_delimiter_size
	if n.fw_flags & ucode_flags_dw_bc_table != 0 { length = (length + 3) / 4 }
	return (u16(sta_id) << 12) | u16(length)
}

fn (mut n Nic) tx_update_sched(queue u32, idx u32, frame_len u32) {
	val := n.tx_sched_entry(bss_sta_id, frame_len)
	table := unsafe { n.sched.virt + u64(queue) * scd_bc_bytes_per_queue }
	store_half(table, idx * 2, val)
	if idx < 64 { store_half(table, (u32(256) + idx) * 2, val) }
}

// Put `frame` (an 802.11 frame whose first `hdr_len` bytes are its header, without the FCS) on the
// queue and ring the doorbell, without waiting for the firmware's answer: `.queued`, or the reason
// nothing was sent (`.refused`, `.fault`). The slot stays busy until the answer frees it
// (`take_tx_response`) or the data path's reaper does. With `hold` the NIC lock taken for the
// doorbell is left held for the caller (who releases it) and the slot is named as the one being
// waited for; without it the lock is released before returning. Never sleeps beyond the NIC lock
// itself, which is immediate while the data path holds the card awake.
fn (mut n Nic) tx_submit(frame &u8, frame_len u32, hdr_len u32, kind TxKind, hold bool) TxOutcome {
	if !n.join.complete || !n.station_queue_ready || n.tx_bufs.bus == 0 {
		n.tx.refused_state++
		return .refused
	}
	// The header must hold the address fields the TX command reads (three addresses at least)
	// and be inside the frame; the slot must hold command, padded header and payload.
	pad := (4 - (hdr_len & 3)) & 3
	if hdr_len < 24 || hdr_len > 32 || hdr_len > frame_len ||
		u32(tx_cmd_header_bytes + tx_cmd_bytes) + hdr_len + pad + (frame_len - hdr_len) > tx_slot_bytes {
		n.tx.refused_size++
		return .refused
	}
	idx := n.tx_cur
	slot := idx & u32(tx_frame_slots - 1)
	if n.tx_busy & (u32(1) << slot) != 0 {
		n.tx.refused_full++
		return .refused
	}
	if !n.nic_lock() {
		n.fail(.nic_lock_timeout)
		return .fault
	}
	queue := dqa_min_mgmt_queue
	payload_len := frame_len - hdr_len
	buf := unsafe { n.tx_bufs.virt + u64(slot) * tx_slot_bytes }
	buf_bus := n.tx_bufs.bus + u64(slot) * tx_slot_bytes
	unsafe {
		C.memset(buf, 0, tx_cmd_header_bytes + tx_cmd_bytes + 32)
		buf[0] = cmd_tx
		buf[1] = 0
		buf[2] = u8(idx)
		buf[3] = u8(queue)
	}
	cmd := unsafe { buf + tx_cmd_header_bytes }
	multicast := (unsafe { frame[4] } & 1) != 0
	mut flags := tx_cmd_flg_bt_dis | tx_cmd_flg_seq_ctl // no QoS control field: the card numbers the frame
	if !multicast { flags |= tx_cmd_flg_ack }
	mut offload := u16(0)
	if pad != 0 {
		flags |= tx_cmd_flg_mh_pad
		offload |= tx_offload_pad
	}
	store_half(cmd, 0, u16(frame_len))
	store_half(cmd, 2, offload)
	store_word(cmd, 4, flags)
	store_word(cmd, 12, n.tx_rate_n_flags)
	scratch := buf_bus + u64(tx_cmd_header_bytes) + 8 // the scratch field inside this slot's own command
	unsafe {
		cmd[16] = bss_sta_id
		cmd[49] = tx_rts_retry_limit
	}
	store_word(cmd, 40, tx_life_time_infinite)
	store_word(cmd, 44, u32(scratch))
	unsafe { cmd[48] = u8(scratch >> 32) }
	if kind == .data {
		unsafe {
			cmd[50] = tx_data_retry_limit
			cmd[51] = tid_non_qos
		}
	} else {
		unsafe {
			cmd[50] = tx_mgmt_retry_limit
			cmd[51] = tx_tid_mgmt
		}
		store_half(cmd, 52, if kind == .association { tx_pm_timeout_assoc } else { tx_pm_timeout_mgmt })
	}
	head := u32(tx_cmd_header_bytes + tx_cmd_bytes)
	unsafe {
		C.memcpy(buf + head, frame, hdr_len)
		if payload_len > 0 { C.memcpy(buf + head + hdr_len + pad, frame + hdr_len, payload_len) }
	}
	// The descriptor: the first sixteen bytes of the command, the rest of the command and the
	// header, then the payload.
	tfd := unsafe { n.data_rings[0].virt + u64(idx) * u64(tfd_bytes) }
	tbs := if payload_len > 0 { u8(3) } else { u8(2) }
	unsafe {
		C.memset(tfd, 0, tfd_bytes)
		tfd[tfd_num_tbs_offset] = tbs
	}
	n.tx_tb(tfd, 0, buf_bus, tx_tb0_bytes)
	n.tx_tb(tfd, 1, buf_bus + u64(tx_tb0_bytes), head + hdr_len + pad - tx_tb0_bytes)
	if payload_len > 0 { n.tx_tb(tfd, 2, buf_bus + u64(head + hdr_len + pad), payload_len) }
	n.tx_update_sched(queue, idx, frame_len)
	n.hw.barrier()
	n.tx_busy |= u32(1) << slot
	if hold {
		n.tx_wait_idx = idx
		n.tx_wait_done = false
	}
	n.data.sent_ns[slot] = n.hw.clock(n.hw.cookie)
	n.tx_cur = (idx + 1) & u32(tx_ring_count - 1)
	n.tx.sent++
	n.tx.last_len = frame_len
	n.wr(hbus_targ_wrptr, (queue << 8) | n.tx_cur)
	if !hold { n.nic_unlock() }
	return .queued
}

// Send `frame` and wait for the firmware's answer. A refusal sends nothing. The NIC lock is held
// until the answer is in (or the wait runs out) so the card cannot go to sleep with the frame in
// flight.
pub fn (mut n Nic) tx_frame(frame &u8, frame_len u32, hdr_len u32, kind TxKind) TxOutcome {
	outcome := n.tx_submit(frame, frame_len, hdr_len, kind, true)
	if outcome != .queued { return outcome }
	mut hw_error := false
	for _ in 0 .. tx_wait_ms {
		_ = n.poll_rx()
		if n.tx_wait_done { break }
		if n.rd(csr_int) & (int_bit_hw_err | int_bit_sw_err) != 0 {
			hw_error = true
			break
		}
		n.delay(1000)
	}
	done := n.tx_wait_done
	n.tx_wait_idx = u32(0xffffffff)
	n.nic_unlock()
	if hw_error {
		n.fail(.hardware_error)
		return .fault
	}
	if !done {
		n.tx.timed_out++
		return .timed_out
	}
	return if n.tx.last_status & tx_status_mask == tx_status_success { TxOutcome.acked } else { TxOutcome.failed }
}

fn (mut n Nic) tx_tb(tfd &u8, which u32, bus u64, length u32) {
	at := u32(tfd_tb_offset) + which * 6
	store_word(tfd, at, u32(bus))
	store_half(tfd, at + 4, u16(((bus >> 32) & 0xf) | (u64(length) << 4)))
}

// The firmware's answer to a frame: byte 0 the frame count (one: nothing here aggregates),
// the attempts that went unacknowledged at 3, the rate at 4, then the status word at 36.
// Matched to a frame by the slot index in the header, and only for a slot still waiting.
fn (mut n Nic) take_tx_response(idx u8, qid u8, payload &u8, plen u32) {
	if u32(qid & 0x7f) != dqa_min_mgmt_queue || plen < tx_resp_bytes || unsafe { payload[0] } != 1 {
		if plen < tx_resp_bytes || unsafe { payload[0] } != 1 { n.tx.malformed++ } else { n.tx.stray++ }
		return
	}
	slot := u32(idx) & u32(tx_frame_slots - 1)
	if n.tx_busy & (u32(1) << slot) == 0 {
		n.tx.stray++
		return
	}
	n.tx_busy &= ~(u32(1) << slot)
	n.tx.answered++
	status := u32(load_half(payload, tx_resp_status_offset))
	n.tx.last_status = status
	n.tx.last_rate = n.frame_word(payload, 4)
	n.tx.last_failure_frame = u32(unsafe { payload[3] })
	if status & tx_status_mask == tx_status_success { n.tx.acked++ } else { n.tx.failed++ }
	if u32(idx) == n.tx_wait_idx { n.tx_wait_done = true }
}

pub fn tx_outcome_name(o TxOutcome) &char {
	return match o {
		.queued { c'queued, answer not waited for' }
		.acked { c'acknowledged' }
		.failed { c'sent, not acknowledged (the firmware reported a failure)' }
		.timed_out { c'no answer from the firmware' }
		.refused { c'not sent' }
		.fault { c'the card stopped answering' }
	}
}
