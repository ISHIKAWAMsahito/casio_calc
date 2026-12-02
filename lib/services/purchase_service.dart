import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 課金状態を配信するインターフェース。
abstract class PurchaseService extends ChangeNotifier {
  bool get isAdRemoved;

  /// 承認待ち（Ask to Buy / 支払い保留など）や購入処理中かどうか。
  bool get isPurchasePending;

  /// ストアから取得済みなら「¥300」のような表示用価格。未取得なら null。
  String? get removeAdsPrice;

  /// 「広告を非表示にする」買い切り商品を購入する。
  Future<bool> purchaseRemoveAds();

  /// 購入の復元。復元できた（または既に購入済み）なら true。
  Future<bool> restorePurchases();
}

/// `in_app_purchase` を利用する広告非表示商品の本番実装。
///
/// ストア側では [removeAdsProductId] を Non-Consumable として登録すること。
class InAppPurchaseService extends ChangeNotifier implements PurchaseService {
  InAppPurchaseService({InAppPurchase? inAppPurchase})
      : _inAppPurchase = inAppPurchase ?? InAppPurchase.instance;

  static const String removeAdsProductId = 'remove_ads';
  static const String _prefsKey = 'remove_ads_purchased';

  /// 購入結果が届かない場合（承認待ち等）にUIを解放するまでの時間。
  /// 解放後にストリームへ結果が届けば、そのまま権利が付与される。
  static const Duration _purchaseTimeout = Duration(minutes: 3);

  /// 復元対象が0件の場合 purchaseStream に何も流れないため、待機を打ち切る時間。
  static const Duration _restoreTimeout = Duration(seconds: 8);

  final InAppPurchase _inAppPurchase;
  StreamSubscription<List<PurchaseDetails>>? _purchaseSubscription;

  bool _isAdRemoved = false;
  bool _isPending = false;
  bool _initialized = false;
  bool _disposed = false;
  ProductDetails? _product;
  Completer<bool>? _purchaseCompleter;
  Completer<bool>? _restoreCompleter;

  @override
  bool get isAdRemoved => _isAdRemoved;

  @override
  bool get isPurchasePending => _isPending;

  @override
  String? get removeAdsPrice => _product?.price;

  /// 保存済みの購入状態を直ちに反映し、その後のストア更新も監視する。
  ///
  /// purchaseStream は未完了トランザクションの再送も受け取るため、
  /// アプリ起動直後（UI表示前）に必ず購読を開始する。
  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;

    final prefs = await SharedPreferences.getInstance();
    _isAdRemoved = prefs.getBool(_prefsKey) ?? false;

    _purchaseSubscription = _inAppPurchase.purchaseStream.listen(
      (purchases) => unawaited(_handlePurchaseUpdates(purchases)),
      onError: (Object _, StackTrace __) {
        _completePendingPurchase(false);
        _finishRestore(false);
      },
      onDone: () =>
          unawaited(_purchaseSubscription?.cancel() ?? Future<void>.value()),
    );

