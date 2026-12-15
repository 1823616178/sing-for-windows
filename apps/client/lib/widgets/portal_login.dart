import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../models/client_models.dart';
import '../state/client_controller.dart';
import '../theme/orbit_theme.dart';
import 'orbit_ui.dart';

Future<ImportPreview?> showPortalLogin(
  BuildContext context,
  ClientController controller, {
  ProfileSummary? profile,
  String? server,
  String? host,
}) => showOrbitModal<ImportPreview>(
  context: context,
  title: profile == null ? 'SBM 用户门户' : '重新登录 SBM',
  icon: LucideIcons.userRound,
  barrierDismissible: false,
  body: _PortalLoginForm(
    controller: controller,
    profile: profile,
    server: server,
    host: host,
  ),
  actions: const [],
);

class _PortalLoginForm extends StatefulWidget {
  const _PortalLoginForm({
    required this.controller,
    this.profile,
    this.server,
    this.host,
  });
  final String? server, host;
  final ClientController controller;
  final ProfileSummary? profile;

  @override
  State<_PortalLoginForm> createState() => _PortalLoginFormState();
}

class _PortalLoginFormState extends State<_PortalLoginForm> {
  late final _server = TextEditingController(
    text: widget.host != null
        ? 'https://${widget.host!}'
        : widget.profile == null
        ? ''
        : 'https://${widget.profile!.sourceHost}',
  );
  final _name = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  final _display = TextEditingController();
  final _invite = TextEditingController();
  bool _register = false;
  String? _notice;
  String? _error;
  bool _busy = false;
  bool _probing = false;

