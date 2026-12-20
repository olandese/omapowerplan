#!/usr/bin/env python3
"""Persist Omapowerplan settings without discarding unrelated Omarchy config.

Based on sandman.py from Sandman by Pierre Berube (MIT, see
THIRD_PARTY_NOTICES.md), extended with per-power-source settings.
"""

from __future__ import annotations

import argparse
import configparser
import fcntl
import json
import math
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

DEFAULT_SCREENSAVER = 150
DEFAULT_DISPLAY = 0
DEFAULT_LOCK = 300
DEFAULT_SLEEP = 0
DEFAULT_HIBERNATE = 0
DEFAULT_LID_ACTION = "system"
LID_ACTIONS = ("system", "nothing", "display", "sleep", "hibernate")
OFF_TIMEOUT = 7 * 24 * 60 * 60
MAX_TIMEOUT = OFF_TIMEOUT
HYPR_OVERRIDE_BEGIN = "-- BEGIN Omapowerplan lid action override"
HYPR_OVERRIDE_END = "-- END Omapowerplan lid action override"
HYPR_OVERRIDE_BLOCK = f"""{HYPR_OVERRIDE_BEGIN}
-- Omapowerplan manages laptop lid-close actions. Omarchy's default lid-close
-- binding locks immediately on lid close, before Omapowerplan can apply Do nothing
-- or Display off, so replace it with monitor/clamshell reconciliation only.
hl.unbind("switch:on:Lid Switch")
o.bind("switch:on:Lid Switch", nil, "omarchy-hyprland-monitor-clamshell", {{ locked = true }})
{HYPR_OVERRIDE_END}
"""
MANAGED_LID_ACTIONS = {"nothing", "display", "sleep", "hibernate"}
LEGACY_HYPR_OVERRIDE = ("-- BEGIN Sandman lid action override", "-- END Sandman lid action override")
# Power sources a setting can differ on. The top-level values are the defaults;
# "ac" and "battery" hold only the settings that differ on that source.
SOURCES = ("ac", "battery")
TIMEOUT_KEYS = ("screensaver", "display", "lock", "sleep")
POWER_PROFILES = ("power-saver", "balanced", "performance")
# Kernel power supplies that bring power in (not batteries).
LINE_POWER_TYPES = {"Mains", "USB", "USB_C", "USB_PD", "USB_PD_DRP", "Wireless"}
# Suspend then hibernate with no delay set: systemd then hibernates a laptop
# once its battery runs low, and needs no system-wide setting for it.
HIBERNATE_LOW_BATTERY = "low-battery"
# The keyboard light is left alone unless a source sets a level, in percent
# (0 is off), so the plan reads the same on another keyboard.
KEYBOARD_UNCHANGED = "unchanged"
# Sandman's sleep drop-in, which sorts after Omapowerplan's and so wins over it.
LEGACY_SLEEP_CONFIG_NAMES = ("90-sandman.conf",)
TIMESPAN_UNITS = {
    "us": 1e-6, "usec": 1e-6, "ms": 1e-3, "msec": 1e-3,
    "": 1, "s": 1, "sec": 1, "second": 1, "seconds": 1,
    "m": 60, "min": 60, "minute": 60, "minutes": 60,
    "h": 3600, "hr": 3600, "hour": 3600, "hours": 3600,
    "d": 86400, "day": 86400, "days": 86400,
    "w": 604800, "week": 604800, "weeks": 604800,
    "M": 2629800, "month": 2629800, "months": 2629800,
    "y": 31557600, "year": 31557600, "years": 31557600,
}
# What to do when the battery drops below a level, or for "high" charges up
# past one. UPower takes its own last-resort action at PercentageAction (2% by
# default), so the critical level stays above that.
BATTERY_ACTIONS = {
    "low": ("nothing", "notify", "saver", "saver-notify"),
    "critical": ("nothing", "notify", "sleep", "hibernate", "poweroff"),
    "high": ("nothing", "notify"),
}
BATTERY_LEVELS = {"low": (5, 80), "critical": (3, 30), "high": (60, 100)}
DEFAULT_BATTERY = {
    "low": {"level": 20, "action": "nothing"},
    "critical": {"level": 5, "action": "nothing"},
    "high": {"level": 80, "action": "nothing"},
}
SYSTEMD_SLEEP_CONFIG = Path("/etc/systemd/sleep.conf.d/90-omapowerplan.conf")
# Charge limit backends: the drivers whose charge limits the panel can change
# in the firmware. The helper only detects them: the driver's module must be
# loaded and the battery must have an end threshold, under the names given in
# the order tried. What each accepts, and its root script, are in
# ChargeLimit.js under the same id (test/model.test.js checks the two agree).
# Only drivers seen working are listed; see "Adding a charge limit backend"
# in README.md.
CHARGE_LIMIT_BACKENDS = (
    {
        "id": "thinkpad",
        "module": "thinkpad_acpi",
        "end": ("charge_control_end_threshold", "charge_stop_threshold"),
        "start": ("charge_control_start_threshold", "charge_start_threshold"),
    },
)


class ConfigError(Exception):
    """An existing config file could not be read, so we must not rewrite it."""


def shell_path() -> Path:
    override = os.environ.get("OMARCHY_SHELL_CONFIG_PATH")
    return Path(override).expanduser() if override else Path.home() / ".config/omarchy/shell.json"


def config_path() -> Path:
    override = os.environ.get("OMAPOWERPLAN_CONFIG_PATH")
    return Path(override).expanduser() if override else Path.home() / ".config/omarchy/omapowerplan.json"


def legacy_config_path() -> Path:
    # Sandman's settings, read once so switching over keeps the same timers.
    override = os.environ.get("OMAPOWERPLAN_LEGACY_CONFIG_PATH")
    return Path(override).expanduser() if override else Path.home() / ".config/omarchy/sandman.json"


def stored_config() -> dict[str, Any]:
    path = config_path()
    if not path.exists() and not path.is_symlink() and legacy_config_path().exists():
        return read_json(legacy_config_path(), {})
    return read_json(path, {})


def hypr_bindings_path() -> Path:
    override = os.environ.get("OMAPOWERPLAN_HYPR_BINDINGS_PATH")
    return Path(override).expanduser() if override else Path.home() / ".config/hypr/bindings.lua"


def systemd_sleep_config_path() -> Path:
    return SYSTEMD_SLEEP_CONFIG


def power_profile_state_dir() -> Path:
    # The same place omarchy-powerprofiles-set keeps the profile per source.
    override = os.environ.get("OMARCHY_POWERPROFILES_STATE_DIR")
    if override:
        return Path(override).expanduser()
    state = os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local/state")
    return Path(state) / "omarchy/powerprofiles"


def current_source(explicit: str | None = None) -> str:
    """The power source settings apply to now: the caller's, else UPower's."""
    if explicit in SOURCES:
        return str(explicit)
    override = os.environ.get("OMAPOWERPLAN_ON_BATTERY")
    if override is not None:
        return "battery" if override == "1" else "ac"
    try:
        answer = subprocess.run(
            ["busctl", "--system", "get-property", "org.freedesktop.UPower",
             "/org/freedesktop/UPower", "org.freedesktop.UPower", "OnBattery"],
            check=True,
            capture_output=True,
            text=True,
            timeout=2,
        ).stdout.strip()
    except (FileNotFoundError, subprocess.SubprocessError):
        return "ac"
    return "battery" if answer == "b true" else "ac"


def diagnostic_path(environment_name: str, default: str) -> Path:
    override = os.environ.get(environment_name)
    return Path(override).expanduser() if override else Path(default)


def read_json(
    path: Path, fallback: dict[str, Any], *, strict: bool = False
) -> dict[str, Any]:
    """Load a JSON object, distinguishing "absent" from "present but unusable".

    A missing file legitimately means "no settings yet", so the fallback applies.
    Anything else - unreadable, malformed, or not a JSON object - means the file
    holds content we failed to understand. When strict, refuse rather than return
    a fallback: callers merge into the result and write it back, so returning a
    fallback here would replace a config we could not read with a bare stub.
    """
    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return fallback.copy()
    except (OSError, UnicodeError) as error:
        # UnicodeDecodeError subclasses ValueError, not OSError, so a file
        # holding invalid UTF-8 would otherwise escape as a traceback.
        if strict:
            raise ConfigError(f"Could not read {path}: {error}") from error
        return fallback.copy()

    try:
        value = json.loads(text)
    except json.JSONDecodeError as error:
        if strict:
            raise ConfigError(
                f"{path} is not valid JSON ({error}). "
                "Fix or remove the file; refusing to overwrite it."
            ) from error
        return fallback.copy()

    if not isinstance(value, dict):
        if strict:
            raise ConfigError(
                f"{path} does not contain a JSON object; refusing to overwrite it."
            )
        return fallback.copy()
    return value


def seconds(value: Any, fallback: int, *, allow_off: bool = False) -> int:
    if isinstance(value, bool):
        return fallback
    try:
        result = int(value)
    except (TypeError, ValueError):
        return fallback
    if allow_off and result == 0:
        return 0
    if result <= 0:
        return fallback
    # Bound persisted values too, not just setter input. An omapowerplan.json written
    # by an older version - or edited by hand - can hold a value large enough to
    # overflow sleepDelaySeconds * 1000 in the QML timer.
    return min(result, MAX_TIMEOUT)


def atomic_write_text(path: Path, text: str) -> None:
    # Replace a symlink's target rather than the link itself.
    path = path.resolve()
    path.parent.mkdir(parents=True, exist_ok=True)
    mode = path.stat().st_mode & 0o777 if path.exists() else 0o600
    fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    temporary_path = Path(temporary)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            stream.write(text)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary_path, mode)
        os.replace(temporary_path, path)
    finally:
        temporary_path.unlink(missing_ok=True)


def atomic_write(path: Path, value: dict[str, Any]) -> None:
    text = json.dumps(value, indent=2) + "\n"
    atomic_write_text(path, text)


def lid_action(value: Any) -> str:
    return value if isinstance(value, str) and value in LID_ACTIONS else DEFAULT_LID_ACTION


def keyboard_value(value: Any) -> int | str | None:
    """A keyboard light setting: KEYBOARD_UNCHANGED or a whole percent, or
    None when the value is unusable."""
    if value == KEYBOARD_UNCHANGED:
        return KEYBOARD_UNCHANGED
    if isinstance(value, int) and not isinstance(value, bool) and 0 <= value <= 100:
        return value
    return None


