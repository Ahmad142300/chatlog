import 'package:flutter/material.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../services/device_registration.dart';
import '../services/models.dart';
import 'chat_log.dart';
import '../services/update_ui.dart';
import 'dart:io';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../services/pairing_service.dart';

class LoginPage extends StatelessWidget {
  const LoginPage({super.key, required this.db});

  final Database db;
  Future<void> _onJoinExistingSession(BuildContext context) async {
    // 1. Register local device_id & X25519 keys first so this device has a public key to send
    await DeviceRegistrationService.registerDevice(db);

    try {
      if (!context.mounted) return;
      final payload = await _promptForPairingPayload(context);
      if (payload == null || payload.trim().isEmpty) {
        await DeviceRegistrationService.clearDeviceRegistration();
        return;
      }

      // 2. Connect to Host over TCP, exchange keys, and clone encrypted DB
      await PairingClientService().joinAndCloneDatabase(payload.trim());
      if (!context.mounted) return;
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(builder: (_) => ChatLogPage(db: db)),
      );
    } catch (e) {
      // 3. Roll back temporary keys on failure so LoginPage remains active on restart
      await DeviceRegistrationService.clearDeviceRegistration();
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Pairing failed: $e')));
    }
  }

  Future<String?> _promptForPairingPayload(BuildContext context) async {
    if (Platform.isLinux || Platform.isMacOS || Platform.isWindows) {
      final controller = TextEditingController();
      return showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Enter Pairing Code'),
          content: TextField(
            controller: controller,
            decoration: const InputDecoration(
              hintText: '{"ip": "...", "port": ...}',
            ),
            maxLines: 3,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(ctx, controller.text),
              child: const Text('Connect'),
            ),
          ],
        ),
      );
    }
    bool handled = false;
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Scan Host QR Code'),
        content: SizedBox(
          width: 260,
          height: 260,
          child: MobileScanner(
            onDetect: (capture) {
              if (handled) return;
              final rawValue = capture.barcodes.firstOrNull?.rawValue;
              if (rawValue != null && rawValue.isNotEmpty) {
                handled = true;
                Navigator.pop(ctx, rawValue);
              }
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Login'),
        actions: [
          IconButton(
            icon: const Icon(
              Icons.system_update,
              color: Color.fromARGB(255, 13, 222, 34),
            ),
            tooltip: 'Check for Updates',
            onPressed: () => UpdateUI.checkWithFeedback(context),
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.only(bottom: 32.0, left: 16.0, right: 16.0),
        child: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 16.0),
                child: SizedBox(
                  height: 56.0,
                  child: FilledButton(
                    // make this button look diffrent when hovered or pressed
                    // style: AppButtonStyles.primaryWithHoverBorder(context),
                    onPressed: () async {
                      print("Initiate new encrypted session button pressed");
                      final db = await DatabaseService().database;
                      await DeviceRegistrationService.registerDevice(db);

                      // Navigate to ChatLogPage after registration
                      Navigator.pushReplacement(
                        context,
                        MaterialPageRoute(
                          builder: (context) => ChatLogPage(db: db),
                        ),
                      );
                    },
                    child: Text(
                      "Initiate new encrypted session",
                      style: TextStyle(color: colorScheme.onPrimary),
                    ),
                  ),
                ),
              ),

              SizedBox(
                height: 56.0,
                child: FilledButton(
                  // style: AppButtonStyles.primaryWithHoverBorder(context),
                  onPressed: () => _onJoinExistingSession(context),
                  child: Text(
                    "Join existing session",
                    style: TextStyle(color: colorScheme.onPrimary),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
