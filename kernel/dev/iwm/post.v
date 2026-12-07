// SPDX-License-Identifier: ISC
// After the access point has said yes: what the reference driver (OpenBSD iwm_run) sends the
// firmware so it treats the station as associated, and then the start of the data path.
//
//   1. The MAC context again (MODIFY), now with the association id and the beacon timing. The
//      reference only does this when it knows the access point's DTIM period; without it, it sends
//      the same context as before (beacons still passed to the host, no station block). That
//      decision is kept here: the DTIM period comes from the TIM element of a beacon, which the
//      join's MAC filter hands to the host, and a beacon is waited for briefly if none was heard.
//   2. The multicast filter (pass all multicast from this access point).
//   3. The MAC power table, with power saving OFF (the reference turns it on; this driver polls a
//      receive ring and never wants the access point to hold frames for a dozing station) and the
//      keep-alive period every station must give.
//   4. The time quota for the binding, unless the firmware shares time between bindings itself.
//
// Not sent, each written down so a hardware result can be read against it: the station update
// (it only applies HT and VHT settings), the smart-FIFO configuration (a power setting), and the
// rate table (every frame goes out at the lowest basic rate; see tx.v).
//
// Every step is advisory, like the protecting time event: a refusal is recorded in `n.post` and the
// data path still starts, because the association itself succeeded and whether it works without
// the step is what a run has to say. Only a dead command path stops it.
module iwm

const beacon_wait_ms = 300 // how long to wait for a beacon when none was heard during the join

// A beacon heard from the access point. `rstamp` is the card's own clock when it arrived (from the
// receive PHY notification just before it), `tsf` the access point's clock in the beacon.
pub struct BeaconInfo {
pub mut:
	seen        bool
	count       u32
	tsf         u64
	rstamp      u32
	interval    u16 // in time units
	dtim_count  u8  // beacons until the next DTIM, from the TIM element
	dtim_period u8
}

pub struct PostReport {
pub mut:
	attempted     bool
	modify        bool // the MAC context update was asked for (false: the bare variant)
	steps_run     u32
	failed_mask   u32 // bit per step (1 MAC context, 2 multicast filter, 3 power table, 4 quota)
	first_failed  u32
	timed         bool // the MAC context carried the association id and beacon timing
	beacon_waited u32  // milliseconds spent waiting for a beacon
	quota_skipped bool // the firmware shares time itself
	quota_bytes   u32
	keep_alive_s  u32
	up            bool // the data path was started
}

fn reciprocal(v u32) u32 {
	if v == 0 { return 0 }
	return u32(0xffffffff) / v
}

// The TIM, beacon interval, device time stamp and the access point's own time stamp of a beacon.
fn (mut n Nic) note_beacon(f &u8, length u32) {
	if length < u32(mgmt_header_bytes + mgmt_fixed_bytes) { return }
	mut b := BeaconInfo{
		seen: true
		count: n.beacon.count + 1
		rstamp: n.rx_stamp
		interval: load_half(f, 32)
		tsf: u64(n.frame_word(f, 24)) | (u64(n.frame_word(f, 28)) << 32)
	}
	mut at := u32(mgmt_header_bytes + mgmt_fixed_bytes)
	for at + 2 <= length {
		id := unsafe { f[at] }
		size := u32(unsafe { f[at + 1] })
		if at + 2 + size > length { break }
		if id == 5 && size >= 4 { // the traffic indication map: DTIM count, DTIM period, ...
			b.dtim_count = unsafe { f[at + 2] }
			b.dtim_period = unsafe { f[at + 3] }
		}
		at += 2 + size
	}
	n.beacon = b
}

// The MAC context update. With the association id, a beacon interval and a DTIM period it carries
// the station block of the reference's iwm_mac_ctxt_cmd_fill_sta and stops asking for foreign
// beacons; without them it is the context as it was (the reference's own fallback). The second
// result says which one was built (true: with the timing). `out` holds `mac_context_cmd_bytes`.
fn mac_context_assoc_cmd(mac [6]u8, net &Network, aid u16, b &BeaconInfo, out &u8) bool {
	cmd := mac_context_cmd(mac, net, fw_ctxt_action_modify)
	unsafe { C.memcpy(out, &cmd[0], mac_context_cmd_bytes) }
	if aid == 0 || !b.seen || b.dtim_period == 0 || b.interval == 0 { return false }
	p := out
	store_word(p, 52, mac_filter_accept_grp)
	dtim_off := u32(b.dtim_count) * u32(b.interval) * time_unit_us
	at := u32(mac_station_block)
	tsf := b.tsf + u64(dtim_off)
	dtim_interval := u32(b.interval) * u32(b.dtim_period)
	store_word(p, at, 1) // is_assoc
	store_word(p, at + 4, b.rstamp + dtim_off) // dtim_time
	store_word(p, at + 8, u32(tsf)) // dtim_tsf
	store_word(p, at + 12, u32(tsf >> 32))
	store_word(p, at + 16, u32(b.interval)) // bi
	store_word(p, at + 20, reciprocal(u32(b.interval)))
	store_word(p, at + 24, dtim_interval)
	store_word(p, at + 28, reciprocal(dtim_interval))
	store_word(p, at + 32, u32(assoc_listen_interval))
	store_word(p, at + 36, u32(aid))
	store_word(p, at + 40, b.rstamp) // assoc_beacon_arrive_time
	return true
}

