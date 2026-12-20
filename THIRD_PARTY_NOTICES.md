# Third-party notices

Omapowerplan contains code from Sandman and Omarchy, and follows ideas from
PowerCore, all used under their licenses. Thank you to all three.

## Sandman

<https://github.com/lgse/sandman>, by Pierre Berube.

Omapowerplan's idle engine started from Sandman: the screensaver, displays-off,
lock, sleep and hibernate timers, the lid handling, the sleep-inhibitor
check, writing systemd's hibernate delay and the bridge for replacement bars
(`Service.qml`, `LidService.qml`, `Model.js`, `bridge/`, `omapowerplan.py` and
the tests under `test/`). Omapowerplan added
the per-power-source plan, the power profiles and the battery rules.

```
MIT License

Copyright (c) 2026 Pierre Berube

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Omarchy

<https://github.com/omacom/omarchy>, by David Heinemeier Hansson.

The battery part of the panel (the battery header, charge bar, stats, the
24-hour history chart and the charge limit) is Omarchy's own Power panel,
`shell/plugins/panels/power/Panel.qml` and `Model.js` (here `BarWidget.qml` and
`PowerModel.js`), and the `power.*` strings in `i18n/` with their translations
come from Omarchy's language files.

```
MIT License

Copyright (c) David Heinemeier Hansson

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## PowerCore

<https://github.com/gdeyoung/omarchy-powercore>, by Greg DeYoung.

Several of Omapowerplan's features follow ideas from PowerCore. Its code was
read for them, and Omapowerplan's code is written anew in its own structure:

- a time limit on every one-off command, so a stalled one cannot block the
  next try (PowerCore's `Probe.js`; here `TimeLimit.js`);
- the power draw on the bar, shown only where it measures the whole computer;
- the battery's charge cycles in the stats;
- a record of what each sleep cost in battery, and a test of hibernation from
  the panel;
- a keyboard light per power source, working with Omarchy's own lock-screen
  blanking;
- a reminder to unplug at a high level, from PowerCore's roadmap.

```
MIT License

Copyright (c) 2026 Greg DeYoung

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
