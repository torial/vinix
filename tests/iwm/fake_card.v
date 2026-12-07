// SPDX-License-Identifier: ISC
// A software model of the parts of an Intel 7260 that start-up touches: enough
// register behaviour to make the driver's polling loops succeed or fail the way
// the hardware's would, a flow-handler DMA engine that copies firmware chunks,
// and an RX engine that delivers an "alive" notification once the CPU is
// released. It is a model written from the reference driver's expectations, not
// from silicon: passing against it shows the driver's logic, not that the real
// card agrees.
module iwm

struct LoadedChunk {
mut:
	dst   u32
	bytes []u8
}

// One frame on the air: where it is heard, how strongly (the energy word), the
// frame itself, and the receive status the card appends. `claim` overrides the
// length the MPDU header states (-1: the real one); `trunc` cuts that many bytes
// off the notification's end; `no_phy` omits the PHY-info notification before it.
struct AirFrame {
mut:
	channel u16
	energy  u32
	frame   []u8
	status  u32 = 3
	claim   int = -1
	trunc   int
	no_phy  bool
}

struct PendingFrame {
	code    u8
	keep    bool // the end report of an aborted scan: a later scan request does not recall it
	at      u64  // ... and it is deliverable from this time, whatever scan runs
	payload []u8
}

struct FakeCard {
mut:
	regs  [4096]u32
	prph  map[u32]u32
	mem_w u32
	mem_r u32
	time  u64

	// The pool is ordinary memory; its "bus" addresses are small numbers that
	// the model maps back to it, as an IOMMU would.
	pool_virt u64
	pool_bus  u64

	// Faults to inject.
	never_ready    bool
	never_clock    bool
	stall_chunks   bool // the chunk DMA never runs at all
	no_latch       bool // DMA runs, but CSR_INT/FH_INT never latch the completion
	bus_master     bool // PCI bus mastering enabled; without it no DMA can run
	no_alive       bool
	bad_status     bool
	alive_len      u32 = 68
	noise_first    bool // another notification arrives before alive
	raise_sw_error bool // the card flags a firmware error instead of answering

	// The host-command side. The card only accepts a command when the queue is
	// set up the way the reference driver sets it up: a ring base written, the
	// queue switched on in the scheduler, a byte-count table address given and
	// the slot's byte count filled in before the doorbell. Anything less and it
	// ignores the doorbell, as silicon does; `rejected` and `reject_why` say so.
	nvm_hw         []u8 // the HW NVM section this card holds
	nvm_sw         []u8 // the SW section: version, SKU and the channel flags
	radio_blocked  bool // the radio switch forbids transmitting
	// What the INIT image reports as its PHY database, one notification payload
	// each, sent after the PHY configuration command.
	phy_db_set     [][]u8
	// Faults on the answers.
	no_responses   bool // never answer a command
	skew_idx       bool // answer with the wrong slot index
	wrong_queue    bool // answer on a queue that is not the command queue
	as_notif       bool // dress the answer up as an unsolicited notification
	twice          bool // answer every command twice
	fail_code      u8   // answer this command with the failure flag set
	nvm_status     u16  // non-zero status in the NVM answer
	nvm_offset     u16  // add this to the offset the NVM answer claims
	nvm_extra_len  u16  // add this to the length the NVM answer claims
	nvm_short      bool // the NVM answer's data is shorter than its length claims
	nvm_section    u16  // add this to the section the NVM answer claims
	no_init_complete bool // calibration starts but never completes
	sched_mismatch bool // the scheduler register disagrees with the alive notification

	// M3. Rules the model enforces because the reference driver follows that
	// order; that silicon enforces them too is NOT established.
	dqa_enabled   bool
	aux_enabled   bool // SCD_QUEUE_CFG for the auxiliary queue was accepted
	aux_sta       bool // ADD_STA for the auxiliary station was accepted
	phy_ctx       int  // PHY contexts added
	pool_bytes    u64  // the DMA pool's size: a buffer pointer outside it is a fault
	groups        []u8 // the group byte of each command accepted
	// Fault injection for the M3 commands.
	add_sta_status  u32 = 1 // what ADD_STA answers; 1 is success
	no_scan_answer  bool
	no_scan_done    bool // the scan frames arrive but neither completion notification
	no_abort_done   bool // the scan abort is answered but no completion is sent
	no_abort_answer bool // the scan abort command is never answered
	only_offload    bool // only the offload-complete notification, not the iteration one
	refuse_phy_db   bool // answer PHY_DB with the failure flag
	refuse_dqa      bool // answer the DQA switch with the failure flag (its code is 0, so fail_code cannot name it)
	// M4: the join contexts. The order the model insists on (channel, MAC, binding, station,
	// time event) is the reference driver's; that the firmware insists on it is NOT established.
	phy_channel     [3]u8 // channel each PHY context was last given
	phy_modified    int   // PHY context MODIFY commands accepted
	station_queues  u32   // bit per station queue (5 to 8) SCD_QUEUE_CFG enabled
	wrptr_seen      u32   // bit per queue whose write pointer the host has written (the reference does so before SCD_QUEUE_CFG)
	mac_ctx         bool  // the BSS MAC context was added
	mac_ctx_bssid   []u8
	binding         bool
	ap_sta          bool  // the station for the access point was added
	time_event      bool
	binding_status  u32   // what the binding answers; 0 is success
	binding_short   bool  // the binding answer carries no status at all
	te_status       u32   // what the time event answers in its status word (the reference accepts 0)
	te_short        bool  // the time event answer is shorter than its layout
	// M4 transmit: what the card does with a frame on a station queue.
	dw_bc_table     bool = true // the scheduler byte count is in dwords (the real image's flags, which the fixture copies, include DW_BC_TABLE)
	tx_frames       [][]u8 // each frame as it goes on the air (header without padding, then payload)
	tx_cmds         [][]u8 // and the 56-byte TX command it came with
	tx_status       u16 = 1 // the status word of the answer: 1 is success
	tx_failure_frame u8     // attempts reported unacknowledged
	tx_no_answer    bool
	tx_two_frames   bool // the answer claims an aggregate of two frames
	tx_resp_twice   bool
	tx_resp_wrong_queue bool
	tx_resp_origin_bit  bool // dress the answer with the firmware-origin bit
	// M4 association: an access point that answers management frames.
	ap_on            bool
	ap_bssid         []u8
	ap_ssid          []u8
	ap_rates         []u8 // the supported rates it expects back, in order
	ap_auth_status   u16
	ap_assoc_status  u16
	ap_aid           u16 = 0xc005
	ap_auth_alg      u16
	ap_auth_seq      u16 = 2
	ap_auth_silent   bool
	ap_assoc_silent  bool
	ap_deauth_after_auth bool
	ap_to_other      bool // its answers are addressed to another station
	ap_from_other    bool // its answers carry another access point's address
	ap_auth_skip     int  // authentication requests it ignores before it starts answering
	ap_stray_after_assoc bool // a stray authentication answer follows the association answer
	ap_bad_crc       bool
	ap_authed        bool
	ap_auth_count    int
	ap_assoc_count   int
	ap_ignored       int
	ap_ignored_why   []string
	ap_sent          [][]u8
	// M4 data path: the commands that follow the association (the bodies the card accepted), what
	// the access point heard from the host, and the timing its beacons carry. Everything the model
	// checks about those commands is typed from the reference's layouts, not from the driver's.
	mac_modified     int
	mac_modify_body  []u8
	mcast_body       []u8
	power_body       []u8
	quota_body       []u8
	ap_data_heard    [][]u8 // 802.11 data frames as they went on the air
	ap_eth_rx        [][]u8 // and each one as the Ethernet frame it carried
	ap_stamp         u32    // the device time stamp in the PHY info of frames it sends
	ap_tsf           u64 = 0x0000000100000000 // the clock its beacons carry
	ap_dtim_period   u8 = 2
	ap_dtim_count    u8 = 1
	ap_beacon_tu     u16 = 100
	ap_no_tim        bool // its beacons carry no TIM element
	// The radio: frames heard during a scan, in the order they arrive. They are
	// held until the host has posted receive buffers, as the card's FIFO would.
	air             []AirFrame
	pending         []PendingFrame
	scan_requests   [][]u8
	scan_channels   []int // channels the last scan request listed
	scan_flags      u32
	scan_aborts     int
	scan_slots      int = 40 // the channel entries the firmware wants (its N_SCAN_CHANNELS)
	delay_stretch   u64 = 1 // a sleep takes this many times longer than asked (a timer tick rounds up)
	scan_latency_ms int = 4000 // how long a scan takes before anything is heard
	scan_not_before u64
	rx_plain        bool // scan frames arrive without the origin bit

