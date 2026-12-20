pragma Singleton
import QtQuick
import "../TimeLimit.js" as TimeLimit

// The Omapowerplan service running the engine in this shell. Service.qml claims it
// (the first copy wins; any other stays idle), and BarWidget.qml reads it:
// replacement bars (e.g. ruixen.bar) give widgets a facade whose serviceFor()
// returns null, and Omacale's starts a second copy of the service when asked
// too early.
QtObject {
  property var service: null
  // How many copies of the service exist (status() reports it).
  property int copies: 0
  // The one-off commands stopped at their time limit, by every part of the
  // plugin in this shell (status() reports it; see TimeLimit.js).
  property var timeLimitHits: TimeLimit.noHits()

  // Whether a run of a one-off command ended at its time limit. Each one that
  // did is counted, and said once in the shell's log.
  function timedOut(name, process, exitCode, exitStatus) {
    if (!TimeLimit.timedOut(process.command, exitCode, exitStatus)) return false
    timeLimitHits = TimeLimit.noteHit(timeLimitHits, name, process.command, new Date().toISOString())
    console.warn(TimeLimit.hitMessage(timeLimitHits.last))
    return true
  }
}