  @override
  void dispose() {
    _server.dispose();
    _name.dispose();
    _password.dispose();
    _confirm.dispose();
    _display.dispose();
    _invite.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final baseUrl = _server.text.trim();
    final userName = _name.text.trim();
    final uri = Uri.tryParse(baseUrl);
    if (uri == null ||
        !uri.isScheme('https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        !const ['', '/', '/portal', '/portal/'].contains(uri.path)) {
      setState(() => _error = '请输入 HTTPS 中心地址，例如 https://panel.example.com');
      return;
    }
    if (userName.isEmpty || _password.text.isEmpty) {
      setState(() => _error = '请填写用户名和密码');
      return;
    }
    if (_register) {
      if (_display.text.trim().runes.length > 64) {
        setState(() => _error = '昵称最多 64 个字符');
        return;
      }
      if (!RegExp(r'^[a-z0-9][a-z0-9_-]{0,31}$').hasMatch(userName)) {
        setState(() => _error = '用户名以小写字母或数字开头，可含下划线和短横线，最多 32 位');
        return;
      }
      if (_password.text.runes.length < 9 ||
          utf8.encode(_password.text).length > 72) {
        setState(() => _error = '密码至少 9 个字符，最多 72 个 UTF-8 字节');
        return;
      }
      if (_password.text != _confirm.text) {
        setState(() => _error = '两次输入的密码不一致');
        return;
      }
    }
    setState(() {
      _notice = null;
      _busy = true;
      _error = null;
    });
    try {
      if (_register) {
        final pending = await widget.controller.portalRegister(
          baseUrl: baseUrl,
          userName: userName,
          password: _password.text,
          displayName: _display.text.trim(),
          invite: _invite.text.trim(),
        );
        if (!mounted) return;
        _password.clear();
        _invite.clear();
        _confirm.clear();
        setState(() {
          _notice = pending
              ? '注册已提交，请等待管理员审核并分配节点后再登录。'
              : '注册成功。请确认管理员已分配节点，再登录获取配置。';
          _busy = false;
          _register = false;
        });
        return;
      }
      final result = await widget.controller.previewPortalLogin(
        baseUrl: baseUrl,
        userName: userName,
        password: _password.text,
        profileId: widget.profile?.id,
        server: widget.server,
      );
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      _password.clear();
      Navigator.of(context).pop(result);
    } catch (e) {
      if (!mounted) return;
      _password.clear();
      _confirm.clear();
      setState(() {
        _busy = false;
        _error = e is ClientError ? e.userMessage : '无法获取配置，请稍后重试';
      });
    }
  }

  Widget _field(
    String label,
    TextEditingController controller, {
    String? hint,
    bool password = false,
    bool readOnly = false,
    bool autofocus = false,
  }) {
    final t = context.orbit;
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(label, style: TextStyle(color: t.textSecondary, fontSize: 12.5)),
          const SizedBox(height: 5),
          TextField(
            controller: controller,
            readOnly: readOnly,
            enabled: !_busy,
            autofocus: autofocus,
            autocorrect: false,
            enableSuggestions: false,
            obscureText: password,
            textInputAction: password && (!_register || controller == _confirm)
                ? TextInputAction.done
                : TextInputAction.next,
            onSubmitted: password && (!_register || controller == _confirm)
                ? (_) => _submit()
                : null,
            style: TextStyle(fontSize: 13, color: t.textPrimary),
            cursorColor: t.accentPrimary,
            decoration: InputDecoration(
              hintText: hint,
              hintStyle: TextStyle(color: t.textMuted),
              isDense: true,
              filled: true,
              fillColor: t.appBg,
              contentPadding: const EdgeInsets.all(11),
              enabledBorder: OutlineInputBorder(
                borderSide: BorderSide(color: t.borderControl),
              ),
              focusedBorder: OutlineInputBorder(
                borderSide: BorderSide(color: t.accentPrimary),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final refresh = widget.profile != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          _register
              ? '创建 SBM 用户账号。管理员开启邀请注册时，请填写一次性邀请码。'
              : refresh
              ? '会话已失效。请使用原账号登录，确认预览后再更新配置。'
              : '保存后每 15 分钟同步账号和节点，检查 TUIC / VLESS / Hysteria2 配置更新。Windows 会加密保存令牌，不保存密码。',
          style: TextStyle(
            fontSize: 12.5,
            height: 1.5,
            color: context.orbit.textSecondary,
          ),
        ),
        const SizedBox(height: 14),
        _field(
          '中心地址',
          _server,
          hint: 'https://panel.example.com',
          readOnly: refresh || widget.host != null,
          autofocus: !refresh,
        ),
        if (widget.server != null)
          Text(
            '单服务器配置 · ${widget.server!}，请登录以单独保存',
            style: TextStyle(color: context.orbit.accentPrimary),
          ),
        _field('用户名', _name, autofocus: refresh),
        if (_register) ...[
          _field('昵称（可选）', _display),
          _field('邀请码（按需填写）', _invite),
        ],
        _field(
          '密码',
          _password,
          password: true,
          hint: _register ? '至少 9 个字符，最多 72 个 UTF-8 字节' : null,
        ),
        if (_register) _field('确认密码', _confirm, password: true),
        if (_notice != null) ...[
          OrbitBanner(tone: OrbitBannerTone.notice, message: _notice!),
          const SizedBox(height: 12),
        ],
        if (_error != null) ...[
          OrbitBanner(tone: OrbitBannerTone.error, message: _error!),
          const SizedBox(height: 12),
        ],
        OrbitButton(
          style: OrbitButtonStyle.primary,
          expand: true,
          icon: _busy ? LucideIcons.loader : LucideIcons.logIn,
          label: _probing
              ? '正在检测中心…'
              : _register
              ? (_busy ? '正在注册…' : '提交注册')
              : (_busy ? '正在登录并获取配置…' : '登录并获取配置'),
          onPressed: _busy ? null : _submit,
        ),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          children: [
            OrbitButton(
              label: '检测中心',
              compact: true,
              style: OrbitButtonStyle.link,
              onPressed: _busy
                  ? null
                  : () async {
                      setState(() {
                        _busy = true;
                        _probing = true;
                        _notice = null;
                        _error = null;
                      });
                      try {
                        final s = await widget.controller.portalHealth(
                          _server.text.trim(),
                        );
                        if (mounted) setState(() => _notice = s);
                      } catch (e) {
                        if (mounted) setState(() => _error = e.toString());
                      } finally {
                        if (mounted) {
                          setState(() {
                            _busy = false;
                            _probing = false;
                          });
                        }
                      }
                    },
            ),
            if (!refresh && widget.server == null)
              Align(
                widthFactor: 1,
                alignment: Alignment.centerRight,
                child: OrbitButton(
                  style: OrbitButtonStyle.link,
                  label: _register ? '返回登录' : '注册账号',
                  onPressed: _busy
                      ? null
                      : () {
                          _password.clear();
                          _confirm.clear();
                          _invite.clear();
                          setState(() {
                            _notice = null;
                            _error = null;
                            _register = !_register;
                          });
                        },
                ),
              ),
          ],
        ),
      ],
    );
  }
}
