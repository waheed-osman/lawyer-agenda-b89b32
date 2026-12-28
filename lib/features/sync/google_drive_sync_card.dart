import 'package:flutter/material.dart';

import '../../core/utils.dart';
import 'google_drive_sync.dart';

/// كارت مزامنة Google Drive المباشر بحساب المستخدم (أندرويد + ويندوز).
class GoogleDriveSyncCard extends StatefulWidget {
  const GoogleDriveSyncCard({super.key});

  @override
  State<GoogleDriveSyncCard> createState() => _GoogleDriveSyncCardState();
}

class _GoogleDriveSyncCardState extends State<GoogleDriveSyncCard> {
  final GoogleDriveSync _sync = GoogleDriveSync.i;
  bool _busy = false;
  DateTime? _lastSync;
  String? _email;
  bool _winConfigured = true;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final email = await _sync.trySilentSignInEmail();
    final last = await _sync.getLastSync();
    final winCfg = GoogleDriveSync.isWindowsDesktop
        ? await _sync.hasWindowsOAuthConfig()
        : true;
    if (!mounted) return;
    setState(() {
      _email = email;
      _lastSync = last;
      _winConfigured = winCfg;
    });
  }

  Future<void> _run(Future<void> Function() job) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await job();
    } catch (e) {
      if (mounted) toast(context, e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _configureWindowsOAuth() async {
    final idCtrl = TextEditingController();
    final secCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('إعداد دخول Google على ويندوز'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'الصق Desktop Client ID وClient Secret من Google Cloud Console (تُحفظ محلياً على جهازك فقط):',
              style: TextStyle(fontSize: 13),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: idCtrl,
              decoration: const InputDecoration(
                labelText: 'Desktop Client ID',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: secCtrl,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Client Secret',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('حفظ')),
        ],
      ),
    );
    if (ok == true && idCtrl.text.trim().isNotEmpty) {
      await _sync.saveWindowsOAuthConfig(
        clientId: idCtrl.text,
        clientSecret: secCtrl.text,
      );
      if (!mounted) return;
      setState(() => _winConfigured = true);
      toast(context, 'تم حفظ إعداد دخول Google على ويندوز محلياً.');
    }
    idCtrl.dispose();
    secCtrl.dispose();
  }

  Future<void> _doSignIn() async {
    if (GoogleDriveSync.isWindowsDesktop && !_winConfigured) {
      await _configureWindowsOAuth();
      if (!_winConfigured) return;
    }
    await _run(() async {
      final email = await _sync.signInEmail();
      if (!mounted) return;
      if (email != null) {
        setState(() => _email = email);
        toast(context, 'تم تسجيل الدخول: $email');
      }
    });
  }

  Future<void> _doSignOut() => _run(() async {
        await _sync.signOut();
        if (!mounted) return;
        setState(() => _email = null);
        toast(context, 'تم تسجيل الخروج من Google Drive');
      });

  Future<void> _doUpload() => _run(() async {
        final msg = await _sync.uploadBackup();
        final last = await _sync.getLastSync();
        if (!mounted) return;
        setState(() => _lastSync = last);
        toast(context, msg);
      });

  Future<void> _doRestore() async {
    final ok = await confirm(
      context,
      'سيتم استبدال بيانات هذا الجهاز بالنسخة المحفوظة في Google Drive. هل تريد المتابعة؟',
    );
    if (!ok) return;
    await _run(() async {
      final msg = await _sync.restoreBackup();
      final last = await _sync.getLastSync();
      if (!mounted) return;
      setState(() => _lastSync = last);
      toast(context, msg);
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final email = _email;
    final ls = _lastSync;
    final lastText = ls == null
        ? 'لم تتم مزامنة Drive بعد'
        : 'آخر مزامنة: ${fmtDate(ls)} ${ls.hour.toString().padLeft(2, '0')}:${ls.minute.toString().padLeft(2, '0')}';

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.cloud_done_outlined, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'مزامنة Google Drive بدون مفاتيح',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                if (email != null)
                  IconButton(
                    tooltip: 'تسجيل الخروج',
                    onPressed: _busy ? null : _doSignOut,
                    icon: const Icon(Icons.logout_rounded),
                  ),
                if (GoogleDriveSync.isWindowsDesktop && email == null)
                  IconButton(
                    tooltip: 'إعداد دخول ويندوز',
                    onPressed: _busy ? null : _configureWindowsOAuth,
                    icon: const Icon(Icons.settings_outlined),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            if (email == null) ...[
              Text(
                GoogleDriveSync.isWindowsDesktop
                    ? 'سجّل الدخول عبر المتصفح لمزامنة القضايا والجلسات والأتعاب والبيانات داخل المجلد المخفي في Drive.'
                    : 'سجّل الدخول بحساب Google لمزامنة القضايا والجلسات والأتعاب والبيانات داخل المجلد المخفي في Drive (سريعة وخفيفة دون استهلاك الذاكرة؛ وللمرفقات الكبيرة استخدم النسخة الاحتياطية المحلية).',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 10),
              FilledButton.icon(
                onPressed: _busy ? null : _doSignIn,
                icon: _busy
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.login_rounded),
                label: Text(
                  GoogleDriveSync.isWindowsDesktop && !_winConfigured
                      ? 'إعداد دخول Google على ويندوز'
                      : 'تسجيل الدخول بحساب Google',
                ),
              ),
            ] else ...[
              SelectableText(
                email,
                textDirection: TextDirection.ltr,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 2),
              Text(lastText, style: theme.textTheme.bodySmall),
              const SizedBox(height: 2),
              Text(
                'ترفع البيانات والجداول فقط (خفيفة وسريعة بدون المرفقات الثقيلة).',
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.outline),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _busy ? null : _doUpload,
                      icon: const Icon(Icons.cloud_upload_outlined),
                      label: const Text('رفع إلى Drive'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _busy ? null : _doRestore,
                      icon: const Icon(Icons.cloud_download_outlined),
                      label: const Text('استعادة من Drive'),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
