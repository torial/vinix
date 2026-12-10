// SPDX-License-Identifier: ISC
module ath9k_htc

// WMI messages. Expected bytes by hand from wmi.h / wmi.c: command id and sequence big-endian, then
// the arguments; register addresses and values big-endian.

fn test_wmi_echo_frame_by_hand() {
	mut buf := []u8{len: 64}
	args := hex('aa bb')
	n := wmi_build(buf.data, buf.len, 1, wmi_echo, 1, args.data, args.len)
	// HTC: endpoint 1, flags 0, payload length 6 (4 WMI header + 2), control 0; WMI: id 0001, seq 0001
	assert buf[..n] == hex('01 00 00 06 00 00 00 00  00 01 00 01 aa bb')
}

fn test_wmi_reg_read_frame_by_hand() {
	mut a := []u8{len: 16}
	an := wmi_args_reg_read(a.data, 0x00004000)
	assert a[..an] == hex('00 00 40 00')
	mut buf := []u8{len: 64}
	n := wmi_build(buf.data, buf.len, 1, wmi_reg_read, 2, a.data, an)
	assert buf[..n] == hex('01 00 00 08 00 00 00 00  00 14 00 02 00 00 40 00')
}

fn test_wmi_reg_write_and_rmw_arguments_by_hand() {
	mut a := []u8{len: 16}
	n := wmi_args_reg_write(a.data, 0x00004000, 0x12345678)
	assert a[..n] == hex('00 00 40 00 12 34 56 78')
	m := wmi_args_reg_rmw(a.data, 0x00008000, 0x0000ff00, 0x000000ff)
	assert a[..m] == hex('00 00 80 00 00 00 ff 00 00 00 00 ff')
	mut buf := []u8{len: 64}
	w := wmi_args_reg_write(a.data, 0x1, 0x2)
	f := wmi_build(buf.data, buf.len, 2, wmi_reg_write, 3, a.data, w)
	assert buf[..f] == hex('02 00 00 0c 00 00 00 00  00 15 00 03 00 00 00 01 00 00 00 02')
}

fn test_wmi_build_refuses_what_does_not_fit() {
	mut buf := []u8{len: 64}
	a := []u8{len: 10}
	assert wmi_build(buf.data, 21, 1, wmi_echo, 1, a.data, 10) == 0 // needs 8 + 4 + 10 = 22
	assert wmi_build(buf.data, 22, 1, wmi_echo, 1, a.data, 10) == 22
}

fn test_wmi_parse() {
	m := wmi_parse(hex('00 14 00 07 de ad be ef').data, 8)
	assert m.ok && !m.is_event
	assert m.id == 0x14 && m.seq == 7
	assert m.payload_off == 4 && m.payload_len == 4
	assert !wmi_parse(hex('00 14 00').data, 3).ok
}

fn test_events_have_the_event_bit() {
	m := wmi_parse(hex('10 01 00 00').data, 4) // TGT_RDY
	assert m.ok && m.is_event
	assert m.id == 0x1001
	assert !wmi_parse(hex('00 14 00 00').data, 4).is_event
}

fn test_sequence_matching() {
	mut w := WmiHost{}
	assert w.begin(wmi_echo) == 1
	assert w.begin(wmi_echo) == 0 // one at a time
	// an answer with the wrong sequence is stale and does not finish the command
	rx0, _ := w.on_message(hex('00 01 00 05').data, 4)
	assert rx0 == .stale
	assert w.pending == 1
	rx1, m := w.on_message(hex('00 01 00 01 aa').data, 5)
	assert rx1 == .answer
	assert m.payload_len == 1
	assert w.pending == 0
	// the same answer again is now stale
	rx2, _ := w.on_message(hex('00 01 00 01 aa').data, 5)
	assert rx2 == .stale
	assert w.begin(wmi_echo) == 2
}

fn test_a_late_answer_after_giving_up_is_stale() {
	mut w := WmiHost{}
	seq := w.begin(wmi_reg_read)
	w.abandon()
	assert w.pending == 0
	// the late answer for `seq`
	late := [u8(0), 0x14, u8(seq >> 8), u8(seq), 0, 0, 0, 0]
	rx, _ := w.on_message(late.data, late.len)
	assert rx == .stale
	// and it must not be taken for the answer to the next command either
	next := w.begin(wmi_reg_read)
	assert next != seq
	rx2, _ := w.on_message(late.data, late.len)
	assert rx2 == .stale
}

// Linux marks "nothing pending" with sequence 0, so a command that wrapped to sequence 0 could be
// confused with none. The counter skips it.
fn test_sequence_wraps_past_zero() {
	mut w := WmiHost{}
	w.tx_seq = 0xfffe
	assert w.begin(wmi_echo) == 0xffff
	w.abandon()
	assert w.begin(wmi_echo) == 1 // not 0
	w.abandon()
	assert w.begin(wmi_echo) == 2
}

fn test_events_never_complete_a_command() {
	mut w := WmiHost{}
	assert w.begin(wmi_echo) == 1
	rx, _ := w.on_message(hex('10 01 00 01').data, 4) // an event whose "sequence" happens to be 1
	assert rx == .event
	assert w.pending == 1
}

fn test_a_message_too_short_for_a_header() {
	mut w := WmiHost{}
	rx, _ := w.on_message(hex('00 01').data, 2)
	assert rx == .invalid
	assert w.short == 1
}
