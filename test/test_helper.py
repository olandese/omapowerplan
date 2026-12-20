import ast
import fcntl
import json
import os
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
DEFAULT_RULES = {
    "lowBattery": {"level": 20, "action": "nothing"},
    "criticalBattery": {"level": 5, "action": "nothing"},
    "highBattery": {"level": 80, "action": "nothing"},
}
HELPER = ROOT / "omapowerplan.py"

SLEEP_CONF_MAIN = """# /etc/systemd/sleep.conf
#  This file is part of systemd.

[Sleep]
#HibernateDelaySec=
#HibernateOnACPower=yes
"""


def drop_in(name, body):
    return f"\n# /etc/systemd/sleep.conf.d/{name}\n[Sleep]\n{body}"


class OmapowerplanHelperTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        base = Path(self.temporary.name)
        self.shell = base / "shell.json"
        self.config = base / "omapowerplan.json"
        self.hypr_bindings = base / "bindings.lua"
        self.systemd_sleep_config = base / "90-omapowerplan.conf"
        self.power_state = base / "power-state"
        self.power_resume = base / "power-resume"
        self.proc_swaps = base / "proc-swaps"
        self.proc_meminfo = base / "proc-meminfo"
        self.lockdown = base / "lockdown"
        self.efi = base / "efi"
        self.image_size = base / "image-size"
        self.sleep_disabled = base / "omarchy-sleep-disabled.conf"
        self.omarchy_bin = base / "omarchy-bin"
        self.omarchy_bin.mkdir()
        self.image_size.write_text("3355443200\n", encoding="utf-8")
        self.sleep_config_text = base / "sleep-config.txt"
        self.sleep_config_text.write_text(SLEEP_CONF_MAIN, encoding="utf-8")
        self.power_state.write_text("freeze mem disk\n", encoding="utf-8")
        self.power_resume.write_text("0:0\n", encoding="utf-8")
        self.proc_swaps.write_text("Filename Type Size Used Priority\n", encoding="utf-8")
        self.proc_meminfo.write_text("MemTotal: 8388608 kB\n", encoding="utf-8")
        self.lockdown.write_text("[none] integrity confidentiality\n", encoding="utf-8")
        self.efi.mkdir()
        self.hypr_bindings.write_text("-- user bindings\n", encoding="utf-8")
        self.shell.write_text(
            json.dumps({"version": 1, "idle": {"screensaver": 150, "lock": 300}, "unrelated": True}),
            encoding="utf-8",
        )
        # The keyboard light: no LED unless a test adds one, and a brightnessctl
        # that only notes what it was asked, so no test reaches the real keyboard.
        self.leds = base / "leds"
        self.runtime = base / "run"
        self.runtime.mkdir()
        self.brightnessctl_log = base / "brightnessctl.log"
        fake_brightnessctl = base / "brightnessctl"
        fake_brightnessctl.write_text(f'#!/bin/sh\necho "$*" >> "{self.brightnessctl_log}"\n', encoding="utf-8")
        fake_brightnessctl.chmod(0o755)
        self.environment = {
            **os.environ,
            "OMARCHY_SHELL_CONFIG_PATH": str(self.shell),
            "OMAPOWERPLAN_CONFIG_PATH": str(self.config),
            "OMAPOWERPLAN_HYPR_BINDINGS_PATH": str(self.hypr_bindings),
            "OMAPOWERPLAN_SYSTEMD_SLEEP_CONFIG_PATH": str(self.systemd_sleep_config),
            "OMAPOWERPLAN_POWER_STATE_PATH": str(self.power_state),
            "OMAPOWERPLAN_POWER_RESUME_PATH": str(self.power_resume),
            "OMAPOWERPLAN_PROC_SWAPS_PATH": str(self.proc_swaps),
            "OMAPOWERPLAN_PROC_MEMINFO_PATH": str(self.proc_meminfo),
            "OMAPOWERPLAN_LOCKDOWN_PATH": str(self.lockdown),
            "OMAPOWERPLAN_EFI_PATH": str(self.efi),
            "OMAPOWERPLAN_POWER_IMAGE_SIZE_PATH": str(self.image_size),
            "OMAPOWERPLAN_SLEEP_DISABLED_PATH": str(self.sleep_disabled),
            "OMAPOWERPLAN_OMARCHY_COMMAND_PATH": str(self.omarchy_bin),
            "OMAPOWERPLAN_SLEEP_CONFIG_TEXT_PATH": str(self.sleep_config_text),
            "OMAPOWERPLAN_SKIP_HYPR_RELOAD": "1",
            "OMAPOWERPLAN_ON_BATTERY": "0",
            "OMAPOWERPLAN_LEGACY_CONFIG_PATH": str(base / "sandman.json"),
            "OMARCHY_POWERPROFILES_STATE_DIR": str(base / "powerprofiles"),
            "OMAPOWERPLAN_LEDS_PATH": str(self.leds),
            "OMAPOWERPLAN_BRIGHTNESSCTL": str(fake_brightnessctl),
            "XDG_RUNTIME_DIR": str(self.runtime),
        }

    def tearDown(self):
        self.temporary.cleanup()

    def run_helper(self, *arguments):
        completed = subprocess.run(
            ["python3", str(HELPER), *arguments],
            env=self.environment,
            check=True,
            text=True,
            capture_output=True,
        )
        return json.loads(completed.stdout)

    def run_helper_expecting_failure(self, *arguments):
        completed = subprocess.run(
            ["python3", str(HELPER), *arguments],
            env=self.environment,
            check=False,
            text=True,
            capture_output=True,
        )
        self.assertNotEqual(completed.returncode, 0, completed.stdout)
        return completed

    def test_init_inherits_omarchy_idle_settings_and_disables_sleep(self):
        expected = {"screensaver": 150, "display": 0, "lock": 300, "sleep": 0, "hibernate": 0, "lid": "system", "keyboard": "unchanged", "ac": {}, "battery": {}, **DEFAULT_RULES}
        self.assertEqual(self.run_helper("init"), expected)
        self.assertEqual(json.loads(self.config.read_text()), expected)

    def test_init_migrates_existing_config_to_include_new_fields(self):
        self.config.write_text(
            json.dumps({"screensaver": 150, "sleep": 3600, "lockDelay": 150}),
            encoding="utf-8",
        )

        expected = {"screensaver": 150, "display": 0, "lock": 300, "sleep": 3600, "hibernate": 0, "lid": "system", "keyboard": "unchanged", "ac": {}, "battery": {}, **DEFAULT_RULES}
        self.assertEqual(self.run_helper("init"), expected)
        self.assertEqual(json.loads(self.config.read_text()), expected)

    def test_screensaver_preserves_lock_and_unrelated_config(self):
        self.run_helper("init")
        self.assertEqual(
            self.run_helper("set-screensaver", "600"),
            {"screensaver": 600, "display": 0, "lock": 300, "sleep": 0, "hibernate": 0, "lid": "system", "keyboard": "unchanged", "ac": {}, "battery": {}, **DEFAULT_RULES},
        )
        shell = json.loads(self.shell.read_text())
        self.assertEqual(shell["idle"], {"screensaver": 600, "lock": 300})
        self.assertTrue(shell["unrelated"])

    def test_symlinked_configs_keep_links_and_update_targets(self):
        base = self.config.parent
        shell_target = base / "dotfiles" / "shell.json"
        config_target = base / "dotfiles" / "omapowerplan.json"
        shell_target.parent.mkdir()
        self.shell.rename(shell_target)
        self.shell.symlink_to(shell_target)
        self.config.symlink_to(config_target)

        self.run_helper("init")
        self.run_helper("set-lock", "900")

        self.assertTrue(self.shell.is_symlink())
        self.assertTrue(self.config.is_symlink())
        self.assertEqual(json.loads(shell_target.read_text())["idle"]["lock"], 900)
        self.assertEqual(json.loads(config_target.read_text())["lock"], 900)

    def test_symlinked_hypr_bindings_keep_link_and_update_target(self):
        target = self.hypr_bindings.parent / "dotfiles" / "bindings.lua"
        target.parent.mkdir()
        self.hypr_bindings.rename(target)
        self.hypr_bindings.symlink_to(target)

        self.run_helper("set-lid", "display")

        self.assertTrue(self.hypr_bindings.is_symlink())
        self.assertIn("BEGIN Omapowerplan lid action override", target.read_text())

    def test_lock_only_changes_auto_lock_timeout(self):
        self.run_helper("init")
        self.assertEqual(
            self.run_helper("set-lock", "900"),
            {"screensaver": 150, "display": 0, "lock": 900, "sleep": 0, "hibernate": 0, "lid": "system", "keyboard": "unchanged", "ac": {}, "battery": {}, **DEFAULT_RULES},
        )
        shell = json.loads(self.shell.read_text())
        self.assertEqual(shell["idle"], {"screensaver": 150, "lock": 900})

    def test_off_uses_safe_long_timeouts(self):
        self.run_helper("init")
        self.run_helper("set-lock", "0")
        self.assertEqual(
            self.run_helper("set-screensaver", "0"),
            {"screensaver": 0, "display": 0, "lock": 0, "sleep": 0, "hibernate": 0, "lid": "system", "keyboard": "unchanged", "ac": {}, "battery": {}, **DEFAULT_RULES},
        )
        shell = json.loads(self.shell.read_text())
        self.assertEqual(
            shell["idle"],
            {"screensaver": 604801, "lock": 604800},
        )

    def test_sleep_only_changes_omapowerplan_state(self):
        self.run_helper("init")
        before = self.shell.read_text()
        self.assertEqual(
            self.run_helper("set-sleep", "3600"),
            {"screensaver": 150, "display": 0, "lock": 300, "sleep": 3600, "hibernate": 0, "lid": "system", "keyboard": "unchanged", "ac": {}, "battery": {}, **DEFAULT_RULES},
        )
        self.assertEqual(self.shell.read_text(), before)

    def test_hibernate_diagnostics_explain_missing_disk_backed_swap(self):
        result = self.run_helper("diagnose-hibernate")

        self.assertTrue(result["kernelHibernate"])
        self.assertEqual(result["suitableSwapKiB"], 0)
        self.assertTrue(result["efiAvailable"])
        self.assertIn("No disk-backed swap is active", result["summary"])

    def test_hibernate_diagnostics_allow_swap_sized_to_ram(self):
        # Real case: a swap file made to match RAM, a few KiB short after the
        # swap header and a newer kernel's MemTotal.
        self.proc_meminfo.write_text("MemTotal: 98265144 kB\n", encoding="utf-8")
        self.proc_swaps.write_text(
            "Filename Type Size Used Priority\n/swap/swapfile file 98265076 0 0\n",
            encoding="utf-8",
        )

        result = self.run_helper("diagnose-hibernate")

        self.assertNotIn("smaller than RAM", result["summary"])

    def test_hibernate_diagnostics_flag_swap_well_below_ram(self):
        self.proc_swaps.write_text(
            "Filename Type Size Used Priority\n/dev/sda2 partition 4194304 0 -2\n",
            encoding="utf-8",
        )

        result = self.run_helper("diagnose-hibernate")

        self.assertIn("smaller than RAM", result["summary"])

    def test_hibernate_diagnostics_report_kernel_resume_and_lockdown_issues(self):
        self.power_state.write_text("freeze mem\n", encoding="utf-8")
        self.efi.rmdir()
        self.lockdown.write_text("none integrity [confidentiality]\n", encoding="utf-8")
        self.proc_swaps.write_text(
            "Filename Type Size Used Priority\n/dev/sda2 partition 16777216 0 -2\n",
            encoding="utf-8",
        )

        result = self.run_helper("diagnose-hibernate")

        self.assertFalse(result["kernelHibernate"])
        self.assertIn("kernel does not advertise", result["summary"])
        self.assertIn("No kernel resume device", result["summary"])
        self.assertIn("lockdown confidentiality", result["summary"])

    def fake_command(self, name, exit_code=0):
        command = self.omarchy_bin / name
        command.write_text(f"#!/bin/sh\nexit {exit_code}\n", encoding="utf-8")
        command.chmod(0o755)

    def test_hibernate_reason_not_set_up_without_disk_swap(self):
        result = self.run_helper("diagnose-hibernate")
        self.assertEqual(result["reason"], "not-set-up")
        self.assertFalse(result["setup"])

    def test_hibernate_setup_offered_when_omarchy_can_set_it_up(self):
        self.fake_command("omarchy-hibernation-available", 1)
        self.fake_command("omarchy-hibernation-setup")
        self.fake_command("omarchy-launch-floating-terminal-with-presentation")
        result = self.run_helper("diagnose-hibernate")
        self.assertEqual(result["reason"], "not-set-up")
        self.assertTrue(result["setup"])

    def test_hibernate_reason_blocked_when_set_up(self):
        self.fake_command("omarchy-hibernation-available", 0)
        self.fake_command("omarchy-hibernation-setup")
        self.fake_command("omarchy-launch-floating-terminal-with-presentation")
        result = self.run_helper("diagnose-hibernate")
        self.assertEqual(result["reason"], "blocked")
        self.assertFalse(result["setup"])

    def test_hibernate_reason_secure_boot_under_lockdown(self):
        self.power_state.write_text("freeze mem\n", encoding="utf-8")
        self.lockdown.write_text("none [integrity] confidentiality\n", encoding="utf-8")
        self.fake_command("omarchy-hibernation-setup")
        self.fake_command("omarchy-launch-floating-terminal-with-presentation")
        result = self.run_helper("diagnose-hibernate")
        self.assertEqual(result["reason"], "secure-boot")
        self.assertFalse(result["setup"])

    def test_hibernate_reason_unsupported_and_sleep_disabled(self):
        self.image_size.unlink()
        self.assertEqual(self.run_helper("diagnose-hibernate")["reason"], "unsupported")
        self.sleep_disabled.write_text("[Sleep]\nAllowSuspend=no\n", encoding="utf-8")
        self.assertEqual(self.run_helper("diagnose-hibernate")["reason"], "sleep-disabled")

    def test_low_battery_hibernate_is_stored(self):
        self.run_helper("init")
        result = self.run_helper("set-hibernate", "low-battery")
        self.assertEqual(result["hibernate"], "low-battery")
        self.assertEqual(self.run_helper("get")["hibernate"], "low-battery")
        self.assertEqual(json.loads(self.config.read_text())["hibernate"], "low-battery")

    def test_plugged_in_cannot_choose_low_battery_or_a_delay(self):
        self.run_helper("init")
        for value in ("low-battery", "3600"):
            completed = self.run_helper_expecting_failure(
                "set-hibernate", value, "--source", "ac", "--current", "ac")
            self.assertNotEqual(completed.returncode, 0)

    def test_on_battery_holds_the_hibernate_choice(self):
        self.run_helper("init")
        self.run_helper("set-hibernate", "0", "--source", "battery", "--current", "ac")
        config = self.run_helper("set-hibernate", "low-battery", "--source", "battery", "--current", "ac")
        # Stored as the system-wide choice; the battery's own Off is gone.
        self.assertEqual(config["hibernate"], "low-battery")
        self.assertEqual(config["battery"], {})
        config = self.run_helper("set-hibernate", "0", "--source", "battery", "--current", "ac")
        self.assertEqual(config["hibernate"], 0)

    def write_sleep_config(self, *drop_ins):
        self.sleep_config_text.write_text(SLEEP_CONF_MAIN + "".join(drop_ins), encoding="utf-8")

    def test_check_needs_nothing_without_a_delay(self):
        self.run_helper("init")
        for value in ("0", "low-battery"):
            self.run_helper("set-hibernate", value)
            result = self.run_helper("hibernate-check", "--battery", "yes")
            self.assertTrue(result["known"])
            self.assertIsNone(result["desired"])
            self.assertTrue(result["matches"])

    def test_check_asks_for_the_delay_and_ac_setting(self):
        self.run_helper("init")
        self.run_helper("set-hibernate", "7200")
        result = self.run_helper("hibernate-check")
        self.assertEqual(result["desired"], {"delay": 7200, "onAC": True})
        self.assertFalse(result["matches"])
        self.assertTrue(result["fixable"])

        # Plugged in: Off waits for unplugging; without a battery there is no AC to wait on.
        self.run_helper("set-hibernate", "0", "--source", "ac", "--current", "ac")
        self.assertEqual(self.run_helper("hibernate-check", "--battery", "yes")["desired"],
                         {"delay": 7200, "onAC": False})
        self.assertEqual(self.run_helper("hibernate-check", "--battery", "no")["desired"],
                         {"delay": 7200, "onAC": True})

        self.write_sleep_config(drop_in("90-omapowerplan.conf", "HibernateDelaySec=2h\nHibernateOnACPower=no\n"))
        self.assertTrue(self.run_helper("hibernate-check", "--battery", "yes")["matches"])

    def test_check_finds_sandmans_leftover(self):
        self.run_helper("init")
        self.run_helper("set-hibernate", "low-battery")
        self.write_sleep_config(drop_in("90-sandman.conf", "HibernateDelaySec=7200s\nHibernateOnACPower=yes\n"))
        result = self.run_helper("hibernate-check")
        self.assertTrue(result["legacy"])
        self.assertFalse(result["matches"])
        self.assertTrue(result["fixable"])
        self.assertEqual(result["delay"], 7200)

    def test_check_names_a_file_that_overrides_the_plan(self):
        self.run_helper("init")
        self.run_helper("set-hibernate", "7200")
        self.write_sleep_config(
            drop_in("90-omapowerplan.conf", "HibernateDelaySec=7200s\nHibernateOnACPower=yes\n"),
            drop_in("95-mine.conf", "HibernateDelaySec=1h 30min\n"),
        )
        result = self.run_helper("hibernate-check")
        self.assertEqual(result["delay"], 5400)
        self.assertFalse(result["matches"])
        self.assertFalse(result["fixable"])
        self.assertEqual(result["blockedBy"], "/etc/systemd/sleep.conf.d/95-mine.conf")

    def test_check_lets_drop_ins_win_over_the_main_file(self):
        self.run_helper("init")
        self.run_helper("set-hibernate", "3600")
        self.sleep_config_text.write_text(
            SLEEP_CONF_MAIN.replace("#HibernateDelaySec=", "HibernateDelaySec=3h")
            + drop_in("10-early.conf", "HibernateDelaySec=90min\n"),
            encoding="utf-8",
        )
        result = self.run_helper("hibernate-check")
        self.assertFalse(result["matches"])
        self.assertTrue(result["fixable"])

        # With hibernation Off, ours is removed and the main file's 3h still applies.
        self.run_helper("set-hibernate", "0")
        result = self.run_helper("hibernate-check")
        self.assertFalse(result["fixable"])
        self.assertEqual(result["blockedBy"], "/etc/systemd/sleep.conf.d/10-early.conf")

    def test_hibernate_delay_changes_omapowerplan_state(self):
        self.run_helper("init")
        before = self.shell.read_text()
        self.assertEqual(
            self.run_helper("set-hibernate", "7200"),
            {"screensaver": 150, "display": 0, "lock": 300, "sleep": 0, "hibernate": 7200, "lid": "system", "keyboard": "unchanged", "ac": {}, "battery": {}, **DEFAULT_RULES},
        )
        self.assertEqual(self.shell.read_text(), before)

    def test_configure_hibernate_writes_and_removes_systemd_dropin(self):
        completed = self.run_helper_expecting_failure("configure-hibernate", "7200")
        self.assertIn("administrator authorization is required", completed.stderr)
        self.assertFalse(self.systemd_sleep_config.exists())

    def test_display_only_changes_omapowerplan_state(self):
        self.run_helper("init")
        before = self.shell.read_text()
        self.assertEqual(
            self.run_helper("set-display", "300"),
            {"screensaver": 150, "display": 300, "lock": 300, "sleep": 0, "hibernate": 0, "lid": "system", "keyboard": "unchanged", "ac": {}, "battery": {}, **DEFAULT_RULES},
        )
        self.assertEqual(self.shell.read_text(), before)

    def test_lid_action_installs_hyprland_override(self):
        self.run_helper("init")
        before = self.shell.read_text()
        self.assertEqual(
            self.run_helper("set-lid", "display"),
            {"screensaver": 150, "display": 0, "lock": 300, "sleep": 0, "hibernate": 0, "lid": "display", "keyboard": "unchanged", "ac": {}, "battery": {}, **DEFAULT_RULES},
        )
        self.assertEqual(self.shell.read_text(), before)
        bindings = self.hypr_bindings.read_text(encoding="utf-8")
        self.assertIn("BEGIN Omapowerplan lid action override", bindings)
        self.assertIn('hl.unbind("switch:on:Lid Switch")', bindings)
        self.assertIn("omarchy-hyprland-monitor-clamshell", bindings)

    def test_system_lid_action_removes_hyprland_override(self):
        self.config.write_text(json.dumps({"lid": "display"}), encoding="utf-8")
        self.run_helper("init")
        self.assertIn(
            "BEGIN Omapowerplan lid action override",
            self.hypr_bindings.read_text(encoding="utf-8"),
        )

        self.run_helper("set-lid", "system")

        bindings = self.hypr_bindings.read_text(encoding="utf-8")
        self.assertNotIn("BEGIN Omapowerplan lid action override", bindings)
        self.assertEqual(bindings, "-- user bindings\n")

    def test_sandman_lid_block_is_replaced(self):
        self.hypr_bindings.write_text(
            "-- user bindings\n\n-- BEGIN Sandman lid action override\n"
            'hl.unbind("switch:on:Lid Switch")\n'
            "-- END Sandman lid action override\n",
            encoding="utf-8",
        )
        self.run_helper("init")
        self.run_helper("set-lid", "display")
        bindings = self.hypr_bindings.read_text(encoding="utf-8")
        self.assertNotIn("Sandman lid action override", bindings)
        self.assertEqual(bindings.count('hl.unbind("switch:on:Lid Switch")'), 1)

        self.run_helper("set-lid", "system")
        self.assertEqual(self.hypr_bindings.read_text(encoding="utf-8"), "-- user bindings\n")

    def test_invalid_lid_action_is_rejected(self):
        self.run_helper("init")
        self.run_helper_expecting_failure("set-lid", "poweroff")
        self.assertEqual(json.loads(self.config.read_text())["lid"], "system")

    def test_invalid_utf8_shell_config_reports_cleanly_and_is_left_intact(self):
        self.run_helper("init")
        damaged = b'{"version": 1, "idle": {"lock": 300}, "x": "\xff\xfe"}'
        self.shell.write_bytes(damaged)

        completed = self.run_helper_expecting_failure("set-lock", "900")

        # A controlled message, not a UnicodeDecodeError traceback.
        self.assertIn("omapowerplan:", completed.stderr)
        self.assertNotIn("Traceback", completed.stderr)
        self.assertEqual(self.shell.read_bytes(), damaged)

    def test_oversized_persisted_value_is_bounded(self):
        self.config.write_text(
            json.dumps({"screensaver": 150, "lock": 300, "sleep": 2000000000}),
            encoding="utf-8",
        )

        result = self.run_helper("init")

        # Must stay under the 32-bit limit of sleepDelaySeconds * 1000.
        self.assertEqual(result["sleep"], 7 * 24 * 60 * 60)
        self.assertLess(result["sleep"] * 1000, 2**31 - 1)
        self.assertEqual(json.loads(self.config.read_text())["sleep"], 7 * 24 * 60 * 60)

    def test_malformed_shell_config_is_left_intact(self):
        self.run_helper("init")
        damaged = '{"version": 1, "idle": {"lock": 300}, "bar": {"position": "top"},}'
        self.shell.write_text(damaged, encoding="utf-8")

        self.run_helper_expecting_failure("set-lock", "900")

        self.assertEqual(self.shell.read_text(encoding="utf-8"), damaged)

    def test_unreadable_shell_config_is_left_intact(self):
        self.run_helper("init")
        original = self.shell.read_text(encoding="utf-8")
        self.shell.chmod(0o000)
        try:
            self.run_helper_expecting_failure("set-lock", "900")
        finally:
            self.shell.chmod(0o644)

        self.assertEqual(self.shell.read_text(encoding="utf-8"), original)

    def test_negative_timeout_is_rejected_rather_than_disabling_lock(self):
        self.run_helper("init")

        self.run_helper_expecting_failure("set-lock", "-5")

        shell = json.loads(self.shell.read_text())
        self.assertEqual(shell["idle"]["lock"], 300)
        self.assertEqual(json.loads(self.config.read_text())["lock"], 300)

    def test_absurd_timeout_is_rejected(self):
        self.run_helper("init")

        self.run_helper_expecting_failure("set-sleep", "2000000000")

        self.assertEqual(json.loads(self.config.read_text())["sleep"], 0)

    def test_missing_shell_config_still_initializes(self):
        self.shell.unlink()
        self.assertEqual(
            self.run_helper("init"),
            {"screensaver": 150, "display": 0, "lock": 300, "sleep": 0, "hibernate": 0, "lid": "system", "keyboard": "unchanged", "ac": {}, "battery": {}, **DEFAULT_RULES},
        )

    def test_damaged_omapowerplan_config_is_rebuilt_from_shell(self):
        self.config.write_text("{not json", encoding="utf-8")
        self.assertEqual(
            self.run_helper("init"),
            {"screensaver": 150, "display": 0, "lock": 300, "sleep": 0, "hibernate": 0, "lid": "system", "keyboard": "unchanged", "ac": {}, "battery": {}, **DEFAULT_RULES},
        )


    # Per power source -------------------------------------------------------

    def shell_idle(self):
        return json.loads(self.shell.read_text())["idle"]

    def test_source_override_keeps_the_default_and_spares_the_other_source(self):
        self.run_helper("init")
        config = self.run_helper("set-sleep", "900", "--source", "battery", "--current", "ac")
        self.assertEqual(config["sleep"], 0)
        self.assertEqual(config["battery"], {"sleep": 900})
        self.assertEqual(config["ac"], {})

    def test_override_for_the_other_source_leaves_omarchy_idle_alone(self):
        self.run_helper("init")
        before = self.shell.read_text()
        self.run_helper("set-lock", "60", "--source", "battery", "--current", "ac")
        self.assertEqual(self.shell.read_text(), before)

    def test_override_for_the_current_source_reaches_omarchy_idle(self):
        self.run_helper("init")
        self.run_helper("set-screensaver", "60", "--source", "battery", "--current", "battery")
        self.assertEqual(self.shell_idle()["screensaver"], 60)

    def test_apply_switches_idle_values_with_the_power_source(self):
        self.run_helper("init")
        self.run_helper("set-lock", "600", "--source", "battery", "--current", "ac")
        self.run_helper("apply", "--current", "battery")
        self.assertEqual(self.shell_idle()["lock"], 600)
        self.run_helper("apply", "--current", "ac")
        self.assertEqual(self.shell_idle()["lock"], 300)

    def test_apply_without_a_change_does_not_rewrite_shell_config(self):
        self.run_helper("init")
        self.run_helper("apply", "--current", "ac")
        stamp = self.shell.stat().st_mtime_ns
        self.run_helper("apply", "--current", "battery")
        self.assertEqual(self.shell.stat().st_mtime_ns, stamp)

    def test_apply_asks_upower_when_no_source_is_given(self):
        self.run_helper("init")
        self.run_helper("set-lock", "600", "--source", "battery", "--current", "ac")
        self.environment["OMAPOWERPLAN_ON_BATTERY"] = "1"
        self.run_helper("apply")
        self.assertEqual(self.shell_idle()["lock"], 600)

    def test_a_value_both_sources_share_is_stored_once(self):
        self.run_helper("init")
        self.run_helper("set-sleep", "900", "--source", "battery", "--current", "ac")
        config = self.run_helper("set-sleep", "900", "--source", "ac", "--current", "ac")
        self.assertEqual(config["sleep"], 900)
        self.assertEqual((config["ac"], config["battery"]), ({}, {}))
        # Setting one source back to what it was splits them again.
        config = self.run_helper("set-sleep", "0", "--source", "ac", "--current", "ac")
        self.assertEqual(config["sleep"], 900)
        self.assertEqual(config["ac"], {"sleep": 0})

    def test_setting_a_source_to_the_default_drops_its_override(self):
        self.run_helper("init")
        self.run_helper("set-lid", "sleep", "--source", "battery", "--current", "ac")
        config = self.run_helper("set-lid", "system", "--source", "battery", "--current", "ac")
        self.assertEqual(config["battery"], {})

    # Keyboard light ---------------------------------------------------------

    def keyboard(self, name="tpacpi::kbd_backlight", top=2):
        led = self.leds / name
        led.mkdir(parents=True)
        (led / "max_brightness").write_text(f"{top}\n", encoding="utf-8")
        (led / "brightness").write_text("1\n", encoding="utf-8")
        return name

    def brightnessctl_calls(self):
        if not self.brightnessctl_log.exists():
            return []
        return self.brightnessctl_log.read_text(encoding="utf-8").splitlines()

    def test_keyboard_light_is_unchanged_by_default(self):
        self.keyboard()
        self.assertEqual(self.run_helper("init")["keyboard"], "unchanged")
        self.run_helper("apply", "--current", "battery")
        self.assertEqual(self.brightnessctl_calls(), [])

    def test_keyboard_light_is_stored_per_source_and_once_when_shared(self):
        self.run_helper("init")
        config = self.run_helper("set-keyboard", "0", "--source", "battery", "--current", "ac")
        self.assertEqual((config["keyboard"], config["battery"]), ("unchanged", {"keyboard": 0}))
        config = self.run_helper("set-keyboard", "off", "--source", "ac", "--current", "ac")
        self.assertEqual((config["keyboard"], config["ac"], config["battery"]), (0, {}, {}))
        config = self.run_helper("set-keyboard", "unchanged", "--source", "ac", "--current", "ac")
        self.assertEqual(config["ac"], {"keyboard": "unchanged"})
        config = self.run_helper("inherit", "keyboard", "--source", "ac", "--current", "ac")
        self.assertEqual(config["ac"], {})

    def test_unusable_keyboard_levels_are_refused_or_dropped(self):
        self.run_helper("init")
        self.run_helper_expecting_failure("set-keyboard", "101", "--source", "battery")
        self.run_helper_expecting_failure("set-keyboard", "bright", "--source", "battery")
        self.config.write_text(json.dumps({"keyboard": "dim", "battery": {"keyboard": 50.5}, "ac": {"keyboard": 30}}),
                               encoding="utf-8")
        config = self.run_helper("get")
        self.assertEqual((config["keyboard"], config["battery"], config["ac"]), ("unchanged", {}, {"keyboard": 30}))

    def test_keyboard_light_reports_the_first_backlight(self):
        self.assertEqual(self.run_helper("keyboard-light"), {"device": None, "max": 0})
        self.keyboard("tpacpi::kbd_backlight", 2)
        (self.leds / "input3::capslock").mkdir()
        self.assertEqual(self.run_helper("keyboard-light"), {"device": "tpacpi::kbd_backlight", "max": 2})

    def test_keyboard_light_follows_the_power_source(self):
        device = self.keyboard(top=2)
        self.run_helper("init")
        self.run_helper("set-keyboard", "0", "--source", "battery", "--current", "ac")
        self.run_helper("set-keyboard", "100", "--source", "ac", "--current", "battery")
        self.assertEqual(self.brightnessctl_calls(), [])
        self.run_helper("apply", "--current", "battery")
        self.run_helper("apply", "--current", "ac")
        self.assertEqual(self.brightnessctl_calls(), [f"-d {device} set 0", f"-d {device} set 2"])

    def test_keyboard_light_set_for_the_source_in_use_applies_at_once(self):
        device = self.keyboard(top=2)
        self.run_helper("init")
        # Low on a two-step keyboard, picked again after the keys changed it.
        self.run_helper("set-keyboard", "50", "--source", "battery", "--current", "battery")
        self.run_helper("set-keyboard", "50", "--source", "battery", "--current", "battery")
        # The default applies where the source in use has no level of its own.
        self.run_helper("set-keyboard", "25", "--current", "ac")
        self.run_helper("set-keyboard", "100", "--current", "battery")
        self.assertEqual(self.brightnessctl_calls(), [f"-d {device} set 1"] * 3)
        # Following the default again, the source in use takes it at once.
        self.run_helper("inherit", "keyboard", "--source", "battery", "--current", "battery")
        self.assertEqual(self.brightnessctl_calls()[3:], [f"-d {device} set 2"])

    def test_keyboard_light_under_the_blanked_lock_is_left_for_the_wake(self):
        device = self.keyboard(top=2)
        self.run_helper("init")
        self.run_helper("set-keyboard", "100", "--source", "ac", "--current", "battery")
        # omarchy-brightness-keyboard off saved the level to bring back on wake.
        saved = self.runtime / f"omarchy-brightness-keyboard-{device}"
        saved.write_text("1\n", encoding="utf-8")
        self.run_helper("apply", "--current", "ac")
        self.assertEqual(self.brightnessctl_calls(), [])
        self.assertEqual(saved.read_text(encoding="utf-8"), "2\n")
        # Restored and removed by the wake: the next change sets the light itself.
        saved.unlink()
        self.run_helper("set-keyboard", "0", "--source", "ac", "--current", "ac")
        self.assertEqual(self.brightnessctl_calls(), [f"-d {device} set 0"])

    def test_keyboard_light_waits_for_omarchys_lock_and_then_gives_up(self):
        device = self.keyboard(top=2)
        self.run_helper("init")
        self.run_helper("set-keyboard", "0", "--source", "battery", "--current", "ac")
        with open(self.runtime / f"omarchy-brightness-keyboard-{device}.lock", "w") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            self.run_helper("apply", "--current", "battery")
        self.assertEqual(self.brightnessctl_calls(), [])

    def upower_conf(self, main, **drop_ins):
        base = Path(self.temporary.name) / "upower"
        (base / "UPower.conf.d").mkdir(parents=True, exist_ok=True)
        (base / "UPower.conf").write_text(main, encoding="utf-8")
        for name, text in drop_ins.items():
            (base / "UPower.conf.d" / name).write_text(text, encoding="utf-8")
        self.environment["OMAPOWERPLAN_UPOWER_CONF_DIR"] = str(base)
        self.environment["OMAPOWERPLAN_UPOWER_CRITICAL_ACTION"] = "HybridSleep"

    def test_upower_policy_reads_the_conf_and_its_drop_ins(self):
        self.upower_conf(
            "[UPower]\n# a comment\nUsePercentageForPolicy=true\nPercentageAction=2.0\nTimeAction=120\n",
            **{"70-mine.conf": "[UPower]\nPercentageAction=5\n",
               "99-later.conf": "[UPower]\nPercentageAction=7.5\n",
               "README.md": "[UPower]\nPercentageAction=50\n"})
        policy = self.run_helper("upower-policy")
        self.assertEqual(policy, {"usePercentage": True, "percentageAction": 7.5, "timeAction": 120,
                                  "action": "HybridSleep"})

    def test_upower_policy_by_time_and_defaults(self):
        self.upower_conf("[UPower]\nUsePercentageForPolicy=false\nTimeAction=300\nPercentageAction=oops\n")
        policy = self.run_helper("upower-policy")
        self.assertFalse(policy["usePercentage"])
        self.assertEqual((policy["timeAction"], policy["percentageAction"]), (300, 2.0))

    def fake_passwordless(self, active):
        bin_dir = Path(self.temporary.name) / "omarchy-bin"
        bin_dir.mkdir(exist_ok=True)
        script = bin_dir / "omarchy-setup-security-passwordless-login"
        script.write_text(f"#!/bin/sh\nexit {0 if active else 1}\n", encoding="utf-8")
        script.chmod(0o755)
        self.environment["OMAPOWERPLAN_OMARCHY_COMMAND_PATH"] = str(bin_dir)

    def test_lid_policy_reports_logind_and_the_lock(self):
        self.environment["OMAPOWERPLAN_LOGIND_LID"] = json.dumps(
            {"battery": "suspend", "ac": "ignore", "docked": "ignore"})
        self.fake_passwordless(False)
        self.assertEqual(self.run_helper("lid-policy"),
                         {"battery": "suspend", "ac": "ignore", "docked": "ignore", "locks": True})

    def test_lid_policy_on_ac_falls_back_to_the_battery_setting(self):
        # logind leaves HandleLidSwitchExternalPower empty unless it is set.
        self.environment["OMAPOWERPLAN_LOGIND_LID"] = json.dumps({"battery": "hibernate", "ac": "", "docked": "ignore"})
        self.fake_passwordless(True)
        policy = self.run_helper("lid-policy")
        self.assertEqual((policy["ac"], policy["locks"]), ("hibernate", False))

    def test_inherit_drops_the_override(self):
        self.run_helper("init")
        self.run_helper("set-display", "300", "--source", "ac", "--current", "ac")
        config = self.run_helper("inherit", "display", "--source", "ac", "--current", "ac")
        self.assertEqual(config["ac"], {})

    def test_inherit_restores_the_default_lock_on_the_current_source(self):
        self.run_helper("init")
        self.run_helper("set-lock", "900", "--source", "ac", "--current", "ac")
        self.run_helper("inherit", "lock", "--source", "ac", "--current", "ac")
        self.assertEqual(self.shell_idle()["lock"], 300)

    def test_a_source_can_turn_hibernate_off_but_not_pick_a_delay(self):
        self.run_helper("init")
        config = self.run_helper("set-hibernate", "0", "--source", "ac", "--current", "ac")
        self.assertEqual(config["ac"], {"hibernate": 0})
        completed = self.run_helper_expecting_failure("set-hibernate", "3600", "--source", "ac", "--current", "ac")
        self.assertIn("system-wide", completed.stderr)

    def test_lid_override_installed_while_any_source_manages_the_lid(self):
        self.run_helper("init")
        self.run_helper("set-lid", "nothing", "--source", "battery", "--current", "ac")
        self.assertIn("BEGIN Omapowerplan lid action override", self.hypr_bindings.read_text())
        self.run_helper("inherit", "lid", "--source", "battery", "--current", "ac")
        self.assertNotIn("Omapowerplan lid action override", self.hypr_bindings.read_text())

    def test_unusable_overrides_on_disk_are_dropped(self):
        self.config.write_text(json.dumps({
            "battery": {"sleep": -5, "lock": "soon", "hibernate": 3600, "lid": "explode", "display": 120},
            "ac": "nonsense",
        }), encoding="utf-8")
        config = self.run_helper("get")
        self.assertEqual(config["battery"], {"display": 120})
        self.assertEqual(config["ac"], {})

    def test_power_profile_is_stored_for_a_source(self):
        self.assertEqual(
            self.run_helper("set-power-profile", "battery", "power-saver"),
            {"source": "battery", "profile": "power-saver"},
        )
        stored = Path(self.environment["OMARCHY_POWERPROFILES_STATE_DIR"]) / "battery"
        self.assertEqual(stored.read_text(), "power-saver\n")

    def test_unknown_power_profile_is_rejected(self):
        self.run_helper_expecting_failure("set-power-profile", "battery", "turbo")

    def test_sandman_settings_are_imported_once(self):
        legacy = Path(self.environment["OMAPOWERPLAN_LEGACY_CONFIG_PATH"])
        legacy.write_text(json.dumps({"screensaver": 120, "display": 600, "lock": 300, "sleep": 0, "hibernate": 0, "lid": "system"}), encoding="utf-8")
        config = self.run_helper("init")
        self.assertEqual((config["screensaver"], config["display"]), (120, 600))
        legacy.write_text(json.dumps({"display": 60}), encoding="utf-8")
        self.assertEqual(self.run_helper("get")["display"], 600)


    def test_battery_rules_are_stored(self):
        self.run_helper("init")
        config = self.run_helper("set-battery-rule", "low", "--level", "25", "--action", "saver")
        self.assertEqual(config["lowBattery"], {"level": 25, "action": "saver"})
        config = self.run_helper("set-battery-rule", "critical", "--action", "hibernate")
        self.assertEqual(config["criticalBattery"], {"level": 5, "action": "hibernate"})

    def test_high_battery_rule_is_stored(self):
        self.run_helper("init")
        config = self.run_helper("set-battery-rule", "high", "--level", "90", "--action", "notify")
        self.assertEqual(config["highBattery"], {"level": 90, "action": "notify"})
        self.assertEqual(config["lowBattery"], DEFAULT_RULES["lowBattery"])
        self.run_helper_expecting_failure("set-battery-rule", "high", "--level", "50")
        self.run_helper_expecting_failure("set-battery-rule", "high", "--action", "saver")

    def test_critical_level_stays_above_upowers_own_action(self):
        self.run_helper("init")
        self.run_helper_expecting_failure("set-battery-rule", "critical", "--level", "2")
        self.run_helper_expecting_failure("set-battery-rule", "low", "--action", "poweroff")

    def test_unusable_battery_rules_on_disk_fall_back(self):
        self.config.write_text(json.dumps({"lowBattery": {"level": 99, "action": "saver"}, "criticalBattery": "x"}), encoding="utf-8")
        config = self.run_helper("get")
        self.assertEqual(config["lowBattery"], {"level": 20, "action": "saver"})
        self.assertEqual(config["criticalBattery"], DEFAULT_RULES["criticalBattery"])

    def power_supplies(self, supplies, modules=()):
        # A fresh folder each time, so a test can try several layouts.
        base = Path(tempfile.mkdtemp(dir=self.temporary.name))
        root = base / "power_supply"
        for name, attributes in supplies.items():
            entry = root / name
            entry.mkdir(parents=True)
            for key, value in attributes.items():
                (entry / key).write_text(value + "\n", encoding="utf-8")
        self.environment["OMAPOWERPLAN_POWER_SUPPLY_PATH"] = str(root)
        # The loaded drivers (/sys/module), and UPower's threshold settings:
        # a firmware mode only, as on the ThinkPad P14s, unless a test says.
        module_root = base / "module"
        module_root.mkdir()
        for module in modules:
            (module_root / module).mkdir()
        self.environment["OMAPOWERPLAN_SYS_MODULE_PATH"] = str(module_root)
        self.environment.setdefault("OMAPOWERPLAN_UPOWER_THRESHOLD_SETTINGS", "4")

    def test_line_power_sees_the_charger_unplugged(self):
        # The ThinkPad case: the AC adapter and both USB-C sources are offline.
        self.power_supplies({
            "AC": {"type": "Mains", "online": "0"},
            "BAT0": {"type": "Battery", "status": "Discharging"},
            "ucsi-source-psy-USBC000:001": {"type": "USB", "online": "0", "scope": "System"},
        })
        self.assertEqual(self.run_helper("line-power"), {"known": True, "online": False})

    def test_line_power_counts_any_charger_online(self):
        self.power_supplies({
            "AC": {"type": "Mains", "online": "0"},
            "ucsi-source-psy-USBC000:002": {"type": "USB", "online": "2", "scope": "System"},
        })
        self.assertEqual(self.run_helper("line-power"), {"known": True, "online": True})

    def test_line_power_ignores_a_device_charger(self):
        self.power_supplies({
            "AC": {"type": "Mains", "online": "0"},
            "hidpp_battery_0": {"type": "Battery", "scope": "Device"},
            "headset-charger": {"type": "USB", "online": "1", "scope": "Device"},
        })
        self.assertEqual(self.run_helper("line-power"), {"known": True, "online": False})

    def test_charge_limit_reads_the_thinkpad_names(self):
        # thinkpad_acpi here has only the older names; UPower then sees no percentage.
        self.power_supplies({
            "AC": {"type": "Mains", "online": "1"},
            "BAT0": {"type": "Battery", "charge_start_threshold": "0", "charge_stop_threshold": "80"},
        }, modules=("thinkpad_acpi",))
        self.assertEqual(self.run_helper("charge-limit"), {
            "battery": "BAT0", "end": 80, "start": None, "actual": {"end": 80, "start": 0},
            "backend": "thinkpad", "startSupported": True, "upower": False,
        })

    def test_charge_limit_reads_the_standard_names_with_a_start(self):
        self.power_supplies({
            "BAT1": {"type": "Battery", "charge_control_start_threshold": "75", "charge_control_end_threshold": "80"},
        })
        self.assertEqual(self.run_helper("charge-limit"), {
            "battery": "BAT1", "end": 80, "start": 75, "actual": {"end": 80, "start": 75},
            "backend": None, "startSupported": False, "upower": False,
        })

    def test_charge_limit_none_at_full_or_without_thresholds(self):
        self.power_supplies({
            "BAT0": {"type": "Battery", "charge_control_end_threshold": "100"},
            "hidpp_battery_0": {"type": "Battery", "scope": "Device", "charge_control_end_threshold": "60"},
        })
        self.assertEqual(self.run_helper("charge-limit"), {
            "battery": "BAT0", "end": None, "start": None, "actual": {"end": 100, "start": 0},
            "backend": None, "startSupported": False, "upower": False,
        })
        self.environment["OMAPOWERPLAN_POWER_SUPPLY_PATH"] = str(Path(self.temporary.name) / "nothing")
        self.assertEqual(self.run_helper("charge-limit"), {
            "battery": None, "end": None, "start": None, "actual": None,
            "backend": None, "startSupported": False, "upower": False,
        })

    # One row per charge limit backend case (omapowerplan.py
    # CHARGE_LIMIT_BACKENDS): the drivers loaded, the battery's attributes,
    # and the backend the helper must find, with or without a start threshold.
    # A new backend adds rows, including ones it must not claim.
    CHARGE_LIMIT_DETECTION = (
        ("ThinkPad, older names", ("thinkpad_acpi",),
         {"charge_start_threshold": "0", "charge_stop_threshold": "80"}, "thinkpad", True),
        ("ThinkPad, kernel names", ("thinkpad_acpi", "battery"),
         {"charge_control_start_threshold": "40", "charge_control_end_threshold": "60"}, "thinkpad", True),
        ("ThinkPad, end only", ("thinkpad_acpi",), {"charge_control_end_threshold": "100"}, "thinkpad", False),
        ("thresholds of another driver", ("asus_wmi",), {"charge_control_end_threshold": "80"}, None, False),
        ("thinkpad_acpi without thresholds", ("thinkpad_acpi",), {"charge_behaviour": "[auto]"}, None, False),
    )

    def test_charge_limit_backend_detection(self):
        for name, modules, attributes, backend, start in self.CHARGE_LIMIT_DETECTION:
            with self.subTest(name):
                self.power_supplies({"BAT0": {"type": "Battery", **attributes}}, modules=modules)
                limit = self.run_helper("charge-limit")
                self.assertEqual((limit["backend"], limit["startSupported"]), (backend, start))

    def test_charge_limit_left_to_upower_when_it_sets_percentages(self):
        # ChargeThresholdSettingsSupported: 1 start, 2 end, 4 a firmware mode.
        self.power_supplies({"BAT0": {"type": "Battery", "charge_stop_threshold": "80"}}, modules=("thinkpad_acpi",))
        for mask, owned in (("4", False), ("0", False), ("2", True), ("3", True), ("7", True)):
            with self.subTest(mask):
                self.environment["OMAPOWERPLAN_UPOWER_THRESHOLD_SETTINGS"] = mask
                self.assertEqual(self.run_helper("charge-limit")["upower"], owned)

    def test_applied_charge_limit_is_saved_and_kept(self):
        self.run_helper("init")
        config = self.run_helper("set-charge-limit", "75", "60", "--backend", "thinkpad", "--battery", "BAT0")
        saved = {"backend": "thinkpad", "battery": "BAT0", "end": 75, "start": 60}
        self.assertEqual(config["chargeLimit"], saved)
        self.assertEqual(json.loads(self.config.read_text())["chargeLimit"], saved)
        # Other changes and a restart keep it.
        self.run_helper("set-sleep", "900")
        self.assertEqual(self.run_helper("init")["chargeLimit"], saved)
        self.assertEqual(self.run_helper("get")["chargeLimit"], saved)
        # Off: no limit, no start.
        self.assertEqual(self.run_helper("set-charge-limit", "100", "0", "--backend", "thinkpad",
                                        "--battery", "BAT0")["chargeLimit"]["end"], 100)

    def test_unusable_charge_limits_are_refused_or_dropped(self):
        self.run_helper("init")
        for end, start, backend, battery in (("0", "0", "thinkpad", "BAT0"), ("101", "0", "thinkpad", "BAT0"),
                                             ("80", "80", "thinkpad", "BAT0"), ("80", "90", "thinkpad", "BAT0"),
                                             ("80", "0", "generic", "BAT0"), ("80", "0", "thinkpad", "../BAT0")):
            with self.subTest((end, start, backend, battery)):
                self.run_helper_expecting_failure("set-charge-limit", end, start, "--backend", backend,
                                                  "--battery", battery)
        self.assertNotIn("chargeLimit", json.loads(self.config.read_text()))
        self.config.write_text(json.dumps({"chargeLimit": {"backend": "thinkpad", "battery": "BAT0",
                                                           "end": 70, "start": 75}}), encoding="utf-8")
        self.assertNotIn("chargeLimit", self.run_helper("init"))

    def test_line_power_unknown_without_chargers(self):
        self.power_supplies({"BAT0": {"type": "Battery"}})
        self.assertEqual(self.run_helper("line-power"), {"known": False, "online": False})

    def test_a_term_from_the_time_limit_ends_the_helper_through_python(self):
        # The settings file is a FIFO, so reading it waits until this test
        # writes; the helper is stopped while it waits.
        fifo = self.config.parent / "fifo.json"
        os.mkfifo(fifo)
        self.environment["OMAPOWERPLAN_CONFIG_PATH"] = str(fifo)
        helper = subprocess.Popen(["python3", str(HELPER), "get"], env=self.environment,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        writer = None
        try:
            # A writer can open the FIFO only once the helper has it open to read.
            deadline = time.monotonic() + 10
            while writer is None:
                try:
                    writer = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)
                except OSError:
                    self.assertLess(time.monotonic(), deadline, "the helper never read its settings")
                    time.sleep(0.01)
            helper.send_signal(signal.SIGTERM)
            self.assertEqual(helper.wait(timeout=10), 128 + signal.SIGTERM)
        finally:
            if writer is not None:
                os.close(writer)
            helper.kill()
            helper.wait()

    def test_every_command_the_helper_runs_has_a_timeout(self):
        # Only the request to sleep runs without one (see request_sleep).
        tree = ast.parse(HELPER.read_text(encoding="utf-8"))
        unlimited = []
        for function in ast.walk(tree):
            if not isinstance(function, ast.FunctionDef):
                continue
            for call in ast.walk(function):
                if (isinstance(call, ast.Call) and isinstance(call.func, ast.Attribute)
                        and isinstance(call.func.value, ast.Name) and call.func.value.id == "subprocess"
                        and not any(keyword.arg == "timeout" for keyword in call.keywords)):
                    unlimited.append(function.name)
        self.assertEqual(unlimited, ["request_sleep"])


class SleepActionTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.drm = Path(self.temporary.name) / "drm"
        self.drm.mkdir()
        self.inhibitors = Path(self.temporary.name) / "inhibitors.json"
        self.set_inhibitors([])
        self.environment = {
            **os.environ,
            "OMAPOWERPLAN_DRM_CLASS_PATH": str(self.drm),
            "OMAPOWERPLAN_SYSTEMCTL": "echo",
            "OMAPOWERPLAN_INHIBITORS_PATH": str(self.inhibitors),
        }

    def set_inhibitors(self, entries):
        # The shape of `busctl --json=short call ... ListInhibitors`.
        self.inhibitors.write_text(
            json.dumps({"type": "a(ssssuu)", "data": [entries]}), encoding="utf-8"
        )

    def tearDown(self):
        self.temporary.cleanup()

    def add_card(self, name, removable):
        device = self.drm / name / "device"
        device.mkdir(parents=True)
        (device / "removable").write_text(f"{removable}\n", encoding="utf-8")

    def sleep(self, *arguments):
        completed = subprocess.run(
            ["python3", str(HELPER), "sleep", *arguments],
            env=self.environment,
            check=True,
            text=True,
            capture_output=True,
        )
        return completed.stdout.strip()

    def test_hibernates_after_sleep_with_only_internal_gpu(self):
        self.add_card("card0", "fixed")
        self.assertEqual(self.sleep("--hibernate-after"), "suspend-then-hibernate")

    def test_plain_suspend_while_egpu_attached(self):
        self.add_card("card0", "removable")
        self.add_card("card1", "fixed")
        self.assertEqual(self.sleep("--hibernate-after"), "suspend")

    def test_plain_suspend_when_hibernate_after_sleep_is_off(self):
        self.assertEqual(self.sleep(), "suspend")

    def test_missing_drm_class_does_not_block_hibernate(self):
        self.environment["OMAPOWERPLAN_DRM_CLASS_PATH"] = str(self.drm / "missing")
        self.assertEqual(self.sleep("--hibernate-after"), "suspend-then-hibernate")

    def idle_sleep_held_off(self, *arguments):
        completed = subprocess.run(
            ["python3", str(HELPER), "sleep", "--idle", *arguments],
            env=self.environment,
            check=False,
            text=True,
            capture_output=True,
        )
        self.assertEqual(completed.returncode, 1, completed.stdout)
        self.assertEqual(completed.stdout, "")
        return completed.stderr

    def test_idle_sleep_backs_off_for_a_block_weak_sleep_lock(self):
        self.set_inhibitors([["sleep", "keep-awake", "Kept awake", "block-weak", 1000, 42]])
        self.assertIn("keep-awake (Kept awake)", self.idle_sleep_held_off())

    def test_idle_sleep_backs_off_for_a_block_lock_that_includes_sleep(self):
        self.set_inhibitors([["shutdown:sleep", "player", "Playing", "block", 1000, 42]])
        self.assertIn("player (Playing)", self.idle_sleep_held_off("--hibernate-after"))

    def test_idle_sleep_ignores_delay_and_non_sleep_locks(self):
        self.set_inhibitors([
            ["sleep", "NetworkManager", "Turn off networks", "delay", 0, 1],
            ["handle-lid-switch", "keep-awake", "Kept awake", "block", 1000, 42],
            ["shutdown", "editor", "Unsaved work", "block", 1000, 43],
        ])
        self.assertEqual(self.sleep("--idle"), "suspend")

    def test_lid_sleep_ignores_inhibitors(self):
        self.set_inhibitors([["sleep", "keep-awake", "Kept awake", "block-weak", 1000, 42]])
        self.assertEqual(self.sleep("--hibernate-after"), "suspend-then-hibernate")

    def test_idle_sleep_goes_ahead_when_logind_cannot_be_read(self):
        self.inhibitors.write_text("not json", encoding="utf-8")
        self.assertEqual(self.sleep("--idle"), "suspend")
        self.environment["OMAPOWERPLAN_INHIBITORS_PATH"] = str(self.inhibitors.parent / "missing")
        self.assertEqual(self.sleep("--idle"), "suspend")


if __name__ == "__main__":
    unittest.main()
