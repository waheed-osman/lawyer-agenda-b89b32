import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../data/backup.dart';

/// مزامنة مشروعات وبيانات أجندة المحامي مع Google Drive داخل المجلد المخفي للتطبيق (drive.appdata)
/// بدون الحاجة لأي GitHub Token أو كلمة سر تشفير يدوية.
/// يدعم أندرويد/iOS عبر google_sign_in، وويندوز ديسكتوب عبر OAuth 2.0 Loopback في المتصفح.
class GoogleDriveSync {
  GoogleDriveSync._();
  static final GoogleDriveSync i = GoogleDriveSync._();

  static const String _scopeDriveAppData = 'https://www.googleapis.com/auth/drive.appdata';
  static const String _backupFileName = 'lawyer_agenda_backup.json';
  static const String _lastSyncPrefKey = 'gdrive_last_sync_at';

  // مفاتيح إعدادات OAuth المحلية لويندوز فقط (لا توجد أي أسرار مدمجة داخل الكود)
  static const String _kWinCid = 'la_gdrive_win_cid';
  static const String _kWinCs = 'la_gdrive_win_cs';
  static const String _kWinAt = 'la_gdrive_win_at';
  static const String _kWinRt = 'la_gdrive_win_rt';
  static const String _kWinExp = 'la_gdrive_win_exp';
  static const String _kWinMail = 'la_gdrive_win_mail';

  final GoogleSignIn _signIn = GoogleSignIn(
    scopes: const <String>['email', _scopeDriveAppData],
  );

  static bool get isWindowsDesktop => !kIsWeb && Platform.isWindows;

  GoogleSignInAccount? get currentUser => isWindowsDesktop ? null : _signIn.currentUser;

  /// هل تم حفظ معرّف Desktop OAuth على هذا الجهاز (لويندوز فقط)؟
  Future<bool> hasWindowsOAuthConfig() async {
    final p = await SharedPreferences.getInstance();
    return (p.getString(_kWinCid) ?? '').trim().isNotEmpty;
  }

  /// حفظ معرّف Desktop OAuth محلياً على ويندوز فقط.
  Future<void> saveWindowsOAuthConfig({
    required String clientId,
    String clientSecret = '',
  }) async {
    final p = await SharedPreferences.getInstance();
    await p.setString(_kWinCid, clientId.trim());
    await p.setString(_kWinCs, clientSecret.trim());
  }

  /// إرجاع البريد الإلكتروني للحساب النشط (على أندرويد أو ويندوز).
  Future<String?> currentEmail() async {
    if (isWindowsDesktop) {
      final p = await SharedPreferences.getInstance();
      final mail = p.getString(_kWinMail);
      final rt = p.getString(_kWinRt);
      final at = p.getString(_kWinAt);
      if ((mail ?? '').isNotEmpty && ((rt ?? '').isNotEmpty || (at ?? '').isNotEmpty)) {
        return mail;
      }
      return null;
    }
    return _signIn.currentUser?.email;
  }

  Future<String?> trySilentSignInEmail() async {
    if (kIsWeb) return null;
    if (isWindowsDesktop) return currentEmail();
    try {
      final acc = await _signIn.signInSilently();
      return acc?.email;
    } catch (_) {
      return null;
    }
  }

  Future<GoogleSignInAccount?> trySilentSignIn() async {
    if (kIsWeb || isWindowsDesktop) return null;
    try {
      return await _signIn.signInSilently();
    } catch (_) {
      return null;
    }
  }

  Future<String?> signInEmail() async {
    if (kIsWeb) {
      throw StateError('مزامنة Google Drive مفعّلة حالياً على نسخة الأندرويد وويندوز.');
    }
    if (isWindowsDesktop) {
      try {
        return await _signInWindowsLoopback();
      } catch (e) {
        throw Exception(_friendlyError(e));
      }
    }
    final acc = await signIn();
    return acc?.email;
  }

  Future<GoogleSignInAccount?> signIn() async {
    if (kIsWeb) {
      throw StateError('مزامنة Google Drive مفعّلة حالياً على نسخة الأندرويد وويندوز.');
    }
    if (isWindowsDesktop) {
      throw StateError('استخدم تسجيل الدخول عبر المتصفح على ويندوز.');
    }
    try {
      return await _signIn.signIn();
    } catch (e) {
      throw Exception(_friendlyError(e));
    }
  }

