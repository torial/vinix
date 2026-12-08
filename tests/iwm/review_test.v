// SPDX-License-Identifier: ISC
// Defects found in review of the first pull request (c0aed05d4): a card blocked by the hardware
// radio switch reported as "booting" for ever, and the scan-abort paths the reviewer's own fix
// (89c244509, "settle expired scans before starting another") put in place: these tests pin the
// behaviours that fix is for from the outside, so a later change cannot lose them quietly.
module iwm

// Each _test.v file is compiled on its own, so the readers in wlan_test.v are not visible here.
fn word_at(b []u8, o int) u32 {
	return u32(b[o]) | u32(b[o + 1]) << 8 | u32(b[o + 2]) << 16 | u32(b[o + 3]) << 24
}

fn status_bytes(rig &Rig, v WlanView) []u8 {
	mut b := []u8{len: 256, init: 0xaa}
	rig.nic.pack_wlan_status(v, b.data)
	return b
}

// A scan whose end never arrives, flagged out of time by the poll, not yet settled.
fn expired_scan_rig() &Rig {
	mut rig := configured_rig()
	rig.card.no_scan_done = true
	rig.card.air << air_beacon(bss(1), 'old', 1, 50, false)
	assert rig.nic.start_scan()
	rig.card.time += u64(scan_deadline_ms + 1000) * 1000000
	assert !rig.nic.poll_scan()
	assert rig.nic.scan.expired
	return rig
}

// ---- the aborted scan's end report ----------------------------------------------------

// The next ioctl may start a scan the instant the last one was settled; the old scan's end
// report must not end it. Taken as the new scan's own, it ends that scan after 100 ms and every
// frame heard after that is discarded as idle traffic.
fn test_the_next_scan_runs_to_its_own_end_after_an_aborted_one() {
	mut rig := expired_scan_rig()
	assert !rig.nic.settle_scan()
	assert rig.nic.failure == .scan_timeout
	assert rig.card.scan_aborts == 1
	rig.card.no_scan_done = false
	rig.card.air = [air_beacon(bss(2), 'new', 11, 45, false)]
	assert rig.nic.run_scan()
	assert rig.nic.failure == .none && rig.nic.stage == .scanned
	assert rig.nic.scan.count == 1 && rig.nic.ssid_at(0) == 'new'
	clean(rig)
}

fn test_a_lost_end_report_after_an_abort_needs_a_restart_and_the_wait_is_bounded() {
	mut rig := expired_scan_rig()
	rig.card.no_abort_done = true
	before := rig.card.time
	assert !rig.nic.settle_scan()
	waited := rig.card.time - before
	assert rig.nic.failure == .scan_abort_timeout
	assert rig.nic.failure.path_broken()
	// About a second of the clock (one second, written out), not for ever and not nothing.
	// A literal, not the driver's constant: the test must disagree with a constant that is wrong.
	assert waited >= 1000000000 && waited < 1200000000, '${waited} ns'
	// A card in this state refuses new scans and the status says fault.
	assert !rig.nic.start_scan()
	assert rig.nic.failure == .scan_abort_timeout
	st := status_bytes(rig, WlanView{ radio: true })
	assert word_at(st, 0) == 6 && int(i32(word_at(st, 4))) == -5
}

// A scan whose end was read after it was flagged is not owed another one: no abort is sent and
// nothing is waited for (waiting would call a healthy card broken).
fn test_a_scan_that_ended_after_it_was_flagged_is_not_aborted_or_waited_for() {
	mut rig := expired_scan_rig()
	rig.card.no_abort_done = true // no second report would ever come
	rig.nic.scan.offload_done = true
	before := rig.card.time
	assert !rig.nic.settle_scan()
	assert rig.nic.failure == .scan_timeout, '${rig.nic.failure}'
	assert rig.card.scan_aborts == 0
	assert rig.card.time - before < 1000000000
}

// ---- the abort command failing --------------------------------------------------------

// The attacker: the abort itself gets no answer. That is a broken command path; the old code
// overwrote it with a recoverable scan timeout, so the status said "ready" and the next scan ran.
fn test_a_failed_abort_is_not_turned_into_a_scan_timeout() {
	mut rig := expired_scan_rig()
	rig.card.no_abort_answer = true
	assert !rig.nic.settle_scan()
	assert rig.nic.failure == .command_timeout
	assert rig.nic.failure.path_broken()
	assert !rig.nic.start_scan() // the broken-command-path guard holds
	st := status_bytes(rig, WlanView{ radio: true })
	assert word_at(st, 0) == 6
}

// ---- the hardware radio switch --------------------------------------------------------

fn blocked_rig() &Rig {
	mut rig := new_rig()
	rig.card.radio_blocked = true
	fw := cmd_firmware(false)
	assert rig.nic.boot(&fw, .init)
	assert rig.nic.run_init_commands()
	assert !rig.nic.radio_enabled
	return rig
}

// Before: this card read as "booting" (2) for ever, with the radio flag on, and Settings disables
// its controls in that state.
fn test_a_card_the_hardware_switch_blocks_reads_as_ready_with_the_radio_off() {
	rig := blocked_rig()
	assert rig.nic.radio_blocked
	st := status_bytes(rig, WlanView{ radio: true })
	assert word_at(st, 0) == 3, 'state ${word_at(st, 0)}: Settings can only control a card that is ready'
	assert word_at(st, 160) == 0
	assert int(i32(word_at(st, 4))) == 0 // not an error: nothing failed
	assert st.len == 256
	clean(rig)
}

fn test_releasing_the_switch_and_starting_again_clears_the_blocked_state() {
	mut rig := blocked_rig()
	rig.card.radio_blocked = false
	fw := cmd_firmware(false)
	rig.nic.stop_device()
	assert rig.nic.boot(&fw, .init)
	assert !rig.nic.radio_blocked, 'a restart must start from a clean state'
	assert rig.nic.run_init_commands()
	assert rig.nic.radio_enabled && !rig.nic.radio_blocked
	st := status_bytes(rig, WlanView{ radio: true })
	assert word_at(st, 0) == 2 // booting: the REGULAR image is still to come
	assert word_at(st, 160) == 1
	clean(rig)
}