	// What the host-command side saw.
	rx_closed   u32 // receive buffers the card has filled, ever
	rx_dropped  int // frames the card could not deliver: the host had posted no buffer
	q_next      [32]u32
	commands    []u8 // codes of the commands the card accepted, in order
	bodies      [][]u8 // and their payloads
	rejected    int
	reject_why  string

	// What happened.
	loaded       []LoadedChunk
	sram_writes  map[u32]u32 // words the host wrote directly into SRAM
	cpu_released bool
	rx_enabled   bool
	resets       int
	writes       []u32 // every register offset written, in order
	nic_awake    bool
	locked_prph  int // prph accesses made while the lock was not held
}

fn fc(cookie voidptr) &FakeCard { return unsafe { &FakeCard(cookie) } }

fn (c &FakeCard) virt(bus u64) voidptr { return voidptr(c.pool_virt + (bus - c.pool_bus)) }

fn fake_read(cookie voidptr, reg u32) u32 {
	mut c := fc(cookie)
	match reg {
		hbus_targ_prph_rdat {
			if !c.nic_awake { c.locked_prph++ }
			return c.prph[c.regs[hbus_targ_prph_raddr / 4] & 0x000fffff]
		}
		hbus_targ_mem_rdat {
			if !c.nic_awake { c.locked_prph++ }
			v := c.sram_word(c.mem_r)
			c.mem_r += 4
			return v
		}
		csr_gp_cntrl {
			v := c.regs[reg / 4]
			return if c.radio_blocked { v & ~gp_cntrl_hw_rf_kill_sw } else { v | gp_cntrl_hw_rf_kill_sw }
		}
		csr_int {
			// The driver polls this; it is where held frames get their turn.
			c.pump()
			return c.regs[reg / 4]
		}
		else { return c.regs[reg / 4] }
	}
}

fn fake_write8(cookie voidptr, reg u32, value u8) {
	mut c := fc(cookie)
	c.writes << reg
	c.regs[reg / 4] = (c.regs[reg / 4] & ~u32(0xff)) | u32(value)
}

fn fake_write(cookie voidptr, reg u32, value u32) {
	mut c := fc(cookie)
	c.writes << reg
	match reg {
		csr_gp_cntrl {
			clock := (value & (gp_cntrl_init_done | gp_cntrl_mac_access_req) != 0) && !c.never_clock
			c.nic_awake = value & gp_cntrl_mac_access_req != 0
			c.regs[reg / 4] = (value & ~gp_cntrl_mac_clock_ready) | if clock { gp_cntrl_mac_clock_ready } else { u32(0) }
		}
		csr_hw_if_config {
			c.regs[reg / 4] = if c.never_ready { value & ~hw_if_config_nic_ready } else { value }
		}
		csr_reset {
			if value & reset_sw_reset != 0 {
				c.resets++
				c.cpu_released = false
				c.regs[reg / 4] = value & ~reset_sw_reset
				// A reset empties the scheduler and the queues, so each boot must
				// set them up again; the receive ring starts over too.
				c.prph.clear()
				c.dqa_enabled = false
				c.aux_enabled = false
				c.aux_sta = false
				c.phy_ctx = 0
				c.pending = []
				c.rx_closed = 0
				c.q_next = [32]u32{}
				c.regs[hbus_targ_wrptr / 4] = 0
				for q in u32(0) .. u32(31) { c.regs[fh_mem_cbbc_queue(q) / 4] = 0 }
			} else if value & reset_stop_master != 0 {
				c.regs[reg / 4] = value | reset_master_disabled
			} else {
				c.regs[reg / 4] = value
				if value == 0 { c.release_cpu() }
			}
		}
		csr_int, csr_fh_int_status {
			c.regs[reg / 4] &= ~value // write-one-to-clear
		}
		hbus_targ_prph_wdat {
			if !c.nic_awake { c.locked_prph++ }
			c.prph[c.regs[hbus_targ_prph_waddr / 4] & 0x000fffff] = value
		}
		hbus_targ_wrptr {
			c.regs[reg / 4] = value
			c.doorbell(value)
		}
		hbus_targ_mem_waddr { c.mem_w = value }
		hbus_targ_mem_raddr { c.mem_r = value }
		hbus_targ_mem_wdat {
			if !c.nic_awake { c.locked_prph++ }
			c.sram_writes[c.mem_w] = value
			c.mem_w += 4
		}
		else {
			c.regs[reg / 4] = value
			if reg == fh_tcsr_tx_config(fh_srvc_chnl) && value & fh_tcsr_tx_config_dma_chnl_enable != 0 {
				c.service_dma()
			}
			if reg == fh_mem_rcsr_chnl0_config { c.rx_enabled = value & fh_rcsr_rx_config_chnl_en_enable != 0 }
			if reg == fh_rscsr_chnl0_wptr { c.pump() } // the host posted buffers
		}
	}
}

fn fake_clock(cookie voidptr) u64 { return fc(cookie).time }

fn fake_delay(cookie voidptr, us u32) {
	mut c := fc(cookie)
	c.time += u64(us) * 1000 * (if us >= 1000 { c.delay_stretch } else { u64(1) })
}

fn fake_barrier() {}

// One word of the card's SRAM: a word the host wrote wins until a DMA covers
// it; otherwise the newest chunk that covers it; otherwise zero.
fn (c &FakeCard) sram_word(addr u32) u32 {
	if addr in c.sram_writes { return c.sram_writes[addr] }
	for i := c.loaded.len - 1; i >= 0; i-- {
		chunk := c.loaded[i]
		if addr >= chunk.dst && addr + 4 <= chunk.dst + u32(chunk.bytes.len) {
			o := int(addr - chunk.dst)
			return u32(chunk.bytes[o]) | u32(chunk.bytes[o + 1]) << 8 | u32(chunk.bytes[o + 2]) << 16 |
				u32(chunk.bytes[o + 3]) << 24
		}
	}
	return 0
}

fn (mut c FakeCard) service_dma() {
	if !c.bus_master || c.stall_chunks { return }
	dst := c.regs[fh_srvc_sram_addr(fh_srvc_chnl) / 4]
	lo := c.regs[fh_tfdib_ctrl0(fh_srvc_chnl) / 4]
	ctrl1 := c.regs[fh_tfdib_ctrl1(fh_srvc_chnl) / 4]
	bus := u64(lo) | (u64(ctrl1 >> fh_mem_tfdib_reg1_addr_bitshift) << 32)
	length := ctrl1 & 0x0fffffff
	mut bytes := []u8{len: int(length)}
	unsafe { C.memcpy(bytes.data, c.virt(bus), length) }
	c.loaded << LoadedChunk{ dst: dst, bytes: bytes }
	for addr in c.sram_writes.keys() {
		if addr >= dst && addr < dst + length { c.sram_writes.delete(addr) }
	}
	if !c.no_latch {
		c.regs[csr_int / 4] |= int_bit_fh_tx
		c.regs[csr_fh_int_status / 4] |= 1
	}
}

fn put32(buf &u8, offset u32, value u32) {
	unsafe {
		buf[offset] = u8(value)
		buf[offset + 1] = u8(value >> 8)
		buf[offset + 2] = u8(value >> 16)
		buf[offset + 3] = u8(value >> 24)
	}
}

