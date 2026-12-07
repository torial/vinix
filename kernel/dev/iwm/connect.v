// SPDX-License-Identifier: ISC
// Authentication and association, the last two steps before the access point accepts data
// frames. Open system only: the frame builders are the Intel driver's own (the same layout the
// ath10k driver sends, written again here so the working driver is not touched).
//
// What is on the air, in order: an authentication request (algorithm 0, sequence 1), the access
// point's answer (algorithm 0, sequence 2, a status), an association request (capabilities,
// listen interval, SSID and supported rates), and its answer (capabilities, a status, the
// association id). Each frame goes out through `tx_frame` (so its transmit answer is recorded
// too) and each answer arrives as a received management frame, read by `take_join_mpdu`.
//
// Every status is kept as the access point sent it, in its own field: an access point may
// accept the authentication and refuse the association, and the two must not be mixed up. A
// refusal here is a report, not a card fault.
module iwm

const auth_frame_bytes = 30
const assoc_frame_max = 128
const auth_alg_open = u16(0)
const auth_seq_request = u16(1)
const auth_seq_answer = u16(2)
const fc_auth = u16(0x00b0)
const fc_assoc_req = u16(0x0000)
const fc_assoc_resp = u16(0x0010)
const fc_disassoc = u16(0x00a0)
const fc_deauth = u16(0x00c0)
const cap_ess = u16(0x0001)
const cap_privacy = u16(0x0010)
const assoc_listen_interval = u16(10)
const assoc_tries = 3 // requests per frame kind before giving up
const assoc_wait_ms = 300 // how long each request waits for its answer
const aid_max = u16(2007)
const aid_mask = u16(0x3fff) // the top two bits of the field are always set on the air

pub enum AssocResult {
	associated
	refused_state    // nothing sent: no completed join, another network, or a second attempt
	tx_refused       // the frame could not be sent (see Nic.tx)
	auth_not_acked   // no authentication request was acknowledged
	auth_unanswered  // acknowledged, but no authentication answer came
	auth_rejected    // answered with a non-zero status
	assoc_not_acked
	assoc_unanswered
	assoc_rejected   // answered with a non-zero status
	assoc_bad_aid    // accepted, but with an association id no access point may give
	deauthenticated  // the access point dropped us while we waited
	fault            // the card stopped answering
}

pub struct AssocReport {
pub mut:
	attempted bool // an exchange was started: one per join, until the image restarts
	waiting   u16  // frame control of the answer being waited for (0: none; the receive path reads this)
	// Authentication.
	auth_sent    u32
	auth_acked   u32 // requests the firmware reports sent and acknowledged
	auth_tx      TxOutcome // outcome of the latest request; only meaningful when auth_sent > 0
	auth_seen    bool
	auth_alg     u16
	auth_seq     u16
	auth_status  u16 // only meaningful when auth_seen
	// Association.
	assoc_sent   u32
	assoc_acked  u32
	assoc_tx     TxOutcome
	assoc_seen   bool
	assoc_status u16
	assoc_caps   u16
	aid_raw      u16 // the association id field as received, top bits included
	aid          u16 // the id once accepted
	// The access point dropped us.
	drop_seen   bool
	drop_kind   u16 // frame control: deauthentication or disassociation
	drop_reason u16
	// What the receive path did with frames while it waited, so silence can be told from
	// frames that were heard and set aside.
	rx_seen     u32 // frames the card handed over
	rx_short    u32 // too short for a management frame, or longer than the notification
	rx_status   u32 // the card flagged the frame (CRC or overrun)
	rx_not_ours u32 // another address, or not a management frame
	rx_other    u32 // a management frame of a kind that is not an answer
	rx_bad      u32 // the awaited kind, but not an answer (wrong algorithm or sequence, too short)
	rx_beacon   u32 // beacons from the access point (kept for their timing, not counted as strays)
	result      AssocResult
}

fn put_mgmt_header(b &u8, control u16, mac [6]u8, bssid [6]u8) {
	store_half(b, 0, control)
	for i in 0 .. 6 {
		unsafe {
			b[4 + i] = bssid[i]
			b[10 + i] = mac[i]
			b[16 + i] = bssid[i]
		}
	}
	// Duration and sequence control stay zero: the firmware numbers the frame (SEQ_CTL).
}

// An open-system authentication request: header, algorithm 0, sequence 1, status 0.
fn auth_request(mac [6]u8, bssid [6]u8, out &u8) u32 {
	unsafe { C.memset(out, 0, auth_frame_bytes) }
	put_mgmt_header(out, fc_auth, mac, bssid)
	store_half(out, 24, auth_alg_open)
	store_half(out, 26, auth_seq_request)
	return auth_frame_bytes
}

