import pathlib

def patch(path, pairs):
    p = pathlib.Path(path)
    t = p.read_text()
    for old, new in pairs:
        if old not in t:
            raise SystemExit("pattern not found in %s: %r" % (path, old[:60]))
        t = t.replace(old, new, 1)
    p.write_text(t)
    print("patched", path)

# 1. the outbound options gain the same tls container every other TLS outbound has
patch("hiddify-sing-box/option/ssh.go", [(
    "type SSHOutboundOptions struct {\n\tDialerOptions\n\tServerOptions\n",
    "type SSHOutboundOptions struct {\n\tDialerOptions\n\tServerOptions\n"
    "\t// H: SSH inside TLS, for servers that answer TLS on the port instead of SSH\n"
    "\tOutboundTLSOptionsContainer\n",
)])

# 2. the outbound dials through TLS when that block is present
patch("hiddify-sing-box/protocol/ssh/outbound.go", [
    ('\t"github.com/sagernet/sing/common/logger"\n',
     '\t"github.com/sagernet/sing/common/logger"\n\t"github.com/sagernet/sing/common/tls"\n'),
    ("\tuotClient         *uot.Client\n",
     "\tuotClient         *uot.Client\n"
     "\ttlsDialer         tls.Dialer //H: set when the server speaks TLS and SSH runs inside it\n"),
    ("\toutbound.ready.Store(false)\n",
     "\toutbound.ready.Store(false)\n\n"
     "\tif options.TLS != nil { //H: SSH inside TLS\n"
     "\t\ttlsConfig, tlsErr := tls.NewClientWithOptions(tls.ClientOptions{\n"
     "\t\t\tContext:       ctx,\n"
     "\t\t\tLogger:        logger,\n"
     "\t\t\tServerAddress: options.Server,\n"
     "\t\t\tOptions:       common.PtrValueOrDefault(options.TLS),\n"
     "\t\t})\n"
     "\t\tif tlsErr != nil {\n"
     "\t\t\treturn nil, tlsErr\n"
     "\t\t}\n"
     "\t\tif tlsConfig != nil { //H: a present but disabled tls block gives no config\n"
     "\t\t\toutbound.tlsDialer = tls.NewDialer(outboundDialer, tlsConfig) //H\n"
     "\t\t}\n"
     "\t}\n"),
    ("\tconn, err := s.dialer.DialContext(adapter.ContextForMultiplexSession(ctx), N.NetworkTCP, s.serverAddr)\n",
     "\tserverDialer := s.dialer\n"
     "\tif s.tlsDialer != nil { //H: the port answers TLS, so the SSH stream runs inside it\n"
     "\t\tserverDialer = s.tlsDialer\n"
     "\t}\n"
     "\tconn, err := serverDialer.DialContext(adapter.ContextForMultiplexSession(ctx), N.NetworkTCP, s.serverAddr)\n"),
])

# 3. the link converter asks for TLS when the server is on a TLS port
patch("ray2sing/ray2sing/ssh.go", [(
    """\tresult := T.Outbound{
\t\tType: "ssh",
\t\tTag:  u.Name,
\t\tOptions: &T.SSHOutboundOptions{""",
    """\topts := &T.SSHOutboundOptions{""",
), (
    """\t\t\tUDPOverTCP: &T.UDPOverTCPOptions{
\t\t\t\tEnabled: true,
\t\t\t},
\t\t},
\t}
\treturn &result, nil""",
    """\t\tUDPOverTCP: &T.UDPOverTCPOptions{
\t\t\tEnabled: true,
\t\t},
\t}
\t// H: a server that answers TLS on its port instead of SSH: run SSH inside TLS
\tif strings.Contains(sshURL, ":443") || decoded["tls"] == "1" || decoded["security"] == "tls" {
\t\topts.TLS = &T.OutboundTLSOptions{Enabled: true, Insecure: true}
\t}
\tresult := T.Outbound{Type: "ssh", Tag: u.Name, Options: opts}
\treturn &result, nil""",
)])