// Hand the host one frame in the next receive buffer, as the card's receive
// engine does: only if the host has posted a buffer for it. The write pointer
// the host maintains, minus the buffers already filled, is how many remain
// (this is the model's reading of the reference driver's behaviour, not
// something measured on silicon). Without one the frame is lost and counted.
fn (mut c FakeCard) deliver(code u8, flags u8, idx u8, qid u8, payload []u8) {
	available := (c.regs[fh_rscsr_chnl0_wptr / 4] - c.rx_closed) & u32(rx_queue_size - 1)
	if available == 0 {
		c.rx_dropped++
		return
	}
	index := c.rx_closed & u32(rx_queue_size - 1)
	desc := u64(c.regs[fh_rscsr_chnl0_rbdcb_base / 4]) << 8
	entry := unsafe { *(&u32(c.virt(desc + u64(index) * 4))) }
	buffer := unsafe { &u8(c.virt(u64(entry) << 8)) }
	put32(buffer, 0, u32(payload.len + 4))
	unsafe {
		buffer[4] = code
		buffer[5] = flags
		buffer[6] = idx
		buffer[7] = qid
		for i in 0 .. payload.len { buffer[8 + i] = payload[i] }
	}
	c.rx_closed++
	status_area := unsafe { &u8(c.virt(u64(c.regs[fh_rscsr_chnl0_stts_wptr / 4]) << 4)) }
	unsafe {
		status_area[0] = u8(c.rx_closed)
		status_area[1] = u8((c.rx_closed >> 8) & 0xf)
	}
	c.regs[csr_int / 4] |= int_bit_fh_rx
}

fn (mut c FakeCard) alive_payload() []u8 {
	mut p := []u8{len: int(c.alive_len)}
	status := if c.bad_status { u32(0xdead) } else { u32(0xcafe) }
	p[0] = u8(status)
	p[1] = u8(status >> 8)
	put32(p.data, 20, 0x00800100) // error table
	put32(p.data, 24, 0x00800200) // log table
	put32(p.data, 40, 0x00a00000) // scheduler base
	if c.alive_len == 64 { put32(p.data, 56, 0x00800300) }
	if c.alive_len == 68 { put32(p.data, 60, 0x00800300) }
	return p
}

fn (mut c FakeCard) release_cpu() {
	c.cpu_released = true
	if c.no_alive || !c.rx_enabled { return }
	if c.raise_sw_error {
		c.regs[csr_int / 4] |= int_bit_sw_err
		return
	}
	// The scheduler's SRAM base is also readable from a register.
	c.prph[scd_sram_base_addr & 0x000fffff] = if c.sched_mismatch { u32(0x00a00040) } else { u32(0x00a00000) }
	if c.noise_first {
		c.deliver(0x77, 0, 0, rx_origin_firmware, [u8(1), 2, 3, 4])
	}
	c.deliver(notif_alive, 0, 0, 0, c.alive_payload())
}

// ---- host commands ----------------------------------------------------------------

fn (mut c FakeCard) reject(why string) {
	c.rejected++
	c.reject_why = why
}

fn (c &FakeCard) read_word(addr u64) u32 { return unsafe { *(&u32(c.virt(addr))) } }

// The doorbell: the host says "queue q now has entries up to slot n". The card
// looks at each new slot's descriptor and command, and only acts on what it
// would be able to act on.
fn (mut c FakeCard) doorbell(value u32) {
	q := (value >> 8) & 0xff
	end := value & 0xff
	if q >= 31 {
		c.reject('doorbell for queue ${q}')
		return
	}
	c.wrptr_seen |= u32(1) << q
	if end == c.q_next[q] { return } // setting the pointer to where it already is
	if !c.nic_awake {
		c.reject('doorbell while the NIC was allowed to sleep')
		return
	}
	ring := u64(c.regs[fh_mem_cbbc_queue(q) / 4]) << 8
	if ring == 0 {
		c.reject('queue ${q} has no descriptor ring base')
		return
	}
	if c.prph[scd_queue_status_bits(q) & 0x000fffff] & (u32(1) << scd_queue_stts_pos_active) == 0 {
		c.reject('queue ${q} is not active in the scheduler')
		return
	}
	table := u64(c.prph[scd_dram_base_addr & 0x000fffff]) << 10
	if table == 0 {
		c.reject('no scheduler byte-count table address')
		return
	}
	for c.q_next[q] != end {
		idx := c.q_next[q]
		c.q_next[q] = (idx + 1) & u32(tx_ring_count - 1)
		tfd := ring + u64(idx) * u64(tfd_bytes)
		if q >= 5 && q <= 8 {
			c.take_tx(q, idx, tfd, table)
			continue
		}
		meta := c.read_word(tfd)
		if (meta >> 24) & 0x1f != 1 {
			c.reject('slot ${idx}: descriptor has ${(meta >> 24) & 0x1f} buffers, want 1')
			continue
		}
		lo := c.read_word(tfd + u64(tfd_tb_offset))
		hi_n_len := u32(unsafe { *(&u16(c.virt(tfd + u64(tfd_tb_offset) + 4))) })
		length := hi_n_len >> 4
		bus := u64(lo) | (u64(hi_n_len & 0xf) << 32)
		if length < 4 || length > u32(cmd_total_max) {
			c.reject('slot ${idx}: command length ${length}')
			continue
		}
		// A buffer pointer the card cannot reach is an IOMMU fault, not a command.
		if bus < c.pool_bus || bus + u64(length) > c.pool_bus + c.pool_bytes {
			c.reject('slot ${idx}: buffer ${bus:x} (+${length}) lies outside the DMA pool')
			continue
		}
		cmd := unsafe { &u8(c.virt(bus)) }
		code := unsafe { cmd[0] }
		group := unsafe { cmd[1] }
		hdr_idx := unsafe { cmd[2] }
		hdr_q := unsafe { cmd[3] }
		if u32(hdr_idx) != idx || u32(hdr_q) != q {
			c.reject('slot ${idx}: header says index ${hdr_idx} queue ${hdr_q}')
			continue
		}
		counted := unsafe { *(&u16(c.virt(table + u64(q) * u64(scd_bc_bytes_per_queue) + u64(idx) * 2))) }
		if counted == 0 {
			c.reject('slot ${idx}: no byte count written before the doorbell')
			continue
		}
		// A command with a group uses the wide header, which says how long its
		// payload is; the descriptor's length must agree with it.
		hdr := if group == 0 { u32(cmd_header_bytes) } else { u32(cmd_header_wide_bytes) }
		if length < hdr {
			c.reject('slot ${idx}: command shorter than its header')
			continue
		}
		if group != 0 {
			claimed := u32(unsafe { *(&u16(c.virt(bus + 4))) })
			if claimed != length - hdr {
				c.reject('slot ${idx}: wide header says ${claimed} payload bytes, descriptor says ${length - hdr}')
				continue
			}
		}
		mut body := []u8{len: int(length - hdr)}
		for i in 0 .. body.len { body[i] = unsafe { cmd[hdr + u32(i)] } }
		c.commands << code
		c.groups << group
		c.bodies << body.clone()
		c.respond(code, group, u8(idx), u8(q), body)
	}
}

fn (mut c FakeCard) answer(code u8, idx u8, q u8, flags u8, payload []u8) {
	if c.no_responses { return }
	mut i := idx
	mut qq := q
	if c.skew_idx { i = idx + 1 }
	if c.wrong_queue { qq = q + 1 }
	if c.as_notif { qq |= rx_origin_firmware }
	c.deliver(code, flags, i, qq, payload)
	if c.twice { c.deliver(code, flags, i, qq, payload) }
}

// A frame the firmware starts on its own (a notification, not an answer). With
// `rx_plain` it leaves the origin bit off, to check nothing relies on it.
fn (mut c FakeCard) queue_notification(code u8, payload []u8) {
	c.pending << PendingFrame{ code: code, payload: payload }
}

// Hand over as many held notifications as there are receive buffers for, in
// order. The card's FIFO holds the rest until the host posts more buffers, and
// nothing is delivered before the scan's dwell time has passed.
fn (mut c FakeCard) pump() {
	if c.pending.len == 0 { return }
	mut taken := 0
	for taken < c.pending.len {
		if c.pending[taken].keep {
			if c.time < c.pending[taken].at { break }
		} else if c.time < c.scan_not_before {
			break
		}
		available := (c.regs[fh_rscsr_chnl0_wptr / 4] - c.rx_closed) & u32(rx_queue_size - 1)
		if available == 0 { break }
		p := c.pending[taken]
		qid := if c.rx_plain { u8(0) } else { rx_origin_firmware }
		c.deliver(p.code, 0, 0, qid, p.payload)
		taken++
	}
	if taken > 0 { c.pending = c.pending[taken..].clone() }
}

fn (mut c FakeCard) phy_payload(f AirFrame) []u8 {
	mut p := []u8{len: rx_phy_info_bytes}
	put16(p.data, u32(rx_phy_flags_offset), if f.channel <= 14 { rx_phy_band_24 } else { u16(0) })
	put16(p.data, u32(rx_phy_channel_offset), f.channel)
	put32(p.data, u32(rx_phy_energy_offset), f.energy)
	return p
}

