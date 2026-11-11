import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/native/qr_decoder.dart';
import 'package:meteor/widgets/qr_scanner/qr_scanner_view.dart';

/// Tries the QR scanner by hand in debug builds, before any flow uses it:
/// shows what it read as text and as bytes.
class QrScannerDebugPage extends StatefulWidget {
  const QrScannerDebugPage({super.key});

  @override
  State<QrScannerDebugPage> createState() => _QrScannerDebugPageState();
}

class _QrScannerDebugPageState extends State<QrScannerDebugPage> {
  ScannedQrCode? _code;
  int _attempt = 0;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final code = _code;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.qrScannerDebugTitle)),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: QrScannerView(
              key: ValueKey(_attempt),
              onScanned: (code) async {
                setState(() => _code = code);
                return true;
              },
            ),
          ),
          if (code != null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SelectableText(code.text),
                  const SizedBox(height: 8),
                  SelectableText(
                    code.bytes
                        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
                        .join(' '),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: FilledButton(
                      onPressed: () => setState(() {
                        _code = null;
                        _attempt++;
                      }),
                      child: Text(l10n.qrScannerDebugScanAgain),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
