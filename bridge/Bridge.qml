pragma Singleton
import QtQuick

// The Omapowerplan service running the engine in this shell. Service.qml claims it
// (the first copy wins; any other stays idle), and BarWidget.qml reads it:
// replacement bars (e.g. ruixen.bar) give widgets a facade whose serviceFor()
// returns null, and Omacale's starts a second copy of the service when asked
// too early.
QtObject {
  property var service: null
  // How many copies of the service exist (status() reports it).
  property int copies: 0
}
