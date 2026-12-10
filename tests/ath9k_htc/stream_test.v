// SPDX-License-Identifier: ISC
module ath9k_htc

// Receive splitter and transmit builder. Expected bytes are written out by hand from hif_usb.c, not
// produced by the code under test.

fn test_one_packet() {
	mut s := rx_splitter_new()
	payload := pattern(20, 1)
	got, dropped := feed_all(mut s, rx_pkt(payload))
	assert !dropped
	assert got.len == 1
	assert got[0] == payload
}

fn test_header_bytes_and_padding_by_hand() {
	mut s := rx_splitter_new()
	// 5 bytes of payload: header 05 00 00 4e, payload, 3 bytes of padding; then 4 bytes: 04 00 00 4e, payload.
	t := hex('05 00 00 4e  01 02 03 04 05 00 00 00  04 00 00 4e  0a 0b 0c 0d')
	got, dropped := feed_all(mut s, t)
	assert !dropped
	assert got.len == 2
	assert got[0] == hex('01 02 03 04 05') // the padding is not part of the packet
	assert got[1] == hex('0a 0b 0c 0d')
}

fn test_empty_transfer_is_nothing_not_an_error() {
	mut s := rx_splitter_new()
	got, dropped := feed_all(mut s, []u8{})
	assert got.len == 0
	assert !dropped
}

// The last packet of a transfer may arrive without its padding.
fn test_missing_final_padding_is_accepted() {
	mut s := rx_splitter_new()
	t := hex('05 00 00 4e  01 02 03 04 05')
	got, dropped := feed_all(mut s, t)
	assert !dropped
	assert got.len == 1
	assert got[0] == hex('01 02 03 04 05')
}

fn test_bad_tag_drops_the_whole_transfer() {
	mut s := rx_splitter_new()
	mut t := rx_pkt(pattern(16, 1)) // a good packet first
	t << hex('04 00 34 12  01 02 03 04') // then a wrong tag
	got, dropped := feed_all(mut s, t)
	assert dropped
	assert got.len == 0 // the good one goes too, as in Linux
	assert s.stats.bad_tag == 1
}

fn test_the_tag_that_means_transmit_is_not_a_receive_tag() {
	mut s := rx_splitter_new()
	got, dropped := feed_all(mut s, hex('04 00 7e 69  01 02 03 04'))
	assert dropped
	assert got.len == 0
}

fn test_length_over_the_limit_drops_the_transfer() {
	mut s := rx_splitter_new()
	// pkt_len 0x8001 = 32769 > 2 * 16384
	got, dropped := feed_all(mut s, hex('01 80 00 4e  00 00 00 00'))
	assert dropped
	assert got.len == 0
	assert s.stats.bad_length == 1
}

fn test_a_transfer_longer_than_the_buffer_is_refused() {
	mut s := rx_splitter_new()
	mut t := []u8{len: 16388}
	t[0] = 0
	_, dropped := feed_all(mut s, t)
	assert dropped
	assert s.stats.bad_length == 1
}

// Linux reads a header or payload that lies past the delivered bytes out of stale memory. Here it
// is a refusal.
fn test_a_payload_running_past_the_end_is_refused() {
	mut s := rx_splitter_new()
	got, dropped := feed_all(mut s, hex('20 00 00 4e  01 02 03 04')) // says 32 bytes, has 4
	assert dropped
	assert got.len == 0
	assert s.stats.truncated == 1
}

fn test_a_header_cut_short_is_refused() {
	mut s := rx_splitter_new()
	mut t := rx_pkt(pattern(8, 2))
	t << hex('08 00') // two bytes of a next header
	got, dropped := feed_all(mut s, t)
	assert dropped
	assert got.len == 0
	assert s.stats.truncated == 1
}

fn test_more_than_ten_packets_delivers_ten() {
	mut s := rx_splitter_new()
	mut t := []u8{}
	for i in 0 .. 12 { t << rx_pkt(pattern(8, i)) }
	got, dropped := feed_all(mut s, t)
	assert !dropped
	assert got.len == 10
	assert got[9] == pattern(8, 9)
	assert s.stats.over_cap == 1
}

fn test_exactly_ten_packets_is_not_over() {
	mut s := rx_splitter_new()
	mut t := []u8{}
	for i in 0 .. 10 { t << rx_pkt(pattern(8, i)) }
	got, _ := feed_all(mut s, t)
	assert got.len == 10
	assert s.stats.over_cap == 0
}

