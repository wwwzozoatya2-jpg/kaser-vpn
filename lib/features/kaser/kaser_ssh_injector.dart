import 'dart:async';
import 'dart:io';

import 'package:hiddify/features/kaser/kaser_ssh.dart';
import 'package:hiddify/utils/custom_loggers.dart';

final _log = infraLogger('KaserSshInjector');

/// Lightweight cross-platform local TCP injector for Desktop (Windows & Linux).
///
/// Android runs the equivalent Kotlin injector inside `VPNService` / `BoxService` so it stays
/// alive in the background and calls `vpnService.protect(socket)` on every outbound socket.
class KaserSshInjector {
  KaserSshInjector._();

  static final KaserSshInjector instance = KaserSshInjector._();

  final List<ServerSocket> _servers = [];
  final Set<Socket> _sockets = {};
  bool _running = false;

  bool get isRunning => _running;

  Future<void> start(List<KaserSshEntry> entries) async {
    await stop();
    if (entries.isEmpty) return;

    for (final entry in entries) {
      try {
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, entry.localPort, shared: false);
        _servers.add(server);
        server.listen(
          (client) => unawaited(_handleClient(client, entry)),
          onError: (_) {},
          cancelOnError: false,
        );
        _log.info('listener bound (${entry.toSanitizedSummary()})');
      } catch (e) {
        _log.warning('failed to bind local listener on port ${entry.localPort}: ${e.runtimeType}');
      }
    }
    _running = _servers.isNotEmpty;
  }

  Future<void> stop() async {
    _running = false;
    final servers = List<ServerSocket>.from(_servers);
    _servers.clear();
    for (final s in servers) {
      try {
        await s.close();
      } catch (_) {}
    }
    final sockets = List<Socket>.from(_sockets);
    _sockets.clear();
    for (final sock in sockets) {
      try {
        sock.destroy();
      } catch (_) {}
    }
  }

  Future<void> _handleClient(Socket client, KaserSshEntry entry) async {
    _sockets.add(client);
    Socket? upstream;
    StreamSubscription<List<int>>? u2c;
    StreamSubscription<List<int>>? c2u;
    try {
      client.setOption(SocketOption.tcpNoDelay, true);
      final dial = await _dialUpstream(entry);
      upstream = dial.socket;
      _sockets.add(upstream);

      if (dial.needsHttpPayload) {
        // Attach a single listener for the full lifetime of the upstream socket so we never
        // double-listen on a single-subscription Dart Socket stream and never drop trailing SSH
        // banner bytes delivered in the same packet right after \r\n\r\n.
        await _sendPayload(upstream, entry);
        final headersDone = Completer<void>();
        final done = Completer<void>();
        final headerBuf = <int>[];
        var parsingHeaders = true;

        u2c = upstream.listen(
          (data) {
            if (parsingHeaders) {
              headerBuf.addAll(data);
              if (headerBuf.length > 16384) {
                if (!headersDone.isCompleted) {
                  headersDone.completeError(const FormatException('HTTP response header too large'));
                }
                if (!done.isCompleted) done.complete();
                return;
              }
              final headerEnd = _indexOfHeaderEnd(headerBuf);
              if (headerEnd >= 0) {
                final firstLineEnd = headerBuf.indexOf(0x0A);
                final statusLine = String.fromCharCodes(
                  headerBuf.sublist(0, firstLineEnd >= 0 ? firstLineEnd : headerEnd),
                ).trim();
                final ok = RegExp(r'^HTTP/\d\.\d\s+(1\d\d|2\d\d)\b').hasMatch(statusLine);
                if (!ok) {
                  if (!headersDone.isCompleted) {
                    headersDone.completeError(const HandshakeException('Upstream proxy rejected payload'));
                  }
                  if (!done.isCompleted) done.complete();
                  return;
                }
                parsingHeaders = false;
                if (headerEnd < headerBuf.length) {
                  try {
                    client.add(headerBuf.sublist(headerEnd));
                  } catch (_) {}
                }
                headerBuf.clear();
                if (!headersDone.isCompleted) headersDone.complete();
              }
              return;
            }
            try {
              client.add(data);
            } catch (_) {}
          },
          onError: (Object err) {
            if (!headersDone.isCompleted) headersDone.completeError(err);
            if (!done.isCompleted) done.complete();
          },
          onDone: () {
            if (!headersDone.isCompleted) {
              headersDone.completeError(const SocketException('Upstream closed before HTTP response'));
            }
            try {
              client.close();
            } catch (_) {}
            if (!done.isCompleted) done.complete();
          },
          cancelOnError: true,
        );

        await headersDone.future.timeout(const Duration(seconds: 15));

        final target = upstream;
        c2u = client.listen(
          (data) {
            try {
              target.add(data);
            } catch (_) {}
          },
          onError: (_) {
            if (!done.isCompleted) done.complete();
          },
          onDone: () {
            try {
              target.close();
            } catch (_) {}
            if (!done.isCompleted) done.complete();
          },
          cancelOnError: true,
        );

        await done.future;
      } else {
        await _relay(client, upstream);
      }
    } catch (e) {
      _log.debug('tunnel dial closed (${entry.mode.wireName}): ${e.runtimeType}');
    } finally {
      await c2u?.cancel();
      await u2c?.cancel();
      _sockets.remove(client);
      if (upstream != null) _sockets.remove(upstream);
      try {
        upstream?.destroy();
      } catch (_) {}
      try {
        client.destroy();
      } catch (_) {}
    }
  }

  Future<({Socket socket, bool needsHttpPayload})> _dialUpstream(KaserSshEntry entry) async {
    const timeout = Duration(seconds: 15);
    final useProxy =
        entry.proxyHost.isNotEmpty &&
        entry.proxyPort > 0 &&
        (entry.mode == KaserSshMode.proxyPayload ||
            entry.mode == KaserSshMode.tlsSni ||
            entry.mode == KaserSshMode.tlsPayload);
    final dialHost = useProxy ? entry.proxyHost : entry.host;
    final dialPort = useProxy ? entry.proxyPort : entry.port;

    final tcp = await Socket.connect(dialHost, dialPort, timeout: timeout);
    tcp.setOption(SocketOption.tcpNoDelay, true);

    switch (entry.mode) {
      case KaserSshMode.direct:
        return (socket: tcp, needsHttpPayload: false);

      case KaserSshMode.directPayload:
      case KaserSshMode.proxyPayload:
        return (socket: tcp, needsHttpPayload: true);

      case KaserSshMode.tlsSni:
      case KaserSshMode.tlsPayload:
        final sni = entry.sni.isNotEmpty ? entry.sni : entry.host;
        final tls = await SecureSocket.secure(
          tcp,
          host: sni,
          supportedProtocols: entry.alpn.isEmpty ? null : entry.alpn,
          onBadCertificate: entry.allowInsecure ? (_) => true : null,
        ).timeout(timeout);
        return (socket: tls, needsHttpPayload: entry.mode == KaserSshMode.tlsPayload);
    }
  }

  Future<void> _sendPayload(Socket socket, KaserSshEntry entry) async {
    final chunks = kaserRenderSshPayload(
      entry.payload,
      host: entry.host,
      port: entry.port,
      proxyUser: entry.mode == KaserSshMode.proxyPayload ? entry.proxyUser : '',
      proxyPass: entry.mode == KaserSshMode.proxyPayload ? entry.proxyPass : '',
    );
    for (final chunk in chunks) {
      if (chunk.delayBeforeMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: chunk.delayBeforeMs));
      }
      socket.add(chunk.bytes);
      await socket.flush();
    }
  }

  int _indexOfHeaderEnd(List<int> buf) {
    for (var i = 0; i <= buf.length - 4; i++) {
      if (buf[i] == 0x0D && buf[i + 1] == 0x0A && buf[i + 2] == 0x0D && buf[i + 3] == 0x0A) {
        return i + 4;
      }
    }
    return -1;
  }

  Future<void> _relay(Socket client, Socket upstream) async {
    final done = Completer<void>();
    final c2u = client.listen(
      (data) {
        try {
          upstream.add(data);
        } catch (_) {}
      },
      onError: (_) {
        if (!done.isCompleted) done.complete();
      },
      onDone: () {
        try {
          upstream.close();
        } catch (_) {}
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: true,
    );
    final u2c = upstream.listen(
      (data) {
        try {
          client.add(data);
        } catch (_) {}
      },
      onError: (_) {
        if (!done.isCompleted) done.complete();
      },
      onDone: () {
        try {
          client.close();
        } catch (_) {}
        if (!done.isCompleted) done.complete();
      },
      cancelOnError: true,
    );
    await done.future;
    await c2u.cancel();
    await u2c.cancel();
  }
}
