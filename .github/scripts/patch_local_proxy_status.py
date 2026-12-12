"""Report the local proxy endpoint the core actually bound, so the updater never guesses a port.

Applied to the core checkout at build time, after patch_ssh_tls.py. Every anchor below must match
exactly; a miss exits non-zero so the build can never proceed with a half-applied patch.

- hcore.proto: three fields on CoreInfoResponse (port, whether it asks for a password, whether
  this core reports the endpoint at all).
- mixed inbound: remembers the TCP endpoint its own listener bound, only while that listener is
  up, and only when it is loopback; clears it on close.
- coreinfo: attaches the live endpoint to every status report.
"""
import pathlib


def patch(path, pairs):
    p = pathlib.Path(path)
    t = p.read_text()
    for old, new in pairs:
        if old not in t:
            raise SystemExit("pattern not found in %s: %r" % (path, old[:70]))
        t = t.replace(old, new, 1)
    p.write_text(t)
    print("patched", path)


patch("v2/hcore/hcore.proto", [(
    """message CoreInfoResponse {
  CoreStates core_state = 1;
  MessageType message_type = 2;
  string message = 3;
}""",
    """message CoreInfoResponse {
  CoreStates core_state = 1;
  MessageType message_type = 2;
  string message = 3;
  // the endpoint this device's own proxy listener bound, 0 when it is not listening: never a
  // configured or LAN address
  uint32 local_proxy_port = 4;
  bool local_proxy_auth_required = 5;
  // false for a core that does not report the endpoint, so the app can tell "no port" from
  // "this core can not say"
  bool local_proxy_status_supported = 6;
}""",
)])

patch("hiddify-sing-box/protocol/mixed/inbound.go", [
    (
        "\t\"net\"\n",
        "\t\"net\"\n\t\"sync/atomic\"\n",
    ),
    (
        "\tauthenticator *auth.Authenticator\n",
        "\tauthenticator *auth.Authenticator\n"
        "\tauthRequired  bool\n"
        "\tboundTCP      atomic.Pointer[net.TCPAddr] // H: what this listener bound, cleared on close\n",
    ),
    (
        "\t\tauthenticator: auth.NewAuthenticator(options.Users),\n",
        "\t\tauthenticator: auth.NewAuthenticator(options.Users),\n"
        "\t\tauthRequired:  len(options.Users) > 0,\n",
    ),
    (
        "\tscope.Add(h.listener.Close)\n\treturn nil\n",
        "\tif tcp := h.listener.TCPListener(); tcp != nil { // H: report the real endpoint, never a guess\n"
        "\t\tif addr, ok := tcp.Addr().(*net.TCPAddr); ok && addr.IP.IsLoopback() {\n"
        "\t\t\th.boundTCP.Store(addr)\n"
        "\t\t}\n"
        "\t}\n"
        "\tscope.Add(func() error {\n"
        "\t\th.boundTCP.Store(nil)\n"
        "\t\treturn h.listener.Close()\n"
        "\t})\n"
        "\treturn nil\n",
    ),
    (
        "func (h *Inbound) NewConnection(",
        "// BoundLocalProxy is the endpoint this listener owns right now, and whether it asks for a\n"
        "// password; (0, false) once it closed.\n"
        "func (h *Inbound) BoundLocalProxy() (int, bool) {\n"
        "\taddr := h.boundTCP.Load()\n"
        "\tif addr == nil || addr.IP.To4() == nil {\n"
        "\t\treturn 0, false\n"
        "\t}\n"
        "\treturn addr.Port, h.authRequired\n"
        "}\n\n"
        "func (h *Inbound) NewConnection(",
    ),
])

patch("v2/hcore/coreinfo.go", [
    (
        "\thcommon \"github.com/hiddify/hiddify-core/v2/hcommon\"\n",
        "\t\"github.com/hiddify/hiddify-core/v2/config\"\n"
        "\thcommon \"github.com/hiddify/hiddify-core/v2/hcommon\"\n"
        "\t\"google.golang.org/protobuf/proto\"\n",
    ),
    (
        "\tstream.Send(currentCoreInfo())\n",
        "\tstream.Send(withLocalProxyStatus(currentCoreInfo()))\n",
    ),
    (
        "\t\t\tstream.Send(info)\n",
        "\t\t\tstream.Send(withLocalProxyStatus(info))\n",
    ),
])

p = pathlib.Path("v2/hcore/coreinfo.go")
p.write_text(p.read_text() + '''
// withLocalProxyStatus adds the endpoint the running core's own proxy listener bound, so the app
// downloads through the tunnel it can see instead of a saved port it can not verify.
func withLocalProxyStatus(info *CoreInfoResponse) *CoreInfoResponse {
	out, ok := proto.Clone(info).(*CoreInfoResponse)
	if !ok {
		return info
	}
	out.LocalProxyStatusSupported = true
	switch out.CoreState {
	case CoreStates_STARTED, CoreStates_WAITING, CoreStates_NO_AVAILABLE_PROXIES, CoreStates_HOT_RELOADING:
	default:
		// not running: nothing is listening, and the report says so by leaving the port at 0
		return out
	}
	if b := static.Box(); b != nil {
		if in, found := b.Inbound().Get(config.InboundMixedTag + "127.0.0.1"); found {
			if listener, ok := in.(interface{ BoundLocalProxy() (int, bool) }); ok {
				port, authRequired := listener.BoundLocalProxy()
				out.LocalProxyPort = uint32(port)
				out.LocalProxyAuthRequired = authRequired
			}
		}
	}
	return out
}
''')
print("patched v2/hcore/coreinfo.go (withLocalProxyStatus)")
