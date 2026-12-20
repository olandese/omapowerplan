# Omapowerplan

One battery icon in the Omarchy bar that does the job of two: Omarchy's Power
panel, plus a power plan for the idle timers, the lid and the power profile,
set separately for **on battery** and **plugged in**, the way Windows does it.

<p align="center">
  <img src="preview.png" alt="The Omapowerplan panel: battery, power profile and the pinned battery history, with Battery saver, the power plan and the battery rules folded to one line each" width="420">
</p>

- **Battery:** charge, time left, health, the last 24 hours and the charge
  limit, as in Omarchy's own Power panel. On a ThinkPad it can also change
  where charging stops and starts again.
- **Power plan:** power profile, keyboard light, screensaver, displays off,
  lock, sleep, hibernate and lid closed, each set for on battery and for
  plugged in. When you plug in or unplug, the plan switches over at once.
- **Battery rules:** at the levels you choose, notify you, switch to
  Power-saver, sleep, hibernate or shut down when the battery runs low, or
  remind you to unplug once it has charged.
- **One widget instead of two:** it replaces Omarchy's Power widget and
  [Sandman](https://github.com/lgse/sandman), and keeps your Sandman timers.

[Install](#install) · [Using it](#using-it) · [Hibernation](#hibernation) ·
[How it works](#how-it-works) · [Command line](#command-line) ·
[Removing it](#removing-it) · [Thanks](#thanks)

## Install

```sh
omarchy plugin add https://github.com/olandese/omapowerplan.git --enable
```

Omapowerplan replaces two widgets, and running it beside either of them makes them
fight over the same settings:

- **Sandman** (`lgse.sandman`): both run the idle timers and the lid.
- Omarchy's **Power** widget (`omarchy.power`): both show the battery.

Disable Sandman, then put Omapowerplan on the bar where the Power widget was:

```sh
omarchy plugin disable lgse.sandman
omarchy bar put olandese.omapowerplan --section right
```

Then remove the Power and Sandman widgets from the bar (Setup › Bar).

Made and tested on Omarchy 4.6. Nothing else has to be installed by hand:
what it uses comes with Omarchy (Python 3, UPower, power-profiles-daemon,
systemd-logind, Hyprland, and polkit's `pkexec` for the two root steps: the
hibernate delay and the charge limit). For hibernation itself, see
[below](#hibernation).

If `~/.config/omarchy/omapowerplan.json` does not exist yet, Omapowerplan starts from
Sandman's `~/.config/omarchy/sandman.json`, so your timers carry over. Your
power profiles carry over too, since Omapowerplan uses the ones Omarchy already
keeps per source.

To update it later:

```sh
omarchy plugin update olandese.omapowerplan
```

## Using it

### The bar icon

<img src="screenshots/bar.png" alt="The right end of the Omarchy bar: the Omapowerplan battery icon, charging, with the percentage beside it" width="230">

The icon shows the charge, and a bolt while charging.

| On the icon  | What it does                                                |
| ------------ | ----------------------------------------------------------- |
| Click        | Opens or closes the panel                                   |
| Middle-click | Steps to the next power profile, without opening the panel  |
| Right-click  | Steps through: percentage, power draw, both, icon only      |

The power draw is what the whole computer uses, in watts, as the battery
reports it, so it shows only on battery: plugged in, the battery's rate is
the charge going in, not the computer's draw. After you unplug, the watts
wait for the battery's first reading of the draw (some batteries take half a
minute) rather than show a stale or 0 W reading. They are whole watts and
change only when the draw clearly does, so the number stays still.

A middle- or right-click says what it changed on Omarchy's on-screen display:
the profile it picked, and until when if the plan uses another one
("Power-saver until you unplug"), or what shows beside the icon now
("Power draw shown", or plugged in "Power draw shown on battery").

To open the panel from a key instead, bind
`omarchy-shell olandese.omapowerplan.panel toggle` in your Hyprland bindings.

### The panel

The panel stays short. The battery history, Battery saver, the power plan and
the battery rules fold away, one open at a time: click a section's header to
open or close it. Each folded section says in a line what it holds: Battery
saver, for instance, says where charging stops ("Charging stops at 80%"), and
the plan what applies right now ("Now plugged in: Performance · Lock 5 min ·
Sleep Off"). A problem stays in sight on its header, such as a sleep nothing watches
or a setting that failed. **Pin** keeps the battery history open above the
others; the pin is saved with the widget's bar entry, like the percentage.

Everything in the panel works from the keyboard too:

| Key                            | What it does                                                        |
| ------------------------------ | ------------------------------------------------------------------- |
| Arrow keys, or `h` `j` `k` `l` | Move between rows and cells; the first press shows where you are    |
| Enter or Space                 | Open or close a section, press a button, or open a cell's choices   |
| Enter, in a list of choices    | Pick the highlighted choice                                         |
| Esc                            | Close the list of choices without picking, or else close the panel  |
| Tab, Shift+Tab                 | Move to the next or previous panel in the same part of the bar      |

### Battery and Battery saver

The header, charge bar, stats, 24-hour history and charge limit are Omarchy's
own Power panel. The stats add the battery's **Charge cycles**, when the
laptop keeps a count: many report 0 or nothing, and then the line stays out.

The **Battery saver** switch says what it does on your laptop, which depends
on the hardware:

- **A percentage limit** Omarchy can read: "Charge to only 80%", with a line
  for what On, Off and "Top up to 100% once" do.
- **Only a firmware charge mode** (UPower's "firmware" mode, no percentage
  visible): the switch is called a battery-saving charge mode, and says that
  the firmware decides how the battery charges.
- **A percentage limit only the kernel shows** (ThinkPads with
  `charge_stop_threshold`): Omarchy's switch does not control it, so the
  panel shows the limit instead of the switch ("Charging stops at 80%", as in
  the picture at the top), marks it on the charge bar,
  counts **Time to 80%** while charging, and says **Holding at 80%** once
  there. If the firmware mode behind Omarchy's switch is on, the switch stays,
  so it can be turned off.

<img src="screenshots/battery-saver.png" alt="The Battery saver section unfolded on a ThinkPad: charging stops at 80% and starts again below 70%, with the two lists that change it" width="520">

**Changing the charge limit** (ThinkPads): under Battery saver, **Stop
charging at** and **Start again below** pick where the firmware stops
charging and where it starts again, or **No start limit**. **Off** charges
to 100%. Picking only chooses: **Apply…** asks for your password and writes
the limit to the firmware. After it, or after a cancelled prompt, the panel
reads the battery again and shows what the firmware holds, not what was
asked. A cancelled prompt changes nothing, and the panel says so.

ThinkPads keep the limit in the firmware (the embedded controller): it stays
after a restart, and Windows and Lenovo Vantage see it too.

The prompt runs a short fixed script with the system's own tools (`sh`,
`cat`, `printf`), shown in full in the password dialog's details; nothing
from the plugin's folder runs as root. The script checks everything itself:
the battery's name is `BAT` and a number, the limits are whole numbers the
driver takes (stop 1–100, start 0–99, the start below the stop), and
`thinkpad_acpi` is loaded. It writes only that battery's two threshold files
in `/sys/class/power_supply`, in an order the driver accepts: the start first
when it is below the stop in force, else the stop first.

Where UPower sets the percentage itself (the first case above), Omarchy's
switch owns the limit, and the panel leaves it to the switch. Other laptops
cannot change it from the panel yet: see
[Adding a charge limit backend](#adding-a-charge-limit-backend).

### Power profile

The three buttons under the battery are a quick picker to change the profile
for now. It leaves the plan alone: the plan takes over again when you plug in
or unplug, and until then the panel says which profile the plan uses.
Middle-clicking the bar icon does the same without opening the panel.

### Power plan

<img src="screenshots/power-plan.png" alt="The Power plan section unfolded: a grid with an On battery and a Plugged in column, rows for Power profile, Keyboard light, Screensaver, Displays off, Lock, Sleep, Hibernate and Lid closed, and the Test… button for hibernation" width="520">

A grid with a column per power source, **On battery** and **Plugged in**, like
Windows' power settings. Its rows are Power profile, Keyboard light,
Screensaver, Displays off, Lock, Sleep, Hibernate and Lid closed.

- Every cell shows what applies on that source. A computer without a battery
  gets a single column.
- The column for the source in use has its heading in bold (above, the laptop
  is plugged in), and the section's own line says what applies right now.
- When you plug in or unplug, the timers switch over at once.

To change a setting, click its cell (or move to it and press Enter) and pick
from the list:

<img src="screenshots/plan-dropdown.png" alt="The Sleep cell under On battery opened, offering Off, 15 min, 30 min, 1 hour, 2 hours and Custom…" width="520">

- **Custom…** turns the cell into a text box: type the time (`45` is
  minutes; `1:30`, `1h30`, `90m` and `30s` work too), Enter sets it, Esc or a
  click elsewhere leaves the cell as it was.
- **Keyboard light** is left as it is (**Unchanged**) until you pick a
  level: Off, the keyboard's own steps (Low and High on a ThinkPad), or a
  percentage on a keyboard with many steps. It is set when you plug in or
  unplug, and when you change it for the source in use. In between, the
  keyboard's brightness keys work as usual. The row shows only on a computer
  with a keyboard backlight.
- **Displays off** offers only the times before the lock screen turns the
  displays off itself: Omarchy's lock does that 5 seconds after locking, and
  Lock Screen Explorer after its own delay. Past that, the cell reads **With
  the lock (…)** and names when they go off.
- **Hibernate** needs the computer set up for it first, and has choices of
  its own: see [Hibernation](#hibernation).
- **Lid closed** can be left to Omarchy, and the cell then says what Omarchy
  does on that source, read from logind's `HandleLidSwitch` settings: on a
  stock Omarchy 4.6 laptop **Omarchy: sleep** on battery and **Omarchy: lock
  only** plugged in (Omarchy locks first, unless passwordless login is on).
  The other choices (Sleep, Hibernate, Displays off, Nothing) are Omapowerplan's
  own.
- Docked with an external screen, the **Plugged in** choice applies too, as
  in Windows: Omarchy's choice, Nothing and Displays off leave clamshell mode
  (only the laptop screen goes off), while Sleep and Hibernate still act. A
  line under the grid says which, in the warning colour for the second.

### Battery rules

<img src="screenshots/battery-rules.png" alt="The Battery rules section unfolded: Low battery at 20% switches to Power-saver and notifies, Critical battery at 5% hibernates, High battery at 80% does nothing, with notes underneath on Battery saver and on what covers the time asleep" width="520">

Choose a level and what happens there:

- **Low battery** (5–80%) can do nothing, notify you, switch to Power-saver,
  or both. Power-saver lasts until you plug in.
- **Critical battery** (3–30%) can do nothing, notify you, sleep, hibernate
  or shut down.
- **High battery** (60–100%) is for charging: it can do nothing or remind
  you to unplug the charger, to spare the battery.

Low and Critical act once each time the battery runs down, High once each
time it charges up past its level. The rules act only while the computer is
awake. The lines under the rules say what covers the time it sleeps; in the
picture, the warning in yellow says that nothing does yet, and how to change
that (see [Hibernation](#hibernation)). When Battery saver already stops the
charge short of full, a line says so: High battery then has little to add.

## Hibernation

Hibernating saves the session to disk and powers off, so a sleeping laptop
cannot lose your work when its battery runs out.

**The computer has to be set up for it first.** Omarchy does that with
`omarchy-hibernation-setup`: a swap file the size of your RAM on the boot drive,
the resume settings, a new boot image, and a restart. When hibernation is not
set up, the Hibernate row says so and **Set up…** runs Omarchy's setup in a
terminal. The row also says when it cannot work:

- while Secure Boot is on, as the kernel's lockdown refuses to hibernate;
- on hardware the kernel or Omarchy does not support, such as Apple Silicon;
- when Omarchy has turned sleep off on the computer.

**Test it once before relying on it.** Some graphics drivers fail to resume.
Once hibernation is set up, **Test…** under the grid hibernates right away,
after asking, the way every hibernation the plan asks for does
(`systemctl hibernate`). Save your work first. The computer turns off; when
you turn it on, it starts up as usual (with an encrypted disk, it asks for
the disk password, as at every start), and then you are back where you left
off: that is the resume, not a fresh start. A notification and the line
under the grid say how it went:

- it hibernated and came back, and when;
- systemctl refused, and what it said;
- it did not hibernate, with systemd's reason;
- it never resumed: the computer started fresh. The attempt is noted before
  hibernating, so the next start, with a new boot, tells it.

**If it turns itself back on.** A computer that starts up again right after
hibernating, without anyone touching it, usually has firmware that handles
the sleep state systemd hibernates into by default (ACPI S4, `platform`
mode) badly; on a ThinkPad P14s it happened docked and undocked alike.
Hibernating with a plain power-off instead fixes it, and changes nothing
else: the session is saved and restored the same way.

```sh
sudo mkdir -p /etc/systemd/sleep.conf.d
printf '[Sleep]\nHibernateMode=shutdown\n' | sudo tee /etc/systemd/sleep.conf.d/80-hibernate-shutdown.conf
```

It applies from the next hibernation; run **Test…** again to check that the
computer stays off until you press the power button. To undo it, delete
the file.

**The choices On battery** (or in the single column, without a battery):

- **Off:** going to sleep is a plain suspend.
- **Low battery** (laptops): sleep is systemd's suspend-then-hibernate with no
  delay, so systemd hibernates once the battery runs low. This needs no system
  setting and no password, and it is the choice to make if you only want
  protection from a flat battery.
- **A delay** (30 minutes to 8 hours): hibernate after that long asleep, or
  sooner if the battery runs low. The delay is one systemd setting for the
  whole system (`/etc/systemd/sleep.conf.d/90-omapowerplan.conf`). Writing it needs
  your password, and Omapowerplan asks when you pick a delay.

This choice is one setting for the whole system, so **Plugged in** can only
follow it or turn it off:

- **Like on battery** hibernates the same way while the charger is in.
- **Off** does not hibernate while the charger is in. Omapowerplan
  still sleeps with suspend-then-hibernate, but tells systemd to start counting
  only once the charger is removed (`HibernateOnACPower=no`). A laptop unplugged
  while asleep then still hibernates instead of running flat.

**What a sleep costs.** To help pick, the panel says under the grid what the
last sleep cost, and, once a few sleeps on battery tell it, what light sleep
costs on this laptop:

> Last sleep: 7h 12m, −6% (0.8% an hour).<br>
> Light sleep uses about 0.8% an hour here (5 sleeps).

At 0.8% an hour a night asleep costs about 6%, and **Low battery** is
enough; at 3% an hour, a delay of a few hours saves most of the battery.
Every sleep counts, whoever starts it: Omapowerplan's own, a lid left to
Omarchy, Suspend from Omarchy's menu.

- A sleep with the charger plugged in or pulled on the way says so, and gets
  no rate.
- A sleep shorter than half an hour gets no rate either: batteries report
  their charge in steps too coarse for that.
- Suspend-then-hibernate is part light sleep, part hibernation. The panel
  says when it hibernated ("It hibernated after 2h"), as systemd's journal
  tells it, and only light sleeps count toward the typical cost. Reading the
  system journal needs the `wheel` or `systemd-journal` group (Omarchy's user
  is in `wheel`); without it, the panel says it can't tell.
- A sleep the laptop never woke from, because the battery ran out or it
  failed to resume, is noted too: the computer started fresh instead.

Writing the delay asks for the administrator password.
The prompt runs a short fixed script with the system's own tools (`sh`,
`mktemp`, `printf`, `mv`, `rm`), shown in full in the password dialog's
details; nothing from the plugin's folder runs as root. It writes the new file
first and removes Sandman's only after that, so a failed write leaves the old
setting in force.

**When the system's settings differ from the plan, the panel says so:**

- A delay was never applied, or the password prompt was cancelled: **Apply…**
  writes it.
- Sandman's `/etc/systemd/sleep.conf.d/90-sandman.conf` is still there: it
  sorts after Omapowerplan's file, so it would win. **Apply…** removes it.
- Another file sets its own delay where Omapowerplan's cannot win: the panel names
  it, and you decide what to do with it.

The low and critical battery rules act only while the computer is awake;
**Low battery** or a delay covers the time it sleeps, for every sleep Omapowerplan
starts (the Sleep timer, Lid closed: Sleep, a critical-battery Sleep). A lid
close left to Omarchy (**Omarchy: sleep**) is logind's plain suspend, and so is Suspend from
Omarchy's menu. The panel says under the rules whether sleep is covered, and
what UPower does on its own: its level and action are read from
`/etc/UPower/UPower.conf` and its drop-ins.

## How it works

- **Settings:** stored in `~/.config/omarchy/omapowerplan.json`.
  - The top-level values apply on both sources.
  - `ac` and `battery` hold only the settings that differ on that source. A
    value set the same on both is stored once, at the top level.
  - `lowBattery`, `criticalBattery` and `highBattery` hold the three rules.
  - `chargeLimit` holds the charge limit applied last, once there is one.
    It is never written to the firmware without **Apply…**, not even at
    startup.
- **Screensaver and Lock:** these are Omarchy's own timers. Omapowerplan writes the
  values for the source in use to `~/.config/omarchy/shell.json`, and rewrites
  them when the source changes.
- **Displays off, Sleep, Hibernate and Lid:** Omapowerplan runs these itself, as
  Sandman does.
  - Sleep backs off while a program holds a sleep inhibitor
    (`systemd-inhibit --list`).
  - Omarchy's Stay Awake pauses the timers.
- **Hibernate:** see [Hibernation](#hibernation).
- **Sleeps:** logind announces every sleep and wake-up (`PrepareForSleep`),
  and Omapowerplan listens with `gdbus monitor`.
  - Going in, it notes the battery level as the kernel reports it. A delay
    lock (`systemd-inhibit --mode=delay`, a few seconds at most) holds the
    sleep back until the note is on disk.
  - Coming out, it reads the battery 10 seconds after waking, as a battery
    can report its old charge at first, and again at 30 and 60 seconds while
    it has not moved.
  - The last 20 sleeps are kept in `~/.local/state/omapowerplan/sleep.json`,
    with the last hibernation test. Nothing is installed and nothing runs
    as root.
- **Lid:** the lid-close override in `~/.config/hypr/bindings.lua` is installed
  while any column picks an action Omapowerplan handles. If Sandman left its own
  block there, Omapowerplan replaces it.
- **Keyboard light:** set with `brightnessctl`, as Omarchy's brightness keys
  do, on the first `*kbd_backlight*` light in `/sys/class/leds`; no password
  needed. It is also set when Omapowerplan starts. It is never polled, so a
  change from the keys stays until the next plug or unplug.
  - Omarchy's lock screen turns the light off and back on with
    `omarchy-brightness-keyboard`, which keeps the level to bring back in
    `$XDG_RUNTIME_DIR`. If you plug in or unplug while the lock has the light
    off, Omapowerplan changes that level instead, under the same lock, so the
    light comes back at the new level when you wake the screen.
- **Power profiles:** these are Omarchy's: it keeps one per source in
  `~/.local/state/omarchy/powerprofiles/` and switches when you plug in or
  unplug. Picking a profile in the plan for the source in use applies it at
  once; the quick picker only switches, without saving.
- **Power source:** UPower's, with one check of its own. Some firmware never
  tells UPower that the charger was pulled while the computer was asleep, so
  it keeps saying "plugged in". While the battery discharges and UPower says
  plugged in, Omapowerplan asks the kernel (`/sys/class/power_supply`) every 30
  seconds and, when no charger is online, uses the battery plan and switches
  to the battery's profile itself.
- **Low battery:** each rule acts once per discharge, and plugging in resets
  it. The critical rule acts only when the level drops past it, never at
  startup.
  - **Switch to Power-saver** lasts until you plug in, when Omarchy switches to
    the Plugged in profile.
  - Omarchy's own warning at 10% and UPower's last-resort action at 2% stay as
    they are.
- **High battery:** the mirror of the low rule. It acts once per charge, when
  the level is crossed going up while plugged in, and unplugging resets it.
  Plugged in already past the level, it waits for the next charge.
- **Time limits:** every command Omapowerplan starts and waits for has a time
  limit, so one that hangs cannot stop it from asking again: 5 seconds for a
  quick question to the system, 10 for Omarchy's scripts, 30 for its own
  helper and for a change.
  - A command stopped at its limit leaves the last known values as they were,
    and the next check asks again. A setting it was saving is reported in the
    panel.
  - The lid monitor, the password prompt, the setup terminal and the requests
    to sleep, hibernate or shut down have no limit.

## Command line

Omapowerplan answers on the shell's IPC target `olandese.omapowerplan`:

```sh
omarchy-shell olandese.omapowerplan status
omarchy-shell olandese.omapowerplan set sleep 900 battery          # seconds; source default, ac or battery
omarchy-shell olandese.omapowerplan set lid display default
omarchy-shell olandese.omapowerplan set keyboard 0 battery         # percent, off, or unchanged
omarchy-shell olandese.omapowerplan inherit sleep battery          # follow the top-level value again
omarchy-shell olandese.omapowerplan setPowerProfile battery power-saver
omarchy-shell olandese.omapowerplan setBatteryRule low 20 saver    # -1 or "" keeps that part
omarchy-shell olandese.omapowerplan setBatteryRule high 80 notify  # low, critical or high
omarchy-shell olandese.omapowerplan setChargeLimit 80 75           # stop at 80%, start below 75% (asks for the password)
omarchy-shell olandese.omapowerplan setChargeLimit 100 0           # Off: charge to 100%
omarchy-shell olandese.omapowerplan set hibernate low-battery default
omarchy-shell olandese.omapowerplan applyHibernate                 # write systemd's setting (asks for the password)
omarchy-shell olandese.omapowerplan setUpHibernation               # Omarchy's hibernation setup, in a terminal
omarchy-shell olandese.omapowerplan testHibernate                  # hibernate now, to test it (no question asked)
omarchy-shell olandese.omapowerplan refresh
```

`status` also lists the last sleeps, oldest first (`sleeps`: when, the
battery going in and coming out, `power`, `kind` and `rate` in % an hour),
and what light sleep typically costs (`lightSleepDrain`). `hibernateTest`
is the last test: `state` is `pending`, `resumed`, `refused`, `failed`,
`no-resume` or `lost` (no sleep followed it), with `reason` and `resumedAt`
when there are.

The panel itself is `olandese.omapowerplan.panel` (`toggle`, `open`, `close`).

`status` reports the charge limit as `chargeLimit`: the backend, the values
it takes, what the battery holds now (`actual`), what was applied last
(`stored`) and how the last **Apply…** ended (`result`).

`status` also says which commands were stopped at their time limit
(`timeLimitHits`): how many times each, and the last one, with when. Each
stop is in the shell's log too, as a warning.

## Removing it

Before removing Omapowerplan, set Lid closed back to Omarchy's own choice (the one
that starts with **Omarchy:**) in every column.
That removes the block it added to `~/.config/hypr/bindings.lua`. Otherwise,
delete the lines between `-- BEGIN Omapowerplan lid action override` and
`-- END Omapowerplan lid action override` yourself.

The screensaver and lock values stay in `shell.json`. **Off** is stored there
as a seven-day timeout, so turn them back on first if you set them Off.

If you set a hibernate delay, set Hibernate to Off or Low battery first. That
removes `/etc/systemd/sleep.conf.d/90-omapowerplan.conf`. Omapowerplan 0.1.0
also installed a helper at `/usr/local/libexec/omapowerplan-configure-hibernate`;
any later **Apply…** removes it, or delete it with `sudo rm`.

A charge limit you set stays in the firmware after Omapowerplan is gone. To
charge to 100% again, pick **Off** under Battery saver first, or afterwards:

```sh
echo 100 | sudo tee /sys/class/power_supply/BAT0/charge_stop_threshold
echo 0 | sudo tee /sys/class/power_supply/BAT0/charge_start_threshold
```

On kernels that use the newer names, the files are
`charge_control_end_threshold` and `charge_control_start_threshold`.

## Development

```sh
npm test        # node --test test/ && python3 -m unittest discover -s test -p 'test_*.py'
omarchy plugin validate .
omarchy agent look plugin .
```

The tests also run on GitHub for every push to main and every pull request.

### Adding a charge limit backend

The charge limit editor works through backends, one per driver, and the
panel, the service and the IPC never look inside one. Only ThinkPads
(`thinkpad_acpi`) have one so far. A new one takes:

1. **Detection**, in `omapowerplan.py`: an entry in `CHARGE_LIMIT_BACKENDS`
   with an id, the driver's module (as in `/sys/module`) and the battery's
   threshold attribute names, in the order to try.
2. **What it takes and its root script**, in `ChargeLimit.js`: an entry in
   `backends` with the same id, the driver and attribute names again, the
   ranges (`min` and `max`, or `values` when the driver takes only a few),
   the presets for the lists, `persistent` (whether the hardware keeps the
   limit across restarts) and the script. `thresholdScript()` builds one for
   a driver with one percentage per attribute; a driver with other rules
   needs a script of its own, with the same checks.
3. **Tests**: a row in `backendCases` in `test/chargelimit.test.js` (the
   attribute layouts, values to take and refuse, and which threshold to write
   first), and rows in `CHARGE_LIMIT_DETECTION` in `test/test_helper.py`. The
   tests check that both halves name the same driver and attributes, and run
   the script against a scratch `/sys`.

Add only drivers you have seen work on real hardware. Some take only a few
values (some LG, Huawei and Samsung models), and a write the driver refuses
is not safe to guess at. Where the hardware forgets the limit at a restart
(`persistent: false`), the panel says so and offers **Apply…** again; nothing
is written without a click. Batteries whose percentage UPower sets itself are
left to Omarchy's switch: a backend for those would go through UPower instead.

### Releasing

```sh
scripts/release.sh minor --push     # or patch, major, or a version such as 1.0.0
```

It bumps the version in `manifest.json` and `package.json`, runs the tests and
`omarchy plugin validate`, commits "Release X.Y.Z" and tags it `vX.Y.Z`. The
tag's message is the release notes: the commits since the last release,
opened in your editor first so you can say what changed in plain words, or
the Markdown in a file given with `--notes FILE`. Pushing the tag runs the
Release workflow, which runs the tests again, checks the tag against both
version numbers and publishes the GitHub release with those notes; it
publishes no release without notes. Without `--push` the script stops after
tagging, and `git push --atomic origin main vX.Y.Z` publishes.

`omarchy plugin update` follows the main branch, not the releases, so a
pushed commit reaches users whether or not it has been released.

## Thanks

Omapowerplan is built on other people's work:

- **[Sandman](https://github.com/lgse/sandman)** by Pierre Berube is where the
  idle engine comes from: the timers, the lid handling, the sleep-inhibitor
  check, writing systemd's hibernate delay and the bridge for replacement bars.
  Omapowerplan adds
  the per-source plan, the power profiles and the battery rules.
- **[Omarchy](https://github.com/omacom/omarchy)** by David Heinemeier Hansson
  supplies the battery half of the panel and its translations: the panel is
  Omarchy's Power panel.
- **[PowerCore](https://github.com/gdeyoung/omarchy-powercore)** by Greg
  DeYoung gave the ideas for the time limits on commands, the power draw on
  the bar, the charge cycles, the sleep record and hibernation test, the
  keyboard light per source and the high-battery reminder.

All three are MIT licensed; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
