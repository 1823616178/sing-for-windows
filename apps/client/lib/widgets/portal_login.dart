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
  bool hostIsHttp = false,
}) => showOrbitModal<ImportPreview>(
  context: context,
  title: profile == null ? 'SBM 用户门户' : '重新登录 SBM',
  icon: LucideIcons.userRound,
  barrierDismissible: false,
  body: PortalLoginForm(
    controller: controller,
    profile: profile,
    server: server,
    host: host,
    hostIsHttp: hostIsHttp,
  ),
  actions: const [],
);

class PortalLoginForm extends StatefulWidget {
  const PortalLoginForm({
    super.key,
    required this.controller,
    this.onPreviewReady,
    this.profile,
    this.server,
    this.host,
    this.hostIsHttp = false,
    this.compactHeader = false,
  });

  final String? server;
  final String? host;
  final bool hostIsHttp;
  final ClientController controller;
  final ProfileSummary? profile;
  final ValueChanged<ImportPreview>? onPreviewReady;
  final bool compactHeader;

  @override
  State<PortalLoginForm> createState() => _PortalLoginFormState();
}

class _PortalLoginFormState extends State<PortalLoginForm> {
  late final _server = TextEditingController(
    text: widget.host != null
        ? '${widget.hostIsHttp ? 'http' : 'https'}://${widget.host!}'
        : widget.profile == null
        ? ''
        : '${widget.profile!.sourceIsHttp ? 'http' : 'https'}://${widget.profile!.sourceHost}',
  );
  final _name = TextEditingController();
  final _scope = TextEditingController();
  bool _singleServer = false;
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  final _display = TextEditingController();
  final _invite = TextEditingController();
  bool _register = false;
  String? _routing;
  String? _notice;
  String? _error;
  bool _busy = false;
  bool _probing = false;

  @override
  void dispose() {
    _server.dispose();
    _name.dispose();
    _scope.dispose();
    _password.dispose();
    _confirm.dispose();
    _display.dispose();
    _invite.dispose();
    super.dispose();
  }

  void _switchMode(bool register) {
    if (_busy || _register == register) return;
    _password.clear();
    _confirm.clear();
    _invite.clear();
    setState(() {
      _notice = null;
      _error = null;
      _register = register;
    });
  }

