// SPDX-License-Identifier: ISC
// Whether the network stack has an IP address for the interface this driver gave it. The driver
// does not run DHCP (the stack does, once the link is up); it only asks the stack from time to
// time and says so in the log, so that "joined, but no address" and "joined and addressed" do not
// look alike. A pure state machine: the glue reads the stack and hands the answer in.
//
// Four states, each with its own wording (nothing is guessed): not asked (the stack was never
// given the interface), waiting (asked, no lease yet), waiting too long (the warning has been
// logged once), and leased. `observe` returns the event the glue must log, once per change.
module iwm

pub const lease_check_ns = u64(500_000_000) // ask the stack twice a second, not on every poll
pub const lease_warn_ns = u64(20_000_000_000) // no lease after this long is worth a line of its own

pub enum LeaseState {
	not_asked // the stack has not been given the interface
	waiting   // the stack has the interface; no lease yet
	leased    // the stack reports an address
}

pub enum LeaseEvent {
	nothing
	obtained   // a lease appeared (log it, with the address)
	still_none // no lease after lease_warn_ns (log it once)
}

// What the stack reports for the interface, as it keeps it (lwIP byte order: the first octet is the
// low byte). Zero in a field means unset.
pub struct LeaseConfig {
pub mut:
	address u32
	netmask u32
	gateway u32
	dns     [3]u32
}

pub struct LeaseWatch {
pub mut:
	state         LeaseState
	started_ns    u64 // when the interface was handed to the stack
	leased_ns     u64 // when the lease was first seen (0 before)
	warned        bool
	next_check_ns u64
}

// The interface was handed to the stack at `now`.
pub fn (mut w LeaseWatch) start(now u64) {
	w.state = .waiting
	w.started_ns = now
	w.leased_ns = 0
	w.warned = false
	w.next_check_ns = now + lease_check_ns
}

// The interface was taken back (or never given): nothing is being asked for.
pub fn (mut w LeaseWatch) clear() {
	w.state = .not_asked
	w.started_ns = 0
	w.leased_ns = 0
	w.warned = false
	w.next_check_ns = 0
}

// True when the glue should ask the stack now. Never while leased (a lease is read again only by
// `report`, which asks for itself) and never before the interface was handed over.
pub fn (w &LeaseWatch) due(now u64) bool {
	return w.state == .waiting && now >= w.next_check_ns
}

// Feed the stack's answer. A lease seen after the warning still returns `obtained`.
pub fn (mut w LeaseWatch) observe(have bool, now u64) LeaseEvent {
	if w.state != .waiting { return .nothing }
	w.next_check_ns = now + lease_check_ns
	if have {
		w.state = .leased
		w.leased_ns = now
		return .obtained
	}
	if !w.warned && now >= w.started_ns && now - w.started_ns >= lease_warn_ns {
		w.warned = true
		return .still_none
	}
	return .nothing
}

// Whole milliseconds since the interface was handed over, 0 if the watch is not running or `now`
// is earlier than the start (a reading taken just before a restart must not wrap to a huge number).
pub fn (w &LeaseWatch) waited_ms(now u64) u64 {
	if w.state == .not_asked || now < w.started_ns { return 0 }
	return (now - w.started_ns) / 1_000_000
}

// Whole milliseconds between the interface being handed over and the lease being seen. The lease
// is seen at the next check, so this is an upper bound that is at most `lease_check_ns` late.
pub fn (w &LeaseWatch) lease_after_ms() u64 {
	if w.state != .leased || w.leased_ns < w.started_ns { return 0 }
	return (w.leased_ns - w.started_ns) / 1_000_000
}
