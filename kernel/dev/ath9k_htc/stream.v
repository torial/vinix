// SPDX-License-Identifier: ISC
// The bulk pipes carry a stream of packets, each behind a 4-byte header: u16 length and u16 tag,
// both little-endian (tag 0x4e00 from the chip, 0x697e to it). Mirrors ath9k_hif_usb_rx_stream and
// __hif_usb_tx / hif_usb_send_mgmt in hif_usb.c (Linux 6.6).
//
// Receive: a bulk-in transfer is up to 16384 bytes and holds several packets, each padded to a
// multiple of four bytes. A packet that does not fit before the 16384th byte is split across two
// transfers; the splitter keeps the first part and finishes the packet when the next transfer
// arrives. Output is a list of (where, how long) records, not copies, except for split packets,
// which are joined in one of two fixed carry buffers. No heap, no strings.
//
// Where this differs from Linux (each has a test that fails without it):
//  - Linux reads packet headers and payloads without checking that they lie inside the bytes the
//    transfer actually delivered (it reads stale buffer contents). Here a header or payload that
//    runs past the end of a short transfer drops the whole transfer.
//  - A transfer that continues a split packet but is shorter than the rest of that packet is
//    dropped (with the carry state reset); Linux would deliver stale bytes as packet data.
//  - A split is accepted only from a full 16384-byte transfer, because the split arithmetic assumes it.
// Where it agrees with Linux on purpose: a bad tag or length drops the WHOLE transfer, including
// packets already found in it and a finished split packet; a transfer with more than ten packets
// delivers the first ten and drops the rest.
module ath9k_htc

pub struct RxPacket {
pub mut:
	carry int // -1: the bytes are in the transfer given to feed(); 0 or 1: in RxSplitter.bufs[carry]
	off   int
	len   int
}

pub struct RxBatch {
pub mut:
	count            int
	pkts             [rx_packets_per_transfer_max]RxPacket
	transfer_dropped bool // the whole transfer was thrown away; count is 0
}

pub struct RxStats {
pub mut:
	transfers          u32
	packets            u32
	split_started      u32
	split_finished     u32
	bad_tag            u32
	bad_length         u32
	truncated          u32 // a header or payload ran past the end of the bytes delivered
	over_cap           u32 // a transfer held more than rx_packets_per_transfer_max packets
	short_continuation u32
}

pub struct RxSplitter {
pub mut:
	remain int // rx_remain_len: bytes of the carried packet, plus its padding, still to come
	pad    int // rx_pad_len
	have   int // rx_transfer_len: payload bytes of the carried packet already stored
	fill   int // the carry buffer the carried packet is in
	next   int // the carry buffer a split starting now would use
	bufs   [2][rx_packet_bytes_max]u8
	stats  RxStats
}

// A new splitter with nothing carried. (Plain struct literal; kept as a function so the glue and the
// tests start from the same state.)
pub fn rx_splitter_new() RxSplitter {
	return RxSplitter{}
}

fn le16_at(data &u8, at int) u16 {
	return unsafe { u16(data[at]) | (u16(data[at + 1]) << 8) }
}

// Is bufs[carry] valid output? Used by the glue and tests to find a packet's bytes.
pub fn (s &RxSplitter) packet_ptr(data &u8, p RxPacket) &u8 {
	if p.carry < 0 { return unsafe { &u8(data + p.off) } }
	return unsafe { &u8(&s.bufs[p.carry][0] + p.off) }
}

fn (mut s RxSplitter) drop_transfer(mut out RxBatch) {
	out.count = 0
	out.transfer_dropped = true
}

