import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/purchase_service.dart';

/// 歯車アイコンから開く設定ダイアログ。
/// 「広告を非表示にする」買い切り購入 と「購入の復元」を提供する。
class SettingsDialog extends StatefulWidget {
  const SettingsDialog({super.key});

  static Future<void> show(BuildContext context) {
    return showDialog(
      context: context,
      builder: (_) => const SettingsDialog(),
    );
  }

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

enum _Action { purchase, restore }

class _SettingsDialogState extends State<SettingsDialog> {
  /// 実行中の操作。null でなければボタンを無効化する。
  _Action? _running;

  bool get _busy => _running != null;

  Future<void> _purchase(PurchaseService service) async {
    if (_busy) return;
    // ダイアログが閉じられても結果を通知できるよう、await前に取得しておく。
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _running = _Action.purchase);

    final ok = await service.purchaseRemoveAds();

    if (mounted) setState(() => _running = null);

    final String message;
    if (ok) {
      message = '購入が完了しました';
    } else if (service.isPurchasePending) {
      message = '購入を処理中です。完了すると自動で広告が非表示になります';
    } else {
      message = '購入を完了できませんでした。通信状況を確認して、もう一度お試しください';
    }
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _restore(PurchaseService service) async {
    if (_busy) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _running = _Action.restore);

    final restored = await service.restorePurchases();

    if (mounted) setState(() => _running = null);

    messenger.showSnackBar(
      SnackBar(
        content: Text(
          restored ? '購入情報を復元しました' : '復元できる購入情報が見つかりませんでした',
        ),
      ),
    );
  }

  Widget? _spinnerFor(_Action action) {
    if (_running != action) return null;
    return const SizedBox(
      width: 20,
      height: 20,
      child: CircularProgressIndicator(strokeWidth: 2),
    );
  }

  // lib/ui/widgets/settings_dialog.dart の _purchaseSubtitle
String _purchaseSubtitle(PurchaseService service) {
  if (service.isAdRemoved) return '購入済み';
  if (service.isPurchasePending) return '処理中です。完了すると自動で反映されます';

  final price = service.removeAdsPrice;
  return price != null ? '$price（買い切り）' : '買い切り（永久に広告非表示）';
}

  @override
  Widget build(BuildContext context) {
    final purchaseService = context.watch<PurchaseService>();
    final removed = purchaseService.isAdRemoved;

    return AlertDialog(
      title: const Text('設定'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(
            leading: Icon(
              removed ? Icons.check_circle : Icons.block,
              color: removed ? Colors.green : Colors.grey,
            ),
            title: Text(removed ? '広告は非表示です' : '広告を非表示にする'),
            subtitle: Text(_purchaseSubtitle(purchaseService)),
            trailing: _spinnerFor(_Action.purchase),
            enabled: !removed && !_busy,
            onTap: (removed || _busy) ? null : () => _purchase(purchaseService),
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.restore),
            title: const Text('購入の復元'),
            trailing: _spinnerFor(_Action.restore),
            enabled: !_busy,
            onTap: _busy ? null : () => _restore(purchaseService),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('閉じる'),
        ),
      ],
    );
  }
}
