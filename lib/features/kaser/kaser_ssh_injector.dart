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

  /// Reloads merged SSH entries from [workingDir] if the Desktop injector is currently running.
  Future<void> reloadFromStore(String workingDir) async {
    if (!isRunning) return;
    final entries = kaserLoadSshStoreSync(workingDir);
    await start(entries);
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
        final expectedResponses = await _sendPayload(upstream, entry);
        final headersDone = Completer<void>();
        final done = Completer<void>();
        final parser = _HttpUpgradeParser(expectedResponses: expectedResponses);
        var parsingHeaders = true;

        u2c = upstream.listen(
          (data) {
            if (parsingHeaders) {
              try {
                final finished = parser.feed(data);
                if (finished) {
                  parsingHeaders = false;
                  final leftover = parser.takeLeftover();
                  if (leftover.isNotEmpty) {
                    try {
                      client.add(leftover);
                    } catch (_) {}
                  }
                  if (!headersDone.isCompleted) headersDone.complete();
                }
              } catch (err) {
                if (!headersDone.isCompleted) headersDone.completeError(err);
                if (!done.isCompleted) done.complete();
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
    final isTls =
        entry.mode == KaserSshMode.tlsSni ||
        entry.mode == KaserSshMode.tlsPayload ||
        entry.mode == KaserSshMode.proxyTlsPayload;
    final useProxy =
        entry.proxyHost.isNotEmpty &&
        entry.proxyPort > 0 &&
        (entry.mode == KaserSshMode.proxyPayload ||
            entry.mode == KaserSshMode.proxyTlsPayload ||
            entry.mode == KaserSshMode.tlsSni ||
            entry.mode == KaserSshMode.tlsPayload);
    final dialHost = useProxy ? entry.proxyHost : entry.host;
    final dialPort = useProxy
        ? entry.proxyPort
        : (isTls && entry.sslPort > 0 ? entry.sslPort : entry.port);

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
      case KaserSshMode.proxyTlsPayload:
        final trimmedSni = entry.sni.trim();
        final sni = trimmedSni.isNotEmpty ? trimmedSni : entry.host;
        final tls = await SecureSocket.secure(
          tcp,
          host: sni,
          supportedProtocols: entry.alpn.isEmpty ? null : entry.alpn,
          onBadCertificate: entry.allowInsecure ? (_) => true : null,
        ).timeout(timeout);
        return (
          socket: tls,
          needsHttpPayload:
              entry.mode == KaserSshMode.tlsPayload ||
              entry.mode == KaserSshMode.proxyTlsPayload,
        );
    }
  }

  Future<int> _sendPayload(Socket socket, KaserSshEntry entry) async {
    final usesProxyAuth =
        entry.mode == KaserSshMode.proxyPayload ||
        entry.mode == KaserSshMode.proxyTlsPayload;
    final chunks = kaserRenderSshPayload(
      entry.payload,
      host: entry.host,
      port: entry.port,
      proxyUser: usesProxyAuth ? entry.proxyUser : '',
      proxyPass: usesProxyAuth ? entry.proxyPass : '',
    );
    final joined = StringBuffer();
    for (final chunk in chunks) {
      joined.write(chunk.data);
      if (chunk.delayBeforeMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: chunk.delayBeforeMs));
      }
      socket.add(chunk.bytes);
      await socket.flush();
    }
    return kaserCountHttpRequests(joined.toString());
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

enum _HttpParsePhase { header, fixedBody, chunkSize, chunkData, chunkCrlf, chunkTrailer }

/// Parses one or more HTTP responses (single & double payloads, `100 Continue`, and intermediate
/// `3xx`/`2xx` responses with `Transfer-Encoding: chunked` or `Content-Length` bodies) without
/// losing any trailing SSH banner bytes delivered in the same TCP packet.
class _HttpUpgradeParser {
  _HttpUpgradeParser({required this.expectedResponses});

  static const _maxHeaderBytes = 16384;
  static const _maxDrainBytes = 1048576;
  static final _codeRx = RegExp(r'^HTTP/\d\.\d\s+(\d{3})\b');

  final int expectedResponses;
  final List<int> _buf = [];
  _HttpParsePhase _phase = _HttpParsePhase.header;
  int _nonContinueRead = 0;
  int _remaining = 0;
  int _drained = 0;

  bool feed(List<int> data) {
    _buf.addAll(data);
    final maxHeaders = (expectedResponses < 1 ? 1 : expectedResponses) + 3;

    while (true) {
      switch (_phase) {
        case _HttpParsePhase.header:
          if (_nonContinueRead > 0 && _buf.length >= 4) {
            if (_buf[0] == 0x53 && _buf[1] == 0x53 && _buf[2] == 0x48 && _buf[3] == 0x2D) {
              // Already received raw `SSH-` banner after an intermediate 200 response.
              return true;
            }
          }
          final headerEnd = _indexOfHeaderEnd(_buf);
          if (headerEnd < 0) {
            if (_buf.length > _maxHeaderBytes) {
              throw const FormatException('HTTP response header too large');
            }
            return false;
          }
          final headerText = String.fromCharCodes(_buf.sublist(0, headerEnd));
          _buf.removeRange(0, headerEnd);

          final lines = headerText.split('\r\n');
          final firstLine = lines.isNotEmpty ? lines.first.trim() : '';
          final match = _codeRx.firstMatch(firstLine);
          if (match == null) {
            throw const FormatException('Invalid HTTP status line');
          }
          final statusCode = int.tryParse(match.group(1)!) ?? 0;

          if (statusCode == 101) {
            return true;
          }
          if (statusCode >= 100 && statusCode <= 199) {
            continue;
          }

          _nonContinueRead++;
          if (_nonContinueRead >= expectedResponses) {
            if (statusCode >= 200 && statusCode <= 299) {
              return true;
            }
            throw HandshakeException('Upstream proxy rejected payload (HTTP $statusCode)');
          }
          if (_nonContinueRead >= maxHeaders) {
            throw const HandshakeException('Too many HTTP responses before tunnel upgrade');
          }

          var isChunked = false;
          var contentLength = -1;
          for (var i = 1; i < lines.length; i++) {
            final line = lines[i];
            final colon = line.indexOf(':');
            if (colon <= 0) continue;
            final key = line.substring(0, colon).trim().toLowerCase();
            final val = line.substring(colon + 1).trim();
            if (key == 'transfer-encoding' && val.toLowerCase().contains('chunked')) {
              isChunked = true;
            } else if (key == 'content-length') {
              contentLength = int.tryParse(val) ?? -1;
            }
          }
          if (isChunked) {
            _drained = 0;
            _phase = _HttpParsePhase.chunkSize;
          } else if (contentLength > 0) {
            _remaining = contentLength;
            _phase = _HttpParsePhase.fixedBody;
          }
          // Otherwise no body: loop straight into reading the next response header.

        case _HttpParsePhase.fixedBody:
          if (_buf.isEmpty) return false;
          final take = _buf.length < _remaining ? _buf.length : _remaining;
          _buf.removeRange(0, take);
          _remaining -= take;
          if (_remaining == 0) {
            _phase = _HttpParsePhase.header;
          }

        case _HttpParsePhase.chunkSize:
          final nl = _buf.indexOf(0x0A);
          if (nl < 0) {
            if (_buf.length > 4096) throw const FormatException('HTTP chunk size line too long');
            return false;
          }
          final lineEnd = nl > 0 && _buf[nl - 1] == 0x0D ? nl - 1 : nl;
          final sizeLine = String.fromCharCodes(_buf.sublist(0, lineEnd)).trim();
          _buf.removeRange(0, nl + 1);
          final semi = sizeLine.indexOf(';');
          final hex = (semi >= 0 ? sizeLine.substring(0, semi) : sizeLine).trim();
          final chunkSize = int.tryParse(hex, radix: 16);
          if (chunkSize == null || chunkSize < 0) {
            throw const FormatException('Invalid chunked body size');
          }
          if (chunkSize == 0) {
            _phase = _HttpParsePhase.chunkTrailer;
          } else {
            _remaining = chunkSize;
            _phase = _HttpParsePhase.chunkData;
          }

        case _HttpParsePhase.chunkData:
          if (_buf.isEmpty) return false;
          final take = _buf.length < _remaining ? _buf.length : _remaining;
          _buf.removeRange(0, take);
          _remaining -= take;
          _drained += take;
          if (_drained > _maxDrainBytes) {
            throw const FormatException('Intermediate HTTP body too large');
          }
          if (_remaining == 0) {
            _phase = _HttpParsePhase.chunkCrlf;
          }

        case _HttpParsePhase.chunkCrlf:
          final nl = _buf.indexOf(0x0A);
          if (nl < 0) return false;
          _buf.removeRange(0, nl + 1);
          _phase = _HttpParsePhase.chunkSize;

        case _HttpParsePhase.chunkTrailer:
          final nl = _buf.indexOf(0x0A);
          if (nl < 0) return false;
          final lineEnd = nl > 0 && _buf[nl - 1] == 0x0D ? nl - 1 : nl;
          _buf.removeRange(0, nl + 1);
          if (lineEnd == 0) {
            _phase = _HttpParsePhase.header;
          }
      }
    }
  }

  List<int> takeLeftover() {
    final out = List<int>.from(_buf);
    _buf.clear();
    return out;
  }

  static int _indexOfHeaderEnd(List<int> buf) {
    for (var i = 0; i <= buf.length - 4; i++) {
      if (buf[i] == 0x0D && buf[i + 1] == 0x0A && buf[i + 2] == 0x0D && buf[i + 3] == 0x0A) {
        return i + 4;
      }
    }
    return -1;
  }
}