fn (mut c FakeCard) mpdu_payload(f AirFrame) []u8 {
	claim := if f.claim >= 0 { f.claim } else { f.frame.len }
	mut p := []u8{len: rx_mpdu_header_bytes + f.frame.len + 4}
	put16(p.data, 0, u16(claim))
	for i in 0 .. f.frame.len { p[rx_mpdu_header_bytes + i] = f.frame[i] }
	put32(p.data, u32(rx_mpdu_header_bytes + f.frame.len), f.status)
	if f.trunc > 0 && f.trunc < p.len { p = p[..p.len - f.trunc].clone() }
	return p
}

// The scan request, checked the way the firmware would: it must have the size
// the reference gives, ask for channels, and come after the queue, station and
// DQA set-up. The channels it lists decide which of the frames on the air are
// heard. Returns false for a request the card refuses.
//
// The sizes here are LITERALS from the reference headers, deliberately not the
// driver's constants (OpenBSD if_iwmreg.h, Linux iwlwifi fw/api/scan.h):
// iwm_scan_req_lmac = 764 bytes before data[]; iwm_scan_channel_cfg_lmac = 12
// ({flags u32, channel_num u16, iter_count u16, iter_interval u32});
// iwm_scan_probe_req_v1 = 528; data[] = one channel entry per slot the
// firmware's N_SCAN_CHANNELS names, then the probe request. A model that read
// the driver's constants would agree with a wrong layout.
fn (mut c FakeCard) take_scan(body []u8) bool {
	c.scan_requests << body.clone()
	if !c.dqa_enabled || !c.aux_enabled || !c.aux_sta { return false }
	slots := c.scan_slots
	if body.len != 764 + slots * 12 + 528 { return false }
	n := int(body[4])
	if n == 0 || n > slots { return false }
	// The probe request template must be where the firmware looks for it: its
	// MAC header segment is 26 bytes at offset 0, and the frame is a probe request.
	tmpl := 764 + slots * 12
	if body[tmpl] != 0 || body[tmpl + 1] != 0 || body[tmpl + 2] != 26 || body[tmpl + 3] != 0 { return false }
	if body[tmpl + 16] != 0x40 { return false }
	c.scan_flags = u32(body[12]) | u32(body[13]) << 8 | u32(body[14]) << 16 | u32(body[15]) << 24
	c.scan_channels = []
	for i in 0 .. n {
		at := 764 + i * 12
		c.scan_channels << int(u16(body[at + 4]) | u16(body[at + 5]) << 8)
	}
	return true
}

fn (mut c FakeCard) start_scan() {
	// Frames of an earlier scan are gone; the end report of one that was aborted is not.
	c.pending = c.pending.filter(it.keep)
	for f in c.air {
		if f.channel !in c.scan_channels { continue }
		if !f.no_phy { c.queue_notification(notif_rx_phy, c.phy_payload(f)) }
		c.queue_notification(notif_rx_mpdu, c.mpdu_payload(f))
	}
	if !c.no_scan_done {
		if !c.only_offload {
			c.queue_notification(notif_scan_iter_complete, [u8(c.scan_channels.len), 0, 0, u8(c.scan_channels[c.scan_channels.len - 1])])
		}
		c.queue_notification(notif_scan_offload_complete, [u8(0), 0, 0, 0])
	}
	c.scan_not_before = c.time + u64(c.scan_latency_ms) * 1000000
}