def keyboard_setting(value: Any) -> int | str:
    setting = keyboard_value(value)
    return KEYBOARD_UNCHANGED if setting is None else setting


def override_seconds(value: Any) -> int | None:
    """A per-source timeout, or None when the value is unusable (inherit)."""
    if isinstance(value, bool):
        return None
    try:
        result = int(value)
    except (TypeError, ValueError):
        return None
    if result < 0:
        return None
    return min(result, MAX_TIMEOUT)


def hibernate_value(value: Any) -> int | str:
    """0 (Off), a delay in seconds, or HIBERNATE_LOW_BATTERY."""
    if value == HIBERNATE_LOW_BATTERY:
        return HIBERNATE_LOW_BATTERY
    return seconds(value, DEFAULT_HIBERNATE, allow_off=True)


def timed_hibernate(value: Any) -> int:
    """The delay a hibernate value asks systemd for, or 0 when it needs none."""
    return value if isinstance(value, int) and not isinstance(value, bool) and value > 0 else 0


def normalized_overrides(value: Any) -> dict[str, int | str]:
    """Keep only the overrides that are usable; anything else inherits.

    The hibernate delay is a single systemd setting, so a source can only turn
    hibernation off (0), never choose a delay of its own.
    """
    if not isinstance(value, dict):
        return {}
    result: dict[str, int | str] = {}
    for key in TIMEOUT_KEYS:
        if key in value:
            seconds_value = override_seconds(value[key])
            if seconds_value is not None:
                result[key] = seconds_value
    if value.get("hibernate") == 0 and not isinstance(value.get("hibernate"), bool):
        result["hibernate"] = 0
    if isinstance(value.get("lid"), str) and value["lid"] in LID_ACTIONS:
        result["lid"] = value["lid"]
    if keyboard_value(value.get("keyboard")) is not None:
        result["keyboard"] = value["keyboard"]
    return result


def effective_config(config: dict[str, Any], source: str) -> dict[str, int | str]:
    """The defaults with the given source's overrides applied."""
    result = {key: config[key] for key in (*TIMEOUT_KEYS, "hibernate", "lid", "keyboard")}
    overrides = config.get(source) if source in SOURCES else None
    if isinstance(overrides, dict):
        result.update(overrides)
    return result


def battery_rule(value: Any, kind: str) -> dict[str, int | str]:
    """A low, critical or high battery rule; unusable fields fall back to the default."""
    default = DEFAULT_BATTERY[kind]
    rule = value if isinstance(value, dict) else {}
    level = rule.get("level")
    low, high = BATTERY_LEVELS[kind]
    if isinstance(level, bool) or not isinstance(level, int) or not low <= level <= high:
        level = default["level"]
    action = rule.get("action")
    if action not in BATTERY_ACTIONS[kind]:
        action = default["action"]
    return {"level": level, "action": action}


def lid_override_action(config: dict[str, Any]) -> str:
    """The Hyprland lid override is one file for every source: install it while
    any source uses an action Omapowerplan manages."""
    for source in (None, *SOURCES):
        action = str(effective_config(config, source)["lid"] if source else config["lid"])
        if action in MANAGED_LID_ACTIONS:
            return action
    return DEFAULT_LID_ACTION


def remove_hypr_override(text: str) -> str:
    """Drop Omapowerplan's block, and Sandman's too: one coming from Sandman would
    otherwise keep both, as Sandman's is never removed once it is gone."""
    for begin, end in ((HYPR_OVERRIDE_BEGIN, HYPR_OVERRIDE_END), LEGACY_HYPR_OVERRIDE):
        pattern = re.compile(rf"\n?{re.escape(begin)}.*?{re.escape(end)}\n?", re.DOTALL)
        text = pattern.sub("\n", text)
    return text.rstrip() + ("\n" if text else "")


def sync_hypr_lid_override(action: str) -> None:
    """Install/remove the Hyprland lid binding override for managed actions."""
    if os.environ.get("OMAPOWERPLAN_DISABLE_HYPR_SYNC"):
        return

    path = hypr_bindings_path()
    try:
        original = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        original = ""
    except (OSError, UnicodeError):
        return

    without_override = remove_hypr_override(original)
    if action in MANAGED_LID_ACTIONS:
        next_text = without_override.rstrip() + "\n\n" + HYPR_OVERRIDE_BLOCK
    else:
        next_text = without_override

    if next_text == original:
        return

    try:
        atomic_write_text(path, next_text)
    except OSError:
        return

    if os.environ.get("OMAPOWERPLAN_SKIP_HYPR_RELOAD") or os.environ.get("OMAPOWERPLAN_HYPR_BINDINGS_PATH"):
        return
    try:
        subprocess.run(["hyprctl", "reload"], check=False, capture_output=True, timeout=2)
    except (FileNotFoundError, subprocess.SubprocessError):
        pass


def current_config() -> dict[str, int | str]:
    # shell.json belongs to Omarchy and holds unrelated settings, so it is read
    # strictly. omapowerplan.json is ours and fully derivable, so a damaged copy may
    # be rebuilt from defaults.
    shell = read_json(shell_path(), {}, strict=True)
    idle = shell.get("idle") if isinstance(shell.get("idle"), dict) else {}
    stored = stored_config()
    shell_screensaver = seconds(idle.get("screensaver"), DEFAULT_SCREENSAVER)
    shell_lock = seconds(idle.get("lock"), DEFAULT_LOCK)
    stored_screensaver = (
        seconds(stored.get("screensaver"), DEFAULT_SCREENSAVER, allow_off=True)
        if "screensaver" in stored
        else shell_screensaver
    )
    stored_lock = (
        seconds(stored.get("lock"), DEFAULT_LOCK, allow_off=True)
        if "lock" in stored
        else shell_lock
    )
    config = {
        "screensaver": stored_screensaver,
        "display": seconds(stored.get("display"), DEFAULT_DISPLAY, allow_off=True),
        "lock": stored_lock,
        "sleep": seconds(stored.get("sleep"), DEFAULT_SLEEP, allow_off=True),
        "hibernate": hibernate_value(stored.get("hibernate")),
        "lid": lid_action(stored.get("lid")),
        "keyboard": keyboard_setting(stored.get("keyboard")),
        "ac": normalized_overrides(stored.get("ac")),
        "battery": normalized_overrides(stored.get("battery")),
        "lowBattery": battery_rule(stored.get("lowBattery"), "low"),
        "criticalBattery": battery_rule(stored.get("criticalBattery"), "critical"),
        "highBattery": battery_rule(stored.get("highBattery"), "high"),
    }
    # Only once a charge limit has been applied.
    limit = charge_limit_setting(stored.get("chargeLimit"))
    if limit is not None:
        config["chargeLimit"] = limit
    return config


def initialize() -> dict[str, int | str]:
    config = current_config()
    # Always persist the normalized shape so existing installs gain new fields.
    atomic_write(config_path(), config)
    sync_hypr_lid_override(lid_override_action(config))
    return config


def effective_idle_timeouts(config: dict[str, int | str]) -> tuple[int, int]:
    lock = int(config["lock"])
    screensaver = int(config["screensaver"])
    lock_timeout = lock if lock > 0 else OFF_TIMEOUT
    screensaver_timeout = screensaver if screensaver > 0 else lock_timeout + 1
    return screensaver_timeout, lock_timeout


def apply_idle_config(config: dict[str, Any], source: str) -> bool:
    """Write the source's screensaver and lock into Omarchy's idle settings.

    Returns whether shell.json changed: a plug or unplug that keeps the same
    values must not rewrite Omarchy's config or restart its idle timers.
    """
    shell = read_json(shell_path(), {"version": 1}, strict=True)
    idle = shell.get("idle") if isinstance(shell.get("idle"), dict) else {}
    screensaver_timeout, lock_timeout = effective_idle_timeouts(effective_config(config, source))
    if idle.get("screensaver") == screensaver_timeout and idle.get("lock") == lock_timeout:
        return False
    shell["idle"] = {
        **idle,
        "screensaver": screensaver_timeout,
        "lock": lock_timeout,
    }
    atomic_write(shell_path(), shell)
    return True


def apply_source(source: str) -> dict[str, Any]:
    """Bring Omarchy's idle settings and the keyboard light in line with the
    power source in use."""
    config = current_config()
    apply_keyboard_light(effective_config(config, source)["keyboard"])
    if apply_idle_config(config, source):
        rearm_native_idle(config, source)
    return config


def rearm_native_idle(config: dict[str, Any], source: str) -> None:
    """Re-register Omarchy's IdleMonitor after changing its timeout.

    Quickshell currently leaves the old idle notification registered when only
    IdleMonitor.timeout changes. Toggling an enabled service fixes that without
    restarting the shell. Never override an intentional Stay Awake state.
    """
    if os.environ.get("OMARCHY_SHELL_CONFIG_PATH"):
        return

    screensaver_timeout, lock_timeout = effective_idle_timeouts(effective_config(config, source))
    for _ in range(20):
        try:
            completed = subprocess.run(
                ["omarchy-shell", "idle", "status"],
                check=True,
                capture_output=True,
                text=True,
                timeout=1,
            )
            status = json.loads(completed.stdout)
        except (FileNotFoundError, subprocess.SubprocessError, json.JSONDecodeError):
            return

        if not status.get("enabled", False):
            return
        if (
            status.get("screensaver") == screensaver_timeout
            and status.get("lock") == lock_timeout
        ):
            try:
                subprocess.run(
                    ["omarchy-shell", "idle", "disable"],
                    check=True,
                    capture_output=True,
                    timeout=1,
                )
                subprocess.run(
                    ["omarchy-shell", "idle", "enable"],
                    check=True,
                    capture_output=True,
                    timeout=1,
                )
            except (FileNotFoundError, subprocess.SubprocessError):
                pass
            return
        time.sleep(0.05)


def store_setting(config: dict[str, Any], key: str, value: int | str, source: str) -> None:
    if source in SOURCES:
        config[source] = {**config[source], key: value}
    else:
        config[key] = value


