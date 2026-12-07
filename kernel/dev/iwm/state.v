// SPDX-License-Identifier: ISC
// Data the driver keeps between the INIT and REGULAR images, and what a scan
// produces. Everything is a fixed-size value inside the Nic: the kernel never
// frees heap memory, and a boot that runs more than once must not grow it.
module iwm

// One PHY database section as the INIT image sent it. The REGULAR image has to
// be given the same sections back, so they outlive the INIT boot.
pub struct PhyEntry {
pub mut:
	size u16
	data [phy_db_entry_bytes]u8
}

pub struct PhyDb {
pub mut:
	cfg  PhyEntry
	nch  PhyEntry
	papd [phy_db_papd_groups]PhyEntry
	txp  [phy_db_txp_groups]PhyEntry
	// Notifications that could not be stored, so a short database is not
	// mistaken for a complete one.
	rejected_type   u32 // a type the reference does not know
	rejected_group  u32 // a channel group beyond the table
	rejected_length u32 // a length longer than the notification, or than an entry holds
	// What was seen, so the log shows the sizes the firmware really sends instead
	// of a guess about them.
	largest_seen    u32 // the biggest section length claimed by any notification
	last_bad_kind   u16 // the most recent notification that could not be kept
	last_bad_size   u16 // its claimed section length
	last_bad_plen   u32 // and the bytes the notification actually held
	skipped_empty   u32 // configuration or calibration missing at replay, so not sent
}

// One access point heard during a scan. Same shape as ath10k's, which is what
// /dev/wlan0 reports to the desktop.
pub struct Network {
pub mut:
	ssid            [32]u8
	ssid_len        u8
	bssid           [6]u8
	channel         u16
	rssi            i16
	secure          bool
	capabilities    u16
	beacon_interval u16
	rsn             [96]u8
	rsn_len         u8
	heard           u32 // frames from this address, kept so repeats are visible
	// The access point's supported rates (elements 1 and 50, bytes as sent: the
	// top bit marks a basic rate). An association request has to list them, and
	// an access point usually refuses one that does not. Sixteen is the cap.
	rates      [16]u8
	rate_count u8
}

// What a scan did, kept as counters so a log can say where frames went.
pub struct ScanState {
pub mut:
	active          bool
	iter_done       bool // iteration-complete notification seen
	offload_done    bool // scan-offload-complete notification seen
	scanned         u8   // channels the firmware says it scanned
	status          u8   // its status for the iteration
	last_channel    u8
	offload_status  u8
	requested       u32 // channels the request asked for
	started_ns      u64
	deadline_ns     u64  // the clock reading after which the scan is given up
	settle_until    u64  // completion seen: keep reading until this clock reading
	expired         bool // the deadline passed; settle_scan will abort the scan
	abort_pending   bool // waiting for offload completion with the scan inactive
	hw_error        bool // the card flagged an error during the scan; settle_scan fails it
	elapsed_ms      u32
	aborted         bool // the deadline passed and the scan was stopped
	answer_status   u32 // the answer to the scan request itself
	phy_seen        u32 // RX PHY notifications
	phy_malformed   u32
	mpdu_seen       u32 // RX MPDU notifications
	mpdu_no_phy     u32 // an MPDU with no PHY notification before it
	dropped_short   u32 // too short to be a management frame, or longer than its buffer
	dropped_status  u32 // the card flagged the frame (CRC or overrun)
	dropped_type    u32 // not a beacon or probe response
	dropped_bad     u32 // an element that overruns the frame, or an impossible SSID/address/channel
	accepted        u32 // beacons and probe responses that updated the table
	table_full      u32 // accepted frames for a new address with no room left
	// Per channel (slot 1..14; slot 0 holds any other number): frames the card
	// reported receiving on it (its PHY info), and beacons and probe responses that
	// named it themselves. `ds_differs` counts those whose own channel is not the
	// one they were received on. Together they say whether other channels hear
	// nothing, or hear things the table then files under channel 1.
	chan_heard      [chan_slots]u32
	chan_beacons    [chan_slots]u32
	ds_differs      u32
	count           int
	networks        [scan_networks_max]Network
	// The last PHY info, which describes the MPDU that follows it.
	have_phy    bool
	phy_channel u16
	phy_flags   u16
	phy_energy  u32
}

// What the REGULAR-image configuration did, step by step.
pub struct ConfigReport {
pub mut:
	steps_run     u32
	failed_mask   u32 // bit per step that was refused or went unanswered
	first_failed  u32 // 1-based number of the first failed step, 0 for none
	first_failure Failure
	add_sta_status u32
}

// What joining a network did, step by step: the five commands that give the firmware
// somewhere to put an association (PHY context channel, MAC context, binding, station,
// protecting time event). A refusal here is a reason to report, not a card fault.
pub struct JoinReport {
pub mut:
	steps_run     u32
	failed_mask   u32 // bit per step that was refused or went unanswered
	first_failed  u32 // 1-based number of the first failed step, 0 for none
	first_failure Failure
	// Why the request was turned away before any command was sent (none: it was not).
	refused Failure
	// The raw answers, kept as the firmware sent them: which polarity the time event's
	// status really has is something only a run can say.
	binding_status u32
	add_sta_status u32
	te_len         u32 // bytes in the time event's answer (0: no answer was read)
	te_status      u32
	te_id          u32
	te_unique      u32
	te_color       u32
	complete       bool // steps 1 to 5 all succeeded: the firmware has a station for the access point
	bssid          [6]u8 // the access point the contexts were made for; association must name the same one
	tx_ridx        u32  // the rate index every frame is sent at (the access point's lowest basic rate)
	// Time event notifications the firmware sent on its own: how many, and the latest action and
	// status words, raw (the reference does not say which values mean "started" and "ended").
	te_note_count  u32
	te_note_action u32
	te_note_status u32
}