// An association request for `net`: what a station that speaks legacy rates only says. It
// advertises no short preamble or short slot (the MAC context is long preamble and long slot) and
// no HT. Returns the length, 0 for a network that cannot be described (no name, or no rates).
fn assoc_request(mac [6]u8, net &Network, out &u8) u32 {
	if net.ssid_len == 0 || net.ssid_len > 32 || net.rate_count == 0 { return 0 }
	unsafe { C.memset(out, 0, assoc_frame_max) }
	put_mgmt_header(out, fc_assoc_req, mac, net.bssid)
	// ESS always (an infrastructure station says so whatever the beacon did); privacy as the access
	// point advertises it; nothing else.
	store_half(out, 24, cap_ess | (net.capabilities & cap_privacy))
	store_half(out, 26, assoc_listen_interval)
	mut at := u32(28)
	unsafe {
		out[at] = 0 // SSID element
		out[at + 1] = net.ssid_len
		for i in u32(0) .. u32(net.ssid_len) { out[at + 2 + i] = net.ssid[i] }
	}
	at += 2 + u32(net.ssid_len)
	mut remaining := u32(net.rate_count)
	mut copied := u32(0)
	for id in [u8(1), 50]! { // supported rates, then extended supported rates
		if remaining == 0 { break }
		count := if remaining > 8 { u32(8) } else { remaining }
		unsafe {
			out[at] = id
			out[at + 1] = u8(count)
			for i in u32(0) .. count { out[at + 2 + i] = net.rates[copied + i] }
		}
		at += 2 + count
		copied += count
		remaining -= count
	}
	return at
}

// A received management frame while an exchange waits for its answer. `payload` is the receive
// notification: a short header, the frame, then the card's status word.
fn (mut n Nic) take_join_mpdu(payload &u8, plen u32) {
	n.assoc.rx_seen++
	if plen < rx_mpdu_header_bytes {
		n.assoc.rx_short++
		return
	}
	length := u32(load_half(payload, 0))
	if length < mgmt_header_bytes + 2 || rx_mpdu_header_bytes + length + 4 > plen {
		n.assoc.rx_short++
		return
	}
	status := n.frame_word(payload, rx_mpdu_header_bytes + length)
	if status & rx_mpdu_status_crc_ok == 0 || status & rx_mpdu_status_overrun_ok == 0 {
		n.assoc.rx_status++
		return
	}
	f := unsafe { payload + rx_mpdu_header_bytes }
	control := load_half(f, 0)
	// A beacon from the access point is not an answer, but its timing is wanted once we are
	// associated (see post.v): kept, and not counted as a stray.
	if control & 0x00fc == fc_beacon && length >= mgmt_header_bytes && same_addr(f, 10, n.join.bssid) &&
		same_addr(f, 16, n.join.bssid) {
		n.assoc.rx_beacon++
		n.note_beacon(f, length)
		return
	}
	// Version 0, type management, no distribution-system bits; sent by the access point to us.
	if control & 0x030f != 0 || !same_addr(f, 4, n.mac) || !same_addr(f, 10, n.join.bssid) ||
		!same_addr(f, 16, n.join.bssid) {
		n.assoc.rx_not_ours++
		return
	}
	kind := control & 0x00fc
	if kind == fc_deauth || kind == fc_disassoc {
		if length < mgmt_header_bytes + 2 {
			n.assoc.rx_short++
			return
		}
		n.assoc.drop_seen = true
		n.assoc.drop_kind = kind
		n.assoc.drop_reason = load_half(f, 24)
		return
	}
	if kind != n.assoc.waiting {
		n.assoc.rx_other++
		return
	}
	if length < 30 {
		n.assoc.rx_bad++
		return
	}
	if kind == fc_auth {
		n.assoc.auth_alg = load_half(f, 24)
		n.assoc.auth_seq = load_half(f, 26)
		if n.assoc.auth_alg != auth_alg_open || n.assoc.auth_seq != auth_seq_answer {
			n.assoc.rx_bad++
			return
		}
		n.assoc.auth_status = load_half(f, 28)
		n.assoc.auth_seen = true
	} else {
		n.assoc.assoc_caps = load_half(f, 24)
		n.assoc.assoc_status = load_half(f, 26)
		n.assoc.aid_raw = load_half(f, 28)
		n.assoc.assoc_seen = true
	}
}

fn same_addr(frame &u8, at u32, mac [6]u8) bool {
	for i in u32(0) .. 6 {
		if unsafe { frame[at + i] } != mac[i] { return false }
	}
	return true
}

