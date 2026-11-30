import 'dart:convert';

import '../utils/encrypt.dart';
import '../utils/storage.dart';

/// 登录时记住的凭据，用于账号过期后一键重新登录。
///
/// 密码用本地固定密钥做 AES 加解密，只是避免明文落盘，不是安全存储；
/// 真要防本地取证得换 Keychain，这里按现有依赖实现。
class LoginCredential {
  final String account;
  final String password;
  final String type; // password / captcha / qr

  const LoginCredential({
    required this.account,
    required this.password,
    required this.type,
  });

  bool get hasPassword => type == 'password' && password.isNotEmpty;
}

class CredentialStore {
  CredentialStore._();

  static const _prefix = 'login_cred_';
  static const _aesKey = 'CourseHelper_Local_Cred_Key_2026';

  static Future<void> save(
    String accountKey, {
    required String account,
    required String type,
    String password = '',
  }) async {
    if (accountKey.isEmpty) return;
    final data = json.encode({
      'account': account,
      'password': password.isEmpty
          ? ''
          : EncryptionUtil.aesCbcEncrypt(password, _aesKey),
      'type': type,
    });
    await StorageManager.prefs.setString('$_prefix$accountKey', data);
  }

  static LoginCredential? load(String accountKey) {
    final raw = StorageManager.prefs.getString('$_prefix$accountKey');
    if (raw == null || raw.isEmpty) return null;
    try {
      final map = json.decode(raw) as Map<String, dynamic>;
      var password = map['password']?.toString() ?? '';
      if (password.isNotEmpty) {
        try {
          password = EncryptionUtil.aesCbcDecrypt(password, _aesKey);
        } catch (_) {
          password = '';
        }
      }
      return LoginCredential(
        account: map['account']?.toString() ?? '',
        password: password,
        type: map['type']?.toString() ?? 'qr',
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> clear(String accountKey) async {
    await StorageManager.prefs.remove('$_prefix$accountKey');
  }
}