// A packet that ends exactly on the last byte of the transfer is not split.
fn test_a_packet_ending_on_the_boundary_is_whole() {
	mut s := rx_splitter_new()
	first := rx_pkt(pattern(2000, 1))
	// 16384 - len(first) - 4 bytes of payload for the second packet: ends exactly at 16384
	n2 := 16384 - first.len - 4
	assert n2 % 4 == 0
	mut t := first.clone()
	t << rx_pkt(pattern(n2, 2))
	assert t.len == 16384
	got, dropped := feed_all(mut s, t)
	assert !dropped
	assert got.len == 2
	assert got[1] == pattern(n2, 2)
	assert s.stats.split_started == 0
	// and the next transfer starts clean
	got2, _ := feed_all(mut s, rx_pkt(pattern(12, 3)))
	assert got2.len == 1 && got2[0] == pattern(12, 3)
}

// A packet that crosses the 16384th byte is finished from the next transfer.
fn test_split_packet_is_joined() {
	mut s := rx_splitter_new()
	a := pattern(2000, 1)
	b := pattern(5000, 2) // will be cut: header at 2004, payload 2008.. -> crosses 16384? no, make it cross
	c := pattern(9000, 3)
	mut stream := []u8{}
	stream << rx_pkt(a)
	stream << rx_pkt(b)
	stream << rx_pkt(c) // 2004 + 5004 + 9004 = 16012, add d to cross
	d := pattern(3000, 4)
	stream << rx_pkt(d)
	assert stream.len > 16384
	t1 := stream[..16384]
	t2 := stream[16384..]
	got1, dr1 := feed_all(mut s, t1)
	assert !dr1
	assert got1.len == 3 // a, b, c whole; d's first part is carried
	assert got1[0] == a && got1[1] == b && got1[2] == c
	assert s.stats.split_started == 1
	got2, dr2 := feed_all(mut s, t2)
	assert !dr2
	assert got2.len == 1
	assert got2[0] == d
	assert s.stats.split_finished == 1
}

// The shape that matters in practice: a long stream of odd-sized packets cut into 16384-byte
// transfers, then fed in order. Everything must come out, in order, byte for byte, whatever the
// sizes (padding and split positions fall in every combination).
fn test_a_long_stream_survives_any_chopping() {
	mut seed := u32(12345)
	for round in 0 .. 40 {
		mut want := [][]u8{}
		mut stream := []u8{}
		mut total := 0
		for total < 60000 {
			seed = seed * 1103515245 + 12345
			// 1800..9799: at most nine per transfer, so the ten-packet cap is not the thing tested
			size := 1800 + int((seed >> 8) % 8000) + (round % 4)
			p := pattern(size, int(seed & 0xff))
			want << p
			stream << rx_pkt(p)
			total += size
		}
		mut s := rx_splitter_new()
		mut got := [][]u8{}
		mut at := 0
		for at < stream.len {
			end := if at + 16384 < stream.len { at + 16384 } else { stream.len }
			g, dropped := feed_all(mut s, stream[at..end])
			assert !dropped
			got << g
			at = end
		}
		assert got.len == want.len
		for i in 0 .. want.len { assert got[i] == want[i] }
		assert s.remain == 0
	}
}

// Packet A is finished from transfer 2, and transfer 2 ends with the start of packet B. A's bytes
// and B's must not share storage, or finishing B would overwrite what the caller still holds of A.
fn test_a_finished_packet_and_a_new_split_in_one_transfer() {
	mut s := rx_splitter_new()
	a := pattern(9000, 1)
	b := pattern(9000, 2)
	c := pattern(9000, 3)
	mut stream := []u8{}
	stream << rx_pkt(a)
	stream << rx_pkt(b)
	stream << rx_pkt(c)
	// transfers: [0,16384) cuts b; [16384, 32768) holds the rest of b and cuts c if stream is long enough
	for stream.len < 40000 { stream << rx_pkt(pattern(1800, 9)) }
	mut got := [][]u8{}
	mut at := 0
	for at < stream.len {
		end := if at + 16384 < stream.len { at + 16384 } else { stream.len }
		g, dropped := feed_all(mut s, stream[at..end])
		assert !dropped
		got << g
		at = end
	}
	assert got[0] == a
	assert got[1] == b
	assert got[2] == c
	assert s.stats.split_started >= 2
}