fn (mut c FakeCard) respond(code u8, group u8, idx u8, q u8, body []u8) {
	mut flags := if code == c.fail_code && c.fail_code != 0 { cmd_flag_failed } else { u8(0) }
	flags |= group
	match code {
		cmd_nvm_access {
			if group != 0 { c.answer(code, idx, q, cmd_flag_failed | group, []) return }
			section := u16(body[2]) | u16(body[3]) << 8
			offset := int(u16(body[4]) | u16(body[5]) << 8)
			want := int(u16(body[6]) | u16(body[7]) << 8)
			image := if section == nvm_section_sw { c.nvm_sw } else { c.nvm_hw }
			mut data := []u8{}
			for i in 0 .. want {
				if offset + i < image.len { data << image[offset + i] }
			}
			mut p := []u8{len: 8}
			put16(p.data, 0, u16(offset) + c.nvm_offset)
			put16(p.data, 2, u16(data.len) + c.nvm_extra_len)
			put16(p.data, 4, section + c.nvm_section)
			put16(p.data, 6, c.nvm_status)
			if c.nvm_short && data.len > 4 { data = data[..data.len - 4] }
			p << data
			c.answer(code, idx, q, flags, p)
		}
		cmd_phy_config {
			c.answer(code, idx, q, flags, [])
			for entry in c.phy_db_set {
				c.deliver(notif_calib_phy_db, 0, 0, rx_origin_firmware, entry)
			}
			if !c.no_init_complete {
				c.deliver(notif_init_complete, 0, 0, rx_origin_firmware, [u8(0), 0, 0, 0])
			}
		}
		cmd_bt_config, cmd_tx_ant_config, cmd_power_table, cmd_thermal_backoff {
			c.answer(code, idx, q, flags, [])
		}
		cmd_dqa_enable {
			// Only the data-path group's DQA switch exists under this code.
			ok := !c.refuse_dqa && group == group_data_path && body.len == 4 && body[0] == 0 && body[1] == 0
			if ok { c.dqa_enabled = true }
			c.answer(code, idx, q, if ok { flags } else { flags | cmd_flag_failed }, [])
		}
		cmd_phy_db {
			size := if body.len >= 4 { int(u16(body[2]) | u16(body[3]) << 8) } else { -1 }
			ok := !c.refuse_phy_db && size == body.len - 4
			c.answer(code, idx, q, if ok { flags } else { flags | cmd_flag_failed }, [])
		}
		cmd_scd_queue_cfg {
			// token 0, station 1, tid 2, queue 3, enable 4, aggregate 5, FIFO 6, window 7.
			mut ok := c.dqa_enabled && body.len == 12 && body[4] == 1
			if ok && body[3] == u8(aux_queue_dqa) {
				ok = body[1] == aux_sta_id
				if ok { c.aux_enabled = true }
			} else if ok && body[3] >= 5 && body[3] <= 8 {
				// A station queue: station 0, TID 0, not aggregated, and the FIFO of its access
				// category (queue 5 best effort 1, 6 background 0, 7 video 2, 8 voice 3).
				fifos := [u8(1), 0, 2, 3]
				ok = body[1] == 0 && body[2] == 0 && body[5] == 0 && body[6] == fifos[int(body[3]) - 5] && body[7] != 0
				ok = ok && c.wrptr_seen & (u32(1) << body[3]) != 0
				if ok {
					c.station_queues |= u32(1) << body[3]
					// The firmware, not the host, switches the queue on in the scheduler.
					c.prph[scd_queue_status_bits(u32(body[3])) & 0x000fffff] |= u32(1) << scd_queue_stts_pos_active
				}
			} else {
				ok = false
			}
			c.answer(code, idx, q, if ok { flags } else { flags | cmd_flag_failed }, [])
		}
		cmd_add_sta {
			if body.len == add_sta_cmd_bytes && body[16] == 0 {
				c.respond_ap_station(code, idx, q, flags, body)
				return
			}
			ok := c.aux_enabled && body.len == add_sta_cmd_bytes && body[16] == aux_sta_id &&
				(u32(body[40]) | u32(body[41]) << 8) == (u32(1) << aux_queue_dqa) && body[4] == u8(mac_index_aux)
			if !ok {
				c.answer(code, idx, q, flags | cmd_flag_failed, [])
				return
			}
			if c.add_sta_status & 0xff == add_sta_success { c.aux_sta = true }
			mut p := []u8{len: 4}
			put32(p.data, 0, c.add_sta_status)
			c.answer(code, idx, q, flags, p)
		}
		cmd_phy_context {
			// Offsets and actions below are typed from the reference's struct, on purpose
			// not from the driver's constants. id and colour at 0, action at 4, band at 16,
			// channel at 17.
			mut ok := body.len == phy_context_cmd_bytes && body[0] < u8(num_phy_ctx)
			if ok && body[4] == 1 { // add
				c.phy_ctx++
			} else if ok && body[4] == 2 { // modify
				ok = int(body[0]) < c.phy_ctx && body[16] == 1 && body[17] >= 1 && body[17] <= 14
				if ok {
					c.phy_channel[body[0]] = body[17]
					c.phy_modified++
				}
			} else {
				ok = false
			}
			c.answer(code, idx, q, if ok { flags } else { flags | cmd_flag_failed }, [])
		}
		cmd_mac_context {
			if c.mac_ctx && body.len == 148 && body[4] == 2 {
				c.respond_mac_modify(code, idx, q, flags, body)
				return
			}
			// action 4, type 8 (5 = BSS station), node address 16, BSSID 24, ack rates 32 and 36,
			// filter flags 52, access category table 60 (8 bytes each, indexed by FIFO).
			mut ok := body.len == 148 && !c.mac_ctx && body[0] == 0 && body[4] == 1 && body[8] == 5
			if ok { for i in 0 .. 6 { if body[16 + i] != model_mac[i] { ok = false } } }
			mut any := false
			if ok { for i in 0 .. 6 { if body[24 + i] != 0 { any = true } } }
			ok = ok && any
			ok = ok && body[32] & 1 != 0 && body[36] & 1 != 0 // 1 and 6 Mb/s are always there
			ok = ok && body[52] & 0x04 != 0 && body[52] & 0x40 != 0 // group frames and beacons
			if ok {
				for k in 0 .. 4 {
					at := 60 + 8 * k
					cw_min := int(body[at]) | int(body[at + 1]) << 8
					cw_max := int(body[at + 2]) | int(body[at + 3]) << 8
					if body[at + 4] == 0 || body[at + 5] != u8(1 << k) || cw_min == 0 || cw_max < cw_min { ok = false }
				}
			}
			if ok {
				c.mac_ctx = true
				c.mac_ctx_bssid = body[24..30].clone()
			}
			c.answer(code, idx, q, if ok { flags } else { flags | cmd_flag_failed }, [])
		}
		cmd_binding {
			// 24 bytes: id and colour 0, action 4, macs[3] at 8, phy at 20.
			ok := body.len == 24 && c.mac_ctx && !c.binding && body[4] == 1 && c.phy_ctx > 0 &&
				u32(body[8]) | u32(body[9]) << 8 == 0 && body[12] == 0xff && body[16] == 0xff && body[20] < u8(c.phy_ctx)
			if !ok {
				c.answer(code, idx, q, flags | cmd_flag_failed, [])
				return
			}
			c.binding = true
			if c.binding_short {
				c.answer(code, idx, q, flags, [])
				return
			}
			mut p := []u8{len: 4}
			put32(p.data, 0, c.binding_status)
			c.answer(code, idx, q, flags, p)
		}
		cmd_time_event {
			// 36 bytes: id and colour 0, action 4, event id 8, interval 24, duration 28,
			// repeat 32, policy 34. It names the station, which has to exist.
			ok := body.len == 36 && c.ap_sta && !c.time_event && body[4] == 1 && body[8] == 0 &&
				(u32(body[28]) | u32(body[29]) << 8) > 0
			if !ok {
				c.answer(code, idx, q, flags | cmd_flag_failed, [])
				return
			}
			c.time_event = true
			mut p := []u8{len: if c.te_short { 8 } else { 16 }}
			put32(p.data, 0, c.te_status)
			put32(p.data, 4, 0)
			if !c.te_short {
				put32(p.data, 8, 1) // unique id
				put32(p.data, 12, 0)
			}
			c.answer(code, idx, q, flags, p)
		}
		cmd_scan_request {
			ok := c.take_scan(body)
			if c.no_scan_answer { return }
			mut p := []u8{len: 4}
			put32(p.data, 0, if ok { u32(1) } else { u32(0) })
			c.answer(code, idx, q, if ok { flags } else { flags | cmd_flag_failed }, p)
			if ok { c.start_scan() }
		}
		cmd_scan_abort {
			c.scan_aborts++
			c.pending = []
			if c.no_abort_answer { return }
			c.answer(code, idx, q, flags, [u8(1), 0, 0, 0])
			if !c.no_abort_done {
				c.pending << PendingFrame{ code: notif_scan_offload_complete, keep: true, at: c.time + 150_000_000, payload: [u8(2), 0, 0, 0] }
			}
		}
		0xd0 { // MCAST_FILTER_CMD: filter_own 0, port 1, count 2, pass_all 3, bssid 4
			mut ok := c.mac_ctx && body.len == 12 && body[0] == 1 && body[1] == 0 && body[2] == 0 && body[3] == 1
			if ok { for i in 0 .. 6 { if body[4 + i] != c.mac_ctx_bssid[i] { ok = false } } }
			if ok { c.mcast_body = body.clone() }
			c.answer(code, idx, q, if ok { flags } else { flags | cmd_flag_failed }, [])
		}
		0xa9 { // MAC_PM_POWER_TABLE: id and colour 0, flags 4, keep alive seconds 6; 40 bytes
			ok := c.mac_ctx && body.len == 40 && w32(body, 0) == 0 && w16(body, 6) >= 25
			if ok { c.power_body = body.clone() }
			c.answer(code, idx, q, if ok { flags } else { flags | cmd_flag_failed }, [])
		}
		0x2c { // TIME_QUOTA_CMD: four bindings of {id_and_color, quota, max_duration[, low_latency]}
			stride := if body.len == 64 { 16 } else { 12 }
			mut ok := c.binding && (body.len == 48 || body.len == 64)
			if ok {
				// Binding 0 holds the whole session; the other three are named invalid with nothing.
				ok = w32(body, 0) == 0 && w32(body, 4) == 128 && w32(body, 8) == 0
				for k in 1 .. 4 {
					ok = ok && w32(body, k * stride) == 0xffffffff && w32(body, k * stride + 4) == 0
				}
			}
			if ok { c.quota_body = body.clone() }
			c.answer(code, idx, q, if ok { flags } else { flags | cmd_flag_failed }, [])
		}
		else {
			c.answer(code, idx, q, cmd_flag_failed, [])
		}
	}
}

// ---- what is on the air -----------------------------------------------------------

// A beacon (or, with subtype 5, a probe response) from `bssid`: header, fixed
// fields, then the SSID, the supported rates and the DS parameter element.
fn beacon_frame(bssid []u8, ssid []u8, channel u8, secure bool, subtype u8) []u8 {
	mut f := []u8{len: 36}
	f[0] = subtype << 4
	for i in 0 .. 6 {
		f[4 + i] = 0xff
		f[10 + i] = bssid[i]
		f[16 + i] = bssid[i]
	}
	f[32] = 100 // beacon interval, 100 TU
	f[34] = if secure { u8(0x11) } else { u8(0x01) } // ESS (+ privacy)
	f << [u8(0), u8(ssid.len)]
	f << ssid
	f << [u8(1), 4, 0x82, 0x84, 0x8b, 0x96]
	if channel != 0 { f << [u8(3), 1, channel] }
	return f
}

// One chain heard at `dbm` below zero (the firmware reports it positive).
fn energy_for(dbm u8) u32 { return u32(dbm) }

fn air_beacon(bssid []u8, ssid string, channel u8, rssi_dbm u8, secure bool) AirFrame {
	return AirFrame{
		channel: u16(channel)
		energy:  energy_for(rssi_dbm)
		frame:   beacon_frame(bssid, ssid.bytes(), channel, secure, 8)
		status:  3
		claim:   -1
	}
}

fn put16(buf &u8, offset u32, value u16) {
	unsafe {
		buf[offset] = u8(value)
		buf[offset + 1] = u8(value >> 8)
	}
}

// What the INIT image's PHY database looks like: the configuration, the
// non-channel calibration, four PAPD groups and nine transmit-power groups,
// 15 notifications in the order the firmware sends them.
fn default_phy_db() [][]u8 {
	mut set := [][]u8{}
	entry := fn (kind u16, data []u8) []u8 {
		mut p := []u8{len: 4}
		put16(p.data, 0, kind)
		put16(p.data, 2, u16(data.len))
		p << data
		return p
	}
	set << entry(phy_db_cfg, [u8(0xc1), 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8])
	// Hardware run 4 showed the real calibration sections are well over a
	// kilobyte; a model with 4-byte ones let a 1024-byte limit in the driver pass
	// every test. These sizes are chosen to sit on both sides of the old limit.
	mut nch := []u8{}
	for i in 0 .. 2600 { nch << u8(0xd1 + i * 3) }
	set << entry(phy_db_calib_nch, nch)
	for g in 0 .. 4 {
		mut data := [u8(g), 0]
		for i in 0 .. 1200 + g * 400 { data << u8(0x40 + g * 16 + i) }
		set << entry(phy_db_calib_papd, data)
	}
	for g in 0 .. 9 {
		mut data := [u8(g), 0]
		for i in 0 .. 14 { data << u8(0x80 + g * 8 + i) }
		set << entry(phy_db_calib_txp, data)
	}
	return set
}

