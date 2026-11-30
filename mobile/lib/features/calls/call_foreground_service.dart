import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../core/logging/app_logger.dart';

/// Typed Dart bridge to `CallForegroundService.kt` and lock-screen / proximity
/// wake-lock helpers registered on `MainActivity.kt`.
///
/// Cleanly no-ops on non-Android platforms (including host-side unit tests).
class CallForegroundServiceBridge {
  CallForegroundServiceBridge({MethodChannel? channel, AppLogger? logger})
      : _channel = channel ?? const MethodChannel(_channelName),
        // ignore: prefer_initializing_formals
        _logger = logger {
    if (defaultTargetPlatform == TargetPlatform.android) {
      _channel.setMethodCallHandler(_handleNativeCall);
    }
  }

  static const String _channelName = 'com.cpchat.mobile/call_service';

  final MethodChannel _channel;
  final AppLogger? _logger;
  VoidCallback? onHangupPressed;

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (call.method == 'onHangupPressed') {
      onHangupPressed?.call();
    }
  }

  Future<void> start({
    required String title,
    String subtitle = 'Tap to return to call',
    bool withCamera = false,
  }) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('start', {
        'title': title,
        'subtitle': subtitle,
        'withCamera': withCamera,
      });
    } on MissingPluginException {
      // Ignored in tests / unsupported hosts.
    } catch (error) {
      _logger?.warn(
        'call',
        'fgs_start_failed',
        meta: {'with_camera': withCamera, 'error': error.toString()},
      );
      debugPrint('CallForegroundService start failed: $error');
    }
  }

  Future<void> update({
    required String title,
    String subtitle = 'Tap to return to call',
    bool withCamera = false,
  }) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('update', {
        'title': title,
        'subtitle': subtitle,
        'withCamera': withCamera,
      });
    } on MissingPluginException {
      // Ignored in tests / unsupported hosts.
    } catch (error) {
      _logger?.warn(
        'call',
        'fgs_update_failed',
        meta: {'with_camera': withCamera, 'error': error.toString()},
      );
      debugPrint('CallForegroundService update failed: $error');
    }
  }

  Future<void> stop() async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('stop');
    } on MissingPluginException {
      // Ignored in tests / unsupported hosts.
    } catch (error) {
      _logger?.warn(
        'call',
        'fgs_stop_failed',
        meta: {'error': error.toString()},
      );
      debugPrint('CallForegroundService stop failed: $error');
    }
  }

  Future<void> setLockScreenVisible(bool visible) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('setLockScreenVisible', {
        'visible': visible,
      });
    } on MissingPluginException {
      // Ignored in tests / unsupported hosts.
    } catch (error) {
      _logger?.warn(
        'call',
        'lock_screen_toggle_failed',
        meta: {'visible': visible, 'error': error.toString()},
      );
      debugPrint('setLockScreenVisible failed: $error');
    }
  }

  Future<void> setProximityWakeLock(bool enabled) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('setProximityWakeLock', {
        'enabled': enabled,
      });
    } on MissingPluginException {
      // Ignored in tests / unsupported hosts.
    } catch (error) {
      _logger?.warn(
        'call',
        'proximity_wakelock_failed',
        meta: {'enabled': enabled, 'error': error.toString()},
      );
      debugPrint('setProximityWakeLock failed: $error');
    }
  }

  void dispose() {
    onHangupPressed = null;
    if (defaultTargetPlatform == TargetPlatform.android) {
      _channel.setMethodCallHandler(null);
    }
  }
}
