import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'huangguo_client.dart';

/// Minimal storage surface so the settings rules can be tested without a keychain.
abstract class HuangguoKeyValue {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class SecureHuangguoKeyValue implements HuangguoKeyValue {
  SecureHuangguoKeyValue([FlutterSecureStorage? storage])
      : _storage = storage ?? const FlutterSecureStorage();
  final FlutterSecureStorage _storage;
  @override
  Future<String?> read(String key) => _storage.read(key: key);
  @override
  Future<void> write(String key, String value) => _storage.write(key: key, value: value);
  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// Keeps the 红果短剧 config twice: typed in on this phone, and pushed from the Hub.
/// The Hub copy wins while it exists, the same rule as the TMDB key.
class HuangguoSettingsStore {
  HuangguoSettingsStore({required HuangguoKeyValue storage}) : _storage = storage;

  final HuangguoKeyValue _storage;

  /// True when a 红果 config exists (from Hub or this phone). Drives the 短剧 category.
  final ValueNotifier<bool> configured = ValueNotifier<bool>(false);

  Future<void> refreshConfigured() async {
    configured.value = await isConfigured();
  }

  static const localBaseKey = 'cineo.huangguo.local_base_url';
  static const localKeyKey = 'cineo.huangguo.local_api_key';
  static const cloudBaseKey = 'cineo.hub.cloud_huangguo_base_url';
  static const cloudKeyKey = 'cineo.hub.cloud_huangguo_api_key';

  Future<HuangguoConfig?> localConfig() => _read(localBaseKey, localKeyKey);

  Future<HuangguoConfig?> cloudConfig() => _read(cloudBaseKey, cloudKeyKey);

  /// The config the app uses: Hub first, then the phone's own entry.
  Future<HuangguoConfig?> resolved() async => (await cloudConfig()) ?? (await localConfig());

  /// Whether the 短剧 category should be shown.
  Future<bool> isConfigured() async => (await resolved()) != null;

  Future<void> saveLocal({required String baseUrl, required String apiKey}) async {
    final config = _validated(baseUrl, apiKey);
    await _storage.write(localBaseKey, config.baseUrl);
    await _storage.write(localKeyKey, config.apiKey);
    await refreshConfigured();
  }

  Future<void> clearLocal() async {
    await _storage.delete(localBaseKey);
    await _storage.delete(localKeyKey);
    await refreshConfigured();
  }

  /// `value` is the Hub's `huangguo` field: a map saves it, null clears it.
  Future<void> applyCloud(Object? value) async {
    if (value == null) {
      await _storage.delete(cloudBaseKey);
      await _storage.delete(cloudKeyKey);
      await refreshConfigured();
      return;
    }
    if (value is! Map) throw const HuangguoException('Hub 下发的红果配置格式不正确');
    final config = _validated(
      value['base_url'] as String? ?? '',
      value['api_key'] as String? ?? '',
    );
    await _storage.write(cloudBaseKey, config.baseUrl);
    await _storage.write(cloudKeyKey, config.apiKey);
    await refreshConfigured();
  }

  Future<HuangguoConfig?> _read(String baseKey, String keyKey) async {
    final base = await _storage.read(baseKey);
    final key = await _storage.read(keyKey);
    if (base == null || key == null || key.isEmpty) return null;
    final normalized = normalizeHuangguoBaseUrl(base);
    if (normalized == null) return null;
    return HuangguoConfig(baseUrl: normalized, apiKey: key);
  }

  HuangguoConfig _validated(String baseUrl, String apiKey) {
    final normalized = normalizeHuangguoBaseUrl(baseUrl);
    if (normalized == null) throw const HuangguoException('请输入有效的 http 或 https 地址');
    final key = apiKey.trim();
    if (key.isEmpty) throw const HuangguoException('请填写红果短剧密钥');
    return HuangguoConfig(baseUrl: normalized, apiKey: key);
  }
}
