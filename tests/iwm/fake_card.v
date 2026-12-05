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
	radio_blocked  bool // the radio switch forbids transmitting
	phy_db_count   int = 2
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
		}
	}
}

fn fake_clock(cookie voidptr) u64 { return fc(cookie).time }

fn fake_delay(cookie voidptr, us u32) {
	mut c := fc(cookie)
	c.time += u64(us) * 1000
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
		meta := c.read_word(tfd)
		if (meta >> 24) & 0x1f != 1 {
			c.reject('slot ${idx}: descriptor has ${(meta >> 24) & 0x1f} buffers, want 1')
			continue
		}
		lo := c.read_word(tfd + u64(tfd_tb_offset))
		hi_n_len := u32(unsafe { *(&u16(c.virt(tfd + u64(tfd_tb_offset) + 4))) })
		length := hi_n_len >> 4
		bus := u64(lo) | (u64(hi_n_len & 0xf) << 32)
		if length < 4 || length > u32(cmd_header_bytes + cmd_payload_max) {
			c.reject('slot ${idx}: command length ${length}')
			continue
		}
		cmd := unsafe { &u8(c.virt(bus)) }
		code := unsafe { cmd[0] }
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
		mut body := []u8{len: int(length) - cmd_header_bytes}
		for i in 0 .. body.len { body[i] = unsafe { cmd[cmd_header_bytes + i] } }
		c.commands << code
		c.bodies << body.clone()
		c.respond(code, u8(idx), u8(q), body)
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

fn (mut c FakeCard) respond(code u8, idx u8, q u8, body []u8) {
	flags := if code == c.fail_code && c.fail_code != 0 { cmd_flag_failed } else { u8(0) }
	match code {
		cmd_nvm_access {
			want := u32(body[6]) | u32(body[7]) << 8
			mut data := []u8{}
			for i in 0 .. int(want) {
				if i < c.nvm_hw.len { data << c.nvm_hw[i] }
			}
			mut p := []u8{len: 8}
			put16(p.data, 0, 0 + c.nvm_offset)
			put16(p.data, 2, u16(data.len) + c.nvm_extra_len)
			put16(p.data, 4, nvm_section_hw + c.nvm_section)
			put16(p.data, 6, c.nvm_status)
			if c.nvm_short && data.len > 4 { data = data[..data.len - 4] }
			p << data
			c.answer(code, idx, q, flags, p)
		}
		cmd_phy_config {
			c.answer(code, idx, q, flags, [])
			for _ in 0 .. c.phy_db_count {
				c.deliver(notif_calib_phy_db, 0, 0, rx_origin_firmware, [u8(1), 0, 4, 0, 9, 9, 9, 9])
			}
			if !c.no_init_complete {
				c.deliver(notif_init_complete, 0, 0, rx_origin_firmware, [u8(0), 0, 0, 0])
			}
		}
		cmd_bt_config, cmd_tx_ant_config {
			c.answer(code, idx, q, flags, [])
		}
		else {
			c.answer(code, idx, q, cmd_flag_failed, [])
		}
	}
}

fn put16(buf &u8, offset u32, value u16) {
	unsafe {
		buf[offset] = u8(value)
		buf[offset + 1] = u8(value >> 8)
	}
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
	// What the driver asks the PCI layer for decides whether the card may DMA.
	r.card.bus_master = pci_command_for_polling(0) & 4 != 0
	return r
}
