// SPDX-License-Identifier: ISC
// A model of the AR9271 as the host sees it over USB: the firmware loader on endpoint 0, then, once
// the "firmware" has been started, an HTC/WMI target on the interrupt pipes. It is written from the
// same reading of the Linux driver as the codecs, so a misreading would be shared; what it does not
// share is code. Every byte is read and written here with its own helpers (not the driver's), so a
// bug in the driver's byte handling cannot hide behind a matching bug here. Values the source does
// not state (the READY message's credit fields, the endpoint numbers the target hands out) are
// invented and marked.
module ath9k_htc

const fake_ready_credits = 0x00ff // INVENTED: the source never reads this field
const fake_ready_credit_size = 0x0600 // INVENTED
const fake_first_endpoint = 1 // INVENTED: endpoints are handed out 1, 2, 3 ... in connect order

fn fbe16(b []u8, i int) int {
	return (int(b[i]) << 8) | int(b[i + 1])
}

fn fbe32(b []u8, i int) u32 {
	return (u32(b[i]) << 24) | (u32(b[i + 1]) << 16) | (u32(b[i + 2]) << 8) | u32(b[i + 3])
}

fn fput16(mut b []u8, v int) {
	b << u8(v >> 8)
	b << u8(v)
}

fn fput32(mut b []u8, v u32) {
	b << u8(v >> 24)
	b << u8(v >> 16)
	b << u8(v >> 8)
	b << u8(v)
}

struct FakeTarget {
mut:
	// loader
	fw_mem        []u8 // the image as written, from 0x501000
	fw_requests   int
	booted        bool
	refuse_control bool // the next control transfer fails
	// HTC
	in_queue      [][]u8 // frames waiting on the interrupt-in pipe
	next_ep       int = fake_first_endpoint
	svc_ep        map[int]int // service id -> endpoint
	refuse_service int = -1 // answer this service with NOT_FOUND
	credits       int // from CONFIG_PIPE
	pipe_cfg_seen bool
	started       bool // SETUP_COMPLETE seen
	// WMI
	wmi_ep        int = -1
	regs          map[u32]u32
	wmi_log       []int // command ids, in order
	drop_answers  bool // never answer a WMI command
	seq_skew      int  // added to every answer's sequence number (to model a stale answer)
	// diagnostics
	unknown_control []string
}

fn new_fake() FakeTarget {
	return FakeTarget{}
}

// ---- endpoint 0 (the loader)

fn (mut t FakeTarget) control_out(request int, value int, data []u8) bool {
	if t.refuse_control {
		t.refuse_control = false
		return false
	}
	t.fw_requests++
	if request == 0x30 {
		addr := value << 8
		if addr < 0x501000 { return false }
		at := addr - 0x501000
		for t.fw_mem.len < at + data.len { t.fw_mem << 0 }
		for i, b in data { t.fw_mem[at + i] = b }
		return true
	}
	if request == 0x31 {
		if value != 0x9030 || data.len != 0 { return false }
		t.booted = true
		t.queue_ready()
		return true
	}
	t.unknown_control << 'request ${request:x}'
	return false
}

fn (mut t FakeTarget) queue_ready() {
	mut f := []u8{}
	f << [u8(0), 0] // endpoint 0, flags
	fput16(mut f, 8) // payload length
	f << [u8(0), 0, 0, 0] // control
	fput16(mut f, 1) // READY
	fput16(mut f, fake_ready_credits)
	fput16(mut f, fake_ready_credit_size)
	f << [u8(4), 0] // max endpoints, pad
	t.in_queue << f
}

// ---- the interrupt pipes

// A frame the host sends on the interrupt-out pipe. false if the target would not accept it.
fn (mut t FakeTarget) interrupt_out(frame []u8) bool {
	if !t.booted || frame.len < 8 { return false }
	ep := int(frame[0])
	plen := fbe16(frame, 2)
	if 8 + plen != frame.len { return false }
	body := frame[8..]
	if ep == 0 { return t.htc_control(body) }
	if ep == t.wmi_ep && t.started { return t.wmi_command(body) }
	return false
}