def fold_shared(config: dict[str, Any], key: str) -> None:
    """The panel has a column per power source. A value both sources end up
    with is stored once, as the default, so the file holds a default plus what
    differs. Hibernate is left alone: its default is the system-wide choice."""
    if key == "hibernate":
        return
    values = [effective_config(config, source)[key] for source in SOURCES]
    if values[0] != values[1]:
        return
    config[key] = values[0]
    for source in SOURCES:
        config[source] = {name: value for name, value in config[source].items() if name != key}


def save_setting(key: str, value: int | str, source: str, current: str) -> dict[str, Any]:
    config = current_config()
    store_setting(config, key, value, source)
    if source in SOURCES:
        fold_shared(config, key)
    finish_change(config, key, current, source)
    return config


def inherit_setting(key: str, source: str, current: str) -> dict[str, Any]:
    """Drop a source's own value so it follows the default again."""
    config = current_config()
    config[source] = {name: value for name, value in config[source].items() if name != key}
    finish_change(config, key, current, source)
    return config


def finish_change(config: dict[str, Any], key: str, current: str, source: str | None = None) -> None:
    if key in ("screensaver", "lock"):
        changed = apply_idle_config(config, current)
        atomic_write(config_path(), config)
        if changed:
            rearm_native_idle(config, current)
        return
    atomic_write(config_path(), config)
    if key == "lid":
        sync_hypr_lid_override(lid_override_action(config))
    elif key == "keyboard" and source is not None and keyboard_in_use(config, source, current):
        apply_keyboard_light(effective_config(config, current)["keyboard"])


def set_timeout(key: str, value: int, source: str, current: str) -> dict[str, Any]:
    if source not in SOURCES:
        # Fall back to the default, never to 0: with allow_off a 0 fallback
        # would turn an unusable value into "Off" and silently stand the
        # screen saver or auto-lock down. Only an explicit 0 means Off.
        fallbacks = {
            "screensaver": DEFAULT_SCREENSAVER,
            "display": DEFAULT_DISPLAY,
            "lock": DEFAULT_LOCK,
            "sleep": DEFAULT_SLEEP,
        }
        value = seconds(value, fallbacks[key], allow_off=True)
    return save_setting(key, value, source, current)


def set_hibernate(value: int | str, source: str = "default", current: str = "ac") -> dict[str, Any]:
    """The hibernate choice is one system setting. On battery holds it (it is
    stored as the default); Plugged in can only turn it off or follow it."""
    if source == "battery":
        config = current_config()
        config["hibernate"] = hibernate_value(value)
        config["battery"] = {name: v for name, v in config["battery"].items() if name != "hibernate"}
        finish_change(config, "hibernate", current)
        return config
    if source in SOURCES:
        if value != 0:
            raise ConfigError(
                "the hibernate delay is system-wide; plugged in can only turn it off or follow on battery"
            )
        return save_setting("hibernate", 0, source, current)
    return save_setting("hibernate", hibernate_value(value), source, current)


def desired_sleep_config(config: dict[str, Any], battery_present: bool) -> dict[str, Any] | None:
    """What systemd's sleep settings have to hold for this plan, or None for
    no delay at all.

    Only a timed hibernate needs HibernateDelaySec. Plugged in set to Off keeps
    the countdown waiting while on AC power, and starts it once unplugged
    (HibernateOnACPower=no, systemd 257 and later).
    """
    delay = timed_hibernate(config["hibernate"])
    if not delay:
        return None
    on_ac = not (battery_present and effective_config(config, "ac")["hibernate"] == 0)
    return {"delay": delay, "onAC": on_ac}


def parse_timespan(raw: str) -> int | None:
    """Seconds in a systemd time span ("7200", "2h", "1h 30min"), or None."""
    text = raw.strip()
    parts = re.findall(r"(\d+(?:\.\d+)?)\s*([A-Za-z]*)", text)
    if not parts or re.sub(r"\s+", "", text) != "".join(number + unit for number, unit in parts):
        return None
    total = 0.0
    for number, unit in parts:
        factor = TIMESPAN_UNITS.get(unit if unit == "M" else unit.lower())
        if factor is None:
            return None
        total += float(number) * factor
    return round(total) or None


def parse_boolean(raw: str) -> bool | None:
    value = raw.strip().lower()
    if value in ("1", "yes", "y", "true", "t", "on"):
        return True
    if value in ("0", "no", "n", "false", "f", "off"):
        return False
    return None


def sleep_config_text() -> str | None:
    """systemd's sleep settings with every drop-in, in the order they apply."""
    override = os.environ.get("OMAPOWERPLAN_SLEEP_CONFIG_TEXT_PATH")
    try:
        if override:
            return Path(override).read_text(encoding="utf-8")
        return subprocess.run(
            ["systemd-analyze", "cat-config", "systemd/sleep.conf"],
            check=True, capture_output=True, text=True, timeout=5,
        ).stdout
    except (OSError, UnicodeError, subprocess.SubprocessError):
        return None


def sleep_config_entries(text: str) -> tuple[list[str], list[tuple[str, str, str]]]:
    """The files `systemd-analyze cat-config` printed, and each [Sleep]
    assignment as (file, key, value), in the order systemd applies them."""
    files: list[str] = []
    entries: list[tuple[str, str, str]] = []
    current = ""
    section = ""
    for raw in text.splitlines():
        header = re.fullmatch(r"# (/\S+\.conf)", raw.rstrip())
        if header:
            current = header.group(1)
            files.append(current)
            section = ""
            continue
        line = raw.strip()
        if not line or line[0] in "#;":
            continue
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1].strip()
            continue
        if section == "Sleep" and "=" in line:
            key, value = line.split("=", 1)
            entries.append((current, key.strip(), value.strip()))
    return files, entries


def sleep_values(entries: list[tuple[str, str, str]]) -> tuple[dict[str, Any], dict[str, str | None]]:
    """The delay and AC setting the entries add up to, and the file each came from."""
    values: dict[str, Any] = {"delay": None, "onAC": True}
    origin: dict[str, str | None] = {"delay": None, "onAC": None}
    for file, key, raw in entries:
        if key == "HibernateDelaySec":
            parsed = parse_timespan(raw) if raw else None
            values["delay"] = parsed if parsed is not None or not raw else raw
            origin["delay"] = file if values["delay"] is not None else None
        elif key == "HibernateOnACPower":
            parsed_ac = parse_boolean(raw) if raw else None
            values["onAC"] = True if parsed_ac is None else parsed_ac
            origin["onAC"] = file if parsed_ac is not None else None
    return values, origin


def sleep_values_match(values: dict[str, Any], desired: dict[str, Any] | None) -> bool:
    if desired is None:
        return values["delay"] is None
    return values["delay"] == desired["delay"] and values["onAC"] == desired["onAC"]


def own_sleep_config_name() -> str:
    return SYSTEMD_SLEEP_CONFIG.name


def entries_after_apply(entries: list[tuple[str, str, str]], desired: dict[str, Any] | None) -> list[tuple[str, str, str]]:
    """The entries as they would stand once the root helper has written ours
    and removed Sandman's."""
    own = own_sleep_config_name()
    kept = [entry for entry in entries
            if Path(entry[0]).name != own and Path(entry[0]).name not in LEGACY_SLEEP_CONFIG_NAMES]
    if desired is None:
        return kept
    path = str(SYSTEMD_SLEEP_CONFIG)
    written = [
        (path, "HibernateDelaySec", f"{desired['delay']}s"),
        (path, "HibernateOnACPower", "yes" if desired["onAC"] else "no"),
    ]
    # Drop-ins apply in file-name order, after the main sleep.conf.
    index = next((position for position, (file, _, _) in enumerate(kept)
                  if "/sleep.conf.d/" in file and Path(file).name > own), len(kept))
    return kept[:index] + written + kept[index:]


def sleep_config_status(config: dict[str, Any], battery_present: bool) -> dict[str, Any]:
    """Whether systemd's sleep settings match the plan, and if not, whether the
    root helper can make them match or another file overrides them."""
    desired = desired_sleep_config(config, battery_present)
    text = sleep_config_text()
    if text is None:
        return {"known": False, "desired": desired, "matches": True, "fixable": False,
                "blockedBy": None, "legacy": False}
    files, entries = sleep_config_entries(text)
    values, _ = sleep_values(entries)
    simulated, simulated_origin = sleep_values(entries_after_apply(entries, desired))
    fixable = sleep_values_match(simulated, desired)
    blocked_by = None
    if not fixable:
        key = "delay" if desired is None or simulated["delay"] != desired["delay"] else "onAC"
        blocked_by = simulated_origin[key]
    return {
        "known": True,
        "desired": desired,
        "delay": values["delay"],
        "onAC": values["onAC"],
        "matches": sleep_values_match(values, desired),
        "fixable": fixable,
        "blockedBy": blocked_by,
        "legacy": any(Path(file).name in LEGACY_SLEEP_CONFIG_NAMES for file in files),
    }


def set_battery_rule(kind: str, level: int | None, action: str | None) -> dict[str, Any]:
    config = current_config()
    key = f"{kind}Battery"
    rule = dict(config[key])
    if level is not None:
        low, high = BATTERY_LEVELS[kind]
        if not low <= level <= high:
            raise ConfigError(f"the {kind} battery level must be between {low}% and {high}%")
        rule["level"] = level
    if action is not None:
        if action not in BATTERY_ACTIONS[kind]:
            raise ConfigError(f"unknown {kind} battery action")
        rule["action"] = action
    config[key] = rule
    atomic_write(config_path(), config)
    return config


def charge_limit_setting(value: Any) -> dict[str, Any] | None:
    """The charge limit last applied, as saved: {backend, battery, end, start}.

    End 100 is no limit and start 0 none; a start is below the end. The
    backend's own ranges are checked in ChargeLimit.js and by its root script.
    """
    if not isinstance(value, dict):
        return None
    backend, battery = value.get("backend"), value.get("battery")
    end, start = value.get("end"), value.get("start")
    if backend not in {entry["id"] for entry in CHARGE_LIMIT_BACKENDS}:
        return None
    if not isinstance(battery, str) or not re.fullmatch(r"BAT[0-9]+", battery):
        return None
    if any(isinstance(number, bool) or not isinstance(number, int) for number in (end, start)):
        return None
    if not (1 <= end <= 100 and 0 <= start <= 99 and (start == 0 or start < end)):
        return None
    return {"backend": backend, "battery": battery, "end": end, "start": start}


