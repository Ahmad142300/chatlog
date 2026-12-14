import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui';
import 'package:cryptography/cryptography.dart';
import 'package:sqflite_sqlcipher/sqflite.dart' show ConflictAlgorithm;
import 'package:path/path.dart';

import 'device_registration.dart';
import 'key_service.dart';
import 'models.dart';

class PairingCrypto {
  static final _x25519 = X25519();
  static final _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  static final _aesGcm = AesGcm.with256bits();

  static Future<SecretKey> deriveSessionKey({
    required List<int> localPrivateKeyBytes,
    required List<int> peerPublicKeyBytes,
  }) async {
    final localKeyPair = await _x25519.newKeyPairFromSeed(localPrivateKeyBytes);
    final peerPublicKey = SimplePublicKey(
      peerPublicKeyBytes,
      type: KeyPairType.x25519,
    );
    final sharedSecret = await _x25519.sharedSecretKey(
      keyPair: localKeyPair,
      remotePublicKey: peerPublicKey,
    );
    return _hkdf.deriveKey(
      secretKey: sharedSecret,
      info: utf8.encode('personal_chat_log_pair_v1'),
    );
  }

  static Future<Uint8List> encrypt(Uint8List plaintext, SecretKey key) async {
    final box = await _aesGcm.encrypt(plaintext, secretKey: key);
    return Uint8List.fromList([
      ...box.nonce,
      ...box.cipherText,
      ...box.mac.bytes,
    ]);
  }

  static Future<Uint8List> decrypt(Uint8List packet, SecretKey key) async {
    final nonce = packet.sublist(0, 12);
    final mac = Mac(packet.sublist(packet.length - 16));
    final cipherText = packet.sublist(12, packet.length - 16);
    final clear = await _aesGcm.decrypt(
      SecretBox(cipherText, nonce: nonce, mac: mac),
      secretKey: key,
    );
    return Uint8List.fromList(clear);
  }
}

class PairingHostService {
  ServerSocket? _server;

  Future<String> startHosting({VoidCallback? onPairedSuccess}) async {
    final ip = await _getLocalLanIp();
    final pin = (100000 + Random.secure().nextInt(900000)).toString();
    final localId = DeviceRegistrationService.deviceId!;
    final localPubKey = await KeyService().getPublicKeyBase64();

    _server = await ServerSocket.bind(InternetAddress.anyIPv4, 45455);
    _server!.listen((client) => _handleClient(client, pin, onPairedSuccess));

    return jsonEncode({
      'ip': ip,
      'port': _server!.port,
      'device_id': localId,
      'public_key': localPubKey,
      'pin': pin,
    });
  }

  Future<void> _handleClient(
    Socket client,
    String expectedPin,
    VoidCallback? onPairedSuccess,
  ) async {
    try {
      final lines = utf8.decoder.bind(client).transform(const LineSplitter());
      final req = jsonDecode(await lines.first) as Map<String, dynamic>;
      if (req['pin'] != expectedPin) return;

      final db = await DatabaseService().database;
      await db.insert('devices', {
        'device_id': req['device_id'],
        'device_name': req['device_name'],
        'public_key': req['public_key'],
        'is_self': 0,
        'created_at': DateTime.now().millisecondsSinceEpoch,
      }, conflictAlgorithm: ConflictAlgorithm.replace);

      final snapshot = {
        'devices': await db.query('devices'),
        'messages': await db.query('messages', orderBy: 'timestamp ASC'),
        'attachments': await db.query('attachments'),
      };

      final sessionKey = await PairingCrypto.deriveSessionKey(
        localPrivateKeyBytes: await KeyService().getPrivateKeyBytes(),
        peerPublicKeyBytes: base64Decode(req['public_key'] as String),
      );
      final encrypted = await PairingCrypto.encrypt(
        Uint8List.fromList(utf8.encode(jsonEncode(snapshot))),
        sessionKey,
      );

      final header = ByteData(4)..setUint32(0, encrypted.length);
      client.add(header.buffer.asUint8List());
      client.add(encrypted);
      await client.flush();

      /////////////////// START
      final mediaDir = await getAppMediaDirectory();
      final attachments = snapshot['attachments'] as List<Map<String, dynamic>>;

      final filesToSend = <String, File>{};
      for (final att in attachments) {
        final rawPath = att['file_path'] as String?;
        if (rawPath == null || rawPath.isEmpty) continue;

        final fileName = basename(rawPath);
        final file = File(rawPath); // rawPath is already absolute on host
        final fallbackFile = File(join(mediaDir.path, fileName));

        if (await file.exists()) {
          filesToSend[fileName] = file;
        } else if (await fallbackFile.exists()) {
          filesToSend[fileName] = fallbackFile;
        }
      }
      // Write 4-byte file count
      final countHeader = ByteData(4)..setUint32(0, filesToSend.length);
      client.add(countHeader.buffer.asUint8List());

      // Stream each encrypted file
      for (final entry in filesToSend.entries) {
        final encPath = await PairingCrypto.encrypt(
          Uint8List.fromList(utf8.encode(entry.key)),
          sessionKey,
        );
        final fileBytes = await entry.value.readAsBytes();
        final encFile = await PairingCrypto.encrypt(fileBytes, sessionKey);

        final pathLen = ByteData(4)..setUint32(0, encPath.length);
        final fileLen = ByteData(8)..setUint64(0, encFile.length);

        client.add(pathLen.buffer.asUint8List());
        client.add(encPath);
        client.add(fileLen.buffer.asUint8List());
        client.add(encFile);
        await client.flush();
      }
      //////// END
      onPairedSuccess?.call();
    } finally {
      await client.close();
      await stopHosting();
    }
  }

