import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../services/pairing_code.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_text.dart';

/// Whether this device can scan a pairing QR code: phones and tablets.
bool get canScanPairingCode =>
    !kIsWeb && (Platform.isAndroid || Platform.isIOS);

/// Opens the camera to scan a host's pairing QR code. Completes with the
/// pairing it describes, or null when the user backs out.
Future<ScannedPairing?> scanPairingCode(BuildContext context) =>
    Navigator.of(context).push<ScannedPairing>(
      MaterialPageRoute(builder: (_) => const _PairScannerPage()),
    );

class _PairScannerPage extends StatefulWidget {
  const _PairScannerPage();

  @override
  State<_PairScannerPage> createState() => _PairScannerPageState();
}

class _PairScannerPageState extends State<_PairScannerPage> {
  final _controller = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
  );
  bool _done = false;
  String? _rejected;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_done) return;
    for (final barcode in capture.barcodes) {
      final pairing = ScannedPairing.parse(barcode.rawValue);
      if (pairing != null) {
        _done = true;
        Navigator.of(context).pop(pairing);
        return;
      }
    }
    if (_rejected == null) {
      setState(
        () => _rejected =
            'That QR code is not an Erebrus AI pairing code. On the host, open Settings → Local server → Pair.',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Scan pairing code'),
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
            errorBuilder: (context, error) => _ScannerMessage(
              icon: Symbols.no_photography,
              text: error.errorCode == MobileScannerErrorCode.permissionDenied
                  ? 'Erebrus AI needs the camera to scan a pairing code. Allow camera access in system settings, or connect manually.'
                  : 'The camera could not start: ${error.errorCode.message}',
            ),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: _ScannerHint(
                  text:
                      _rejected ??
                      'On the host, open Settings → Local server → Pair and point the camera at its code.',
                  warning: _rejected != null,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ScannerHint extends StatelessWidget {
  const _ScannerHint({required this.text, this.warning = false});

  final String text;
  final bool warning;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: AppColors.surface.withA(0.92),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: warning ? AppColors.warn : AppColors.stroke),
      ),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: AppText.grotesk(13, color: AppColors.textPrimary, height: 1.4),
      ),
    );
  }
}

class _ScannerMessage extends StatelessWidget {
  const _ScannerMessage({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: AppColors.bg,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 36, color: AppColors.textSecondary),
              const SizedBox(height: 14),
              Text(
                text,
                textAlign: TextAlign.center,
                style: AppText.grotesk(
                  14,
                  color: AppColors.textSecondary,
                  height: 1.45,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