// A SW section as a 7260 with both bands enabled would hold: 2.4 GHz channels
// 1-13 valid and active (14 absent), the lower 5 GHz channels active, 52-144
// passive with radar detection, and 149-165 active.
fn nvm_sw_image(sku u16) []u8 {
	mut out := []u8{len: 256}
	put16(out.data, u32(nvm_sw_version_word * 2), 0x0b01)
	put16(out.data, u32(nvm_sw_radio_cfg_word * 2), 0x0123)
	put16(out.data, u32(nvm_sw_sku_word * 2), sku)
	for i in 0 .. nvm_channel_count {
		mut flags := u16(0)
		ch := int(nvm_channel_number(i))
		if ch == 14 {
			flags = 0
		} else if ch <= 13 || (ch >= 36 && ch <= 48) || ch >= 149 {
			flags = nvm_channel_valid | nvm_channel_active
		} else {
			flags = nvm_channel_valid | nvm_channel_radar
		}
		put16(out.data, u32(nvm_sw_channels_byte + i * 2), flags)
	}
	return out
}

// The address the model's NVM holds, and the HW section that carries it: a
// KiB of pattern with the address at word 0x15, each pair of bytes swapped, as
// the 7000 family stores it.
const model_mac = [u8(0x00), 0x1e, 0x65, 0xa1, 0xb2, 0xc3]

fn nvm_image(mac []u8) []u8 {
	mut out := []u8{len: 1024}
	for i in 0 .. out.len { out[i] = u8(i * 13 + 5) }
	for pair in 0 .. 3 {
		out[nvm_hw_addr_offset + pair * 2] = mac[pair * 2 + 1]
		out[nvm_hw_addr_offset + pair * 2 + 1] = mac[pair * 2]
	}
	return out
}

// A Nic wired to a FakeCard, with a pool carved from ordinary memory. The
// memory's address stands in for its bus address.
struct Rig {
mut:
	card FakeCard
	nic  Nic
	mem  []u8
}

fn new_rig() &Rig {
	mut r := &Rig{}
	r.mem = []u8{len: int(pool_bytes_needed) + 8192}
	base := (u64(r.mem.data) + 4095) & ~u64(4095)
	bus := u64(0x10000000)
	r.card.pool_virt = base
	r.card.pool_bus = bus
	r.nic = Nic{
		hw:             Hardware{
			cookie:  voidptr(&r.card)
			read:    fake_read
			write:   fake_write
			write8:  fake_write8
			clock:   fake_clock
			delay:   fake_delay
			barrier: fake_barrier
		}
		pool:           Pool{ virt: unsafe { &u8(voidptr(base)) }, bus: bus, bytes: pool_bytes_needed }
		host_int_quirk: true
	}
	r.card.regs[csr_hw_rev / 4] = 0x00000144
	r.card.nvm_hw = nvm_image(model_mac)
	r.card.nvm_sw = nvm_sw_image(nvm_sku_band_24ghz | nvm_sku_band_52ghz)
	r.card.phy_db_set = default_phy_db()
	r.card.pool_bytes = pool_bytes_needed
	// What the driver asks the PCI layer for decides whether the card may DMA.
	r.card.bus_master = pci_command_for_polling(0) & 4 != 0
	return r
}

// ADD_STA for the access point (station 0): add, the BSS MAC context's id, the address the
// MAC context named, the four access-category queues, and a binding to hang it on.
fn (mut c FakeCard) respond_ap_station(code u8, idx u8, q u8, flags u8, body []u8) {
	mut ok := c.mac_ctx && c.binding && !c.ap_sta && body[0] == 0 && body[4] == 0 && c.station_queues == 0x1e0
	if ok { for i in 0 .. 6 { if body[8 + i] != c.mac_ctx_bssid[i] { ok = false } } }
	// tfd_queue_msk at 40: queues 5 to 8; tid_disable_tx at 2.
	ok = ok && (u32(body[40]) | u32(body[41]) << 8 | u32(body[42]) << 16 | u32(body[43]) << 24) == 0x1e0
	if !ok {
		c.answer(code, idx, q, flags | cmd_flag_failed, [])
		return
	}
	if c.add_sta_status & 0xff == add_sta_success { c.ap_sta = true }
	mut p := []u8{len: 4}
	put32(p.data, 0, c.add_sta_status)
	c.answer(code, idx, q, flags, p)
}

// ---- frames sent by the host on a station queue --------------------------------------