def set_charge_limit(backend: str, battery: str, end: int, start: int) -> dict[str, Any]:
    """Save the charge limit the firmware now holds. Only the shell calls this,
    after the root script has written it; this writes nothing as root."""
    limit = charge_limit_setting({"backend": backend, "battery": battery, "end": end, "start": start})
    if limit is None:
        raise ConfigError("unusable charge limit")
    config = current_config()
    config["chargeLimit"] = limit
    atomic_write(config_path(), config)
    return config


def set_power_profile(source: str, profile: str) -> dict[str, str]:
    """Remember the power profile for a source without switching to it now.

    omarchy-powerprofiles-set switches as it saves, so the panel uses it for
    the source in use and this for the other one. Omarchy applies the saved
    profile itself when the power source changes.
    """
    if source not in SOURCES or profile not in POWER_PROFILES:
        raise ConfigError("unknown power source or profile")
    atomic_write_text(power_profile_state_dir() / source, profile + "\n")
    return {"source": source, "profile": profile}


def omarchy_command(name: str) -> str | None:
    """An Omarchy command on PATH (OMAPOWERPLAN_OMARCHY_COMMAND_PATH replaces PATH)."""
    return shutil.which(name, path=os.environ.get("OMAPOWERPLAN_OMARCHY_COMMAND_PATH"))


def omarchy_probe(name: str) -> bool | None:
    """Run an Omarchy check command: True or False, or None when it is missing."""
    command = omarchy_command(name)
    if not command:
        return None
    try:
        return subprocess.run([command], check=False, capture_output=True, timeout=10).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return None


def hibernate_diagnostics() -> dict[str, Any]:
    """Report safe, read-only checks for common hibernation prerequisites."""
    issues: list[str] = []

    power_state_path = diagnostic_path("OMAPOWERPLAN_POWER_STATE_PATH", "/sys/power/state")
    resume_path = diagnostic_path("OMAPOWERPLAN_POWER_RESUME_PATH", "/sys/power/resume")
    swaps_path = diagnostic_path("OMAPOWERPLAN_PROC_SWAPS_PATH", "/proc/swaps")
    meminfo_path = diagnostic_path("OMAPOWERPLAN_PROC_MEMINFO_PATH", "/proc/meminfo")
    lockdown_path = diagnostic_path(
        "OMAPOWERPLAN_LOCKDOWN_PATH", "/sys/kernel/security/lockdown"
    )
    efi_path = diagnostic_path("OMAPOWERPLAN_EFI_PATH", "/sys/firmware/efi")

    try:
        kernel_hibernate = "disk" in power_state_path.read_text(encoding="utf-8").split()
    except (OSError, UnicodeError):
        kernel_hibernate = False
    if not kernel_hibernate:
        issues.append("The kernel does not advertise hibernation support.")

    memory_kib = 0
    try:
        for line in meminfo_path.read_text(encoding="utf-8").splitlines():
            if line.startswith("MemTotal:"):
                memory_kib = int(line.split()[1])
                break
    except (OSError, UnicodeError, ValueError, IndexError):
        pass

    suitable_swap_kib = 0
    try:
        lines = swaps_path.read_text(encoding="utf-8").splitlines()[1:]
        for line in lines:
            fields = line.split()
            if len(fields) >= 3 and not fields[0].startswith("/dev/zram"):
                suitable_swap_kib += int(fields[2])
    except (OSError, UnicodeError, ValueError):
        pass
    if suitable_swap_kib == 0:
        issues.append(
            "No disk-backed swap is active. Configure a swap file or partition "
            "large enough for hibernation; zram alone cannot store the image."
        )
    # A swap area sized to RAM can still read a little short: the swap header
    # takes a page, and MemTotal moves by a few pages between kernels. Allow 1%.
    elif memory_kib and suitable_swap_kib < memory_kib * 0.99:
        issues.append(
            "Disk-backed swap is smaller than RAM. Hibernation may need a larger "
            "swap area when memory use is high."
        )

    try:
        resume_value = resume_path.read_text(encoding="utf-8").strip()
    except (OSError, UnicodeError):
        resume_value = ""
    resume_configured = bool(resume_value and resume_value != "0:0")
    efi_available = efi_path.is_dir()
    if not resume_configured and not efi_available:
        issues.append(
            "No kernel resume device is configured and EFI resume discovery is unavailable."
        )

    lockdown_mode = "unknown"
    try:
        lockdown = lockdown_path.read_text(encoding="utf-8")
        selected = re.search(r"\[([^]]+)]", lockdown)
        lockdown_mode = selected.group(1) if selected else lockdown.strip() or "unknown"
    except (OSError, UnicodeError):
        pass
    if lockdown_mode == "confidentiality":
        issues.append("Kernel lockdown confidentiality mode can prevent hibernation.")

    if not issues:
        issues.append(
            "The basic checks passed, but logind still reports hibernation as unavailable. "
            "Check system logs and firmware support."
        )

    # One reason the panel can explain. Omarchy turns hibernation off while
    # Secure Boot is on: the kernel's lockdown then drops "disk" from the states.
    image_size_path = diagnostic_path("OMAPOWERPLAN_POWER_IMAGE_SIZE_PATH", "/sys/power/image_size")
    sleep_disabled_path = diagnostic_path(
        "OMAPOWERPLAN_SLEEP_DISABLED_PATH", "/etc/systemd/sleep.conf.d/omarchy-sleep-disabled.conf"
    )
    if sleep_disabled_path.exists():
        reason = "sleep-disabled"
    elif not image_size_path.exists() or omarchy_probe("omarchy-hw-aarch64-apple"):
        reason = "unsupported"
    elif not kernel_hibernate:
        reason = "secure-boot" if lockdown_mode in ("integrity", "confidentiality") else "unsupported"
    else:
        set_up = omarchy_probe("omarchy-hibernation-available")
        if set_up is None:
            set_up = (suitable_swap_kib > 0 and suitable_swap_kib >= memory_kib * 0.99
                      and (resume_configured or efi_available))
        reason = "blocked" if set_up else "not-set-up"
    setup = reason == "not-set-up" and bool(
        omarchy_command("omarchy-hibernation-setup")
        and omarchy_command("omarchy-launch-floating-terminal-with-presentation")
    )

    return {
        "kernelHibernate": kernel_hibernate,
        "memoryKiB": memory_kib,
        "suitableSwapKiB": suitable_swap_kib,
        "resumeConfigured": resume_configured,
        "efiAvailable": efi_available,
        "lockdownMode": lockdown_mode,
        "reason": reason,
        "setup": setup,
        "issues": issues,
        "summary": " ".join(issues),
    }


def removable_gpus() -> list[str]:
    """The kernel marks PCI devices behind Thunderbolt/USB4 external ports as
    removable, which identifies eGPUs without depending on bus numbers."""
    drm = diagnostic_path("OMAPOWERPLAN_DRM_CLASS_PATH", "/sys/class/drm")
    try:
        cards = sorted(drm.glob("card*/device/removable"))
    except OSError:
        return []
    found = []
    for removable in cards:
        try:
            if removable.read_text(encoding="utf-8").strip() == "removable":
                found.append(removable.parent.parent.name)
        except OSError:
            continue
    return found


def sleep_action(hibernate_after_sleep: bool, gpus: list[str]) -> str:
    """eGPUs can hang or reset the machine when resuming from hibernation, so
    skip the timed hibernate while one is attached."""
    return "suspend-then-hibernate" if hibernate_after_sleep and not gpus else "suspend"


def blocking_sleep_inhibitors() -> list[str]:
    """Name the inhibitors that hold a blocking lock on sleep.

    Both `block` and `block-weak` count. logind lets the owner of a block-weak
    lock override it, which suits a suspend the user asks for, but not one an
    idle timer decides. A keep-awake toggle can then hold off idle sleep with a
    block-weak lock and still let the user suspend by hand. A full block lock
    makes that ask for an administrator password on systemd 257 and later.
    If logind cannot be asked, nothing is held off.
    """
    override = os.environ.get("OMAPOWERPLAN_INHIBITORS_PATH")
    try:
        if override:
            text = Path(override).read_text(encoding="utf-8")
        else:
            text = subprocess.run(
                ["busctl", "--system", "--json=short", "call", "org.freedesktop.login1",
                 "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "ListInhibitors"],
                check=True,
                capture_output=True,
                text=True,
                timeout=2,
            ).stdout
        inhibitors = json.loads(text)["data"][0]
    except (OSError, UnicodeError, ValueError, KeyError, IndexError, TypeError,
            subprocess.SubprocessError):
        return []

    held = []
    for entry in inhibitors if isinstance(inhibitors, list) else []:
        if not isinstance(entry, list) or len(entry) < 4:
            continue
        what, who, why, mode = (str(field) for field in entry[:4])
        if "sleep" in what.split(":") and mode in ("block", "block-weak"):
            held.append(f"{who} ({why})")
    return held


def request_sleep(hibernate_after_sleep: bool, idle: bool = False) -> int:
    # Only the idle timer backs off. A lid close is an explicit request, and
    # logind ignores sleep inhibitors for it too (LidSwitchIgnoreInhibited).
    if idle:
        held = blocking_sleep_inhibitors()
        if held:
            print(f"omapowerplan: idle sleep held off by {'; '.join(held)}", file=sys.stderr)
            return 1
    gpus = removable_gpus()
    action = sleep_action(hibernate_after_sleep, gpus)
    if hibernate_after_sleep and gpus:
        print(
            f"omapowerplan: removable GPU attached ({', '.join(gpus)}); suspending without hibernation",
            file=sys.stderr,
        )
    systemctl = os.environ.get("OMAPOWERPLAN_SYSTEMCTL", "systemctl")
    # The one command without a timeout: the request must not be cut while
    # the computer goes to sleep, and polkit may ask for a password first.
    return subprocess.run([systemctl, action], check=False).returncode


def configure_hibernate(value: int, on_ac: bool = True) -> None:
    """Set systemd's suspend-then-hibernate delay.

    systemd owns the RTC wake alarm needed while the computer is suspended, so
    this drop-in is necessarily system-wide. The panel does this through pkexec
    with Model.js's fixed sleepConfigScript, which runs only the system's own
    tools; this development command does the same steps in the same order and
    never redirects its privileged write through the environment. Sandman's
    drop-in is removed only once the new setting is in place, so a failed
    write leaves the old one in force.
    """
    path = systemd_sleep_config_path()
    if os.geteuid() != 0:
        raise ConfigError("administrator authorization is required to change the hibernate delay")
    try:
        if value == 0:
            path.unlink(missing_ok=True)
        else:
            atomic_write_text(
                path,
                "[Sleep]\n"
                f"HibernateDelaySec={value}s\n"
                f"HibernateOnACPower={'yes' if on_ac else 'no'}\n",
            )
        for name in LEGACY_SLEEP_CONFIG_NAMES:
            (path.parent / name).unlink(missing_ok=True)
    except OSError as error:
        raise ConfigError(f"Could not update {path}: {error}") from error


def set_lid(value: str, source: str = "default", current: str = "ac") -> dict[str, Any]:
    return save_setting("lid", value, source, current)


def set_keyboard(value: int | str, source: str = "default", current: str = "ac") -> dict[str, Any]:
    return save_setting("keyboard", value, source, current)


def keyboard_in_use(config: dict[str, Any], source: str, current: str) -> bool:
    """Whether a change to a source's keyboard light is to the one in use,
    and so is set at once: also when picked again, after the keys changed the
    light. A change to the other source leaves the light alone."""
    return source == current or (source not in SOURCES and "keyboard" not in config[current])


def leds_dir() -> Path:
    return Path(os.environ.get("OMAPOWERPLAN_LEDS_PATH", "/sys/class/leds"))


def keyboard_light() -> dict[str, Any]:
    """The keyboard backlight Omarchy's brightness keys drive: the first
    *kbd_backlight* LED, as omarchy-brightness-keyboard picks it, and its top
    step. Reading it needs no root."""
    try:
        entries = sorted(leds_dir().glob("*kbd_backlight*"))
    except OSError:
        entries = []
    top = read_attribute(entries[0] / "max_brightness") if entries else None
    if top is None or not top.isdigit() or int(top) == 0:
        return {"device": None, "max": 0}
    return {"device": entries[0].name, "max": int(top)}


def keyboard_level(percent: int, top: int) -> int:
    """The device's step for a level in percent: the nearest, but never 0 for
    a level above 0, so Low on a keyboard with few steps is not off. Model.js
    keyboardLevel names the same step."""
    if percent <= 0 or top < 1:
        return 0
    return max(1, min(top, math.floor(percent * top / 100 + 0.5)))


def keyboard_restore_path(device: str) -> Path:
    """Where omarchy-brightness-keyboard keeps the level to bring back after
    the lock screen blanked the light, under a lock file next to it."""
    runtime = os.environ.get("XDG_RUNTIME_DIR") or "/tmp"
    return Path(runtime) / f"omarchy-brightness-keyboard-{device}"


def hold_lock(descriptor: int, seconds: float = 2.0) -> bool:
    """Omarchy holds the lock only while it blanks or restores the light;
    give up rather than hold up the settings queue behind it."""
    deadline = time.monotonic() + seconds
    while True:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.05)
        except OSError:
            return False