// A transfer that continues a split packet but is too short to finish it: the packet is dropped and
// the carry cleared, so the next transfer is read from its start. (Linux would finish the packet
// from stale buffer bytes and then parse the next transfer as a continuation.)
fn test_short_continuation_is_dropped_and_forgotten() {
	mut s := rx_splitter_new()
	mut stream := []u8{}
	stream << rx_pkt(pattern(2000, 1))
	stream << rx_pkt(pattern(9000, 2))
	stream << rx_pkt(pattern(9000, 3))
	got1, _ := feed_all(mut s, stream[..16384])
	assert got1.len == 2 // the 9000-byte third packet is carried
	assert s.remain > 0
	// the carried packet needs about 1800 more bytes; give 100
	got2, dropped := feed_all(mut s, pattern(100, 7))
	assert dropped
	assert got2.len == 0
	assert s.stats.short_continuation == 1
	assert s.remain == 0
	// a good transfer afterwards is read from byte 0
	got3, dr3 := feed_all(mut s, rx_pkt(pattern(40, 5)))
	assert !dr3
	assert got3.len == 1 && got3[0] == pattern(40, 5)
}

// The carry state is public so the glue can log it; impossible states must not be acted on.
fn test_impossible_carry_state_is_refused() {
	mut s := rx_splitter_new()
	s.remain = 2
	s.pad = 3 // would copy a negative length
	_, dropped := feed_all(mut s, rx_pkt(pattern(8, 1)))
	assert dropped
	assert s.remain == 0
}

// A split is only trusted from a full transfer: the arithmetic assumes the transfer ends at 16384.
fn test_split_from_a_short_transfer_is_refused() {
	mut s := rx_splitter_new()
	mut t := rx_pkt(pattern(100, 1))
	t << hex('00 50 00 4e') // claims 20480 bytes, in a transfer of 108 bytes
	got, dropped := feed_all(mut s, t)
	assert dropped
	assert got.len == 0
	assert s.remain == 0
}

// A packet that could not be finished from one more transfer is refused up front.
fn test_packet_too_big_to_carry_is_refused() {
	mut s := rx_splitter_new()
	mut t := rx_pkt(pattern(2000, 1))
	t << hex('00 80 00 4e') // 32768 bytes of payload
	for t.len < 16384 { t << 0 }
	got, dropped := feed_all(mut s, t)
	assert dropped
	assert got.len == 0
	assert s.remain == 0
	assert s.stats.bad_length == 1
}

// A zero-length packet is delivered as empty (the HTC layer rejects it); it must not stall.
fn test_zero_length_packet_advances() {
	mut s := rx_splitter_new()
	mut t := hex('00 00 00 4e')
	t << rx_pkt(pattern(8, 1))
	got, dropped := feed_all(mut s, t)
	assert !dropped
	assert got.len == 2
	assert got[0].len == 0
	assert got[1] == pattern(8, 1)
}

// ---- transmit

fn test_tx_single_packet_by_hand() {
	mut buf := []u8{len: 64}
	mut b := tx_builder_new(buf.data, buf.len)
	assert b.add(hex('aa bb cc').data, 3)
	assert b.len == 7
	assert buf[..7] == hex('03 00 7e 69  aa bb cc')
}

fn test_tx_aggregate_aligns_each_packet() {
	mut buf := []u8{len: 256}
	mut b := tx_builder_new(buf.data, buf.len)
	assert b.add(hex('aa bb cc').data, 3) // header at 0, ends at 7, next at 8
	assert b.add(hex('01 02 03 04').data, 4) // header at 8, ends at 16, next at 16
	assert b.add(hex('ee').data, 1) // header at 16
	assert b.count == 3
	assert b.len == 21 // no padding after the last packet
	assert buf[..21] == hex('03 00 7e 69 aa bb cc 00  04 00 7e 69 01 02 03 04  01 00 7e 69 ee')
}

fn test_tx_refuses_what_does_not_fit_and_writes_nothing() {
	mut buf := []u8{len: 12}
	for i in 0 .. 12 { buf[i] = 0x55 }
	mut b := tx_builder_new(buf.data, buf.len)
	assert b.add(hex('01 02 03 04').data, 4) // 8 bytes
	assert !b.add(hex('05 06 07 08').data, 4) // would end at 16 > 12
	assert b.count == 1
	assert b.len == 8
	assert buf[8] == 0x55 && buf[11] == 0x55 // untouched
}

fn test_tx_aggregate_is_capped_at_twenty() {
	mut buf := []u8{len: 4096}
	mut b := tx_builder_new(buf.data, buf.len)
	for _ in 0 .. 20 { assert b.add(hex('01').data, 1) }
	assert !b.add(hex('01').data, 1)
	assert b.count == 20
}

fn test_tx_stream_round_trips_through_the_receive_framing_shape() {
	// The two directions use the same 4-byte header with different tags; only the tag differs.
	mut buf := []u8{len: 64}
	mut b := tx_builder_new(buf.data, buf.len)
	assert b.add(hex('de ad be ef 01').data, 5)
	assert buf[0] == 5 && buf[1] == 0
	assert buf[2] == 0x7e && buf[3] == 0x69
	assert buf[2] != 0x00 // not the receive tag's low byte
}
