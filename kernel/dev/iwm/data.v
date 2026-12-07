// SPDX-License-Identifier: ISC
// The data path: Ethernet frames out of the network stack onto the air, and frames from the access
// point into a queue the platform glue hands to the stack. Everything here is polled and never
// sleeps, because the callers are the scheduler's device poll (receive) and the stack's send
// callback (transmit), neither of which may wait for the card.
//
// Transmit does not wait for the firmware's answer, unlike the association exchange: a frame is
// built into one of the 32 slots, the doorbell is rung and the call returns; the answer frees the
// slot when the poll reads it. A slot whose answer never comes is freed by `data_tick` after a few
// seconds (counted, so a card that stops answering is visible, not silent).
//
// Receive converts each data frame on the spot into an Ethernet frame in a small ring. The glue
// takes frames out of the ring after it has let go of the card's lock, because the stack answers
// some frames at once (ARP, TCP acknowledgements) by sending, which comes straight back here.
//
// The card is kept awake for as long as the data path is up (one reference on the NIC lock, taken
// in `data_start` and given back in `data_stop`), so a send never has to wait for the hardware to
// wake. The firmware's own power saving between frames is the device power mode set during
// configuration; the station itself is told not to doze (see post.v).
module iwm

pub const eth_ring_slots = 16
const eth_ring_bytes = eth_ring_slots * eth_slot_bytes
const data_scratch_bytes = 1600
const data_reap_ns = u64(3000000000) // a slot unanswered this long is given up
// An access point forgets an idle station after a few minutes; a null frame this often is
// cheap and keeps the association. (Much shorter than the usual 300 s, and much longer than the
// lease traffic, so it is rare on a busy link.)
const data_keepalive_ns = u64(30000000000)

pub enum DataSend {
	queued
	not_up       // the data path is not running
	short        // not an Ethernet frame
	oversize     // too big for a slot
	wrong_source // the Ethernet source is not this station
	no_slot      // every transmit slot is still waiting for its answer
	fault        // the card stopped answering
}

pub struct DataState {
pub mut:
	up           bool // frames flow: set by data_start, cleared by data_stop
	holds_awake  bool // one reference of the NIC lock belongs to this path
	dropped      bool // the access point sent a deauthentication or disassociation
	drop_kind    u16  // its frame control
	drop_reason  u16
	last_tx_ns   u64 // when a frame was last queued (keep-alive timing)
	last_seq     u32 // sequence number of the last unicast frame converted
	seq_valid    bool
	// Transmit counters (the frame-level ones are in Nic.tx).
	tx_queued    u32
	tx_not_up    u32
	tx_short     u32
	tx_oversize  u32
	tx_source    u32
	tx_no_slot   u32
	tx_keepalive u32
	tx_reaped    u32
	// Receive counters.
	rx_frames     u32 // receive notifications read while the path was up
	rx_short      u32 // too short, or longer than the notification
	rx_status     u32 // the card flagged the frame (CRC or overrun)
	rx_queued     u32 // converted and put in the ring
	rx_duplicate  u32 // a retransmission of the frame just converted
	rx_ring_full  u32 // converted, but the glue had not emptied the ring
	rx_ctrl       u32 // control frames and anything else that is neither management nor data
	rx_mgmt_other u32 // management frames that are not a beacon, deauthentication or disassociation
	rx_beacons    u32 // beacons from the access point
	rx_drop       [rx_drop_kinds]u32
	// What the glue did with the ring: frames the stack took and ones it refused.
	rx_taken      u32
	rx_refused    u32
	// The ring of converted frames.
	ring_head u32
	ring_tail u32
	ring_len  [eth_ring_slots]u32
	ring      [eth_ring_bytes]u8
	sent_ns   [tx_frame_slots]u64 // when each transmit slot was queued
	scratch   [data_scratch_bytes]u8 // the 802.11 frame being built for one send
}

fn (n &Nic) now_ns() u64 { return n.hw.clock(n.hw.cookie) }

// Forget everything about the last session. A memset, not an assignment, because the struct holds
// the ring (a stack temporary of that size is not wanted in a kernel).
pub fn (mut n Nic) data_reset() {
	unsafe { C.memset(voidptr(&n.data), 0, sizeof(DataState)) }
	n.beacon = BeaconInfo{}
	n.post = PostReport{}
}

// Start the data path: take the card awake and let frames flow. Returns false if the card will
// not stay awake.
pub fn (mut n Nic) data_start() bool {
	if n.data.up { return true }
	if !n.nic_lock() { return n.fail(.nic_lock_timeout) }
	n.data.holds_awake = true
	n.data.up = true
	n.data.dropped = false
	n.data.last_tx_ns = n.now_ns()
	return true
}

// Stop it: frames are no longer taken or sent, and the card may sleep again. Safe to call twice,
// and after the card was reset (which already cleared the lock count).
pub fn (mut n Nic) data_stop() {
	n.data.up = false
	if n.data.holds_awake {
		n.data.holds_awake = false
		if n.locks > 0 { n.nic_unlock() }
	}
}

// ---- Receive ------------------------------------------------------------------------------