def apply_keyboard_light(value: Any) -> str:
    """Set the keyboard light to a level in percent; leave it when unchanged.

    The lock screen blanks the light with omarchy-brightness-keyboard, which
    saves the level and sets it back on wake. Set now, the wake would undo the
    level, or the light would come on under the blanked lock. So while a
    level is saved, change that instead, under the same lock.
    """
    if keyboard_value(value) in (None, KEYBOARD_UNCHANGED):
        return "unchanged"
    light = keyboard_light()
    device = light["device"]
    if not device:
        return "none"
    level = keyboard_level(int(value), light["max"])
    saved = keyboard_restore_path(device)
    try:
        lock = os.open(f"{saved}.lock", os.O_WRONLY | os.O_CREAT | os.O_CLOEXEC, 0o644)
    except OSError as error:
        print(f"omapowerplan: keyboard light not set: {error}", file=sys.stderr)
        return "failed"
    try:
        if not hold_lock(lock):
            print("omapowerplan: keyboard light not set: its brightness is busy", file=sys.stderr)
            return "busy"
        try:
            blanked = saved.stat().st_size > 0
        except OSError:
            blanked = False
        if blanked:
            try:
                atomic_write_text(saved, f"{level}\n")
            except OSError as error:
                print(f"omapowerplan: keyboard light not set: {error}", file=sys.stderr)
                return "failed"
            print(f"omapowerplan: keyboard light {level} of {light['max']} once the lock screen wakes",
                  file=sys.stderr)
            return "on-wake"
        brightnessctl = os.environ.get("OMAPOWERPLAN_BRIGHTNESSCTL", "brightnessctl")
        try:
            completed = subprocess.run([brightnessctl, "-d", device, "set", str(level)],
                                       check=False, capture_output=True, timeout=5)
        except (OSError, subprocess.SubprocessError) as error:
            print(f"omapowerplan: keyboard light not set: {error}", file=sys.stderr)
            return "failed"
        if completed.returncode != 0:
            print("omapowerplan: keyboard light not set: brightnessctl failed", file=sys.stderr)
            return "failed"
        print(f"omapowerplan: keyboard light {level} of {light['max']}", file=sys.stderr)
        return "set"
    finally:
        os.close(lock)


def timeout(raw: str) -> int:
    """Accept 0 (Off) or a positive timeout no larger than MAX_TIMEOUT.

    Rejecting out-of-range values here keeps a bad number from reaching the
    QML side, where the sleep timer multiplies seconds by 1000 into a 32-bit
    int and would overflow past roughly 24 days.
    """
    try:
        value = int(raw)
    except ValueError:
        raise argparse.ArgumentTypeError(f"{raw!r} is not a whole number of seconds")
    if value < 0:
        raise argparse.ArgumentTypeError("timeout cannot be negative")
    if value > MAX_TIMEOUT:
        raise argparse.ArgumentTypeError(f"timeout cannot exceed {MAX_TIMEOUT} seconds")
    return value


def hibernate_argument(raw: str) -> int | str:
    return HIBERNATE_LOW_BATTERY if raw == HIBERNATE_LOW_BATTERY else timeout(raw)


def keyboard_argument(raw: str) -> int | str:
    """unchanged, off, or a whole percent from 0 (off) to 100."""
    if raw == KEYBOARD_UNCHANGED:
        return KEYBOARD_UNCHANGED
    if raw == "off":
        return 0
    if not raw.isdigit() or int(raw) > 100:
        raise argparse.ArgumentTypeError(f"{raw!r} is not {KEYBOARD_UNCHANGED}, off or a percentage from 0 to 100")
    return int(raw)


def add_source_arguments(command: argparse.ArgumentParser) -> None:
    command.add_argument("--source", choices=("default", *SOURCES), default="default",
                         help="change the default, or only what applies on one power source")
    command.add_argument("--current", choices=SOURCES,
                         help="the power source in use (asked from UPower when left out)")


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(description=__doc__)
    commands = result.add_subparsers(dest="command", required=True)
    commands.add_parser("init")
    commands.add_parser("get")
    commands.add_parser("diagnose-hibernate")
    commands.add_parser("line-power", help="whether the kernel sees a charger")
    commands.add_parser("charge-limit", help="the battery's charge thresholds, as the kernel reports them, "
                        "and the backend that can change them")
    commands.add_parser("upower-policy", help="when UPower acts on a critical battery, and how")
    commands.add_parser("lid-policy", help="what closing the lid does when Omapowerplan leaves it to the system")
    commands.add_parser("keyboard-light", help="the keyboard backlight and its top step")
    apply = commands.add_parser("apply")
    apply.add_argument("--current", choices=SOURCES)
    for key in TIMEOUT_KEYS:
        setter = commands.add_parser(f"set-{key}")
        setter.add_argument("seconds", type=timeout)
        add_source_arguments(setter)
    hibernate = commands.add_parser("set-hibernate")
    hibernate.add_argument("seconds", type=hibernate_argument,
                           help=f"seconds of sleep before hibernating, 0 for Off, or {HIBERNATE_LOW_BATTERY}")
    add_source_arguments(hibernate)
    check = commands.add_parser("hibernate-check",
                                help="compare systemd's sleep settings with the plan")
    check.add_argument("--battery", choices=("yes", "no"), default="yes")
    inherit = commands.add_parser("inherit", help="let a power source follow the default again")
    inherit.add_argument("key", choices=(*TIMEOUT_KEYS, "hibernate", "lid", "keyboard"))
    inherit.add_argument("--source", choices=SOURCES, required=True)
    inherit.add_argument("--current", choices=SOURCES)
    configure_hibernate_parser = commands.add_parser("configure-hibernate")
    configure_hibernate_parser.add_argument("seconds", type=timeout)
    configure_hibernate_parser.add_argument("--on-ac", choices=("yes", "no"), default="yes")
    lid = commands.add_parser("set-lid")
    lid.add_argument("action", choices=LID_ACTIONS)
    add_source_arguments(lid)
    keyboard = commands.add_parser("set-keyboard", help="the keyboard light on a power source")
    keyboard.add_argument("level", type=keyboard_argument,
                          help=f"a percentage, 0 or off for off, or {KEYBOARD_UNCHANGED} to leave it alone")
    add_source_arguments(keyboard)
    rule = commands.add_parser("set-battery-rule", help="what to do when the battery runs low, or charges up")
    rule.add_argument("kind", choices=tuple(BATTERY_ACTIONS))
    rule.add_argument("--level", type=int)
    rule.add_argument("--action")
    limit = commands.add_parser("set-charge-limit", help="save the charge limit the firmware was set to")
    limit.add_argument("end", type=int)
    limit.add_argument("start", type=int)
    limit.add_argument("--backend", required=True)
    limit.add_argument("--battery", required=True)
    profile = commands.add_parser("set-power-profile")
    profile.add_argument("source", choices=SOURCES)
    profile.add_argument("profile", choices=POWER_PROFILES)
    sleep_now = commands.add_parser("sleep")
    sleep_now.add_argument("--hibernate-after", action="store_true")
    sleep_now.add_argument("--idle", action="store_true",
                           help="requested by the idle timer: back off while a sleep inhibitor is held")
    sleep_log = commands.add_parser("sleep-log", help="note the battery going into and coming out of a sleep")
    sleep_log.add_argument("step", choices=("begin", "wake", "end", "recover", "told", "show"))
    sleep_log.add_argument("--on-battery", choices=("yes", "no"),
                           help="the service's power source, used when the kernel shows no charger")
    sleep_log.add_argument("--final", action="store_true",
                           help="end: take the battery reading even if it has not moved yet")
    sleep_log.add_argument("--at", type=float, help="when it happened, in seconds since the epoch (default: now)")
    commands.add_parser("test-hibernate", help="hibernate now, to see that this computer comes back from it")
    return result


