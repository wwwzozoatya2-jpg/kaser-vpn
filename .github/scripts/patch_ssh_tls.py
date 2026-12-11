"""Give the sing-box SSH outbound a TLS layer, and teach the ssh:// converter to ask for it.

Applied to the core checkout at build time. Every anchor below must match exactly; a miss exits
non-zero so the build can never proceed with a half-applied patch.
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


patch("hiddify-sing-box/option/ssh.go", [(
    """type SSHOutboundOptions struct {
\tDialerOptions
\tServerOptions
""",
    """type SSHOutboundOptions struct {
\tDialerOptions
\tServerOptions
\t// H: SSH inside TLS, for servers that answer TLS on the port instead of SSH
\tOutboundTLSOptionsContainer
""",
)])

patch("hiddify-sing-box/protocol/ssh/outbound.go", [
    (
        "\t\"context\"\n",
        "\t\"context\"\n\t\"crypto/tls\"\n",
    ),
    (
        "\tuotClient         *uot.Client\n",
        "\tuotClient         *uot.Client\n"
        "\ttlsConfig         *tls.Config //H: set when the server speaks TLS and SSH runs inside it\n",
    ),
    (
        "\toutbound.ready.Store(false)\n",
        "\toutbound.ready.Store(false)\n\n"
        "\tif options.TLS != nil && options.TLS.Enabled { //H: SSH inside TLS\n"
        "\t\toutbound.tlsConfig = &tls.Config{\n"
        "\t\t\tServerName:         options.TLS.ServerName,\n"
        "\t\t\tInsecureSkipVerify: options.TLS.Insecure, //H: these servers ship no verifiable chain\n"
        "\t\t}\n"
        "\t}\n",
    ),
    (
        "\tconn, err := s.dialer.DialContext(adapter.ContextForMultiplexSession(ctx), N.NetworkTCP, s.serverAddr)\n"
        "\tif err != nil {\n"
        "\t\treturn nil, err\n"
        "\t}\n",
        "\tconn, err := s.dialer.DialContext(adapter.ContextForMultiplexSession(ctx), N.NetworkTCP, s.serverAddr)\n"
        "\tif err != nil {\n"
        "\t\treturn nil, err\n"
        "\t}\n"
        "\tif s.tlsConfig != nil { //H: the port answers TLS, so the SSH stream runs inside it\n"
        "\t\ttlsConn := tls.Client(conn, s.tlsConfig)\n"
        "\t\tif tlsErr := tlsConn.HandshakeContext(ctx); tlsErr != nil {\n"
        "\t\t\t_ = conn.Close()\n"
        "\t\t\treturn nil, E.Cause(tlsErr, \"tls handshake with ssh server\")\n"
        "\t\t}\n"
        "\t\tconn = tlsConn\n"
        "\t}\n",
    ),
])

patch("ray2sing/ray2sing/ssh.go", [
    (
        "\tresult := T.Outbound{\n\t\tType: \"ssh\",\n\t\tTag:  u.Name,\n\t\tOptions: &T.SSHOutboundOptions{\n",
        "\topts := &T.SSHOutboundOptions{\n",
    ),
    (
        "\t\t\tUDPOverTCP: &T.UDPOverTCPOptions{\n\t\t\t\tEnabled: true,\n\t\t\t},\n\t\t},\n\t}\n\treturn &result, nil\n",
        "\t\tUDPOverTCP: &T.UDPOverTCPOptions{\n\t\t\tEnabled: true,\n\t\t},\n\t}\n"
        "\t// H: a server that answers TLS on its port instead of SSH: run SSH inside TLS\n"
        "\tif strings.Contains(sshURL, \":443\") || decoded[\"tls\"] == \"1\" || decoded[\"security\"] == \"tls\" {\n"
        "\t\topts.TLS = &T.OutboundTLSOptions{Enabled: true, Insecure: true}\n"
        "\t}\n"
        "\tresult := T.Outbound{Type: \"ssh\", Tag: u.Name, Options: opts}\n"
        "\treturn &result, nil\n",
    ),
])
print("patch applied")