// The MAC power table into `out` (`mac_power_cmd_bytes`): power saving off, and the keep-alive
// period (at least three DTIM periods, never under 25 seconds), which the firmware wants whatever
// the power scheme. Returns the keep-alive in seconds.
fn mac_power_cmd(dtim_period u32, interval u32, out &u8) u32 {
	unsafe { C.memset(out, 0, mac_power_cmd_bytes) }
	period := if dtim_period == 0 { u32(1) } else { dtim_period }
	mut ms := 3 * period * interval
	if ms < mac_power_keep_alive_min_s * 1000 { ms = mac_power_keep_alive_min_s * 1000 }
	seconds := (ms + 999) / 1000
	store_word(out, 0, bss_mac_index)
	// flags (4) stay 0: no power saving, no power management
	store_half(out, 6, u16(seconds))
	return seconds
}

// The multicast filter: keep our own group frames out, pass every other group frame from the
// access point.
fn mcast_filter_cmd(bssid [6]u8) [mcast_filter_cmd_bytes]u8 {
	mut b := [mcast_filter_cmd_bytes]u8{}
	unsafe {
		b[0] = 1 // filter_own
		b[3] = 1 // pass_all
		for i in 0 .. 6 { b[4 + i] = bssid[i] }
	}
	return b
}

// The whole session to this one binding, as the reference's iwm_update_quotas does it for one
// active interface: every fragment of the scheduling session. The other three bindings are named
// invalid with no quota. Writes into `out` (`time_quota_v2_bytes` of room) and returns the length
// (the layout has one more word per binding when the firmware has the low-latency API).
fn time_quota_cmd(v2 bool, out &u8) u32 {
	unsafe { C.memset(out, 0, time_quota_v2_bytes) }
	stride := if v2 { u32(16) } else { u32(12) }
	for i in u32(0) .. 4 { store_word(out, i * stride, fw_ctxt_invalid) }
	store_word(out, 0, bss_phy_context) // binding id = PHY context id, colour 0
	store_word(out, 4, time_quota_max)
	return if v2 { u32(time_quota_v2_bytes) } else { u32(time_quota_v1_bytes) }
}

// Count a step; a refusal is recorded and, unless the command path itself is gone, cleared from the
// card's own failure (the same rule as the join's steps).
fn (mut n Nic) post_step(ok bool) bool {
	n.post.steps_run++
	if ok { return true }
	n.post.failed_mask |= u32(1) << (n.post.steps_run - 1)
	if n.post.first_failed == 0 { n.post.first_failed = n.post.steps_run }
	if !n.failure.path_broken() { n.failure = .none }
	return false
}

// Read the receive ring until a beacon from the access point has been heard or the wait is up. The
// join's MAC filter hands beacons to the host, so on a normal access point this takes at most one
// beacon interval.
fn (mut n Nic) wait_beacon() {
	n.assoc.waiting = fc_beacon
	mut waited := u32(0)
	for waited < beacon_wait_ms && !n.beacon.seen {
		_ = n.poll_rx()
		if n.beacon.seen { break }
		if n.rd(csr_int) & (int_bit_hw_err | int_bit_sw_err) != 0 {
			n.fail(.hardware_error)
			break
		}
		n.delay(1000)
		waited++
	}
	n.assoc.waiting = 0
	n.post.beacon_waited = waited
}

// Send the steps above for the association `n.assoc` reports, then start the data path. `modify`
// false skips step 1 (the "bare" variant: the card is left with the MAC context it was joined
// with), for the case where the update itself upsets the firmware. Returns true when the data
// path is up. Needs the join complete and an accepted association; anything else sends nothing.
pub fn (mut n Nic) finish_association(net &Network, modify bool) bool {
	// `result` is `.associated` in a fresh report (it is the enum's zero value), so an exchange
	// must also have been tried: the zero value is not an answer.
	if !n.join.complete || !n.assoc.attempted || n.assoc.result != .associated || n.data.up ||
		net.bssid != n.join.bssid {
		return false
	}
	n.post = PostReport{ attempted: true, modify: modify }
	if !n.beacon.seen { n.wait_beacon() }
	if n.failure.path_broken() { return false }
	interval := if n.beacon.interval != 0 { u32(n.beacon.interval) } else { u32(net.beacon_interval) }
	if modify {
		mut cmd := [mac_context_cmd_bytes]u8{}
		n.post.timed = mac_context_assoc_cmd(n.mac, net, n.assoc.aid, &n.beacon, &cmd[0])
		if !n.post_step(n.send_cmd(cmd_mac_context, &cmd[0], mac_context_cmd_bytes)) && n.failure.path_broken() { return false } // 1
	} else {
		n.post.steps_run++ // step 1 is not sent: its number is kept
	}
	mut filter := mcast_filter_cmd(n.join.bssid)
	if !n.post_step(n.send_cmd(cmd_mcast_filter, &filter[0], mcast_filter_cmd_bytes)) && n.failure.path_broken() { return false } // 2
	mut power := [mac_power_cmd_bytes]u8{}
	n.post.keep_alive_s = mac_power_cmd(u32(n.beacon.dtim_period), interval, &power[0])
	if !n.post_step(n.send_cmd(cmd_mac_power_table, &power[0], mac_power_cmd_bytes)) && n.failure.path_broken() { return false } // 3
	if n.fw_dynamic_quota {
		n.post.quota_skipped = true
	} else {
		mut quota := [time_quota_v2_bytes]u8{}
		n.post.quota_bytes = time_quota_cmd(n.fw_quota_v2, &quota[0])
		if !n.post_step(n.send_cmd(cmd_time_quota, &quota[0], n.post.quota_bytes)) && n.failure.path_broken() { return false } // 4
	}
	if !n.data_start() { return false }
	n.post.up = true
	return true
}

pub fn post_step_name(step u32) &char {
	return match step {
		1 { c'MAC context update' }
		2 { c'multicast filter' }
		3 { c'MAC power table' }
		4 { c'time quota' }
		else { c'unknown step' }
	}
}