// A frame handed to queue 5..8. Every check below is typed from the reference's iwm_tx (OpenBSD),
// not from the driver's constants: the descriptor's buffers (the first exactly sixteen bytes, the
// second the rest of the command, an optional third the payload), the command header, the TX
// command's fields, the 802.11 header's padding, and the scheduler's byte count for exactly this
// frame. A frame that breaks one is rejected and not "sent". That the real firmware checks the
// same things is not established.
fn (mut c FakeCard) take_tx(q u32, idx u32, tfd u64, table u64) {
	meta := c.read_word(tfd)
	ntbs := (meta >> 24) & 0x1f
	if ntbs < 2 || ntbs > 3 {
		c.reject('queue ${q} slot ${idx}: ${ntbs} buffers, want 2 or 3')
		return
	}
	mut tb_bus := [3]u64{}
	mut tb_len := [3]u32{}
	for i in 0 .. int(ntbs) {
		at := tfd + u64(4 + 6 * i)
		lo := c.read_word(at)
		hi_n_len := u32(unsafe { *(&u16(c.virt(at + 4))) })
		tb_len[i] = hi_n_len >> 4
		tb_bus[i] = u64(lo) | (u64(hi_n_len & 0xf) << 32)
		if tb_len[i] == 0 || tb_bus[i] < c.pool_bus || tb_bus[i] + u64(tb_len[i]) > c.pool_bus + c.pool_bytes {
			c.reject('queue ${q} slot ${idx}: buffer ${i} (${tb_bus[i]:x} +${tb_len[i]}) lies outside the DMA pool')
			return
		}
	}
	if tb_len[0] != 16 {
		c.reject('queue ${q} slot ${idx}: first buffer is ${tb_len[0]} bytes, want 16')
		return
	}
	if tb_bus[1] != tb_bus[0] + 16 {
		c.reject('queue ${q} slot ${idx}: second buffer does not continue the first')
		return
	}
	cmd := unsafe { &u8(c.virt(tb_bus[0])) }
	if unsafe { cmd[0] } != 0x1c || u32(unsafe { cmd[2] }) != idx || u32(unsafe { cmd[3] }) != q {
		c.reject('queue ${q} slot ${idx}: command header says code ${unsafe { cmd[0] }} index ${unsafe { cmd[2] }} queue ${unsafe { cmd[3] }}')
		return
	}
	mut tx := []u8{len: 56}
	for i in 0 .. 56 { tx[i] = unsafe { cmd[4 + i] } }
	region := int(tb_len[0] + tb_len[1]) - 60 // the 802.11 header and its padding
	if region < 24 || region > 36 || region % 4 != 0 {
		c.reject('queue ${q} slot ${idx}: header region is ${region} bytes (want 24..36 and a multiple of 4)')
		return
	}
	hdr := unsafe { &u8(c.virt(tb_bus[0] + 60)) }
	fc0 := unsafe { hdr[0] }
	fc1 := unsafe { hdr[1] }
	ftype := (fc0 >> 2) & 3
	mut hdrlen := 24
	if ftype == 2 && fc0 & 0x80 != 0 { hdrlen += 2 } // QoS data
	if fc1 & 3 == 3 { hdrlen += 6 } // four addresses
	pad := (4 - (hdrlen & 3)) & 3
	if region != hdrlen + pad {
		c.reject('queue ${q} slot ${idx}: header region ${region}, want ${hdrlen} + ${pad} padding')
		return
	}
	flags := w32(tx, 4)
	offload := w16(tx, 2)
	padded := pad != 0
	flag_pad := flags & (u32(1) << 20) != 0
	offload_pad := offload & (u32(1) << 13) != 0
	if padded != flag_pad || padded != offload_pad {
		c.reject('queue ${q} slot ${idx}: padding ${pad} but flags ${flags:x} offload ${offload:x}')
		return
	}
	payload := if ntbs == 3 { int(tb_len[2]) } else { 0 }
	if int(w16(tx, 0)) != hdrlen + payload {
		c.reject('queue ${q} slot ${idx}: TX command length ${w16(tx, 0)}, frame is ${hdrlen + payload}')
		return
	}
	unicast := unsafe { hdr[4] } & 1 == 0
	flag_ack := flags & (u32(1) << 3) != 0
	if flag_ack != unicast || flags & (u32(1) << 12) == 0 || flags & (u32(1) << 13) == 0 {
		c.reject('queue ${q} slot ${idx}: TX flags ${flags:x}, destination unicast: ${unicast}')
		return
	}
	rate := w32(tx, 12)
	ant := (rate >> 14) & 7
	plcp := rate & 0xff
	cck := rate & (u32(1) << 9) != 0
	good_plcp := if cck { plcp in [u32(10), 20, 55, 110] } else { plcp in [u32(13), 15, 5, 7, 9, 11, 1, 3] }
	if (ant != 1 && ant != 2) || !good_plcp || rate & ~u32(0x1c2ff) != 0 {
		c.reject('queue ${q} slot ${idx}: rate_n_flags ${rate:x}')
		return
	}
	scratch := u64(w32(tx, 44)) | (u64(tx[48]) << 32)
	if tx[16] != 0 || scratch != tb_bus[0] + 4 + 8 || w32(tx, 40) != 0xffffffff || tx[49] != 3 {
		c.reject('queue ${q} slot ${idx}: station ${tx[16]}, scratch ${scratch:x} (want ${tb_bus[0] + 12:x}), life ${w32(tx, 40):x}, rts retries ${tx[49]}')
		return
	}
	if ftype == 0 {
		subtype := fc0 >> 4
		want_pm := if subtype == 0 || subtype == 2 { u32(3) } else { u32(2) }
		if tx[51] != 8 || w16(tx, 52) != want_pm || tx[50] != 3 {
			c.reject('queue ${q} slot ${idx}: management frame with TID ${tx[51]}, PM timeout ${w16(tx, 52)}, retries ${tx[50]}')
			return
		}
	} else if tx[51] != 0 || w16(tx, 52) != 0 || tx[50] != 7 {
		c.reject('queue ${q} slot ${idx}: data frame with TID ${tx[51]}, PM timeout ${w16(tx, 52)}, retries ${tx[50]}')
		return
	}
	// The scheduler's count: the frame, 4 bytes of CRC and 4 of delimiter, in dwords when the
	// firmware has the dword table, with station 0 on top. Written at the slot's index and, for
	// the first 64 slots, again 256 entries further on.
	mut want := u32(hdrlen + payload + 8)
	if c.dw_bc_table { want = (want + 3) / 4 }
	got := u32(unsafe { *(&u16(c.virt(table + u64(q) * u64(scd_bc_bytes_per_queue) + u64(idx) * 2))) })
	if got != want {
		c.reject('queue ${q} slot ${idx}: scheduler byte count ${got}, want ${want}')
		return
	}
	if idx < 64 {
		dup := u32(unsafe { *(&u16(c.virt(table + u64(q) * u64(scd_bc_bytes_per_queue) + u64(256 + idx) * 2))) })
		if dup != want {
			c.reject('queue ${q} slot ${idx}: duplicate byte count ${dup}, want ${want}')
			return
		}
	}
	if c.station_queues & (u32(1) << q) == 0 || !c.ap_sta {
		c.reject('queue ${q} slot ${idx}: no station, or the queue was never enabled')
		return
	}
	// The frame as it goes on the air: the header without its padding, then the payload.
	mut frame := []u8{}
	for i in 0 .. hdrlen { frame << unsafe { hdr[i] } }
	if ntbs == 3 {
		pl := unsafe { &u8(c.virt(tb_bus[2])) }
		for i in 0 .. payload { frame << unsafe { pl[i] } }
	}
	c.tx_frames << frame
	c.tx_cmds << tx
	if c.tx_status == 1 { c.ap_hear(frame) } // an unacknowledged frame was not heard
	if c.tx_no_answer { return }
	mut p := []u8{len: 44}
	p[0] = if c.tx_two_frames { u8(2) } else { u8(1) }
	p[3] = c.tx_failure_frame
	put32(p.data, 4, rate)
	put16(p.data, 36, c.tx_status)
	p[38] = u8(idx)
	p[39] = u8(q)
	put32(p.data, 40, idx + 1)
	rq := if c.tx_resp_wrong_queue { u8(q + 1) } else { u8(q) } | (if c.tx_resp_origin_bit { u8(0x80) } else { u8(0) })
	c.deliver(0x1c, 0, u8(idx), rq, p)
	if c.tx_resp_twice { c.deliver(0x1c, 0, u8(idx), rq, p) }
}


// ---- an access point that answers the host's management frames -------------------------
//
// The checks are typed from the standard's frame layouts, not from the driver's builders: the
// addresses, the body of an authentication request, and the elements of an association request
// (SSID first, then the supported rates, in the order the access point advertised them). A frame
// that fails one is ignored the way a real access point ignores it, and the reason is kept in
// `ap_ignored_why`. What the real access point does with the same frame is not established.
fn (mut c FakeCard) ap_hear(frame []u8) {
	if !c.ap_on { return }
	if frame.len >= 24 && frame[0] & 0x0c == 0x08 {
		c.ap_hear_data(frame)
		return
	}
	if frame.len < 26 {
		c.ap_ignore('${frame.len} bytes')
		return
	}
	if frame[0] & 0x0f != 0 {
		c.ap_ignore('not a management frame: ${frame[0]:x}')
		return
	}
	for i in 0 .. 6 {
		if frame[4 + i] != c.ap_bssid[i] || frame[16 + i] != c.ap_bssid[i] {
			c.ap_ignore('addressed to another access point')
			return
		}
		if frame[10 + i] != model_mac[i] {
			c.ap_ignore('sent from another station')
			return
		}
	}
	kind := frame[0] & 0xfc
	if kind == 0xb0 {
		c.ap_auth_count++
		if frame.len != 30 || w16(frame, 24) != 0 || w16(frame, 26) != 1 || w16(frame, 28) != 0 {
			c.ap_ignore('authentication request body: ${frame[24..]}')
			return
		}
		if c.ap_auth_skip > 0 {
			c.ap_auth_skip--
			return
		}
		if c.ap_auth_silent { return }
		c.ap_authed = c.ap_auth_status == 0
		mut body := []u8{len: 6}
		put16(body.data, 0, c.ap_auth_alg)
		put16(body.data, 2, c.ap_auth_seq)
		put16(body.data, 4, c.ap_auth_status)
		c.ap_send(0xb0, body)
		if c.ap_deauth_after_auth { c.ap_send(0xc0, [u8(3), 0]) }
	} else if kind == 0x00 {
		c.ap_assoc_count++
		if !c.ap_authed {
			c.ap_send(0xc0, [u8(6), 0]) // reason 6: a class 2 frame from a station that is not authenticated
			return
		}
		if frame.len < 30 {
			c.ap_ignore('association request of ${frame.len} bytes')
			return
		}
		cap := w16(frame, 24)
		if cap & ~u32(0x0011) != 0 || cap & 1 == 0 {
			c.ap_ignore('capabilities ${cap:x}')
			return
		}
		mut at := 28
		if frame[at] != 0 || at + 2 + int(frame[at + 1]) > frame.len || frame[at + 1] != c.ap_ssid.len {
			c.ap_ignore('SSID element: ${frame[28..]}')
			return
		}
		for i in 0 .. c.ap_ssid.len {
			if frame[at + 2 + i] != c.ap_ssid[i] {
				c.ap_ignore('SSID differs')
				return
			}
		}
		at += 2 + c.ap_ssid.len
		mut rates := []u8{}
		mut first := true
		for at + 2 <= frame.len {
			id := frame[at]
			n := int(frame[at + 1])
			if at + 2 + n > frame.len {
				c.ap_ignore('element ${id} overruns the frame')
				return
			}
			if (first && id != 1) || (!first && id != 50) {
				c.ap_ignore('rates element ${id} out of order')
				return
			}
			if n == 0 || n > 8 {
				c.ap_ignore('rates element of ${n}')
				return
			}
			for i in 0 .. n { rates << frame[at + 2 + i] }
			first = false
			at += 2 + n
		}
		if rates != c.ap_rates {
			c.ap_ignore('rates ${rates} want ${c.ap_rates}')
			return
		}
		if c.ap_assoc_silent { return }
		mut body := []u8{len: 6}
		put16(body.data, 0, 0x0001)
		put16(body.data, 2, c.ap_assoc_status)
		put16(body.data, 4, c.ap_aid)
		c.ap_send(0x10, body)
		if c.ap_stray_after_assoc { c.ap_send(0xb0, [u8(0), 0, 2, 0, 0, 0]) }
	} else {
		c.ap_ignore('management subtype ${kind:x}')
	}
}

