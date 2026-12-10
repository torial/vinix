// SPDX-License-Identifier: ISC
module ath9k_htc

import os

// "0a 0B ff" -> bytes. Spaces ignored. For test vectors written out by hand from the source.
fn hex(s string) []u8 {
	mut out := []u8{}
	mut hi := -1
	for c in s {
		if c == ` ` || c == `\n` || c == `\t` { continue }
		v := if c >= `0` && c <= `9` {
			int(c - `0`)
		} else if c >= `a` && c <= `f` {
			int(c - `a`) + 10
		} else if c >= `A` && c <= `F` {
			int(c - `A`) + 10
		} else {
			panic('hex(): bad character ${c.ascii_str()}')
		}
		if hi < 0 {
			hi = v
		} else {
			out << u8(hi * 16 + v)
			hi = -1
		}
	}
	if hi >= 0 { panic('hex(): odd number of digits') }
	return out
}

// n bytes of a pattern that differs for every position and every seed.
fn pattern(n int, seed int) []u8 {
	mut out := []u8{cap: n}
	for i in 0 .. n { out << u8((i * 7 + seed * 31 + (i >> 8) * 13 + 1) & 0xff) }
	return out
}

// ---- receive-stream builders

// One packet as the chip sends it: length, tag, payload, padding to a multiple of four.
fn rx_pkt(payload []u8) []u8 {
	mut out := []u8{}
	out << u8(payload.len)
	out << u8(payload.len >> 8)
	out << u8(0x00) // tag 0x4e00, little-endian
	out << u8(0x4e)
	out << payload
	for out.len % 4 != 0 { out << 0 }
	return out
}

// Feed one transfer and return the packets it produced, copied out of wherever they live.
fn feed_all(mut s RxSplitter, transfer []u8) ([][]u8, bool) {
	mut batch := RxBatch{}
	s.feed(transfer.data, transfer.len, mut batch)
	mut got := [][]u8{}
	for i in 0 .. batch.count {
		p := batch.pkts[i]
		ptr := s.packet_ptr(transfer.data, p)
		mut b := []u8{cap: p.len}
		for j in 0 .. p.len { b << unsafe { ptr[j] } }
		got << b
	}
	return got, batch.transfer_dropped
}

// ---- driving the whole host stack against the fake

struct Session {
mut:
	t    FakeTarget
	htc  HtcHost
	wmi  WmiHost
	buf  [512]u8
	wmi_ep int = -1
}

// Run the firmware download through the plan, then answer from the fake. false at the first failure.
fn (mut s Session) load_firmware(image []u8) bool {
	mut plan, ok := fw_plan_new(u32(image.len))
	if !ok { return false }
	for {
		step, more := plan.next()
		if !more { break }
		data := image[int(step.offset)..int(step.offset + step.len)]
		if !s.t.control_out(int(step.request), int(step.value), data) { return false }
	}
	return true
}

// Pull every queued frame from the target through the HTC host layer. Returns the frames seen.
fn (mut s Session) pump() []HtcRx {
	mut seen := []HtcRx{}
	for {
		f := s.t.interrupt_in() or { break }
		seen << s.htc.on_frame(f.data, f.len)
	}
	return seen
}

fn (mut s Session) send(n int) bool {
	if n == 0 { return false }
	mut frame := []u8{cap: n}
	for i in 0 .. n { frame << s.buf[i] }
	return s.t.interrupt_out(frame)
}

// Bring the target all the way up: firmware, READY, the nine services, credits, start.
fn (mut s Session) bring_up(image []u8) bool {
	if !s.load_firmware(image) { return false }
	s.pump()
	if s.htc.stage != .ready { return false }
	for svc in [svc_wmi_control, svc_wmi_beacon, svc_wmi_cab, svc_wmi_uapsd, svc_wmi_mgmt,
		svc_wmi_data_be, svc_wmi_data_bk, svc_wmi_data_vi, svc_wmi_data_vo] {
		if !s.send(s.htc.connect(svc, &s.buf[0], 512)) { return false }
		s.pump()
		if s.htc.endpoint_of(svc) < 0 { return false }
	}
	if !s.send(s.htc.config_pipe(&s.buf[0], 512)) { return false }
	if !s.send(s.htc.setup_complete(&s.buf[0], 512)) { return false }
	s.wmi_ep = s.htc.endpoint_of(svc_wmi_control)
	return true
}

// One WMI command and its answer's arguments. none if anything went wrong (the reason is in the
// counters of s.wmi and s.t).
fn (mut s Session) wmi_call(id u16, args []u8) ?[]u8 {
	seq := s.wmi.begin(id)
	if seq == 0 { return none }
	n := wmi_build(&s.buf[0], 512, u8(s.wmi_ep), id, seq, args.data, args.len)
	if !s.send(n) { return none }
	f := s.t.interrupt_in() or { return none }
	r := htc_parse(f.data, f.len)
	if r.kind != .service_data || int(r.endpoint) != s.wmi_ep { return none }
	rx, m := s.wmi.on_message(unsafe { &u8(f.data) + r.payload_off }, r.payload_len)
	if rx != .answer { return none }
	return f[r.payload_off + m.payload_off..r.payload_off + m.payload_off + m.payload_len]
}

// ---- the source cross-check (see ids_test.v)

// Where a copy of the Linux ath9k sources is, or ''.
fn ath9k_src_dir() string {
	return os.getenv('ATH9K_SRC')
}