    // 価格表示用。起動をブロックしないよう待たない。
    unawaited(_loadProduct());
    notifyListeners();
  }

  Future<ProductDetails?> _loadProduct() async {
    if (_product != null) return _product;
    try {
      if (!await _inAppPurchase.isAvailable()) return null;
      final response = await _inAppPurchase.queryProductDetails(
        const <String>{removeAdsProductId},
      );
      if (response.error != null) return null;
      for (final details in response.productDetails) {
        if (details.id == removeAdsProductId) {
          _product = details;
          if (!_disposed) notifyListeners();
          return details;
        }
      }
    } catch (e) {
      debugPrint('Failed to load product details: $e');
    }
    return null;
  }

  @override
  Future<bool> purchaseRemoveAds() async {
    await initialize();
    if (_isAdRemoved) return true;

    // 購入処理中なら同じ結果を待つ（二重購入の防止）。
    final inFlight = _purchaseCompleter;
    if (inFlight != null) return inFlight.future;

    final product = await _loadProduct();
    if (product == null) return false;

    final completer = Completer<bool>();
    _purchaseCompleter = completer;
    try {
      final started = await _inAppPurchase.buyNonConsumable(
        purchaseParam: PurchaseParam(productDetails: product),
      );
      if (!started) _completePendingPurchase(false);
    } catch (e) {
      debugPrint('buyNonConsumable failed: $e');
      _completePendingPurchase(false);
    }

    return completer.future.timeout(
      _purchaseTimeout,
      onTimeout: () {
        _completePendingPurchase(false);
        return false;
      },
    );
  }

  @override
  Future<bool> restorePurchases() async {
    await initialize();
    if (_isAdRemoved) return true;

    final inFlight = _restoreCompleter;
    if (inFlight != null) return inFlight.future;

    if (!await _inAppPurchase.isAvailable()) return false;

    final completer = Completer<bool>();
    _restoreCompleter = completer;
    try {
      await _inAppPurchase.restorePurchases();
    } catch (e) {
      debugPrint('restorePurchases failed: $e');
      _finishRestore(false);
      return false;
    }

    // 復元結果は purchaseStream で受信して永続化する。
    return completer.future.timeout(
      _restoreTimeout,
      onTimeout: () {
        _finishRestore(false);
        return false;
      },
    );
  }

  Future<void> _handlePurchaseUpdates(List<PurchaseDetails> purchases) async {
    for (final purchase in purchases) {
      try {
        if (purchase.productID != removeAdsProductId) continue;

        switch (purchase.status) {
          case PurchaseStatus.pending:
            _setPending(true);
            break;
          case PurchaseStatus.purchased:
          case PurchaseStatus.restored:
            _setPending(false);
            await _grantRemoveAds();
            _completePendingPurchase(true);
            _finishRestore(true);
            break;
          case PurchaseStatus.error:
            _setPending(false);
            debugPrint(
              'Purchase error: code=${purchase.error?.code} '
              'message=${purchase.error?.message} '
              'details=${purchase.error?.details}',
            );
            if (_isAlreadyOwnedError(purchase.error)) {
              // 既に所有しているのに購入が拒否された場合は、復元で権利を回復する。
              unawaited(_recoverOwnedPurchase());
            } else {
              _completePendingPurchase(false);
              _finishRestore(false);
            }
            break;
          case PurchaseStatus.canceled:
            _setPending(false);
            _completePendingPurchase(false);
            _finishRestore(false);
            break;
        }
      } finally {
        // ストアが要求する完了処理を必ず行う。未完了の取引を残さない。
        // （Androidは未acknowledgeのまま3日経つと自動返金される）
        if (purchase.pendingCompletePurchase) {
          try {
            await _inAppPurchase.completePurchase(purchase);
          } catch (e) {
            debugPrint('completePurchase failed: $e');
          }
        }
      }
    }
  }

  /// Androidの「既に所有している」エラーかどうか。
  /// エラーの格納先はプラグイン版により異なるため、文字列でゆるく判定する。
  /// iOSでは復元時にApple IDの確認が出ることがあるため、自動復元は行わない。
  bool _isAlreadyOwnedError(IAPError? error) {
    if (defaultTargetPlatform != TargetPlatform.android || error == null) {
      return false;
    }
    final text = '${error.code} ${error.message} ${error.details}'
        .toLowerCase()
        .replaceAll('_', '')
        .replaceAll(' ', '');
    return text.contains('alreadyowned');
  }

  Future<void> _recoverOwnedPurchase() async {
    final restored = await restorePurchases();
    if (!restored) _completePendingPurchase(false);
  }

  Future<void> _grantRemoveAds() async {
    if (!_disposed && !_isAdRemoved) {
      _isAdRemoved = true;
      notifyListeners();
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefsKey, true);
    } catch (e) {
      // 保存に失敗しても、このセッション中は広告を非表示にする。
      debugPrint('Failed to persist purchase flag: $e');
    }
  }

  void _setPending(bool value) {
    if (_isPending == value) return;
    _isPending = value;
    if (!_disposed) notifyListeners();
  }

  void _completePendingPurchase(bool result) {
    final completer = _purchaseCompleter;
    if (completer == null || completer.isCompleted) return;
    _purchaseCompleter = null;
    completer.complete(result);
  }

  void _finishRestore(bool result) {
    final completer = _restoreCompleter;
    if (completer == null || completer.isCompleted) return;
    _restoreCompleter = null;
    completer.complete(result);
  }

  @override
  void dispose() {
    _disposed = true;
    _completePendingPurchase(false);
    _finishRestore(false);
    unawaited(_purchaseSubscription?.cancel() ?? Future<void>.value());
    super.dispose();
  }
}

/// MVP用モック実装。
/// 実際のストア課金は行わず、ローカルフラグ (SharedPreferences) の
/// ON/OFF切り替えのみで「購入完了 → 広告非表示」の動作確認ができる。
///
/// 本番サービスとは別のキーを使うため、モックでの購入が
/// 本番ビルドの「購入済み」状態に混入しない。
class MockPurchaseService extends ChangeNotifier implements PurchaseService {
  static const _prefsKey = 'mock_remove_ads_purchased';

  bool _isAdRemoved = false;
  bool _initialized = false;

  @override
  bool get isAdRemoved => _isAdRemoved;

  @override
  bool get isPurchasePending => false;

  @override
  String? get removeAdsPrice => '¥380';

  /// アプリ起動時に一度呼び出し、保存済みフラグを読み込む。
  Future<void> initialize() async {
    if (_initialized) return;
    final prefs = await SharedPreferences.getInstance();
    _isAdRemoved = prefs.getBool(_prefsKey) ?? false;
    _initialized = true;
    notifyListeners();
  }

  @override
  Future<bool> purchaseRemoveAds() async {
    // ストア通信をシミュレートし、即座に成功として扱う。
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefsKey, true);
    _isAdRemoved = true;
    notifyListeners();
    return true;
  }

  @override
  Future<bool> restorePurchases() async {
    final prefs = await SharedPreferences.getInstance();
    final restored = prefs.getBool(_prefsKey) ?? false;
    _isAdRemoved = restored;
    notifyListeners();
    return restored;
  }

  /// デバッグ・設定画面からの手動リセット用（QA目的）。
  Future<void> debugReset() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefsKey, false);
    _isAdRemoved = false;
    notifyListeners();
  }
}
