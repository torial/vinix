// SPDX-License-Identifier: ISC
// WMI, the command channel carried by the WMI control HTC service (wmi.c, wmi.h in Linux 6.6). A
// command is [HTC frame header][u16 command id][u16 sequence][arguments], all multi-byte fields
// BIG-endian; the answer is the same shape with the same sequence number and the result as its
// arguments. Events from the target have bit 0x1000 set in the id and no sequence to match.
//
// Registers are reached through three commands: REG_READ (argument: one or more u32 addresses; the
// answer holds the same number of u32 values), REG_WRITE (pairs of u32 address and value, up to 62
// pairs) and REG_RMW (triples of address, bits to set, bits to clear; up to 15). This is how the
// host drives the chip's PHY: there is no other path to it.
module ath9k_htc

pub struct WmiMsg {
pub mut:
	ok          bool // false: too short to hold a WMI header
	is_event    bool
	id          u16
	seq         u16
	payload_off int // offset of the arguments/answer in the bytes given
	payload_len int
}

// Parse a WMI message (the payload of a frame from the WMI control endpoint).
pub fn wmi_parse(data &u8, len int) WmiMsg {
	mut m := WmiMsg{}
	if len < wmi_header_bytes { return m }
	m.ok = true
	m.id = be16_at(data, 0)
	m.seq = be16_at(data, 2)
	m.is_event = m.id & wmi_event_flag != 0
	m.payload_off = wmi_header_bytes
	m.payload_len = len - wmi_header_bytes
	return m
}

// Build a complete frame for the WMI endpoint `endpoint`: HTC header, WMI header, arguments.
// Returns its length, or 0 if it does not fit in `cap` or the arguments are longer than HTC allows.
pub fn wmi_build(buf &u8, cap int, endpoint u8, id u16, seq u16, args &u8, args_len int) int {
	payload := wmi_header_bytes + args_len
	n := htc_frame_header_bytes + payload
	if args_len < 0 || n > cap || payload > 0xffff { return 0 }
	htc_put_header(buf, endpoint, 0, payload)
	put_be16(buf, htc_frame_header_bytes, id)
	put_be16(buf, htc_frame_header_bytes + 2, seq)
	if args_len > 0 {
		unsafe { C.memcpy(buf + htc_frame_header_bytes + wmi_header_bytes, args, args_len) }
	}
	return n
}

// Argument builders. Each writes into `buf` (which must hold the bytes it says) and returns how many.
pub fn wmi_args_reg_read(buf &u8, addr u32) int {
	put_be32(buf, 0, addr)
	return 4
}

pub fn wmi_args_reg_write(buf &u8, addr u32, value u32) int {
	put_be32(buf, 0, addr)
	put_be32(buf, 4, value)
	return 8
}

pub fn wmi_args_reg_rmw(buf &u8, addr u32, set u32, clr u32) int {
	put_be32(buf, 0, addr)
	put_be32(buf, 4, set)
	put_be32(buf, 8, clr)
	return 12
}

// The commands pending state: one command at a time (Linux holds op_mutex), matched by sequence.
// The sequence starts at 1 and skips 0 when it wraps: Linux uses 0 as "nothing pending" after a
// timeout, so a wrapped command with sequence 0 would be indistinguishable from none.
pub struct WmiHost {
pub mut:
	tx_seq     u16
	pending    u16 // sequence of the command awaiting an answer; 0 = none
	pending_id u16
	// what happened to frames from the target
	answered   u32
	stale      u32 // an answer whose sequence is not the pending one (late, or never asked)
	events     u32
	short      u32
}

// Start a command: returns the sequence to put in the frame, or 0 if one is already pending.
pub fn (mut w WmiHost) begin(id u16) u16 {
	if w.pending != 0 { return 0 }
	w.tx_seq++
	if w.tx_seq == 0 { w.tx_seq = 1 }
	w.pending = w.tx_seq
	w.pending_id = id
	return w.tx_seq
}

// Give up on the pending command (the glue's timeout). A late answer then counts as stale.
pub fn (mut w WmiHost) abandon() {
	w.pending = 0
}

pub enum WmiRx {
	answer // matches the pending command; the caller reads the payload
	event
	stale
	invalid
}

// Classify a message from the target against the pending command. On `answer` the command is done.
pub fn (mut w WmiHost) on_message(data &u8, len int) (WmiRx, WmiMsg) {
	m := wmi_parse(data, len)
	if !m.ok {
		w.short++
		return WmiRx.invalid, m
	}
	if m.is_event {
		w.events++
		return WmiRx.event, m
	}
	if w.pending == 0 || m.seq != w.pending {
		w.stale++
		return WmiRx.stale, m
	}
	w.pending = 0
	w.answered++
	return WmiRx.answer, m
}