  Future<String> _getLocalLanIp() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLinkLocal: false,
    );

    // 1. Prefer private LAN addresses on Wi-Fi / Ethernet interfaces
    for (final iface in interfaces) {
      final name = iface.name.toLowerCase();
      final isLanIface =
          name.startsWith('wlan') ||
          name.startsWith('en') ||
          name.startsWith('eth') ||
          name.startsWith('wl');
      if (!isLanIface) continue;

      for (final addr in iface.addresses) {
        if (!addr.isLoopback && _isPrivateLanIp(addr.address)) {
          return addr.address;
        }
      }
    }

    // 2. Fallback: any private LAN IPv4 that isn't cellular/VPN/Docker
    for (final iface in interfaces) {
      final name = iface.name.toLowerCase();
      if (name.startsWith('rmnet') ||
          name.startsWith('ccmni') ||
          name.startsWith('v4-') ||
          name.startsWith('tun') ||
          name.startsWith('docker') ||
          name.startsWith('br-')) {
        continue;
      }
      for (final addr in iface.addresses) {
        if (!addr.isLoopback && _isPrivateLanIp(addr.address)) {
          return addr.address;
        }
      }
    }

    throw Exception('No LAN IPv4 address found');
  }

  bool _isPrivateLanIp(String ip) {
    return ip.startsWith('192.168.') ||
        ip.startsWith('10.') ||
        RegExp(r'^172\.(1[6-9]|2\d|3[0-1])\.').hasMatch(ip);
  }

  Future<void> stopHosting() async {
    await _server?.close();
    _server = null;
  }
}

class PairingClientService {
  Future<void> joinAndCloneDatabase(String qrPayloadJson) async {
    final host = jsonDecode(qrPayloadJson) as Map<String, dynamic>;
    final socket = await Socket.connect(
      host['ip'] as String,
      host['port'] as int,
      timeout: const Duration(seconds: 10),
    );

    try {
      final localId = DeviceRegistrationService.deviceId!;
      final localPubKey = await KeyService().getPublicKeyBase64();

      socket.write(
        '${jsonEncode({'device_id': localId, 'device_name': Platform.localHostname, 'public_key': localPubKey, 'pin': host['pin']})}\n',
      );
      await socket.flush();

      final builder = await socket.fold<BytesBuilder>(
        BytesBuilder(),
        (b, chunk) => b..add(chunk),
      ); //this will read all data until the socket is closed
      final raw = builder.takeBytes();
      final len = ByteData.sublistView(raw, 0, 4).getUint32(0);
      final encrypted = raw.sublist(4, 4 + len);

      final sessionKey = await PairingCrypto.deriveSessionKey(
        localPrivateKeyBytes: await KeyService().getPrivateKeyBytes(),
        peerPublicKeyBytes: base64Decode(host['public_key'] as String),
      );
      final decrypted = await PairingCrypto.decrypt(encrypted, sessionKey);
      final snapshot =
          jsonDecode(utf8.decode(decrypted)) as Map<String, dynamic>;

      //////// START
      final mediaDir = await getAppMediaDirectory();
      var offset = 4 + len;

      if (offset + 4 <= raw.length) {
        final fileCount = ByteData.sublistView(
          raw,
          offset,
          offset + 4,
        ).getUint32(0);
        offset += 4;

        for (var i = 0; i < fileCount; i++) {
          final pathLen = ByteData.sublistView(
            raw,
            offset,
            offset + 4,
          ).getUint32(0);
          offset += 4;
          final fileName = utf8.decode(
            await PairingCrypto.decrypt(
              raw.sublist(offset, offset + pathLen),
              sessionKey,
            ),
          );
          offset += pathLen;

          final fileLen = ByteData.sublistView(
            raw,
            offset,
            offset + 8,
          ).getUint64(0);
          offset += 8;
          final fileBytes = await PairingCrypto.decrypt(
            raw.sublist(offset, offset + fileLen),
            sessionKey,
          );
          offset += fileLen;

          final outFile = File(join(mediaDir.path, basename(fileName)));
          await outFile.parent.create(recursive: true);
          await outFile.writeAsBytes(fileBytes, flush: true);
        }
      }
      ///////  END
      final db = await DatabaseService().database;
      await db.transaction((txn) async {
        for (final row in (snapshot['devices'] as List)) {
          final map = Map<String, dynamic>.from(row as Map);
          map['is_self'] = (map['device_id'] == localId) ? 1 : 0;
          await txn.insert(
            'devices',
            map,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        for (final row in (snapshot['messages'] as List)) {
          await txn.insert(
            'messages',
            Map<String, dynamic>.from(row as Map),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        for (final row in (snapshot['attachments'] as List)) {
          final map = Map<String, dynamic>.from(row as Map);
          final rawPath = map['file_path'] as String?;
          if (rawPath != null && rawPath.isNotEmpty) {
            map['file_path'] = join(mediaDir.path, basename(rawPath));
          }
          await txn.insert(
            'attachments',
            map,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      });
    } finally {
      await socket.close();
    }
  }
}