// A frame from the access point (or heard on the channel), while the data path is up. `payload` is
// the receive notification: a short header, the frame, then the card's status word.
fn (mut n Nic) take_data_mpdu(payload &u8, plen u32) {
	n.data.rx_frames++
	if plen < rx_mpdu_header_bytes {
		n.data.rx_short++
		return
	}
	length := u32(load_half(payload, 0))
	if length < 10 || rx_mpdu_header_bytes + length + 4 > plen {
		n.data.rx_short++
		return
	}
	status := n.frame_word(payload, rx_mpdu_header_bytes + length)
	if status & rx_mpdu_status_crc_ok == 0 || status & rx_mpdu_status_overrun_ok == 0 {
		n.data.rx_status++
		return
	}
	f := unsafe { payload + rx_mpdu_header_bytes }
	control := load_half(f, 0)
	ftype := (control >> 2) & 3
	if ftype == 0 {
		n.take_mgmt_while_up(f, length, control)
		return
	}
	if ftype != 2 {
		n.data.rx_ctrl++
		return
	}
	if n.data.ring_head - n.data.ring_tail >= u32(eth_ring_slots) {
		n.data.rx_ring_full++
		return
	}
	slot := n.data.ring_head & u32(eth_ring_slots - 1)
	out := unsafe { &n.data.ring[slot * u32(eth_slot_bytes)] }
	elen, why := data_to_ethernet(f, length, n.join.bssid, n.mac, out, u32(eth_slot_bytes))
	if why != .none {
		n.data.rx_drop[int(why)]++
		return
	}
	// A retransmission carries the retry bit and the sequence number of the frame before it. Only
	// unicast frames are checked (a group frame is not acknowledged, so it is not retried).
	if unsafe { f[4] } & 1 == 0 {
		seq := u32(load_half(f, 22) >> 4)
		if unsafe { f[1] } & fc1_retry != 0 && n.data.seq_valid && n.data.last_seq == seq {
			n.data.rx_duplicate++
			return
		}
		n.data.last_seq = seq
		n.data.seq_valid = true
	}
	n.data.ring_len[slot] = elen
	n.data.ring_head++
	n.data.rx_queued++
}

// A management frame while the data path is up: the access point dropping us matters most.
// Beacons are kept for their timing; anything else is counted.
fn (mut n Nic) take_mgmt_while_up(f &u8, length u32, control u16) {
	if length < mgmt_header_bytes || !same_addr(f, 10, n.join.bssid) || !same_addr(f, 16, n.join.bssid) {
		n.data.rx_mgmt_other++
		return
	}
	kind := control & 0x00fc
	to_us := same_addr(f, 4, n.mac) || unsafe { f[4] } & 1 != 0
	if kind == fc_deauth || kind == fc_disassoc {
		if to_us && length >= mgmt_header_bytes + 2 {
			n.data.dropped = true
			n.data.drop_kind = kind
			n.data.drop_reason = load_half(f, 24)
		}
		return
	}
	if kind == fc_beacon {
		n.data.rx_beacons++
		n.note_beacon(f, length)
		return
	}
	n.data.rx_mgmt_other++
}

// The converted frame at the front of the ring, or a null pointer and 0. The frame stays in the
// ring until `eth_pop`.
pub fn (n &Nic) eth_front() (&u8, u32) {
	if n.data.ring_head == n.data.ring_tail { return unsafe { nil }, 0 }
	slot := n.data.ring_tail & u32(eth_ring_slots - 1)
	return unsafe { &n.data.ring[slot * u32(eth_slot_bytes)] }, n.data.ring_len[slot]
}

pub fn (mut n Nic) eth_pop() {
	if n.data.ring_head != n.data.ring_tail { n.data.ring_tail++ }
}

pub fn (n &Nic) eth_pending() bool { return n.data.ring_head != n.data.ring_tail }

// ---- Transmit -----------------------------------------------------------------------------

// Queue one Ethernet frame for the access point. Never waits.
pub fn (mut n Nic) data_send(eth &u8, elen u32) DataSend {
	if !n.data.up {
		n.data.tx_not_up++
		return .not_up
	}
	frame := unsafe { &n.data.scratch[0] }
	flen, why := ethernet_to_data(eth, elen, n.join.bssid, n.mac, frame, u32(data_scratch_bytes))
	match why {
		.short {
			n.data.tx_short++
			return .short
		}
		.oversize {
			n.data.tx_oversize++
			return .oversize
		}
		.wrong_source {
			n.data.tx_source++
			return .wrong_source
		}
		.none {}
	}
	outcome := n.tx_submit(frame, flen, dot11_data_header, .data, false)
	if outcome == .fault { return .fault }
	if outcome != .queued {
		n.data.tx_no_slot++
		return .no_slot
	}
	n.data.tx_queued++
	n.data.last_tx_ns = n.now_ns()
	return .queued
}

// Housekeeping for the poll: free slots whose answers are long overdue, and keep an idle
// association alive. `now` is the clock reading in nanoseconds.
pub fn (mut n Nic) data_tick(now u64) {
	if !n.data.up { return }
	if n.tx_busy != 0 {
		for slot in 0 .. tx_frame_slots {
			bit := u32(1) << u32(slot)
			if n.tx_busy & bit != 0 && now > n.data.sent_ns[slot] && now - n.data.sent_ns[slot] > data_reap_ns {
				n.tx_busy &= ~bit
				n.data.tx_reaped++
			}
		}
	}
	if !n.data.dropped && now > n.data.last_tx_ns && now - n.data.last_tx_ns > data_keepalive_ns {
		frame := unsafe { &n.data.scratch[0] }
		flen := null_data_frame(n.join.bssid, n.mac, frame)
		// Stamped whether or not it was queued: a full queue is not made worse by trying every poll.
		n.data.last_tx_ns = now
		if n.tx_submit(frame, flen, dot11_data_header, .data, false) == .queued { n.data.tx_keepalive++ }
	}
}

pub fn data_send_name(s DataSend) &char {
	return match s {
		.queued { c'queued' }
		.not_up { c'the data path is not running' }
		.short { c'not an Ethernet frame' }
		.oversize { c'too big' }
		.wrong_source { c'source address is not this station' }
		.no_slot { c'every transmit slot is waiting for an answer' }
		.fault { c'the card stopped answering' }
	}
}