// One frame from the access point to the host, as the card would hand it over: the PHY
// notification, then the frame with its status word.
fn (mut c FakeCard) ap_send(kind u8, body []u8) {
	mut f := []u8{len: 24}
	f[0] = kind
	for i in 0 .. 6 {
		f[4 + i] = if c.ap_to_other { u8(0x66) } else { model_mac[i] }
		f[10 + i] = c.ap_bssid[i] ^ (if c.ap_from_other && i == 5 { u8(0xff) } else { u8(0) })
		f[16 + i] = c.ap_bssid[i] ^ (if c.ap_from_other && i == 5 { u8(0xff) } else { u8(0) })
	}
	f << body
	c.ap_sent << f
	a := AirFrame{ channel: 6, energy: 50, frame: f, status: if c.ap_bad_crc { u32(2) } else { u32(3) } }
	c.queue_notification(notif_rx_phy, c.phy_payload(a))
	c.queue_notification(notif_rx_mpdu, c.mpdu_payload(a))
}

fn (mut c FakeCard) ap_ignore(why string) {
	c.ap_ignored++
	c.ap_ignored_why << why
}

// ---- the data path: what an access point does with data frames -----------------------------

// A data frame from the host, checked against the standard's layout: to the distribution system,
// addressed to this access point from this station, a null frame (no body) or an RFC 1042
// encapsulated Ethernet frame. The Ethernet frame it carried is kept for the test to read.
fn (mut c FakeCard) ap_hear_data(frame []u8) {
	c.ap_data_heard << frame.clone()
	if frame[1] & 3 != 1 {
		c.ap_ignore('data frame without ToDS only: ${frame[1]:x}')
		return
	}
	for i in 0 .. 6 {
		if frame[4 + i] != c.ap_bssid[i] {
			c.ap_ignore('data frame addressed to another access point')
			return
		}
		if frame[10 + i] != model_mac[i] {
			c.ap_ignore('data frame from another station')
			return
		}
	}
	subtype := frame[0] >> 4
	if subtype == 4 { return } // null function: nothing to deliver
	if subtype != 0 || frame.len < 32 {
		c.ap_ignore('data subtype ${subtype}, ${frame.len} bytes')
		return
	}
	if frame[24] != 0xaa || frame[25] != 0xaa || frame[26] != 3 || frame[27] != 0 || frame[28] != 0 || frame[29] != 0 {
		c.ap_ignore('LLC header ${frame[24..30]}')
		return
	}
	mut eth := []u8{}
	eth << frame[16..22] // destination
	eth << frame[10..16] // source
	eth << frame[30..32] // type
	eth << frame[32..]
	c.ap_eth_rx << eth
}

// One frame from the access point to the host, built by the caller, with the PHY info that
// carries the device time stamp.
fn (mut c FakeCard) ap_emit(f []u8) {
	c.ap_sent << f
	a := AirFrame{ channel: 6, energy: 50, frame: f, status: if c.ap_bad_crc { u32(2) } else { u32(3) } }
	mut phy := c.phy_payload(a)
	put32(phy.data, 4, c.ap_stamp)
	c.queue_notification(notif_rx_phy, phy)
	c.queue_notification(notif_rx_mpdu, c.mpdu_payload(a))
}

// A data frame from the access point: ToDS 0, FromDS 1, destination, the access point, source,
// then RFC 1042 LLC and the payload.
fn (mut c FakeCard) ap_data_frame(da []u8, sa []u8, ethertype u16, payload []u8) []u8 {
	mut f := []u8{len: 24}
	f[0] = 0x08
	f[1] = 0x02
	for i in 0 .. 6 {
		f[4 + i] = da[i]
		f[10 + i] = c.ap_bssid[i]
		f[16 + i] = sa[i]
	}
	f << [u8(0xaa), 0xaa, 3, 0, 0, 0, u8(ethertype >> 8), u8(ethertype & 0xff)]
	f << payload
	return f
}

fn (mut c FakeCard) ap_send_data(da []u8, sa []u8, ethertype u16, payload []u8) {
	f := c.ap_data_frame(da, sa, ethertype, payload)
	c.ap_emit(f)
}

// A beacon from the access point: broadcast, with the clock, the interval, the capabilities, the
// SSID, the rates and (unless `ap_no_tim`) a TIM element carrying the DTIM count and period.
fn (mut c FakeCard) ap_beacon_frame() []u8 {
	mut f := []u8{len: 24}
	f[0] = 0x80
	for i in 0 .. 6 {
		f[4 + i] = 0xff
		f[10 + i] = c.ap_bssid[i]
		f[16 + i] = c.ap_bssid[i]
	}
	mut body := []u8{len: 12}
	put32(body.data, 0, u32(c.ap_tsf))
	put32(body.data, 4, u32(c.ap_tsf >> 32))
	put16(body.data, 8, c.ap_beacon_tu)
	put16(body.data, 10, 0x0401)
	f << body
	f << [u8(0), u8(c.ap_ssid.len)]
	f << c.ap_ssid
	f << [u8(1), 4, 0x82, 0x84, 0x8b, 0x96]
	f << [u8(3), 1, 6]
	if !c.ap_no_tim { f << [u8(5), 4, c.ap_dtim_count, c.ap_dtim_period, 0, 0] }
	return f
}

fn (mut c FakeCard) ap_send_beacon() {
	f := c.ap_beacon_frame()
	c.ap_emit(f)
}

// The MAC context update the driver sends after the association. The model accepts it only when
// every field agrees with the beacon it last sent and with the association it answered; the
// offsets are typed from the reference's iwm_mac_data_sta, on purpose not from the driver's constants.
fn (mut c FakeCard) respond_mac_modify(code u8, idx u8, q u8, flags u8, body []u8) {
	mut ok := w32(body, 0) == 0 && body[8] == 5
	if ok { for i in 0 .. 6 { if body[16 + i] != model_mac[i] || body[24 + i] != c.mac_ctx_bssid[i] { ok = false } } }
	ok = ok && body[52] & 0x04 != 0 // group frames always
	assoc := w32(body, 100)
	if ok && assoc == 1 {
		bi := w32(body, 116)
		dtim := w32(body, 124)
		off := u32(c.ap_dtim_count) * u32(c.ap_beacon_tu) * 1024
		ok = body[52] & 0x40 == 0 // the station block replaces the foreign-beacon filter
		ok = ok && bi == u32(c.ap_beacon_tu) && w32(body, 120) == 0xffffffff / bi
		ok = ok && dtim == bi * u32(c.ap_dtim_period) && w32(body, 128) == 0xffffffff / dtim
		ok = ok && w32(body, 132) == 10 && w32(body, 136) == u32(c.ap_aid & 0x3fff)
		ok = ok && w32(body, 104) == c.ap_stamp + off && w32(body, 140) == c.ap_stamp
		tsf := u64(w32(body, 108)) | (u64(w32(body, 112)) << 32)
		ok = ok && tsf == c.ap_tsf + u64(off)
	} else if ok {
		// No timing known: the context as it was, beacons still passed to the host, no station block.
		ok = assoc == 0 && body[52] & 0x40 != 0
		for i in 100 .. 148 { if body[i] != 0 { ok = false } }
	}
	if ok {
		c.mac_modified++
		c.mac_modify_body = body.clone()
	}
	c.answer(code, idx, q, if ok { flags } else { flags | cmd_flag_failed }, [])
}