  Future<void> _probeServer() async {
    if (_busy) return;
    final baseUrl = _server.text.trim();
    if (baseUrl.isEmpty) {
      setState(() {
        _notice = null;
        _error = '请先输入中心地址，例如 https://panel.example.com';
      });
      return;
    }
    setState(() {
      _busy = true;
      _probing = true;
      _notice = null;
      _error = null;
    });
    try {
      final s = await widget.controller.portalHealth(baseUrl);
      if (mounted) setState(() => _notice = s);
    } catch (e) {
      if (mounted) {
        setState(
          () => _error = e is ClientError ? e.userMessage : '无法连接到中心，请核对地址与网络',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _probing = false;
        });
      }
    }
  }

  Future<void> _submit() async {
    if (_busy) return;
    final baseUrl = _server.text.trim();
    final userName = _name.text.trim();
    final uri = Uri.tryParse(baseUrl);
    if (uri == null ||
        !(uri.isScheme('http') || uri.isScheme('https')) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        !const ['', '/', '/portal', '/portal/'].contains(uri.path)) {
      setState(
        () => _error = '请输入 HTTP 或 HTTPS 中心地址，例如 https://panel.example.com',
      );
      return;
    }
    if (userName.isEmpty || _password.text.isEmpty) {
      setState(() => _error = '请填写用户名和密码');
      return;
    }
    if (!_register && _singleServer &&
        !RegExp(r'^[a-z0-9_-]{1,32}$').hasMatch(_scope.text.trim())) {
      setState(() => _error = '服务器 ID 限 1–32 位小写字母、数字、下划线或短横线');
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
        server: _singleServer ? _scope.text.trim() : widget.server,
        routing: _routing,
      );
      if (!mounted) return;
      _password.clear();
      if (widget.onPreviewReady != null) {
        setState(() => _busy = false);
        widget.onPreviewReady!(result);
      } else if (ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop(result);
      } else {
        setState(() => _busy = false);
      }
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

  @override
  Widget build(BuildContext context) {
    final t = context.orbit;
    final refresh = widget.profile != null;
    final canSwitchMode = !refresh && widget.server == null;
    final serverReadOnly = refresh || widget.host != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (canSwitchMode) ...[
          OrbitSegmentedControl<bool>(
            expand: true,
            enabled: !_busy,
            value: _register,
            onChanged: _switchMode,
            options: const [
              OrbitSegmentOption(
                value: false,
                label: '登录 SBM',
                icon: LucideIcons.logIn,
              ),
              OrbitSegmentOption(
                value: true,
                label: '注册账号',
                icon: LucideIcons.userPlus,
              ),
            ],
          ),
          const SizedBox(height: 12),
        ],
        if (!widget.compactHeader || _register || refresh) ...[
          Text(
            _register
                ? '创建 SBM 用户账号。若管理员开启邀请注册，请填写一次性邀请码。'
                : refresh
                ? '会话已失效。请使用原账号登录，确认预览后再更新配置。'
                : '保存后每 15 分钟静默检查账号与节点更新，Windows 使用 DPAPI 加密保存令牌，不保存密码。',
            style: TextStyle(fontSize: 12, height: 1.5, color: t.textSecondary),
          ),
          const SizedBox(height: 14),
        ],
        if (widget.server != null) ...[
          OrbitBanner(
            tone: OrbitBannerTone.notice,
            message: '单服务器配置 · ${widget.server!}，请登录以单独保存',
          ),
          const SizedBox(height: 12),
        ],
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: OrbitTextField(
            label: '中心地址',
            labelTrailing: InkWell(
              onTap: _busy ? null : _probeServer,
              mouseCursor: _busy
                  ? SystemMouseCursors.basic
                  : SystemMouseCursors.click,
              borderRadius: BorderRadius.circular(4),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _probing ? LucideIcons.loader : LucideIcons.radio,
                      size: 12,
                      color: _busy ? t.textDisabled : t.accentPrimary,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      _probing ? '检测中…' : '检测中心',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                        color: _busy ? t.textDisabled : t.accentPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            controller: _server,
            hintText: 'https://panel.example.com',
            prefixIcon: LucideIcons.globe,
            readOnly: serverReadOnly,
            enabled: !_busy,
            autofocus: !refresh && !widget.compactHeader,
            textInputAction: TextInputAction.next,
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: OrbitTextField(
            label: '用户名',
            controller: _name,
            hintText: _register ? '小写字母或数字开头，1–32 位' : '输入门户用户名',
            prefixIcon: LucideIcons.userRound,
            enabled: !_busy,
            autofocus: refresh,
            textInputAction: TextInputAction.next,
          ),
        ),
        if (_register) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: OrbitTextField(
              label: '昵称（可选）',
              controller: _display,
              hintText: '用于在概览卡片展示',
              prefixIcon: LucideIcons.badgeInfo,
              enabled: !_busy,
              textInputAction: TextInputAction.next,
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: OrbitTextField(
              label: '邀请码（按需填写）',
              controller: _invite,
              hintText: '开启邀请注册时必填',
              prefixIcon: LucideIcons.ticket,
              enabled: !_busy,
              textInputAction: TextInputAction.next,
            ),
          ),
        ],
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: OrbitTextField(
            label: '密码',
            controller: _password,
            hintText: _register ? '至少 9 个字符，最多 72 字节' : '输入门户密码',
            prefixIcon: LucideIcons.lock,
            obscureText: true,
            showPasswordToggle: true,
            enabled: !_busy,
            textInputAction: _register
                ? TextInputAction.next
                : TextInputAction.done,
            onSubmitted: _register ? null : (_) => _submit(),
          ),
        ),
        if (_register)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: OrbitTextField(
              label: '确认密码',
              controller: _confirm,
              hintText: '再次输入密码',
              prefixIcon: LucideIcons.lockKeyhole,
              obscureText: true,
              showPasswordToggle: true,
              enabled: !_busy,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _submit(),
            ),
          ),
        if (!_register) ...[
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('分流模式', style: TextStyle(fontSize: 12, color: t.textSecondary)),
              if (canSwitchMode)
                OrbitButton(
                  label: _singleServer ? '恢复全部服务器' : '指定服务器',
                  compact: true,
                  style: OrbitButtonStyle.link,
                  onPressed: _busy ? null : () => setState(() {
                    _singleServer = !_singleServer;
                    _error = null;
                  }),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final mode in <(String?, String)>[
                if (refresh) (null, '保留原模式'),
                ('', '跟随分组'),
                ('global', '全局代理'),
                ('cn', '中外分流'),
                ('direct', '全局直连'),
              ])
                OrbitButton(
                  label: mode.$2,
                  compact: true,
                  style: (_routing ?? (refresh ? null : '')) == mode.$1
                      ? OrbitButtonStyle.tinted
                      : OrbitButtonStyle.secondary,
                  onPressed: _busy
                      ? null
                      : () => setState(() => _routing = mode.$1),
                ),
            ],
          ),
          const SizedBox(height: 12),
        ],
        if (!_register && _singleServer) ...[
          OrbitTextField(
            label: '仅导入此服务器',
            controller: _scope,
            hintText: '输入中心服务器 ID，例如 hk1',
            enabled: !_busy,
            prefixIcon: LucideIcons.server,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 12),
        ],
        if (_notice != null) ...[
          OrbitBanner(tone: OrbitBannerTone.notice, message: _notice!),
          const SizedBox(height: 12),
        ],
        if (_error != null) ...[
          OrbitBanner(tone: OrbitBannerTone.error, message: _error!),
          const SizedBox(height: 12),
        ],
        const SizedBox(height: 2),
        OrbitButton(
          style: OrbitButtonStyle.primary,
          expand: true,
          icon: _busy && !_probing
              ? LucideIcons.loader
              : (_register ? LucideIcons.userPlus : LucideIcons.logIn),
          label: _register
              ? (_busy && !_probing ? '正在注册…' : '提交注册')
              : (_busy && !_probing ? '正在登录并获取配置…' : '登录并获取配置'),
          onPressed: _busy ? null : _submit,
        ),
      ],
    );
  }
}