def power_supply_dir() -> Path:
    return Path(os.environ.get("OMAPOWERPLAN_POWER_SUPPLY_PATH", "/sys/class/power_supply"))


def read_attribute(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8").strip()
    except OSError:
        return None


def line_power() -> dict[str, Any]:
    """Whether the kernel sees a charger, independent of UPower.

    UPower only learns about a charger from the kernel's change events, and
    some firmware sends none when the charger is pulled while the computer is
    asleep. Reading `online` asks the firmware again.
    """
    states = []
    try:
        entries = sorted(power_supply_dir().iterdir())
    except OSError:
        entries = []
    for entry in entries:
        if read_attribute(entry / "type") not in LINE_POWER_TYPES:
            continue
        # A device's own charger (a mouse, a headset) does not power the computer.
        if read_attribute(entry / "scope") == "Device":
            continue
        online = read_attribute(entry / "online")
        if online is None or not online.isdigit():
            continue
        states.append(int(online) > 0)
    return {"known": bool(states), "online": any(states)}


def threshold(entry: Path, names: tuple[str, ...]) -> int | None:
    for name in names:
        value = read_attribute(entry / name)
        if value is not None:
            return int(value) if value.isdigit() else None
    return None


def module_dir() -> Path:
    return Path(os.environ.get("OMAPOWERPLAN_SYS_MODULE_PATH", "/sys/module"))


def charge_limit_backend(entry: Path) -> dict[str, Any] | None:
    """The backend that can change this battery's thresholds, or None."""
    for backend in CHARGE_LIMIT_BACKENDS:
        if not (module_dir() / backend["module"]).is_dir():
            continue
        if any((entry / name).is_file() for name in backend["end"]):
            return backend
    return None


def upower_owns_thresholds(battery: str) -> bool:
    """Whether UPower sets this battery's thresholds as percentages.

    Omarchy's Battery saver switch then has UPower write them, so a second
    writer would fight it. UPower's ChargeThresholdSettingsSupported has a bit
    for the start (1) and the end (2); a firmware charge mode alone is 4.
    OMAPOWERPLAN_UPOWER_THRESHOLD_SETTINGS stands in for UPower in tests.
    """
    raw = os.environ.get("OMAPOWERPLAN_UPOWER_THRESHOLD_SETTINGS")
    if raw is None:
        try:
            completed = subprocess.run(
                ["busctl", "get-property", "org.freedesktop.UPower",
                 f"/org/freedesktop/UPower/devices/battery_{battery}", "org.freedesktop.UPower.Device",
                 "ChargeThresholdSupported", "ChargeThresholdSettingsSupported"],
                check=False, capture_output=True, text=True, timeout=5,
            )
        except (OSError, subprocess.SubprocessError):
            return False
        lines = completed.stdout.splitlines()
        if completed.returncode != 0 or len(lines) < 2 or lines[0].strip() != "b true":
            return False
        raw = lines[1].strip().removeprefix("u ")
    return raw.isdigit() and int(raw) & 3 != 0


def charge_limit() -> dict[str, Any]:
    """The battery's charge thresholds as the kernel reports them.

    UPower (and so Omarchy) cannot always tell: on a ThinkPad whose driver
    only has the older attribute names it sees just an on/off firmware mode,
    though the firmware holds a percentage. 0 and 100 mean no limit.

    end and start are the limit to show (None for none); actual holds the
    thresholds as they are (end 100 and start 0 for none), for changing them.
    backend names the one that can (ChargeLimit.js), startSupported whether
    the battery has a start threshold, and upower whether UPower manages them.
    """
    try:
        entries = sorted(power_supply_dir().iterdir())
    except OSError:
        entries = []
    for entry in entries:
        if read_attribute(entry / "type") != "Battery" or read_attribute(entry / "scope") == "Device":
            continue
        end = threshold(entry, ("charge_control_end_threshold", "charge_stop_threshold"))
        if end is None:
            continue
        start = threshold(entry, ("charge_control_start_threshold", "charge_start_threshold"))
        limited = 0 < end < 100
        backend = charge_limit_backend(entry)
        return {
            "battery": entry.name,
            "end": end if limited else None,
            "start": start if limited and start is not None and 0 < start < end else None,
            "actual": {"end": end if limited else 100, "start": start or 0},
            "backend": backend["id"] if backend else None,
            "startSupported": bool(backend) and any((entry / name).is_file() for name in backend["start"]),
            "upower": bool(backend) and upower_owns_thresholds(entry.name),
        }
    return {"battery": None, "end": None, "start": None, "actual": None, "backend": None,
            "startSupported": False, "upower": False}


UPOWER_DROP_IN = re.compile(r"^[0-9][0-9]-[A-Za-z0-9_-]*\.conf$")


def upower_conf_dir() -> Path:
    return Path(os.environ.get("OMAPOWERPLAN_UPOWER_CONF_DIR", "/etc/UPower"))


def upower_critical_action() -> str:
    """The action UPower takes on a critical battery ("PowerOff", "Hibernate",
    "HybridSleep", "Sleep", ...), as UPower resolves it, or "" if unknown."""
    override = os.environ.get("OMAPOWERPLAN_UPOWER_CRITICAL_ACTION")
    if override is not None:
        return override
    try:
        completed = subprocess.run(
            ["busctl", "--json=short", "call", "org.freedesktop.UPower", "/org/freedesktop/UPower",
             "org.freedesktop.UPower", "GetCriticalAction"],
            capture_output=True, text=True, timeout=5, check=False)
        data = json.loads(completed.stdout).get("data") if completed.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired, ValueError, AttributeError):
        return ""
    return str(data[0]) if isinstance(data, list) and data and isinstance(data[0], str) else ""


def upower_policy() -> dict[str, Any]:
    """When UPower acts on its own: UPower.conf, then its drop-ins in name
    order (later files win), and the action it resolves to."""
    base = upower_conf_dir()
    files = [base / "UPower.conf"]
    try:
        files += sorted(path for path in (base / "UPower.conf.d").iterdir() if UPOWER_DROP_IN.match(path.name))
    except OSError:
        pass
    settings: dict[str, str] = {}
    for path in files:
        parser = configparser.ConfigParser(strict=False, interpolation=None)
        parser.optionxform = str  # type: ignore[assignment,method-assign]
        try:
            parser.read_string(path.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, configparser.Error):
            continue
        if parser.has_section("UPower"):
            settings.update(parser["UPower"])

    def number(key: str, default: float) -> float:
        try:
            value = float(settings.get(key, default))
        except ValueError:
            return default
        return value if value >= 0 else default

    return {
        "usePercentage": settings.get("UsePercentageForPolicy", "true").strip().lower() != "false",
        "percentageAction": number("PercentageAction", 2.0),
        "timeAction": int(number("TimeAction", 120)),
        "action": upower_critical_action(),
    }


def logind_lid_settings() -> dict[str, str]:
    """logind's HandleLidSwitch* settings ("suspend", "ignore", ...), "" when unknown."""
    override = os.environ.get("OMAPOWERPLAN_LOGIND_LID")
    if override is not None:
        try:
            data = json.loads(override)
        except ValueError:
            data = {}
        return {key: str(data.get(key, "")) for key in ("battery", "ac", "docked")}
    names = {"battery": "HandleLidSwitch", "ac": "HandleLidSwitchExternalPower", "docked": "HandleLidSwitchDocked"}
    settings = {}
    for key, name in names.items():
        try:
            completed = subprocess.run(
                ["busctl", "--json=short", "get-property", "org.freedesktop.login1", "/org/freedesktop/login1",
                 "org.freedesktop.login1.Manager", name],
                capture_output=True, text=True, timeout=5, check=False)
            value = json.loads(completed.stdout).get("data") if completed.returncode == 0 else ""
        except (OSError, subprocess.TimeoutExpired, ValueError, AttributeError):
            value = ""
        settings[key] = value if isinstance(value, str) else ""
    return settings


def lid_policy() -> dict[str, Any]:
    """What closing the lid does when Omapowerplan leaves it to the system: logind's
    action per case, and whether Omarchy's lid script locks first (it does,
    unless passwordless login is on)."""
    settings = logind_lid_settings()
    # logind uses HandleLidSwitch on external power too, unless that is set.
    settings["ac"] = settings["ac"] or settings["battery"]
    command = omarchy_command("omarchy-setup-security-passwordless-login")
    passwordless = False
    if command:
        try:
            passwordless = subprocess.run([command, "--active"], capture_output=True, timeout=5,
                                          check=False).returncode == 0
        except (OSError, subprocess.TimeoutExpired):
            passwordless = False
    return {**settings, "locks": not passwordless}


def exit_on_terminate() -> None:
    """End the helper through Python's own exit on SIGTERM.

    The shell runs the helper under a time limit (TimeLimit.js), which stops
    it with SIGTERM. Exiting this way runs the `finally` blocks, so a write cut
    off midway removes its temporary file (atomic_write_text).
    """
    signal.signal(signal.SIGTERM, lambda signum, _frame: sys.exit(128 + signum))


# ---------- What a sleep costs ----------
# The service notes the battery going into every sleep and coming out of it,
# whoever started it, on logind's PrepareForSleep. The notes live in the
# plugin's own state file: the last sleeps, and the one under way.
SLEEP_LOG_LIMIT = 20
# Shorter sleeps get no rate: the battery reports its charge in steps too
# coarse to tell from a few minutes.
SLEEP_RATE_MIN_SECONDS = 30 * 60
# A reading that has not moved since going in counts as stale only after a
# sleep long enough to cost something.
SLEEP_STALE_MIN_SECONDS = 10 * 60
# A level that rose more than this "on battery" had a charger in for a while.
SLEEP_RISE_TOLERANCE = 0.5
# A shell that came back this soon after waking can still take the reading
# for the sleep it missed.
SLEEP_RECOVER_SECONDS = 120
# systemd-sleep's journal messages as each sleep operation starts and ends,
# and how far outside logind's two announcements they may fall.
SLEEP_START_MESSAGE_ID = "6bbd95ee977941e497c48be27c254128"
SLEEP_STOP_MESSAGE_ID = "8811e6df2a8e40f58a94cea26f8ebf14"
SLEEP_JOURNAL_SLACK = 10