// Keep reading until the awaited answer is in, the access point drops us, or the wait is up. A
// card that flags an error ends the wait as a failure.
fn (mut n Nic) wait_answer(want u16) bool {
	for _ in 0 .. assoc_wait_ms {
		_ = n.poll_rx()
		if n.assoc.drop_seen || (want == fc_auth && n.assoc.auth_seen) ||
			(want == fc_assoc_resp && n.assoc.assoc_seen) { return true }
		if n.rd(csr_int) & (int_bit_hw_err | int_bit_sw_err) != 0 {
			n.fail(.hardware_error)
			return false
		}
		n.delay(1000)
	}
	return false
}

fn (mut n Nic) assoc_end(result AssocResult) AssocResult {
	n.assoc.waiting = 0
	n.assoc.result = result
	return result
}

// Authenticate with, then associate to, the access point `net` that `join_contexts` set up.
// Runs once per join (a second attempt needs the image restarted, like a second join). Never
// throws the card away for a refusal: the answer is the report in `n.assoc`.
pub fn (mut n Nic) associate(net &Network) AssocResult {
	if !n.join.complete || n.assoc.attempted || net.bssid != n.join.bssid {
		return .refused_state
	}
	n.assoc = AssocReport{ attempted: true }
	n.beacon = BeaconInfo{} // timing is wanted from this access point, heard from now on
	mut frame := [assoc_frame_max]u8{}
	// Authentication.
	alen := auth_request(n.mac, net.bssid, &frame[0])
	n.assoc.waiting = fc_auth
	for _ in 0 .. assoc_tries {
		n.assoc.auth_sent++
		outcome := n.tx_frame(&frame[0], alen, mgmt_header_bytes, .management)
		n.assoc.auth_tx = outcome
		if outcome == .fault { return n.assoc_end(.fault) }
		if outcome == .refused { return n.assoc_end(.tx_refused) }
		if outcome == .acked { n.assoc.auth_acked++ }
		// The answer can arrive while the transmit answer is being read.
		if n.assoc.auth_seen || n.assoc.drop_seen { break }
		if outcome == .acked && n.wait_answer(fc_auth) { break }
		if n.failure.path_broken() { return n.assoc_end(.fault) }
	}
	if n.assoc.drop_seen { return n.assoc_end(.deauthenticated) }
	if !n.assoc.auth_seen {
		return n.assoc_end(if n.assoc.auth_acked == 0 { AssocResult.auth_not_acked } else { AssocResult.auth_unanswered })
	}
	if n.assoc.auth_status != 0 { return n.assoc_end(.auth_rejected) }
	// Association.
	rlen := assoc_request(n.mac, net, &frame[0])
	if rlen == 0 { return n.assoc_end(.refused_state) }
	n.assoc.waiting = fc_assoc_resp
	for _ in 0 .. assoc_tries {
		n.assoc.assoc_sent++
		outcome := n.tx_frame(&frame[0], rlen, mgmt_header_bytes, .association)
		n.assoc.assoc_tx = outcome
		if outcome == .fault { return n.assoc_end(.fault) }
		if outcome == .refused { return n.assoc_end(.tx_refused) }
		if outcome == .acked { n.assoc.assoc_acked++ }
		if n.assoc.assoc_seen || n.assoc.drop_seen { break }
		if outcome == .acked && n.wait_answer(fc_assoc_resp) { break }
		if n.failure.path_broken() { return n.assoc_end(.fault) }
	}
	if n.assoc.drop_seen { return n.assoc_end(.deauthenticated) }
	if !n.assoc.assoc_seen {
		return n.assoc_end(if n.assoc.assoc_acked == 0 { AssocResult.assoc_not_acked } else { AssocResult.assoc_unanswered })
	}
	if n.assoc.assoc_status != 0 { return n.assoc_end(.assoc_rejected) }
	aid := n.assoc.aid_raw & aid_mask
	if aid == 0 || aid > aid_max { return n.assoc_end(.assoc_bad_aid) }
	n.assoc.aid = aid
	return n.assoc_end(.associated)
}

pub fn assoc_result_name(r AssocResult) &char {
	return match r {
		.associated { c'associated' }
		.refused_state { c'refused: no completed join, another network, or already tried' }
		.tx_refused { c'a frame could not be sent' }
		.auth_not_acked { c'authentication request never acknowledged' }
		.auth_unanswered { c'authentication acknowledged, no answer' }
		.auth_rejected { c'authentication rejected' }
		.assoc_not_acked { c'association request never acknowledged' }
		.assoc_unanswered { c'association acknowledged, no answer' }
		.assoc_rejected { c'association rejected' }
		.assoc_bad_aid { c'association accepted with an impossible id' }
		.deauthenticated { c'dropped by the access point' }
		.fault { c'the card stopped answering' }
	}
}
