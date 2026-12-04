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

// Write one notification frame into receive buffer `index`.
fn (mut c FakeCard) post(index u32, code u8, payload []u8) {
	desc := u64(c.regs[fh_rscsr_chnl0_rbdcb_base / 4]) << 8
	entry := unsafe { *(&u32(c.virt(desc + u64(index) * 4))) }
	buffer := unsafe { &u8(c.virt(u64(entry) << 8)) }
	put32(buffer, 0, u32(payload.len + 4))
	unsafe {
		buffer[4] = code
		buffer[5] = 0
		buffer[6] = 0
		buffer[7] = 0
		for i in 0 .. payload.len { buffer[8 + i] = payload[i] }
	}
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
	status_area := unsafe { &u8(c.virt(u64(c.regs[fh_rscsr_chnl0_stts_wptr / 4]) << 4)) }
	mut closed := u32(1)
	if c.noise_first {
		c.post(0, 0x77, [u8(1), 2, 3, 4])
		c.post(1, notif_alive, c.alive_payload())
		closed = 2
	} else {
		c.post(0, notif_alive, c.alive_payload())
	}
	unsafe {
		status_area[0] = u8(closed)
		status_area[1] = u8(closed >> 8)
	}
	c.regs[csr_int / 4] |= int_bit_fh_rx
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
	// What the driver asks the PCI layer for decides whether the card may DMA.
	r.card.bus_master = pci_command_for_polling(0) & 4 != 0
	return r
}
