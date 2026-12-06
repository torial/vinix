// SPDX-License-Identifier: ISC
// The PHY database. The INIT image measures the radio and reports the result as
// a series of notifications; the REGULAR image has to be given the same
// sections back before it will transmit or receive properly. Follows OpenBSD's
// iwm_phy_db_set_section / iwm_send_phy_db_data. Notification contents are
// radio input from firmware we do not control, so every length is checked
// against the notification and against the storage before anything is copied.
module iwm

fn (mut n Nic) phy_db_entry(kind u16, group u16) ?&PhyEntry {
	match kind {
		phy_db_cfg { return unsafe { &n.phy_db.cfg } }
		phy_db_calib_nch { return unsafe { &n.phy_db.nch } }
		phy_db_calib_papd {
			if group >= phy_db_papd_groups { return none }
			return unsafe { &n.phy_db.papd[group] }
		}
		phy_db_calib_txp {
			if group >= phy_db_txp_groups { return none }
			return unsafe { &n.phy_db.txp[group] }
		}
		else { return none }
	}
}

fn (mut d PhyDb) note_bad(kind u16, size u16, plen u32) {
	d.last_bad_kind = kind
	d.last_bad_size = size
	d.last_bad_plen = plen
}

// Keep one notification's section. The payload is {type u16, length u16,
// data[length]}; for the two per-channel-group kinds the group number is the
// first u16 of the data. A section that cannot be kept is counted by reason,
// never silently dropped.
fn (mut n Nic) phy_db_store(payload &u8, plen u32) {
	if plen < 4 {
		n.phy_db.rejected_length++
		return
	}
	kind := load_half(payload, 0)
	size := load_half(payload, 2)
	if u32(size) > n.phy_db.largest_seen { n.phy_db.largest_seen = u32(size) }
	if u32(size) + 4 > plen || size > phy_db_entry_bytes {
		n.phy_db.rejected_length++
		n.phy_db.note_bad(kind, size, plen)
		return
	}
	mut group := u16(0)
	if kind == phy_db_calib_papd || kind == phy_db_calib_txp {
		if size < 2 {
			n.phy_db.rejected_length++
			n.phy_db.note_bad(kind, size, plen)
			return
		}
		group = load_half(payload, 4)
	}
	if kind == 0 || kind >= phy_db_max_type || kind == 3 {
		n.phy_db.rejected_type++
		n.phy_db.note_bad(kind, size, plen)
		return
	}
	mut entry := n.phy_db_entry(kind, group) or {
		n.phy_db.rejected_group++
		n.phy_db.note_bad(kind, size, plen)
		return
	}
	entry.size = size
	unsafe { C.memcpy(&entry.data[0], payload + 4, size) }
}

// How many sections of each kind the INIT image gave us.
pub fn (n &Nic) phy_db_counts() (u32, u32, u32, u32) {
	mut papd := u32(0)
	mut txp := u32(0)
	for g in 0 .. phy_db_papd_groups {
		if n.phy_db.papd[g].size != 0 { papd++ }
	}
	for g in 0 .. phy_db_txp_groups {
		if n.phy_db.txp[g].size != 0 { txp++ }
	}
	return if n.phy_db.cfg.size != 0 { u32(1) } else { u32(0) }, if n.phy_db.nch.size != 0 {
		u32(1)
	} else {
		u32(0)
	}, papd, txp
}

fn (mut n Nic) send_phy_db_entry(kind u16, entry &PhyEntry) bool {
	mut body := [phy_db_entry_bytes + 4]u8{}
	store_half(&body[0], 0, kind)
	store_half(&body[0], 2, entry.size)
	unsafe { C.memcpy(&body[4], &entry.data[0], entry.size) }
	return n.send_cmd_ex(cmd_phy_db, 0, &body[0], u32(entry.size) + 4, true)
}

// Give the REGULAR image its database, in the reference's order: the
// configuration, the calibration that is not per channel, every PAPD group, then
// every transmit-power group. Empty groups are skipped, as the reference does.
// The configuration and the non-channel calibration are the reference's
// unconditional sends, but the reference always has them; this driver may not
// (INIT gave none), and replaying a zero-length calibration is what hardware run 4
// answered with a firmware error. So a missing one is not sent, and is counted in
// skipped_empty so the log says the database was short.
fn (mut n Nic) send_phy_db() bool {
	if n.phy_db.cfg.size == 0 {
		n.phy_db.skipped_empty++
	} else if !n.send_phy_db_entry(phy_db_cfg, &n.phy_db.cfg) {
		return false
	}
	if n.phy_db.nch.size == 0 {
		n.phy_db.skipped_empty++
	} else if !n.send_phy_db_entry(phy_db_calib_nch, &n.phy_db.nch) {
		return false
	}
	for g in 0 .. phy_db_papd_groups {
		if n.phy_db.papd[g].size == 0 { continue }
		if !n.send_phy_db_entry(phy_db_calib_papd, &n.phy_db.papd[g]) { return false }
		n.delay(1000)
	}
	for g in 0 .. phy_db_txp_groups {
		if n.phy_db.txp[g].size == 0 { continue }
		if !n.send_phy_db_entry(phy_db_calib_txp, &n.phy_db.txp[g]) { return false }
		n.delay(1000)
	}
	return true
}
