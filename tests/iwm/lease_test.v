// SPDX-License-Identifier: ISC
// The address watcher (lease.v). Times are literals in nanoseconds, not the driver's constants, so
// a changed constant cannot change what the test expects: asking twice a second, and one warning
// after 20 s without an address.
module iwm

fn test_a_watch_that_was_never_started_asks_nothing_and_credits_nothing() {
	mut w := LeaseWatch{}
	assert w.state == .not_asked
	assert !w.due(u64(100_000_000_000))
	// an answer that arrives for an interface the stack was never given is not a lease
	assert w.observe(true, u64(100_000_000_000)) == .nothing
	assert w.state == .not_asked
	assert w.lease_after_ms() == 0
}

fn test_the_stack_is_asked_twice_a_second_not_on_every_poll() {
	mut w := LeaseWatch{}
	w.start(u64(1_000_000_000))
	assert w.state == .waiting
	assert !w.due(u64(1_000_000_000))
	assert !w.due(u64(1_499_999_999))
	assert w.due(u64(1_500_000_000))
	assert w.observe(false, u64(1_500_000_000)) == .nothing
	assert !w.due(u64(1_500_000_001)) // asked just now: not again until half a second later
	assert !w.due(u64(1_999_999_999))
	assert w.due(u64(2_000_000_000))
}

fn test_one_warning_after_twenty_seconds_and_never_a_second() {
	mut w := LeaseWatch{}
	w.start(u64(5_000_000_000))
	assert w.observe(false, u64(24_999_999_999)) == .nothing // one nanosecond short of 20 s
	assert w.observe(false, u64(25_000_000_000)) == .still_none
	assert w.observe(false, u64(25_500_000_000)) == .nothing
	assert w.observe(false, u64(60_000_000_000)) == .nothing
	assert w.state == .waiting // still asking: a warning is not a verdict
}

fn test_a_lease_is_reported_once_with_its_delay_also_after_the_warning() {
	mut w := LeaseWatch{}
	w.start(u64(5_000_000_000))
	assert w.observe(false, u64(26_000_000_000)) == .still_none
	assert w.observe(true, u64(31_250_000_000)) == .obtained
	assert w.state == .leased
	assert w.lease_after_ms() == 26250
	assert !w.due(u64(99_000_000_000)) // a lease is not asked for again
	assert w.observe(true, u64(99_000_000_000)) == .nothing
	assert w.observe(false, u64(99_500_000_000)) == .nothing // nor does a later "none" undo it here
}

fn test_a_fast_lease_has_no_warning() {
	mut w := LeaseWatch{}
	w.start(u64(2_000_000_000))
	assert w.observe(true, u64(2_500_000_000)) == .obtained
	assert w.lease_after_ms() == 500
	assert w.observe(false, u64(40_000_000_000)) == .nothing // nothing left to warn about
}

fn test_taking_the_interface_back_forgets_everything_and_a_new_start_begins_again() {
	mut w := LeaseWatch{}
	w.start(u64(1_000_000_000))
	assert w.observe(false, u64(22_000_000_000)) == .still_none
	assert w.observe(true, u64(23_000_000_000)) == .obtained
	w.clear()
	assert w.state == .not_asked
	assert w.lease_after_ms() == 0
	assert !w.due(u64(500_000_000_000))
	assert w.observe(true, u64(500_000_000_000)) == .nothing
	// a second join: the warning is armed again and the old lease is not carried over
	w.start(u64(600_000_000_000))
	assert w.state == .waiting
	assert w.lease_after_ms() == 0
	assert w.observe(false, u64(619_999_999_999)) == .nothing
	assert w.observe(false, u64(620_000_000_000)) == .still_none
}

fn test_starting_again_without_taking_back_first_arms_the_warning_again() {
	mut w := LeaseWatch{}
	w.start(u64(1_000_000_000))
	assert w.observe(false, u64(21_000_000_000)) == .still_none
	w.start(u64(30_000_000_000)) // no clear() in between
	assert w.observe(false, u64(49_999_999_999)) == .nothing
	assert w.observe(false, u64(50_000_000_000)) == .still_none
}

fn test_a_reading_older_than_the_start_neither_warns_nor_wraps() {
	mut w := LeaseWatch{}
	w.start(u64(30_000_000_000))
	// a clock reading taken just before a restart (another CPU started the watch in between)
	assert w.observe(false, u64(29_000_000_000)) == .nothing
	assert w.waited_ms(u64(29_000_000_000)) == 0
	assert w.waited_ms(u64(30_000_000_000)) == 0
	assert w.waited_ms(u64(32_500_000_000)) == 2500
	mut idle := LeaseWatch{}
	assert idle.waited_ms(u64(90_000_000_000)) == 0 // never started: not "90 s of waiting"
}