fn (mut t FakeTarget) htc_control(body []u8) bool {
	if body.len < 2 { return false }
	match fbe16(body, 0) {
		2 { // CONNECT_SERVICE
			if body.len != 10 { return false }
			service := fbe16(body, 2)
			dl := int(body[6])
			ul := int(body[7])
			mut status := 0
			mut ep := 0
			if service == t.refuse_service {
				status = 1
			} else if service == 0x0100 && !(ul == 4 && dl == 3) {
				return false // the control service lives on the interrupt pipes
			} else if service != 0x0100 && !(ul == 1 && dl == 2) {
				return false
			} else {
				ep = t.next_ep
				t.next_ep++
				t.svc_ep[service] = ep
				if service == 0x0100 { t.wmi_ep = ep }
			}
			mut f := []u8{}
			f << [u8(0), 0]
			fput16(mut f, 10)
			f << [u8(0), 0, 0, 0]
			fput16(mut f, 3) // CONNECT_SERVICE_RESPONSE
			fput16(mut f, service)
			f << u8(status)
			f << u8(ep)
			fput16(mut f, 1500) // INVENTED max message length
			f << [u8(0), 0]
			t.in_queue << f
			return true
		}
		5 { // CONFIG_PIPE
			if body.len != 4 { return false }
			if body[2] != 1 { return false } // the bulk-out pipe
			t.credits = int(body[3])
			t.pipe_cfg_seen = true
			return true
		}
		4 { // SETUP_COMPLETE
			if body.len != 2 || !t.pipe_cfg_seen { return false }
			t.started = true
			return true
		}
		else {
			return false
		}
	}
}

fn (mut t FakeTarget) wmi_command(body []u8) bool {
	if body.len < 4 { return false }
	id := fbe16(body, 0)
	seq := fbe16(body, 2)
	args := body[4..]
	t.wmi_log << id
	mut ans := []u8{}
	match id {
		1 { // ECHO: the arguments come back
			ans << args
		}
		3 { // GET_FW_VERSION: major 1, minor 4
			fput16(mut ans, 1)
			fput16(mut ans, 4)
		}
		0x14 { // REG_READ: any number of addresses, one value each
			if args.len == 0 || args.len % 4 != 0 { return false }
			for i := 0; i < args.len; i += 4 {
				fput32(mut ans, t.regs[fbe32(args, i)])
			}
		}
		0x15 { // REG_WRITE: pairs
			if args.len == 0 || args.len % 8 != 0 || args.len / 8 > 62 { return false }
			for i := 0; i < args.len; i += 8 { t.regs[fbe32(args, i)] = fbe32(args, i + 4) }
		}
		0x20 { // REG_RMW: triples, value = (value | set) & ~clr
			if args.len == 0 || args.len % 12 != 0 || args.len / 12 > 15 { return false }
			for i := 0; i < args.len; i += 12 {
				r := fbe32(args, i)
				t.regs[r] = (t.regs[r] | fbe32(args, i + 4)) & ~fbe32(args, i + 8)
			}
		}
		else {
			return false
		}
	}
	if t.drop_answers { return true }
	mut f := []u8{}
	f << u8(t.wmi_ep)
	f << u8(0)
	fput16(mut f, 4 + ans.len)
	f << [u8(0), 0, 0, 0]
	fput16(mut f, id)
	fput16(mut f, (seq + t.seq_skew) & 0xffff)
	f << ans
	t.in_queue << f
	return true
}

// Take the next frame the target has for the host (interrupt-in), or none.
fn (mut t FakeTarget) interrupt_in() ?[]u8 {
	if t.in_queue.len == 0 { return none }
	f := t.in_queue[0]
	t.in_queue.delete(0)
	return f
}