def sleep_log_path() -> Path:
    override = os.environ.get("OMAPOWERPLAN_SLEEP_LOG_PATH")
    if override:
        return Path(override).expanduser()
    state = os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local/state")
    return Path(state) / "omapowerplan/sleep.json"


def boot_id() -> str:
    """This boot's id. Hibernation restores it with the rest of the kernel; a
    computer that started fresh has a new one."""
    path = diagnostic_path("OMAPOWERPLAN_BOOT_ID_PATH", "/proc/sys/kernel/random/boot_id")
    return read_attribute(path) or ""


def read_number(path: Path) -> int | None:
    value = read_attribute(path)
    return int(value) if value is not None and value.isdigit() else None


def battery_reading() -> dict[str, Any] | None:
    """The batteries' charge now, as the kernel reports it: UPower's own level
    lags behind for a while after waking. The raw sample tells a reading
    that has not moved since an earlier one."""
    readings: list[tuple[str, int, int]] = []
    try:
        entries = sorted(power_supply_dir().iterdir())
    except OSError:
        entries = []
    for entry in entries:
        if read_attribute(entry / "type") != "Battery" or read_attribute(entry / "scope") == "Device":
            continue
        if read_attribute(entry / "present") == "0":
            continue
        for unit in ("energy", "charge"):
            now, full = read_number(entry / f"{unit}_now"), read_number(entry / f"{unit}_full")
            if now is not None and full:
                readings.append((unit, now, full))
                break
        else:
            capacity = read_number(entry / "capacity")
            if capacity is not None:
                readings.append(("capacity", capacity, 100))
    if not readings:
        return None
    units = {unit for unit, _, _ in readings}
    if len(units) == 1:
        percent = sum(now for _, now, _ in readings) / sum(full for _, _, full in readings) * 100
    else:
        percent = sum(now / full * 100 for _, now, full in readings) / len(readings)
    energy = sum(now for _, now, _ in readings) / 1e6 if units == {"energy"} else None
    return {
        "percent": round(min(percent, 100.0), 2),
        "energy": round(energy, 3) if energy is not None else None,
        "sample": [now for _, now, _ in readings],
    }


def on_battery_now(fallback: bool | None) -> bool | None:
    """Whether the computer runs on battery, by the kernel's chargers, which
    it reads again on waking; the service's answer when it shows none."""
    power = line_power()
    return not power["online"] if power["known"] else fallback


def sleep_journal(since: float, until: float) -> list[dict[str, Any]]:
    """systemd-sleep's messages as each sleep operation started and ended,
    oldest first. Empty when the journal has none: it cannot be read (not in
    the wheel or systemd-journal group), or has been rotated away."""
    override = os.environ.get("OMAPOWERPLAN_JOURNAL_PATH")
    try:
        if override:
            text = Path(override).read_text(encoding="utf-8")
        else:
            text = subprocess.run(
                ["journalctl", "--no-pager", "--quiet", "--output=json",
                 f"--since=@{int(since)}", f"--until=@{int(until) + 1}",
                 f"MESSAGE_ID={SLEEP_START_MESSAGE_ID}", f"MESSAGE_ID={SLEEP_STOP_MESSAGE_ID}"],
                check=False, capture_output=True, text=True, timeout=10,
            ).stdout
    except (OSError, UnicodeError, subprocess.SubprocessError):
        return []
    events = []
    for line in text.splitlines():
        try:
            entry = json.loads(line)
            time_us = int(entry["__REALTIME_TIMESTAMP"])
            priority = int(entry.get("PRIORITY", 6))
        except (ValueError, KeyError, TypeError, AttributeError):
            continue
        message_id = entry.get("MESSAGE_ID")
        if message_id not in (SLEEP_START_MESSAGE_ID, SLEEP_STOP_MESSAGE_ID):
            continue
        message = entry.get("MESSAGE") if isinstance(entry.get("MESSAGE"), str) else ""
        # "Performing sleep operation 'hibernate'...": the step that runs, where
        # SLEEP= can name the whole of suspend-then-hibernate.
        named = re.search(r"'([a-z-]+)'", message)
        events.append({
            "time": time_us / 1e6,
            "start": message_id == SLEEP_START_MESSAGE_ID,
            "operation": named.group(1) if named else str(entry.get("SLEEP") or ""),
            # A sleep that failed is logged as an error.
            "failed": message_id == SLEEP_STOP_MESSAGE_ID and priority <= 3,
            "message": message,
        })
    return sorted(events, key=lambda event: event["time"])


def failure_reason(message: str) -> str:
    """The cause in systemd-sleep's "Failed to put system to sleep. System
    resumed again: <cause>"."""
    cause = message.rsplit(": ", 1)[-1] if ": " in message else message
    return cause.strip().rstrip(".")


def sleep_phases(events: list[dict[str, Any]], start: float, end: float) -> dict[str, Any]:
    """How the computer slept between logind's two announcements.

    kind: "light" (suspend; hybrid sleep too, which stays in memory unless the
    power runs out), "hibernate", "both" (suspend-then-hibernate that went on
    to hibernate, at hibernatedAt), or "unknown" when the journal says
    nothing. A step counts only if it did not fail: when hibernating fails,
    systemd suspends again. slept is False when every step failed.
    """
    inside = [event for event in events
              if start - SLEEP_JOURNAL_SLACK <= event["time"] <= end + SLEEP_JOURNAL_SLACK]
    steps = []
    for index, event in enumerate(inside):
        if not event["start"]:
            continue
        stop = next((later for later in inside[index + 1:] if not later["start"]), None)
        steps.append((event["operation"], event["time"], stop is None or not stop["failed"]))
    done = [(operation, time) for operation, time, ok in steps if ok]
    hibernated = next((time for operation, time in done if operation == "hibernate"), None)
    light = any(operation in ("suspend", "hybrid-sleep") for operation, _ in done)
    if not steps:
        kind = "unknown"
    elif hibernated is not None:
        kind = "both" if light else "hibernate"
    else:
        kind = "light"
    failures = [event for event in inside if not event["start"] and event["failed"]]
    return {
        "kind": kind,
        "hibernatedAt": round(hibernated) if hibernated is not None and light else None,
        "slept": not steps or bool(done),
        "failure": failure_reason(failures[-1]["message"]) if failures else None,
    }


def sleep_power(before: bool | None, after: bool | None, rose: bool) -> str:
    """Where the power came from during a sleep, as far as its two ends tell:
    "battery" or "ac" throughout, "plugged-in" or "unplugged" on the way,
    "mixed" when a level that rose on battery shows a charger in for a
    while, or "unknown"."""
    if before is None or after is None:
        return "unknown"
    if before and after:
        return "mixed" if rose else "battery"
    if not before and not after:
        return "ac"
    return "plugged-in" if before else "unplugged"


def number_or_none(value: Any) -> float | None:
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def sleep_record(pending: dict[str, Any], end: float, reading: dict[str, Any] | None,
                 phases: dict[str, Any]) -> dict[str, Any]:
    """One sleep: its two ends, the battery level at each (None when not
    taken), where the power came from, how it slept, and the rate in % an
    hour (and watts) over the whole sleep, for one on battery throughout and
    long enough to tell."""
    start = float(pending["start"])
    seconds = max(0.0, end - start)
    before = number_or_none(pending.get("percent"))
    after = reading["percent"] if reading else None
    drop = before - after if before is not None and after is not None else None
    wake_on_battery = pending.get("wakeOnBattery")
    power = sleep_power(pending.get("onBattery"), wake_on_battery if isinstance(wake_on_battery, bool) else None,
                        drop is not None and drop < -SLEEP_RISE_TOLERANCE)
    rate = watts = None
    if power == "battery" and drop is not None and seconds >= SLEEP_RATE_MIN_SECONDS:
        hours = seconds / 3600
        rate = round(max(0.0, drop) / hours, 2)
        energy_before = number_or_none(pending.get("energy"))
        energy_after = number_or_none(reading.get("energy")) if reading else None
        if energy_before is not None and energy_after is not None:
            watts = round(max(0.0, energy_before - energy_after) / hours, 2)
    return {
        "start": round(start),
        "end": round(end),
        "from": before,
        "to": after,
        "power": power,
        "kind": phases["kind"],
        "hibernatedAt": phases["hibernatedAt"],
        "rate": rate,
        "watts": watts,
    }


def load_sleep_log() -> dict[str, Any]:
    """The plugin's state file. It is ours alone and only a record, so a
    damaged one starts over."""
    stored = read_json(sleep_log_path(), {})
    pending = stored.get("pending")
    sleeps = stored.get("sleeps")
    test = stored.get("test")
    return {
        "version": 1,
        "pending": pending if isinstance(pending, dict) and number_or_none(pending.get("start")) is not None else None,
        "sleeps": [entry for entry in sleeps if isinstance(entry, dict)][-SLEEP_LOG_LIMIT:]
        if isinstance(sleeps, list) else [],
        "test": test if isinstance(test, dict) and number_or_none(test.get("at")) is not None else None,
    }


def save_sleep_log(log: dict[str, Any]) -> None:
    try:
        atomic_write(sleep_log_path(), log)
    except OSError as error:
        raise ConfigError(f"Could not write {sleep_log_path()}: {error}") from error


def finish_sleep(log: dict[str, Any], reading: dict[str, Any] | None, now: float) -> None:
    """Turn the note going into a sleep into a record, with the battery
    coming out of it (None when it could not be read in time). When the
    service missed the wake-up, the journal tells when it was."""
    pending = log.get("pending")
    log["pending"] = None
    if not pending:
        return
    start = float(pending["start"])
    events = sleep_journal(start - SLEEP_JOURNAL_SLACK, now + SLEEP_JOURNAL_SLACK)
    woke = number_or_none(pending.get("woke"))
    if woke is None:
        woke = next((event["time"] for event in events
                     if not event["start"] and not event["failed"] and event["time"] >= start), None)
    if woke is None:
        return
    settle_hibernate_test(log, now, events, woke)
    phases = sleep_phases(events, start, woke)
    # Without a battery there is nothing to tell; a sleep that failed never was.
    if number_or_none(pending.get("percent")) is None or not phases["slept"]:
        return
    log["sleeps"] = (log["sleeps"] + [sleep_record(pending, woke, reading, phases)])[-SLEEP_LOG_LIMIT:]


