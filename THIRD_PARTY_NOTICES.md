# Third-party notices

Omapowerplan contains code from the projects below, used under their licenses.
Thank you to both.

## Sandman

<https://github.com/lgse/sandman>, by Pierre Berube.

Omapowerplan's idle engine started from Sandman: the screensaver, displays-off,
lock, sleep and hibernate timers, the lid handling, the sleep-inhibitor
check, the hibernate helper and the bridge for replacement bars
(`Service.qml`, `LidService.qml`, `Model.js`, `bridge/`, `omapowerplan.py`,
`omapowerplan-configure-hibernate` and the tests under `test/`). Omapowerplan added
the per-power-source plan, the power profiles and the low-battery rules.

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
