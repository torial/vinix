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
	work := os.join_path(os.temp_dir(), 'vinix-iwm-${os.getpid()}')
	os.mkdir_all(work) or { panic(err) }
	defer { os.rmdir_all(work) or {} }
	for name in ['firmware.v', 'regs.v', 'nic.v', 'boot.v'] {
		os.cp(root + '/kernel/dev/iwm/' + name, work + '/' + name) or { panic(err) }
	}
	for name in ['fixture.v', 'firmware_test.v', 'fake_card.v', 'boot_test.v'] {
		os.cp(root + '/tests/iwm/' + name, work + '/' + name) or { panic(err) }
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