# ---------- Testing hibernation ----------
# A test with no sleep in the journal this long after it is taken as lost:
# systemctl took it, but the computer never went to sleep, or the journal
# cannot be read.
HIBERNATE_TEST_LOST_SECONDS = 120


def hibernate_test_result(test: dict[str, Any], events: list[dict[str, Any]], woke: float) -> dict[str, Any]:
    """What a hibernation test came to, once the computer is back: it
    hibernated and resumed ("resumed", hibernated True), came back with no
    word on it in the journal ("resumed", hibernated None), or did not
    hibernate ("failed", with systemd-sleep's reason when it gave one)."""
    phases = sleep_phases(events, float(test["at"]), woke)
    result = {"at": test["at"], "boot": test.get("boot", ""), "resumedAt": round(woke)}
    if phases["kind"] in ("hibernate", "both"):
        return {**result, "state": "resumed", "hibernated": True}
    if phases["kind"] == "unknown":
        return {**result, "state": "resumed", "hibernated": None}
    return {**result, "state": "failed", "reason": phases["failure"]}


def settle_hibernate_test(log: dict[str, Any], now: float, events: list[dict[str, Any]] | None = None,
                          woke: float | None = None) -> None:
    """Settle a test still under way once the computer is back from it. The
    wake-up is the sleep's, or else the first systemd-sleep reports after
    the test, failed or not."""
    test = log.get("test")
    if not test or test.get("state") != "pending":
        return
    at = float(test["at"])
    if events is None:
        events = sleep_journal(at - SLEEP_JOURNAL_SLACK, now + SLEEP_JOURNAL_SLACK)
    if woke is None:
        woke = next((event["time"] for event in events if not event["start"] and event["time"] >= at), None)
    if woke is not None and woke >= at:
        log["test"] = {**hibernate_test_result(test, events, woke), "told": False}


def refusal_reason(stderr: str, code: int) -> str:
    """Why systemctl would not hibernate, in its own words, without the
    "Call to Hibernate failed:" in front."""
    lines = [line.strip() for line in stderr.splitlines() if line.strip()]
    if not lines:
        return f"systemctl exited with {code}."
    return re.sub(r"^Call to \w+ failed:\s*", "", lines[-1])


def test_hibernate(now: float) -> dict[str, Any]:
    """Hibernate now, to see that this computer comes back from it. It asks
    the way the plugin asks for every hibernation, systemctl hibernate, so
    the same checks apply. The attempt is noted first: a computer that never
    comes back starts fresh, with another boot id, and the service tells it
    from that when it starts. A refusal is noted with systemctl's reason."""
    log = load_sleep_log()
    test = {"at": round(now, 1), "boot": boot_id(), "state": "pending"}
    log["test"] = test
    save_sleep_log(log)
    systemctl = os.environ.get("OMAPOWERPLAN_SYSTEMCTL", "systemctl")
    try:
        completed = subprocess.run([systemctl, "hibernate"], check=False, capture_output=True, text=True, timeout=60)
        reason = refusal_reason(completed.stderr, completed.returncode) if completed.returncode != 0 else None
    except (OSError, subprocess.SubprocessError) as error:
        reason = str(error)
    if reason is not None:
        log = load_sleep_log()
        log["test"] = {**test, "state": "refused", "reason": reason, "told": False}
        save_sleep_log(log)
    return log


def sleep_log_begin(fallback_on_battery: bool | None, now: float) -> dict[str, Any]:
    """logind announced a sleep: note the battery going in."""
    log = load_sleep_log()
    if log["pending"]:
        # The last wake-up went unseen (the monitor was restarting): keep
        # what the journal can tell of that sleep.
        finish_sleep(log, None, now)
    reading = battery_reading()
    log["pending"] = {
        "start": round(now, 1),
        "boot": boot_id(),
        "onBattery": on_battery_now(fallback_on_battery),
        **({"percent": reading["percent"], "energy": reading["energy"], "sample": reading["sample"]}
           if reading else {}),
    }
    save_sleep_log(log)
    return log


def sleep_log_wake(fallback_on_battery: bool | None, now: float) -> dict[str, Any]:
    """logind announced the wake-up: note when, and whether a charger is in
    now, before one plugged in right after waking can blur it. The battery
    is read later (sleep_log_end)."""
    log = load_sleep_log()
    pending = log["pending"]
    if pending and "woke" not in pending:
        pending["woke"] = round(now, 1)
        pending["wakeOnBattery"] = on_battery_now(fallback_on_battery)
        save_sleep_log(log)
    return log


def sleep_log_end(fallback_on_battery: bool | None, now: float, final: bool) -> dict[str, Any]:
    """Read the battery coming out of the sleep and keep the record. Right
    after waking, a battery can still report the charge it had going in: the
    very same sample after a long sleep on battery is taken for that, and the
    service asks again later (waiting), unless this is its last try. With a
    charger in, a level that holds is no surprise."""
    log = load_sleep_log()
    pending = log["pending"]
    if not pending:
        if log["test"] and log["test"].get("state") == "pending":
            settle_hibernate_test(log, now)
            save_sleep_log(log)
        return {**log, "waiting": False}
    if "woke" not in pending:
        pending["woke"] = round(now, 1)
        pending["wakeOnBattery"] = on_battery_now(fallback_on_battery)
    reading = battery_reading()
    stale = (reading is not None and reading["sample"] == pending.get("sample")
             and pending.get("onBattery") is True and pending.get("wakeOnBattery") is True
             and float(pending["woke"]) - float(pending["start"]) >= SLEEP_STALE_MIN_SECONDS)
    if stale and not final:
        return {**log, "waiting": True}
    finish_sleep(log, reading, now)
    save_sleep_log(log)
    return {**log, "waiting": False}


def sleep_log_told() -> dict[str, Any]:
    """The service has told the test's outcome (a notification): it is not
    told again. An outcome is "told": False from when it is known; tests
    from before that have no "told" and are never told."""
    log = load_sleep_log()
    test = log["test"]
    if test and test.get("told") is False:
        log["test"] = {**test, "told": True}
        save_sleep_log(log)
    return log


def sleep_log_recover(now: float) -> dict[str, Any]:
    """At the service's start: settle a note left by a shell that stopped
    during a sleep or right after it. From another boot, the computer never
    woke up from that sleep: it started fresh (the battery ran out, or it
    did not resume). So did a hibernation test from another boot."""
    log = load_sleep_log()
    original = json.dumps(log, sort_keys=True)
    pending = log["pending"]
    test = log["test"]
    if test and test.get("state") == "pending" and test.get("boot") and test["boot"] != boot_id():
        log["test"] = {**test, "state": "no-resume", "told": False}
    if not pending:
        settle_hibernate_test(log, now)
    elif pending.get("boot") and pending["boot"] != boot_id() and "woke" not in pending:
        log["pending"] = None
        if number_or_none(pending.get("percent")) is not None:
            record = sleep_record(pending, float(pending["start"]), None,
                                  {"kind": "no-resume", "hibernatedAt": None})
            log["sleeps"] = (log["sleeps"] + [{**record, "end": None}])[-SLEEP_LOG_LIMIT:]
    else:
        woke = number_or_none(pending.get("woke"))
        recent = woke is not None and now - woke <= SLEEP_RECOVER_SECONDS
        finish_sleep(log, battery_reading() if recent else None, now)
    test = log["test"]
    if test and test.get("state") == "pending" and now - float(test["at"]) > HIBERNATE_TEST_LOST_SECONDS:
        log["test"] = {**test, "state": "lost", "told": False}
    if json.dumps(log, sort_keys=True) != original:
        save_sleep_log(log)
    return log


def main() -> int:
    args = parser().parse_args()
    if args.command == "sleep":
        return request_sleep(args.hibernate_after, args.idle)
    exit_on_terminate()
    try:
        if args.command == "init":
            config = initialize()
        elif args.command == "get":
            config = current_config()
        elif args.command == "diagnose-hibernate":
            config = hibernate_diagnostics()
        elif args.command == "line-power":
            config = line_power()
        elif args.command == "charge-limit":
            config = charge_limit()
        elif args.command == "upower-policy":
            config = upower_policy()
        elif args.command == "lid-policy":
            config = lid_policy()
        elif args.command == "keyboard-light":
            config = keyboard_light()
        elif args.command == "hibernate-check":
            config = sleep_config_status(current_config(), args.battery == "yes")
        elif args.command == "apply":
            config = apply_source(current_source(args.current))
        elif args.command in ("set-screensaver", "set-display", "set-lock", "set-sleep"):
            config = set_timeout(args.command[4:], args.seconds, args.source,
                                 current_source(args.current))
        elif args.command == "set-hibernate":
            config = set_hibernate(args.seconds, args.source, current_source(args.current))
        elif args.command == "inherit":
            config = inherit_setting(args.key, args.source, current_source(args.current))
        elif args.command == "configure-hibernate":
            configure_hibernate(args.seconds, args.on_ac == "yes")
            config = {"hibernate": args.seconds}
        elif args.command == "set-battery-rule":
            config = set_battery_rule(args.kind, args.level, args.action)
        elif args.command == "set-charge-limit":
            config = set_charge_limit(args.backend, args.battery, args.end, args.start)
        elif args.command == "set-power-profile":
            config = set_power_profile(args.source, args.profile)
        elif args.command == "set-keyboard":
            config = set_keyboard(args.level, args.source, current_source(args.current))
        elif args.command == "sleep-log":
            now = args.at if args.at is not None else time.time()
            fallback = None if args.on_battery is None else args.on_battery == "yes"
            if args.step == "begin":
                config = sleep_log_begin(fallback, now)
            elif args.step == "wake":
                config = sleep_log_wake(fallback, now)
            elif args.step == "end":
                config = sleep_log_end(fallback, now, args.final)
            elif args.step == "recover":
                config = sleep_log_recover(now)
            elif args.step == "told":
                config = sleep_log_told()
            else:
                config = load_sleep_log()
        elif args.command == "test-hibernate":
            config = test_hibernate(time.time())
        else:
            config = set_lid(args.action, args.source, current_source(args.current))
    except ConfigError as error:
        print(f"omapowerplan: {error}", file=sys.stderr)
        return 1
    print(json.dumps(config, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
