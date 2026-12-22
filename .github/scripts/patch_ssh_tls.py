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
        "\t\tserverName := options.TLS.ServerName\n"
        "\t\tinsecure := options.TLS.Insecure\n"
        "\t\t// H: these servers are a bare address with a certificate nothing can verify. A name with\n"
        "\t\t// the chain checked is a handshake Go refuses to start at all, so the default here is to\n"
        "\t\t// skip the check and say so once, instead of leaving the tunnel up and passing nothing.\n"
        "\t\tif serverName == \"\" && !insecure {\n"
        "\t\t\tinsecure = true\n"
        "\t\t\tlogger.Warn(\"ssh: the TLS layer has no server name and no insecure flag; skipping verification\")\n"
        "\t\t}\n"
        "\t\toutbound.tlsConfig = &tls.Config{\n"
        "\t\t\tServerName:         serverName,\n"
        "\t\t\tInsecureSkipVerify: insecure,\n"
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
        "\t\thsCtx, hsCancel := context.WithTimeout(ctx, 10*time.Second)\n"
        "\t\ttlsErr := tlsConn.HandshakeContext(hsCtx)\n"
        "\t\thsCancel()\n"
        "\t\tif tlsErr != nil {\n"
        "\t\t\t_ = conn.Close()\n"
        "\t\t\treturn nil, E.Cause(tlsErr, \"tls handshake with ssh server\")\n"
        "\t\t}\n"
        "\t\tconn = tlsConn\n"
        "\t}\n",
    ),
])

patch("ray2sing/ray2sing/ssh.go", [
    (
        "\t\"strings\"\n",
        "\t\"encoding/base64\"\n\t\"encoding/json\"\n\t\"net/url\"\n\t\"strings\"\n",
    ),
    (
        "\tdecoded := u.Params\n",
        "\tdecoded := u.Params\n"
        "\t// H: NetMod puts its parameters in one base64 blob instead of named query parameters.\n"
        "\t// Read it when it is readable; a blob nothing can decode is left alone, and the link\n"
        "\t// behaves exactly as it did before.\n"
        "\tif len(decoded) == 1 {\n"
        "\t\tblobParams := map[string]string{}\n"
        "\t\tfor blob, empty := range decoded {\n"
        "\t\t\tif blob == \"\" || empty != \"\" {\n"
        "\t\t\t\tcontinue\n"
        "\t\t\t}\n"
        "\t\t\tvar extra map[string]string\n"
        "\t\t\tfor _, enc := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding} {\n"
        "\t\t\t\traw, decodeErr := enc.DecodeString(blob)\n"
        "\t\t\t\tif decodeErr != nil {\n"
        "\t\t\t\t\tcontinue\n"
        "\t\t\t\t}\n"
        "\t\t\t\tif json.Unmarshal(raw, &extra) == nil && extra != nil {\n"
        "\t\t\t\t\tbreak\n"
        "\t\t\t\t}\n"
        "\t\t\t\textra = map[string]string{}\n"
        "\t\t\t\tif q, parseErr := url.ParseQuery(string(raw)); parseErr == nil && len(q) > 0 {\n"
        "\t\t\t\t\tfor k, v := range q {\n"
        "\t\t\t\t\t\tif len(v) > 0 {\n"
        "\t\t\t\t\t\t\textra[k] = v[0]\n"
        "\t\t\t\t\t\t}\n"
        "\t\t\t\t\t}\n"
        "\t\t\t\t\tbreak\n"
        "\t\t\t\t}\n"
        "\t\t\t\textra = nil\n"
        "\t\t\t}\n"
        "\t\t\tfor _, key := range []string{\"pk\", \"hk\", \"sni\", \"server_name\", \"tls\", \"security\", \"password\", \"username\", \"user\"} {\n"
        "\t\t\t\tif v, ok := extra[key]; ok {\n"
        "\t\t\t\t\tblobParams[key] = v\n"
        "\t\t\t\t}\n"
        "\t\t\t}\n"
        "\t\t}\n"
        "\t\tfor k, v := range blobParams {\n"
        "\t\t\tif decoded[k] == \"\" {\n"
        "\t\t\t\tdecoded[k] = v\n"
        "\t\t\t}\n"
        "\t\t}\n"
        "\t}\n",
    ),
    (
        "\tresult := T.Outbound{\n\t\tType: \"ssh\",\n\t\tTag:  u.Name,\n\t\tOptions: &T.SSHOutboundOptions{\n",
        "\topts := &T.SSHOutboundOptions{\n",
    ),
    (
        "\t\t\tUDPOverTCP: &T.UDPOverTCPOptions{\n\t\t\t\tEnabled: true,\n\t\t\t},\n\t\t},\n\t}\n\treturn &result, nil\n",
        "\t\tUDPOverTCP: &T.UDPOverTCPOptions{\n\t\t\tEnabled: true,\n\t\t},\n\t}\n"
        "\t// H: a server that answers TLS on its port instead of SSH: run SSH inside TLS\n"
        "\tif opts.ServerPort == 443 || decoded[\"tls\"] == \"1\" || decoded[\"security\"] == \"tls\" {\n"
        "\t\topts.TLS = &T.OutboundTLSOptions{Enabled: true, Insecure: true}\n"
        "\t\tif name := decoded[\"sni\"]; name != \"\" {\n"
        "\t\t\topts.TLS.ServerName = name\n"
        "\t\t} else if name := decoded[\"server_name\"]; name != \"\" {\n"
        "\t\t\topts.TLS.ServerName = name\n"
        "\t\t}\n"
        "\t}\n"
        "\tresult := T.Outbound{Type: \"ssh\", Tag: u.Name, Options: opts}\n"
        "\treturn &result, nil\n",
    ),
])
print("patch applied")
