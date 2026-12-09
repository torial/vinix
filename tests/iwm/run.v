// SPDX-License-Identifier: ISC
// v run tests/iwm/run.v
// Set VINIX_IWM_UCODE to a copy of iwlwifi-7260-17.ucode to also run the
// parser against the real Intel image. Without it that test prints SKIPPED.
module main

import os

fn main() {
	// A passing V test prints nothing, so a skipped control would look green.
	// Say so here, where it always shows.
	ucode := os.getenv('VINIX_IWM_UCODE')
	if ucode == '' {
		eprintln('NOTE: VINIX_IWM_UCODE is not set. The parser was NOT run against a real Intel image; only synthetic images were tested.')
	} else if !os.exists(ucode) {
		eprintln('ERROR: VINIX_IWM_UCODE=${ucode} does not exist; refusing to report a result.')
		exit(2)
	} else {
		eprintln('Real-image control enabled: ${ucode}')
	}
	root := os.real_path(os.join_path(os.dir(@FILE), '..', '..'))
	check_glue_seams(root)
	work := os.join_path(os.temp_dir(), 'vinix-iwm-${os.getpid()}')
	os.mkdir_all(work) or { panic(err) }
	defer { os.rmdir_all(work) or {} }
	// Every driver file except the platform glue (which imports the kernel), and
	// every test file except this runner. Listing names by hand lets a new file
	// be forgotten; copying by pattern cannot.
	mut copied := 0
	for name in os.ls(root + '/kernel/dev/iwm') or { panic(err) } {
		if !name.ends_with('.v') || name.starts_with('platform_') { continue }
		os.cp(root + '/kernel/dev/iwm/' + name, work + '/' + name) or { panic(err) }
		copied++
	}
	for name in os.ls(root + '/tests/iwm') or { panic(err) } {
		if !name.ends_with('.v') || name == 'run.v' { continue }
		os.cp(root + '/tests/iwm/' + name, work + '/' + name) or { panic(err) }
		copied++
	}
	if copied < 8 {
		eprintln('ERROR: only ${copied} source files found; refusing to report a result.')
		exit(2)
	}
	os.write_file(work + '/v.mod', "Module { name: 'iwm_fixture' }") or { panic(err) }
	mut p := os.new_process(os.getenv_opt('V') or { @VEXE })
	p.set_args(['-nocache', '-gc', 'none', '-manualfree', '-cc', 'clang', 'test', work])
	p.run()
	p.wait()
	code := p.code
	p.close()
	exit(code)
}

// The platform glue imports the kernel, so no test here can compile it. What it must agree with
// the rest of the kernel on is checked as text, and the check refuses to report rather than
// pass when it cannot find what it is looking at.
//
// Seam: devcore.pci_power_down_blocker() refuses every system sleep while a bound PCI device's
// driver lacks a suspend or a resume callback (kernel/devcore/pci_state.v). The control is the
// `shutdown:` entry of the same registration: if the block cannot be found with it, the check
// is looking at the wrong text and says so instead of passing.
fn check_glue_seams(root string) {
	path := root + '/kernel/dev/iwm/platform_amd64.v'
	text := os.read_file(path) or {
		eprintln('ERROR: cannot read ${path}; refusing to report a result.')
		exit(2)
	}
	start := text.index('devcore.register_driver(devcore.Driver{') or {
		eprintln('ERROR: no devcore.register_driver call in ${path}; refusing to report a result.')
		exit(2)
	}
	rest := text[start..]
	stop := rest.index('}) or {}') or {
		eprintln('ERROR: the driver registration in ${path} has no end; refusing to report a result.')
		exit(2)
	}
	block := rest[..stop]
	if !block.contains('\n\t\tshutdown:') {
		eprintln('ERROR: the control (shutdown:) is not in the registration block; the seam check is not looking at it. Refusing to report a result.')
		exit(2)
	}
	for field in ['suspend', 'resume'] {
		if !block.contains('\n\t\t${field}:') {
			eprintln('FAIL: the iwm driver registers no ${field} callback: every system sleep would be refused while the card is bound (devcore.pci_power_down_blocker).')
			exit(1)
		}
	}
	check_lease_seam(text, path)
}

// Seam: the address watcher (lease.v) must be started whenever the glue hands the interface to the
// stack and cleared whenever it takes it back, or `report` would say "none yet" about an interface
// the stack does not hold (or never ask about one it does). Each `card_net_attached = true` needs
// `card_lease.start(` within the next 4 lines, each `= false` needs `card_lease.clear()` within
// the next 4. The control is that both assignments exist at all: if neither is found the check is
// looking at the wrong text, and says so.
fn check_lease_seam(text string, path string) {
	lines := text.split('\n')
	mut sets := 0
	mut clears := 0
	for i, line in lines {
		want := if line.trim_space() == 'card_net_attached = true' {
			sets++
			'card_lease.start('
		} else if line.trim_space() == 'card_net_attached = false' {
			clears++
			'card_lease.clear()'
		} else {
			continue
		}
		mut found := false
		// the watcher may be started just before the flag is raised (a report must never see the
		// flag without a start time), or cleared just after it is dropped
		lo := if i >= 4 { i - 4 } else { 0 }
		for j in lo .. i + 5 {
			if j < lines.len && lines[j].contains(want) { found = true }
		}
		if !found {
			eprintln('FAIL: ${path}:${i + 1}: `${line.trim_space()}` is not followed by `${want}` within 4 lines: the address watcher would disagree with the stack.')
			exit(1)
		}
	}
	if sets == 0 || clears == 0 {
		eprintln('ERROR: found ${sets} places that hand the interface to the stack and ${clears} that take it back in ${path}; the lease seam check is not looking at them. Refusing to report a result.')
		exit(2)
	}
}