  Future<String> _signInWindowsLoopback() async {
    final p = await SharedPreferences.getInstance();
    final clientId = (p.getString(_kWinCid) ?? '').trim();
    final clientSecret = (p.getString(_kWinCs) ?? '').trim();
    if (clientId.isEmpty) {
      throw Exception('أدخل Desktop OAuth Client ID أولاً من زر «إعداد دخول Google على ويندوز».');
    }

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final redirectUri = 'http://127.0.0.1:${server.port}/oauth2callback';
    final rnd = Random.secure();
    final state = List<int>.generate(16, (_) => rnd.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final authUri = Uri.https('accounts.google.com', '/o/oauth2/v2/auth', {
      'client_id': clientId,
      'redirect_uri': redirectUri,
      'response_type': 'code',
      'scope': 'email profile $_scopeDriveAppData',
      'access_type': 'offline',
      'prompt': 'consent',
      'state': state,
    });

    try {
      final opened = await launchUrl(authUri, mode: LaunchMode.externalApplication);
      if (!opened) throw Exception('browser');
    } catch (_) {
      await server.close(force: true);
      throw Exception('تعذّر فتح المتصفح لإتمام تسجيل الدخول.');
    }

    String? code;
    String? oauthErr;
    try {
      await for (final req in server.timeout(const Duration(minutes: 3))) {
        if (req.uri.path == '/oauth2callback') {
          code = req.uri.queryParameters['code'];
          oauthErr = req.uri.queryParameters['error'];
          if (req.uri.queryParameters['state'] != state) {
            code = null;
            oauthErr ??= 'state_mismatch';
          }
          req.response.statusCode = 200;
          req.response.headers.contentType = ContentType.html;
          req.response.write(
            oauthErr != null
                ? '<!doctype html><html dir="rtl" lang="ar"><meta charset="utf-8"><body style="font-family:sans-serif;text-align:center;padding:40px"><h2>تم إلغاء تسجيل الدخول</h2><p>يمكنك إغلاق هذه الصفحة والرجوع لأجندة المحامي.</p></body></html>'
                : '<!doctype html><html dir="rtl" lang="ar"><meta charset="utf-8"><body style="font-family:sans-serif;text-align:center;padding:40px"><h2>تم تسجيل الدخول بنجاح</h2><p>يمكنك إغلاق هذه الصفحة والرجوع لأجندة المحامي.</p></body></html>',
          );
          await req.response.close();
          break;
        } else {
          req.response.statusCode = 404;
          await req.response.close();
        }
      }
    } on TimeoutException {
      throw Exception('انتهى وقت انتظار تسجيل الدخول من المتصفح (3 دقائق).');
    } finally {
      await server.close(force: true);
    }

    if (oauthErr != null || code == null || code.isEmpty) {
      throw Exception('لم يكتمل تسجيل الدخول عبر المتصفح${oauthErr == null ? '' : ' ($oauthErr)'}.');
    }

    final body = <String, String>{
      'code': code,
      'client_id': clientId,
      'redirect_uri': redirectUri,
      'grant_type': 'authorization_code',
    };
    if (clientSecret.isNotEmpty) {
      body['client_secret'] = clientSecret;
    }

    final tokenRes = await http
        .post(Uri.https('oauth2.googleapis.com', '/token'), body: body)
        .timeout(const Duration(seconds: 20));
    if (tokenRes.statusCode != 200) {
      throw Exception('فشل تبادل رمز الدخول مع Google (HTTP ${tokenRes.statusCode}). تأكد من Client ID / Client Secret.');
    }

    final tok = jsonDecode(utf8.decode(tokenRes.bodyBytes)) as Map<String, dynamic>;
    final accessToken = '${tok['access_token'] ?? ''}';
    final refreshToken = '${tok['refresh_token'] ?? ''}';
    final expiresIn = (tok['expires_in'] as num?)?.toInt() ?? 3600;
    if (accessToken.isEmpty) {
      throw Exception('لم يُرجع Google رمز وصول صالح.');
    }

    final infoRes = await http
        .get(
          Uri.https('www.googleapis.com', '/oauth2/v2/userinfo'),
          headers: {'Authorization': 'Bearer $accessToken'},
        )
        .timeout(const Duration(seconds: 15));
    var email = 'حساب Google';
    if (infoRes.statusCode == 200) {
      final info = jsonDecode(utf8.decode(infoRes.bodyBytes)) as Map<String, dynamic>;
      final rawEmail = '${info['email'] ?? ''}'.trim();
      if (rawEmail.isNotEmpty) email = rawEmail;
    }

    await p.setString(_kWinAt, accessToken);
    if (refreshToken.isNotEmpty) {
      await p.setString(_kWinRt, refreshToken);
    }
    final expMs = DateTime.now().add(Duration(seconds: expiresIn - 60)).millisecondsSinceEpoch;
    await p.setInt(_kWinExp, expMs);
    await p.setString(_kWinMail, email);
    return email;
  }

  Future<Map<String, String>> _windowsAuthHeaders() async {
    final p = await SharedPreferences.getInstance();
    var accessToken = (p.getString(_kWinAt) ?? '').trim();
    final refreshToken = (p.getString(_kWinRt) ?? '').trim();
    final expMs = p.getInt(_kWinExp) ?? 0;
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    if (accessToken.isEmpty || nowMs >= expMs) {
      if (refreshToken.isEmpty) {
        throw StateError('انتهت جلسة ويندوز — سجّل الدخول بحساب Google مرة أخرى.');
      }
      final clientId = (p.getString(_kWinCid) ?? '').trim();
      final clientSecret = (p.getString(_kWinCs) ?? '').trim();
      if (clientId.isEmpty) {
        throw StateError('معرّف Desktop OAuth Client ID مفقود.');
      }
      final body = <String, String>{
        'refresh_token': refreshToken,
        'client_id': clientId,
        'grant_type': 'refresh_token',
      };
      if (clientSecret.isNotEmpty) body['client_secret'] = clientSecret;
      final res = await http
          .post(Uri.https('oauth2.googleapis.com', '/token'), body: body)
          .timeout(const Duration(seconds: 20));
      if (res.statusCode != 200) {
        throw StateError('تعذّر تجديد جلسة Google على ويندوز — سجّل الدخول مرة أخرى.');
      }
      final tok = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      accessToken = '${tok['access_token'] ?? ''}';
      final expiresIn = (tok['expires_in'] as num?)?.toInt() ?? 3600;
      await p.setString(_kWinAt, accessToken);
      await p.setInt(_kWinExp, DateTime.now().add(Duration(seconds: expiresIn - 60)).millisecondsSinceEpoch);
    }
    return <String, String>{'Authorization': 'Bearer $accessToken'};
  }

  Future<void> signOut() async {
    if (isWindowsDesktop) {
      final p = await SharedPreferences.getInstance();
      await p.remove(_kWinAt);
      await p.remove(_kWinRt);
      await p.remove(_kWinExp);
      await p.remove(_kWinMail);
      return;
    }
    try {
      await _signIn.signOut();
    } catch (_) {}
  }

  Future<DateTime?> getLastSync() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_lastSyncPrefKey);
      return raw == null ? null : DateTime.tryParse(raw);
    } catch (_) {
      return null;
    }
  }

  Future<void> _saveLastSync(DateTime dt) async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_lastSyncPrefKey, dt.toIso8601String());
    } catch (_) {}
  }

  Future<Map<String, String>> _authHeaders() async {
    if (isWindowsDesktop) {
      return _windowsAuthHeaders();
    }
    final user = _signIn.currentUser ?? await _signIn.signInSilently();
    if (user == null) {
      throw StateError('سجّل الدخول بحساب Google أولاً.');
    }
    try {
      return await user.authHeaders;
    } catch (e) {
      // إعادة محاولة واحدة بعد 800ms لتخطي خطأ main thread deadlock الذي يظهر أحياناً بعد أول موافقة Android.
      if (e.toString().toLowerCase().contains('deadlock')) {
        await Future<void>.delayed(const Duration(milliseconds: 800));
        return await user.authHeaders;
      }
      rethrow;
    }
  }

  Future<String?> _findBackupFileId(Map<String, String> headers) async {
    final uri = Uri.https('www.googleapis.com', '/drive/v3/files', <String, String>{
      'spaces': 'appDataFolder',
      'q': "name='$_backupFileName' and trashed=false",
      'fields': 'files(id,name,modifiedTime,size)',
      'pageSize': '5',
    });
    final res = await http.get(uri, headers: headers).timeout(const Duration(seconds: 30));
    if (res.statusCode != 200) {
      throw Exception('تعذّر قراءة قائمة نسخ Drive (${res.statusCode}).');
    }
    final data = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
    final files = (data['files'] as List?) ?? const <dynamic>[];
    if (files.isEmpty) return null;
    final first = files.first as Map<String, dynamic>;
    return first['id'] as String?;
  }

  static String formatSize(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    final kb = (bytes / 1024).round();
    return '${kb < 1 ? 1 : kb} KB';
  }

  /// يرفع نسخة JSON كاملة من بيانات التطبيق إلى المجلد المخفي في Google Drive.
  Future<String> uploadBackup() async {
    try {
      final headers = await _authHeaders();
      final jsonText = await Backup.exportJson(withFiles: false);
      final jsonBytes = Uint8List.fromList(utf8.encode(jsonText));
      final existingId = await _findBackupFileId(headers);

      if (existingId != null) {
        final uri = Uri.https(
          'www.googleapis.com',
          '/upload/drive/v3/files/$existingId',
          const <String, String>{'uploadType': 'media'},
        );
        final res = await http
            .patch(
              uri,
              headers: <String, String>{
                ...headers,
                'Content-Type': 'application/json; charset=utf-8',
              },
              body: jsonBytes,
            )
            .timeout(const Duration(seconds: 90));
        if (res.statusCode < 200 || res.statusCode >= 300) {
          throw Exception('فشل تحديث النسخة على Drive (${res.statusCode}).');
        }
      } else {
        const boundary = 'lawyer_agenda_drive_boundary';
        final meta = jsonEncode(<String, dynamic>{
          'name': _backupFileName,
          'parents': const <String>['appDataFolder'],
          'mimeType': 'application/json',
        });
        final builder = BytesBuilder(copy: false)
          ..add(utf8.encode(
            '--$boundary\r\n'
            'Content-Type: application/json; charset=UTF-8\r\n\r\n'
            '$meta\r\n'
            '--$boundary\r\n'
            'Content-Type: application/json; charset=UTF-8\r\n\r\n',
          ))
          ..add(jsonBytes)
          ..add(utf8.encode('\r\n--$boundary--\r\n'));
        final bodyBytes = builder.takeBytes();
        final uri = Uri.https(
          'www.googleapis.com',
          '/upload/drive/v3/files',
          const <String, String>{'uploadType': 'multipart'},
        );
        final res = await http
            .post(
              uri,
              headers: <String, String>{
                ...headers,
                'Content-Type': 'multipart/related; boundary=$boundary',
              },
              body: bodyBytes,
            )
            .timeout(const Duration(seconds: 90));
        if (res.statusCode < 200 || res.statusCode >= 300) {
          throw Exception('فشل رفع النسخة إلى Drive (${res.statusCode}).');
        }
      }

      await _saveLastSync(DateTime.now());
      return 'تم رفع نسخة القضايا والبيانات على Google Drive بنجاح (${formatSize(jsonBytes.length)}).';
    } catch (e) {
      throw Exception(_friendlyError(e));
    }
  }

  /// ينزّل آخر نسخة محفوظة في Google Drive ويستعيدها داخل قاعدة البيانات المحلية.
  Future<String> restoreBackup() async {
    try {
      final headers = await _authHeaders();
      final fileId = await _findBackupFileId(headers);
      if (fileId == null) {
        return 'لا توجد نسخة محفوظة على حساب Google هذا بعد.';
      }
      final uri = Uri.https(
        'www.googleapis.com',
        '/drive/v3/files/$fileId',
        const <String, String>{'alt': 'media'},
      );
      final res = await http.get(uri, headers: headers).timeout(const Duration(seconds: 90));
      if (res.statusCode != 200) {
        throw Exception('تعذّر تنزيل النسخة من Drive (${res.statusCode}).');
      }
      final jsonText = utf8.decode(res.bodyBytes);
      await Backup.restoreJson(jsonText, keepLocalFiles: true);
      await _saveLastSync(DateTime.now());
      return 'تمت استعادة بياناتك من Google Drive بنجاح (${formatSize(res.bodyBytes.length)}).';
    } catch (e) {
      throw Exception(_friendlyError(e));
    }
  }

  String _friendlyError(Object e) {
    final s = e.toString();
    final low = s.toLowerCase();
    if (low.contains('apiexception: 10') || low.contains('sign_in_failed')) {
      return 'إعداد Google Cloud غير مكتمل لهذا التطبيق (تأكد من Android OAuth Client وبصمتَي SHA-1 لـ com.lawyer.agenda).';
    }
    if (low.contains('accessnotconfigured') || low.contains('drive api has not been used')) {
      return 'Google Drive API غير مفعّل في مشروع Google Cloud.';
    }
    if (low.contains('out of memory') || low.contains('outofmemory')) {
      return 'حجم المرفقات كبير على ذاكرة الهاتف. تم تحويل مزامنة Drive للبيانات والجداول فقط.';
    }
    if (low.contains('network') || low.contains('socketexception')) {
      return 'تعذّر الاتصال بالإنترنت. حاول مرة أخرى.';
    }
    return s.replaceFirst('Exception: ', '');
  }
}