// Feed one bulk-in transfer of `len` bytes at `data`. The packets found are listed in `out`; they
// stay valid until the next call. A transfer that continues a split packet finishes it first.
pub fn (mut s RxSplitter) feed(data &u8, len int, mut out RxBatch) {
	out.count = 0
	out.transfer_dropped = false
	s.stats.transfers++
	if len < 0 || len > rx_buf_bytes {
		s.stats.bad_length++
		s.remain = 0
		s.drop_transfer(mut out)
		return
	}
	mut index := 0
	if s.remain != 0 {
		rest := s.remain - s.pad // payload bytes still to come
		if rest < 0 || len < rest {
			// The rest of the packet is not in this transfer (or the carry state is impossible):
			// nothing here can complete it, and it must not be completed from stale bytes.
			s.stats.short_continuation++
			s.remain = 0
			s.drop_transfer(mut out)
			return
		}
		unsafe { C.memcpy(&s.bufs[s.fill][0] + s.have, data, rest) }
		out.pkts[0] = RxPacket{ carry: s.fill, off: 0, len: s.have + rest }
		out.count = 1
		s.stats.split_finished++
		index = s.remain
		s.remain = 0
		s.next = 1 - s.fill
	}
	for index < len {
		if index + stream_header_bytes > len {
			s.stats.truncated++
			s.drop_transfer(mut out)
			return
		}
		pkt_len := int(le16_at(data, index))
		pkt_tag := le16_at(data, index + 2)
		if pkt_tag != rx_stream_tag {
			s.stats.bad_tag++
			s.drop_transfer(mut out)
			return
		}
		if pkt_len > rx_packet_bytes_max {
			s.stats.bad_length++
			s.drop_transfer(mut out)
			return
		}
		pad := if pkt_len & 3 == 0 { 0 } else { 4 - (pkt_len & 3) }
		chk := index
		index = index + stream_header_bytes + pkt_len + pad
		if index > rx_buf_bytes {
			// Does not end inside this transfer: keep the part that is here.
			if len != rx_buf_bytes {
				s.stats.truncated++
				s.drop_transfer(mut out)
				return
			}
			// The rest must fit in ONE following transfer: this scheme never carries a packet over
			// three. (Linux would read past the end of its 16384-byte buffer to finish such a packet.)
			if index - rx_buf_bytes - pad > rx_buf_bytes {
				s.stats.bad_length++
				s.drop_transfer(mut out)
				return
			}
			have := rx_buf_bytes - chk - stream_header_bytes
			s.remain = index - rx_buf_bytes
			s.pad = pad
			s.have = have
			s.fill = s.next
			unsafe { C.memcpy(&s.bufs[s.fill][0], data + chk + stream_header_bytes, have) }
			s.stats.split_started++
			break
		}
		if chk + stream_header_bytes + pkt_len > len {
			s.stats.truncated++
			s.drop_transfer(mut out)
			return
		}
		if out.count == rx_packets_per_transfer_max {
			s.stats.over_cap++
			break // deliver the ten found, drop the rest (as Linux does)
		}
		out.pkts[out.count] = RxPacket{ carry: -1, off: chk + stream_header_bytes, len: pkt_len }
		out.count++
	}
	s.stats.packets += u32(out.count)
}

// ---- transmit ----

pub const tx_buf_bytes_max = 32768 // MAX_TX_BUF_SIZE

// Builds one bulk-out transfer holding up to tx_aggregate_max packets, each behind a header with
// the payload length and the TX tag, each starting on a 4-byte boundary. The length of the transfer
// does not include padding after the last packet (hif_usb.c: `tx_buf->len += tx_buf->offset`).
pub struct TxBuilder {
pub mut:
	buf    &u8 = unsafe { nil }
	cap    int
	offset int // where the next header goes
	len    int // bytes to send
	count  int
}

pub fn tx_builder_new(buf &u8, cap int) TxBuilder {
	return TxBuilder{ buf: unsafe { buf }, cap: cap }
}

// Add one packet. false (and nothing written) if it would not fit or the aggregate is full.
pub fn (mut t TxBuilder) add(payload &u8, n int) bool {
	if n < 0 || n > 0xffff || t.count >= tx_aggregate_max { return false }
	if t.offset + stream_header_bytes + n > t.cap { return false }
	unsafe {
		t.buf[t.offset] = u8(n)
		t.buf[t.offset + 1] = u8(n >> 8)
		t.buf[t.offset + 2] = u8(tx_stream_tag)
		t.buf[t.offset + 3] = u8(tx_stream_tag >> 8)
		if n > 0 { C.memcpy(t.buf + t.offset + stream_header_bytes, payload, n) }
	}
	t.len = t.offset + stream_header_bytes + n
	t.offset += ((stream_header_bytes + n - 1) / 4 + 1) * 4
	t.count++
	return true
}
